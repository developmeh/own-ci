# shellcheck shell=bash disable=SC2153
# (No shebang: NixOS's `script` supplies one, and runs it under set -e.
# SC2153: the upper-case names are inputs, read from the environment.)
#
# The build box's idle auto-down. A systemd timer runs this every minute.
# Once the box has had no build and no SSH session for idle_minutes, it
# powers itself off, and the launch template makes that a termination.
#
# Busy is either of:
#   - a directory in /nix/var/nix/builds: a build is running;
#   - an established connection to sshd: every remote build, every
#     `nix store ping` and every interactive login is one.
#
# A box idle for the whole window stops sshd, so nothing new can connect,
# then checks both once more. If anything is there it starts sshd again
# and keeps the box. sshd is KillMode=process on NixOS, so stopping it
# leaves open sessions, and the builds riding on them, alive.
#
# The clock is uptime, not the wall clock, so a clock step cannot cut the
# window short. The last busy time lives in /run, which every boot clears,
# so a box that just started counts as busy and gets the whole window.
#
# Every probe succeeds when what it looks at is missing: a missing builds
# directory is 0 builds, never an exit that leaves the box running.
#
# Written without a dollar-brace or two single quotes in a row, because it
# is embedded in a Nix multi-line string (main.tf refuses the plan otherwise).
#
# Every input can be replaced, for test/idle.bats: BOX_NOW, BUILDS_DIR,
# BUSY_DIRS, BUSY_SSH, BUSY_DIRS_FINAL, BUSY_SSH_FINAL, IDLE_STATE,
# POWEROFF, SSHD_STOP and SSHD_START.
set -o pipefail

limit_minutes="$BUILDBOX_IDLE_MINUTES"
[ -n "$limit_minutes" ] || limit_minutes=30
state="$IDLE_STATE"
[ -n "$state" ] || state=/run/buildbox-idle/last-busy
builds="$BUILDS_DIR"
[ -n "$builds" ] || builds=/nix/var/nix/builds
poweroff="$POWEROFF"
[ -n "$poweroff" ] || poweroff="systemctl poweroff"
sshd_stop="$SSHD_STOP"
[ -n "$sshd_stop" ] || sshd_stop="systemctl stop sshd.service"
sshd_start="$SSHD_START"
[ -n "$sshd_start" ] || sshd_start="systemctl start sshd.service"
now="$BOX_NOW"
if [ -z "$now" ]; then
  read -r up _ </proc/uptime
  now="$(echo "$up" | cut -d. -f1)"
fi

build_dirs() { { find "$builds" -mindepth 1 -maxdepth 1 2>/dev/null || true; } | wc -l; }
ssh_sessions() { { ss -Htn state established '( sport = :22 )' || true; } | wc -l; }
busy() { [ "$1" -gt 0 ] || [ "$2" -gt 0 ]; }

dirs="$BUSY_DIRS"
[ -n "$dirs" ] || dirs="$(build_dirs)"
sessions="$BUSY_SSH"
[ -n "$sessions" ] || sessions="$(ssh_sessions)"

mkdir -p "$(dirname "$state")"
if busy "$dirs" "$sessions" || [ ! -s "$state" ]; then
  echo "$now" >"$state"
  exit 0
fi

last="$(cat "$state")"
idle=$((now - last))
if [ "$idle" -lt $((limit_minutes * 60)) ]; then
  exit 0
fi

# The final check, with sshd stopped so nothing new arrives between it
# and the power-off. Anything that ends this early starts sshd again.
$sshd_stop
trap '$sshd_start' EXIT
dirs="$BUSY_DIRS_FINAL"
[ -n "$dirs" ] || dirs="$(build_dirs)"
sessions="$BUSY_SSH_FINAL"
[ -n "$sessions" ] || sessions="$(ssh_sessions)"
if busy "$dirs" "$sessions"; then
  echo "$now" >"$state"
  echo "buildbox-idle: idle $idle s, but busy at the final check; kept"
  exit 0
fi

trap - EXIT
echo "buildbox-idle: no build and no ssh session for $idle s (limit $limit_minutes min); powering off"
# A power-off that fails must not leave the box up with sshd stopped,
# where nothing could reach it.
if ! $poweroff; then
  $sshd_start
  echo "buildbox-idle: the power-off failed; sshd started again"
  exit 1
fi
