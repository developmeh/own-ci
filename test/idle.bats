#!/usr/bin/env bats
# terraform/idle.sh with every probe replaced: no box, no sshd, no power-off.

setup() {
  export IDLE_STATE="$BATS_TEST_TMPDIR/last-busy"
  export BUILDBOX_IDLE_MINUTES=30
  export POWEROFF="echo POWEROFF"
  export SSHD_STOP="echo SSHD_STOP"
  export SSHD_START="echo SSHD_START"
  export BUSY_DIRS=0 BUSY_SSH=0 BUSY_DIRS_FINAL=0 BUSY_SSH_FINAL=0
  script="$BATS_TEST_DIRNAME/../terraform/idle.sh"
}

@test "a box that just booted counts as busy and records the time" {
  BOX_NOW=100 run bash "$script"
  [ "$status" -eq 0 ]
  [ "$(cat "$IDLE_STATE")" = 100 ]
  [[ "$output" != *POWEROFF* ]]
}

@test "a running build resets the clock" {
  echo 100 >"$IDLE_STATE"
  BOX_NOW=5000 BUSY_DIRS=1 run bash "$script"
  [ "$(cat "$IDLE_STATE")" = 5000 ]
  [[ "$output" != *POWEROFF* ]]
}

@test "an open ssh session resets the clock" {
  echo 100 >"$IDLE_STATE"
  BOX_NOW=5000 BUSY_SSH=2 run bash "$script"
  [ "$(cat "$IDLE_STATE")" = 5000 ]
}

@test "idle for less than the window keeps the box" {
  echo 100 >"$IDLE_STATE"
  BOX_NOW=1899 run bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" != *SSHD_STOP* ]]
}

@test "idle for the whole window powers off, with sshd stopped first" {
  echo 100 >"$IDLE_STATE"
  BOX_NOW=1900 run bash "$script"
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == SSHD_STOP ]]
  [[ "$output" == *POWEROFF* ]]
  [[ "$output" != *SSHD_START* ]]
}

@test "a build that arrives at the final check keeps the box and restarts sshd" {
  echo 100 >"$IDLE_STATE"
  BOX_NOW=1900 BUSY_DIRS_FINAL=1 run bash "$script"
  [[ "$output" == *"kept"* ]]
  [[ "$output" == *SSHD_START* ]]
  [[ "$output" != *POWEROFF* ]]
}

@test "a failed power-off starts sshd again and says so" {
  echo 100 >"$IDLE_STATE"
  BOX_NOW=1900 POWEROFF=false run bash "$script"
  [ "$status" -eq 1 ]
  [[ "$output" == *SSHD_START* ]]
}

@test "idle.sh holds nothing a Nix multi-line string would misread" {
  ! grep -q "''" "$script"
  ! grep -qF '${' "$script"
}
