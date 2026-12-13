#!/usr/bin/env bats
load helper.bash
setup() { airport_setup; G="$ROOT/baggage/autoinstall.sh"; }
@test "customs: explain missing input and show help" {
  fails_with '--iso is required' bash "$G"
  fails_with 'ISO not found' bash "$G" -s "$WORK/missing.iso"
  run bash "$G" --help; [ "$status" -eq 0 ]; [[ "$output" == *Usage:* ]]
}
@test "customs: stop after three failed mounts" {
  needs_root
  stub "$BIN/mount" <<'SH'
echo try >> "$WORK/tries"; exit 1
SH
  for cmd in sleep umount; do stub "$BIN/$cmd" <<< 'exit 0'; done
  fails_with 'cannot loop-mount ISO' bash "$G" -s "$ISO"
  [ "$(wc -l < tries)" -eq 3 ]
}
@test "customs: Debian installer is recognized, Debian label alone is not enough" {
  needs_root
  stub "$BIN/mount" <<'SH'
m="${!#}"; mkdir -p "$m/.disk"; echo Debian > "$m/.disk/info"
if [[ -e "$WORK/with-kernel" ]]; then mkdir -p "$m/install.amd"; touch "$m/install.amd/vmlinuz"; fi
SH
  stub "$BIN/umount" <<< 'exit 0'
  fails_with 'debian-installer not found' bash "$G" -q -s "$ISO"
  touch with-kernel; run --separate-stderr bash "$G" -q -s "$ISO"
  [ "$status" -eq 0 ]; [ "$output" = debian ]
}
# Integration only: real mounts are confined to a private mount namespace.
real_gate() {
  needs_root
  [[ -r "$1" ]] || skip 'set TEST_ISO or TEST_BAD_ISO to an absolute readable ISO path'
  PATH="${PATH#*:}" run --separate-stderr unshare --mount --propagation private bash "$G" -q -s "$1"
}
@test "real ISO: gate prints only the expected family" {
  real_gate "${TEST_ISO:-}"; [ "$status" -eq 0 ]; [ "$output" = "${TEST_FAMILY:-ubuntu}" ]
}
@test "real unsupported installer: gate refuses the flight" {
  real_gate "${TEST_BAD_ISO:-}"; [ "$status" -eq 1 ]; [[ "$stderr" == *'NOT supported'* ]]
}

