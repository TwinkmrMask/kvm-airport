#!/usr/bin/env bats
load helper.bash
setup() { airport_setup; G="$ROOT/baggage/weather.sh"; }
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
di_tree() {
  mkdir -p tree/install.amd
  touch tree/install.amd/{vmlinuz,initrd.gz}
  stub "$BIN/lsinitramfs" <<'SH'
printf '%s\n' usr/lib/debian-installer-startup.d/S30initrd-preseed var/lib/dpkg/info/main-menu.templates
SH
}
live_tree() {
  mkdir -p tree/casper
  touch tree/casper/{vmlinuz,initrd,live.squashfs}
  stub "$BIN/unsquashfs" <<< 'echo squashfs-root/var/lib/snapd/seed/snaps/subiquity_1.snap'
}
@test "customs: a label or a kernel alone is not an installer" {
  mkdir -p tree/{.disk,install.amd}; echo Debian > tree/.disk/info; touch tree/install.amd/vmlinuz
  fails_with 'no confirmed route' "$G" --tree tree
}
@test "customs: identify initrd preseed without distribution metadata" {
  di_tree
  run --separate-stderr "$G" --tree tree
  [ "$status" = 0 ]; [ "$output" = $'installer=debian-installer\nautomation=preseed' ]
  stub "$BIN/lsinitramfs" <<< 'echo var/lib/dpkg/info/main-menu.templates'
  fails_with 'no confirmed route' "$G" --tree tree
}
@test "customs: reject mixed installer media" {
  live_tree; di_tree
  fails_with 'ambiguous installer' "$G" --tree tree
}
@test "customs: Subiquity snap selects autoinstall" {
  live_tree
  run --separate-stderr "$G" --tree tree
  [ "$status" = 0 ]; [ "$output" = $'installer=subiquity\nautomation=autoinstall' ]
}
@test "customs: Anaconda with stage2 and pxeboot reports kickstart" {
  mkdir -p tree/images/pxeboot; touch tree/images/pxeboot/{vmlinuz,initrd.img} tree/images/install.img
  echo '[stage2]' > tree/.treeinfo
  run --separate-stderr "$G" --tree tree
  [ "$status" = 0 ]; [ "$output" = $'installer=anaconda\nautomation=kickstart' ]
}
# Integration only: real mounts are confined to a private mount namespace.
real_gate() {
  needs_root
  [[ -r "$1" ]] || skip 'set TEST_ISO or TEST_BAD_ISO to an absolute readable ISO path'
  PATH="${PATH#*:}" run --separate-stderr unshare --mount --propagation private bash "$G" -q -s "$1"
}
@test "real ISO: gate prints only the expected pair" {
  real_gate "${TEST_ISO:-}"; [ "$status" -eq 0 ]; [ "$output" = "installer=${TEST_INSTALLER:-debian-installer}"$'\n'"automation=${TEST_AUTOMATION:-preseed}" ]
}
@test "real unsupported installer: gate refuses the flight" {
  real_gate "${TEST_BAD_ISO:-}"; [ "$status" -eq 1 ]; [[ "$stderr" == *'NOT supported'* ]]
}
