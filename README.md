# your-own-ci: a nix builder on AWS that deletes itself

I run a lot of coding agents at once, working on [burl](https://github.com/developmeh/burl), it's a bit large at this point and the automation has grown alongside. By the time I got comfortable leaving the agents unattended I didn't have enough compute to keep the work from backing up. I needed to expand, I needed a reliable way to distribute builds arbitrarily to any of the various compute resources I own: a Mac, and old gaming laptop, my old desktop, AWS EC2. I also needed to be frugal, electricity is expensive and I needed the resources to only run when needed. This is the culmination of that need, and it's a WIP so it's messy. Using an EC2 running NixOS _remote builder_ I measure my queue spin up an instance and after 30 minutes with no build and no ssh session it terminates itself, deleted, disk and all. The next build that needs it makes a new one, which only really lags about 80 to 100 seconds.

To be upfront that this is a demonstration cut. Burl's version also deals with boxes I stopped by hand, orphaned instances, per-run instance types, a "router" with slots and reservations, a stall watchdog and a live fleet pane (see below). The idle script here has passing specs and the shell is linted, but I haven't run this extract against a fresh AWS account, so in the words of Donald Knuth - _Beware of bugs in the above code; I have only proved it correct, not tried it._, and let it spend your money. The longer story is on [developmeh.com](https://developmeh.com/i-made-a-thing/box-and-desk/).

```
terraform/          launch template, instant EC2 fleet, budget
  configuration.nix.tftpl   the box's NixOS, sent as gzipped user data
  idle.sh                   the idle auto-down, run by a timer on the box
box.sh              up | down | status | builder-line
test/               bats specs for idle.sh
docs/               screenshots from burl, simulated data
```

## Nix is why any of this works

I'm biased here, I've been pushing nix at every problem for a while now. But I really don't think a throwaway builder is practical without it, or at least I wouldn't want to build one. A nix build is a derivation (pronounced repeatable), which is a recipe where each input (each source, compiler, flag and dependency) is named by a hash. The output path is worked out from those hashes before anything runs. Think of a recipe that lists the exact brand and batch of every ingredient. Anyone who follows it makes the same dish. Any `x86_64-linux` machine that runs the derivation in nix's sandbox produces the same store path, and the result comes back as an ordinary path in your local store.

The config is pretty terse, which is sometimes what keeps Nix out of people's toolchain, this isn't so bad though. `box.sh builder-line` prints them for you with your ssh user and key filled in, and it looks something like this:

```nix
nix.distributedBuilds = true;
nix.buildMachines = [{
  hostName = "buildbox";
  protocol = "ssh-ng";
  system = "x86_64-linux";
  maxJobs = 8;          # the box's vCPU count
  speedFactor = 2;
  supportedFeatures = [ "big-parallel" "benchmark" ];
}];
nix.settings.builders-use-substitutes = true;
```

Two settings, `builders-use-substitutes` and `trusted-users` do most of the lifting. Substitutes on your side(local) tells the box(remote builder) to fetch what it's missing from cache.nixos.org itself, instead of your laptop pushing the inputs(dependencies) to the remote Nix store. Thus a fresh box fills its store from the public cache. On the box, the `nixbuilder` account is in `trusted-users`, so your laptop can send it paths that are unsigned securely, like the contents of your working copy or work tree.

This is also why I'm comfortable letting the box delete itself. It felt all Marie Kondo when I could say to the EBS, "you have brought me joy but I need you no longer so I am going to let you go." The next remote build is just the same one built up from nothing, wonder why they called it Nix? What a derivation declares as an output is what copies back, thus nothing valuable is ever only on the builder. I haven't computed the cost of refilling the store on each new remote but after the first run it's mostly hydrated.

### Gotcha, Evaluations

Nix can also treat the remote machine as the store itself (`--store ssh-ng://buildbox`), so evaluation writes there too, this is great but comes with some caveats to its use. In burl, evaluating a check took 3 seconds against my local store and 301 seconds pinned to the AWS box. So keep the box in `buildMachines` and send it builds, not evaluation.

That split makes more sense once you see the two steps inside each nix build. Evaluation is nix reading your `.nix` files and running the language to work out what needs building. Each package touched becomes a derivation, a `.drv` file in the store that spells out the inputs and the build command, and writing those files is called instantiating. Building, which nix calls realizing, is running a derivation to produce its output. A remote builder only needs that second step. Your computer does the evaluating and sends the box what each build needs, and the box only runs the builds. When the box is the store, every `.drv` that evaluation writes becomes a trip over ssh, and for a check the size of burl's that is where the 301 seconds went.

## What ends up on the box

Per remote configuration is written once and aside from the store is static, so a remote is the NixOS project's AMI and a NixOS configuration sent as user data, rendered by the terraform. The image runs `amazon-init`, which writes that configuration and runs `nixos-rebuild switch` at boot, activating the configuration.

```mermaid
flowchart TB
  subgraph laptop["Your machine: box.sh up"]
    tfvars["terraform.tfvars<br/>types, idle minutes, ssh CIDR, budget"]
    tmpl["configuration.nix.tftpl"]
    idle["idle.sh"]
    key["builder public key"]
    render["tofu templatefile<br/>then base64gzip"]
    tfvars --> render
    tmpl --> render
    idle -->|"embedded in a Nix string"| render
    key --> render
  end

  subgraph aws["AWS"]
    lt["Launch template<br/>NixOS AMI, gp3 root, delete on termination<br/>shutdown behavior: terminate"]
    sg["Security group<br/>port 22 from one address"]
    fleet["Instant EC2 Fleet, on-demand<br/>r7a.2xlarge, then r6i.2xlarge,<br/>in any default subnet"]
    budget["Budget, credits excluded<br/>alerts at 50, 80, 100 percent"]
    sg --> lt
    lt --> fleet
  end

  render -->|"user data, at most 14 KB"| lt

  subgraph box["The box, at first boot"]
    init["amazon-init<br/>writes /etc/nixos/configuration.nix<br/>runs nixos-rebuild switch"]
    user["nixbuilder user<br/>trusted by nix, your key only"]
    nixs["nix settings<br/>flakes, min-free, max-free"]
    weight["nix-daemon CPUWeight 20<br/>so sshd stays responsive"]
    swap["swap at half of RAM"]
    sshd["sshd, no passwords<br/>keepalive 60 s x 3"]
    timer["buildbox-idle timer<br/>runs idle.sh every minute"]
    init --> user & nixs & weight & swap & sshd & timer
  end

  fleet -->|"launches one instance"| init
```

## How it knows to shut down

Because I'd forget, or my laptop would be asleep, I avoided a local process that had to monitor the remote's existence. So the remote decides for itself. A systemd timer runs `idle.sh` every minute and the script checks if there is a build directory under `/nix/var/nix/builds`, and if anybody is connected on port 22. If both those checks are 'no' it starts accumulating time, which is reset if there is an interruption. After the timer has expired, 30 minutes default, it stops sshd so nothing new can connect, checks once more in case something snuck in that last minute, and powers off. The launch template sets `instance_initiated_shutdown_behavior = "terminate"` and the root volume has `delete_on_termination`. So a power-off is the end of the instance and its disk, nothing is left stopped billing for storage.

```mermaid
flowchart TD
  tick(["buildbox-idle timer, every minute"]) --> probe{"A build directory in /nix/var/nix/builds,<br/>or an established ssh connection on port 22?"}
  probe -->|"yes"| mark["Record now as the last busy time"] --> done(["Wait for the next tick"])
  probe -->|"no"| first{"Any last busy time recorded?<br/>It lives in /run, cleared every boot"}
  first -->|"no, so the box just booted"| mark
  first -->|"yes"| window{"Idle for idle_minutes?<br/>Measured on uptime, not the wall clock"}
  window -->|"not yet"| done
  window -->|"yes"| stop["Stop sshd so nothing new can connect.<br/>Open sessions survive: KillMode=process"]
  stop --> final{"Busy at the final check?"}
  final -->|"yes"| restart["Start sshd again,<br/>record now as busy"] --> done
  final -->|"no"| off["systemctl poweroff"]
  off -->|"fails"| recover["Start sshd again, exit 1,<br/>try again next tick"] --> done
  off -->|"succeeds"| term["EC2 sees a shutdown from inside:<br/>terminate, per the launch template"]
  term --> gone(["Instance and root volume deleted.<br/>Billing stops."])
```

A couple of smaller guards feed into that loop. sshd drops a client after three missed keepalives a minute apart (`ClientAliveInterval 60`, `ClientAliveCountMax 3`), so a laptop that went to sleep in the middle of a build shows up as idle in three minutes instead of the kernel's two hours. Each probe also treats something missing as idle, so a box that doesn't have a builds directory yet still counts down instead of staying up forever. The idle clock runs on uptime rather than the wall clock, so a clock jump can't cut the window short.

## Rubber Meets the Road (Your Mileage may Vary)

I sized the box by memory and not cores, so this is a rubber meets the road kind of decision you might need to adjust. In burl a full check with 14 jobs took 1762 s and peaked at 28.5 GiB. With 4 jobs it took 1733 s at 21.1 GiB, so the extra jobs bought nothing but a bigger peak. The default is a 64 GiB memory-optimized type, `r7a.2xlarge` first and `r6i.2xlarge` if there's no capacity, tried in every default subnet by an instant EC2 Fleet with `prioritized` allocation. What matters is the vCPU count, because nix sends the box a fixed `maxJobs` no matter which type the fleet picked. That count also has to fit your on-demand vCPU quota (`vcpu_quota`), which on a new account is often pretty small. Both are checked as preconditions so a bad plan fails before EC2 gets involved.

It's on-demand and not spot. I tried spot and it was reclaimed twice in under an hour in the middle of a check.

Every box has a new ssh host key, which normally means trusting it on first use and hoping. Instead `box.sh up` reads the ED25519 fingerprint that the NixOS image prints on the instance's console, through `aws ec2 get-console-output`, and only accepts the scanned key if it matches. The fingerprint comes over the AWS API rather than the network path ssh uses, so it's real verification.

EC2 refuses user data over 16 KB, and `plan` doesn't catch it, so I added a precondition that refuses anything over 14 KB. The configuration goes up gzipped, and the NixOS image decompresses it before amazon-init reads it.

## Setup

```
nix develop
ssh-keygen -t ed25519 -N '' -f ~/.ssh/buildbox_ed25519
mkdir -p ~/.local/state/nix-buildbox
cp terraform/terraform.tfvars.example ~/.local/state/nix-buildbox/terraform.tfvars   # then edit it
./box.sh up
./box.sh builder-line    # paste into your NixOS configuration
```

*Please use an AWS profile for an IAM user that's limited to EC2, budgets and this region, and never a root login.* The security group only admits ssh from one address, your current public one, which gets read again on every `up`.

## Tests

```
nix flake check      # shellcheck and the bats specs
bats test            # just the specs
```

The specs run `idle.sh` with probes mocked, so they never touch remote or sshd.

## The burl bits that aren't in here

Everything from here down lives in burl and not in own-ci, but it's the part people ask me about, so here's a sketch.

The first is how my laptop hears from the box. I have a fleet pane I watch all evening, and it originally ssh'd into the box every 30 seconds to read load and memory. The box counts each ssh session as busy, so the act of watching it kept it awake. Now the box runs [kwike](https://git.sr.ht/~ninjapanzer/kwike), my event log with a daemon, and it pushes instead of pulls these details. It posts `buildbox.up` once per boot and `buildbox.stat` every 30 seconds with load, memory, store space and the names of the running builds. Then the idle script posts `buildbox.stopping` just before it powers off, so my system can tell a box shutdown instead of going dark. This is constructed from a stream open over mutual TLS and picks up from its last event after a drop, in the case the remote restarted or was resized. The security group admits only my address to kwike's port and the daemon accepts only my certificate.

```mermaid
sequenceDiagram
  participant L as Laptop: box-stream
  participant K as Box: kwike daemon, mTLS port
  participant S as Box: kwike watch, every 30 s
  participant I as Box: idle.sh

  Note over L,K: Trust both ways before any event.<br/>The laptop's client certificate is in the user data.<br/>The box's certificate fingerprint is checked<br/>against the one printed on its EC2 console.

  K->>K: buildbox.up, once per boot
  L->>K: GET /events, with Last-Event-ID
  K-->>L: buildbox.up
  loop every 30 s
    S->>K: buildbox.stat: load, memory, store free, builds, job names
    K-->>L: buildbox.stat
    L->>L: write stat.json, then commit the cursor<br/>on the frame's closing blank line
  end
  K-->>L: keepalive every 25 s
  Note over L: 60 s with no bytes is a dead link:<br/>reconnect and resume from the cursor
  I->>K: buildbox.stopping: idle seconds, limit, uptime
  K-->>L: buildbox.stopping
  Note over L: The box went down on purpose,<br/>not a dropped connection
  I->>I: systemctl poweroff
```

![The box's kwike stream read with curl: buildbox.up, buildbox.stat, a keepalive and buildbox.stopping](docs/kwike-stream.png)

*The request and the event shapes are burl's. The values are simulated.*

The second is the fleet pane, which puts demand and supply next to each other. On the left is my laptop's load, its check queue and live agent lane, and on the right each builder, read from its kwike stream.

![burl's fleet pane: Claude usage, the laptop's load and check queue, the live lanes, the AWS build box and a desktop builder](docs/fleet-pane.png)

*Drawn by burl's pane script and its kwike stream reader, fed simulated readings. The lane names are real.*

The third is how a derivation gets at a GPU. The box here doesn't have one, but my desktop lends its RTX 3060 to benchmark burl, and the neat part is it's still plain nix. The derivation sets `requiredSystemFeatures = [ "gpu" ]`, and `gpu` is just a name that nix matches against what builders advertise. Only the desktop's entry in `nix.buildMachines` lists `"gpu"` in `supportedFeatures`, so the build goes there. If nothing advertises it, nix fails the build.

```
# /etc/nix/nix.conf on the GPU machine. Setting system-features replaces the
# default list, so keep what `nix config show system-features` printed.
system-features = <existing features> gpu
extra-sandbox-paths = /dev/nvidiactl /dev/nvidia0 /dev/nvidia-modeset? /dev/nvidia-uvm? /dev/nvidia-uvm-tools?
```

The `?` lets nix skip a missing node. Builds on that machine see those nodes. The kernel driver lives on the host and I hold it at a pinned version (the desktop runs Ubuntu, so that's `apt-mark hold`), while the libraries the build loads come from nixpkgs:

```nix
nvidia = (nvPkgs.linuxPackages.nvidiaPackages.mkDriver {
  version = "595.99.02";              # the host's /proc/driver/nvidia/version
  sha256_64bit = "sha256-...";        # NVIDIA's published hash for that installer
  useSettings = false;
  usePersistenced = false;
}).override { libsOnly = true; };
```

NVIDIA's userspace is unfree, so `nvPkgs` is a nixpkgs that allows only NVIDIA's packages and sets `nvidia.acceptLicense`. Those libraries only work with a kernel module of exactly their version. Luckily `/proc` inside the sandbox is the host's, so builds fails loudly if an unattended driver update broke the match:

```nix
pkgs.runCommand "bench-on-gpu" { requiredSystemFeatures = [ "gpu" ]; } ''
  loaded=$(head -1 /proc/driver/nvidia/version | grep -oE '[0-9]{3}\.[0-9]+(\.[0-9]+)?' | head -1)
  if [ "$loaded" != "${nvidia.version}" ]; then
    echo "kernel module $loaded, userspace ${nvidia.version}" >&2; exit 1
  fi
  mkdir -p $out
  __EGL_VENDOR_LIBRARY_FILENAMES=${nvidia}/share/glvnd/egl_vendor.d/10_nvidia.json \
  LD_LIBRARY_PATH=${nvidia}/lib \
    ${bench} > $out/log
''
```

```mermaid
flowchart TD
  drv["A derivation sets<br/>requiredSystemFeatures = [ gpu ]"] --> sched{"Laptop: which builder in<br/>nix.buildMachines lists gpu<br/>in supportedFeatures?"}
  sched -->|"the desktop"| conf["Desktop nix.conf<br/>system-features ... gpu<br/>extra-sandbox-paths /dev/nvidia*"]
  sched -->|"none"| refuse(["Nix fails the build rather than<br/>run it on the wrong hardware"])
  conf --> sandbox["The build's sandbox sees<br/>/dev/nvidiactl and /dev/nvidia0"]
  sandbox --> check{"Pinned NVIDIA userspace version<br/>= /proc/driver/nvidia/version?"}
  check -->|"no"| fail(["Exit 1, naming both versions"])
  check -->|"yes"| egl["Load NVIDIA's EGL vendor file,<br/>open an EGL device, no X server"]
  egl --> out(["Run on the GPU, write the result to $out"])
```

The sandbox has no X server and no monitor, so the program draws through an EGL device and a pbuffer. burl's bench uses GLFW, so I preload a stand-in `libglfw.so.3` that opens an EGL pbuffer instead of a window. I want to be clear that none of this makes a GPU build deterministic. A timing isn't a reproducible output, so burl treats the bench as a measurement, with a `run` argument that changes the derivation each time, and never as a check. And here is one of those places I am abusing Nix a little bit, by randomizing the inputs I am forcing the build to be new each time, this is also a big waste of disk space since it creates a new store path. If you do this consider some regular cleanup work. I suspect the same thing could be done on an AWS instance, but I haven't tried it.

## License

MIT, same as burl.
