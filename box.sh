#!/usr/bin/env bash
# Drives the build box. Run it inside `nix develop`, which carries tofu,
# aws and ssh.
#
#   up             make the box if there is none (or the one in the state
#                  terminated itself), trust its host key against its own
#                  console, and point the `buildbox` ssh alias at it
#   down           destroy it, disk included, and remove the alias
#   status         running, stopped or gone, and its address
#   builder-line   the NixOS lines that send this machine's builds to it
#
# A cut-down version of the script this was extracted from, which also
# handles boxes stopped by hand, orphaned instances, per-run instance
# types and two `up`s racing each other. Read it before you trust this
# one with money.
set -euo pipefail

here="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
tf="$here/terraform"

# State and settings live outside the checkout, so every worktree drives
# the same box and deleting one cannot lose the record of what exists.
state_dir="${BUILDBOX_STATE_DIR:-$HOME/.local/state/nix-buildbox}"
tfvars="$state_dir/terraform.tfvars"
key="$HOME/.ssh/buildbox_ed25519"
known_hosts="$state_dir/known_hosts"
alias_file="$HOME/.ssh/config.d/buildbox"
user=nixbuilder

die() { echo "box: $*" >&2; exit 1; }

tofu_() { tofu -chdir="$tf" "$@"; }

init() {
  mkdir -p "$state_dir"
  [ -f "$tfvars" ] || die "$tfvars is missing; copy terraform/terraform.tfvars.example there and fill it in"
  [ -f "$key" ] || die "no builder key at $key; make one with: ssh-keygen -t ed25519 -N '' -f $key"
  tofu_ init -input=false -reconfigure -backend-config="path=$state_dir/terraform.tfstate" >/dev/null
}

# SSH is open to one address, read again on every apply so a changed home
# address is followed.
ssh_cidr() {
  local ip
  ip="$(curl -fsS --max-time 10 https://checkip.amazonaws.com)" || die "could not read this machine's public address"
  echo "$ip/32"
}

apply() { # running, then any extra tofu arguments
  local running="$1"
  shift
  tofu_ apply -input=false -auto-approve -var-file="$tfvars" \
    -var "ssh_cidr=$(ssh_cidr)" -var "running=$running" "$@"
}

instance_id() {
  local id
  id="$(tofu_ output -raw instance_id 2>/dev/null)" && [ -n "$id" ] && [ "$id" != null ] || return 1
  echo "$id"
}

describe() { # id, query
  aws ec2 describe-instances --instance-ids "$1" \
    --query "Reservations[0].Instances[0].$2" --output text
}

# running, pending, stopped, stopping, shutting-down, terminated or gone.
# Empty when the state names no instance. Any other failure to read
# (throttling, an expired token) is an error, not a missing box: treating
# it as gone would replace a box that is mid-build.
instance_state() {
  local id s rc=0
  id="$(instance_id)" || return 0
  s="$(describe "$id" State.Name 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    case $s in *InvalidInstanceID.NotFound*) echo gone; return 0 ;; esac
    echo "$s"
    return 1
  fi
  [ -n "$s" ] && [ "$s" != None ] || s=gone
  echo "$s"
}

# The ED25519 fingerprint the box prints on its own console at first boot.
# It arrives over the AWS API, not over the network path ssh uses, so a
# scanned key that matches it really is the box's key. Every new box has
# a new host key, so this replaces trust-on-first-use.
console_fingerprint() {
  aws ec2 get-console-output --instance-id "$1" --latest --query Output --output text 2>/dev/null \
    | tr -d '\r' \
    | awk '/BEGIN SSH HOST KEY FINGERPRINTS/ { on = 1; next }
           /END SSH HOST KEY FINGERPRINTS/   { on = 0 }
           on && $NF == "(ED25519)" && !seen { print $2; seen = 1 }'
}

fingerprint_of() { ssh-keygen -lf "$1" 2>/dev/null | awk '!seen { print $2; seen = 1 }'; }

trust_host_key() { # address, console fingerprint
  local scanned tmp
  scanned="$(ssh-keyscan -t ed25519 "$1" 2>/dev/null | awk '$2 == "ssh-ed25519" && !seen { print $2, $3; seen = 1 }')"
  [ -n "$scanned" ] || return 1
  tmp="$(mktemp "$known_hosts.XXXXXX")"
  echo "buildbox $scanned" >"$tmp"
  if [ "$(fingerprint_of "$tmp")" != "$2" ]; then
    die "the key at $1 is not the one on the box's console ($2); refusing it"
  fi
  mv "$tmp" "$known_hosts"
  echo "box: trusted the host key $2, matched against the console"
}

# HostKeyAlias files the key under `buildbox`, not the address, which
# changes with every box. ConnectTimeout keeps a dead alias cheap: nix
# gives up after five seconds and moves on to the next builder.
write_alias() { # address
  mkdir -p "$(dirname "$alias_file")"
  printf '%s\n' \
    "Host buildbox" \
    "  HostName $1" \
    "  User $user" \
    "  IdentityFile $key" \
    "  IdentitiesOnly yes" \
    "  ConnectTimeout 5" \
    "  HostKeyAlias buildbox" \
    "  UserKnownHostsFile $known_hosts" \
    "  StrictHostKeyChecking yes" >"$alias_file"
  echo "box: wrote $alias_file ($1)"
}

wait_for_box() { # id
  local addr fp
  aws ec2 wait instance-running --instance-ids "$1"
  addr="$(describe "$1" PublicIpAddress)"
  [ "$addr" != None ] || die "the instance has no public address"
  echo "box: $1 is running at $addr; waiting for its console fingerprint"
  for _ in $(seq 60); do
    fp="$(console_fingerprint "$1")"
    if [ -n "$fp" ] && trust_host_key "$addr" "$fp"; then
      write_alias "$addr"
      for _ in $(seq 60); do
        if ssh -F "$alias_file" buildbox true 2>/dev/null; then
          echo "box: up at $addr, ${SECONDS}s after \`box.sh up\` started"
          return 0
        fi
        sleep 5
      done
      die "$user did not accept ssh at $addr within 5 minutes"
    fi
    sleep 5
  done
  die "no host key fingerprint on the console of $1 within 5 minutes"
}

case "${1:-}" in
  up)
    init
    state="$(instance_state)" || die "could not read the state of $(instance_id), so nothing was changed: $state"
    replace=()
    case $state in
      running | pending)
        echo "box: already $state"
        wait_for_box "$(instance_id)"
        exit 0
        ;;
      terminated | shutting-down | gone)
        # The box ended itself when idle. Its fleet is replaced, which
        # launches a new box.
        echo "box: the state's instance is $state; making a new box"
        replace=("-replace=aws_ec2_fleet.builder[0]")
        ;;
      stopped | stopping)
        die "the box was stopped by hand; start it in the console or run \`box.sh down\` first"
        ;;
    esac
    apply true "${replace[@]}"
    wait_for_box "$(instance_id)"
    ;;
  down)
    init
    apply false
    rm -f "$alias_file" "$known_hosts"
    echo "box: destroyed, alias removed"
    ;;
  status)
    init
    id="$(instance_id)" || { echo "down: no box in the state"; exit 0; }
    state="$(instance_state)" || die "could not read the state of $id: $state"
    case $state in
      terminated | shutting-down | gone)
        echo "$id is $state: it ended itself when idle; \`box.sh up\` makes a new one" ;;
      *)
        echo "$id: $state, $(describe "$id" InstanceType), address $(describe "$id" PublicIpAddress)" ;;
    esac
    ;;
  builder-line)
    init
    vcpus="$(tofu_ output -raw vcpus)"
    cat <<EOF
# NixOS: send this machine's builds to the box, then nixos-rebuild switch.
nix.distributedBuilds = true;
nix.buildMachines = [{
  hostName = "buildbox";
  sshUser = "$user";
  protocol = "ssh-ng";
  sshKey = "$key";
  system = "x86_64-linux";
  maxJobs = $vcpus;
  speedFactor = 2;
  supportedFeatures = [ "big-parallel" "benchmark" ];
}];
nix.settings.builders-use-substitutes = true;
# Root's nix-daemon opens the connection, so root needs the alias too:
# include $alias_file from /etc/ssh/ssh_config, or copy its Host block.
EOF
    ;;
  *)
    die "usage: box.sh up|down|status|builder-line"
    ;;
esac
