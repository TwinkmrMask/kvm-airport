#!/usr/bin/env bats
load helper.bash
setup() { airport_setup; V="$ROOT/vm.sh"; }
@test "runway: auto mode requires both installer and seed" {
  fails_with 'requires -s' bash "$V" --auto -n vm-01
  fails_with 'requires -e' bash "$V" --auto -n vm-01 -s "$ISO"
}
@test "runway: refuse to overwrite an existing disk by default" {
  needs_root; mkdir -p "$KVM_AIRPORT_IMAGES"; echo preserve > "$KVM_AIRPORT_IMAGES/vm-01.qcow2"
  stub "$BIN/virsh" <<< '[[ $3 == dominfo ]] || exit 97; exit 1'
  touch seed.iso
  fails_with 'disk image already exists' bash "$V" --auto -n vm-01 -s "$ISO" -e seed.iso
  [ "$(cat "$KVM_AIRPORT_IMAGES/vm-01.qcow2")" = preserve ]
}
@test "runway: detach optical media only; leave the system disk attached" {
  needs_root; export KVM_AIRPORT_URI=test:///default
  stub "$BIN/virsh" <<'SH'
[[ $1 == --connect && $2 == test:///default && $4 == vm-01 ]]
case "$3" in
  dominfo) exit 0;;
  domblklist) printf '%s\n' 'file disk vda system.qcow2' 'file cdrom sda boot.iso' 'file cdrom sdb seed.iso';;
  detach-disk) [[ $5 == --config ]]; echo "$6" >> "$WORK/detached";;
  *) exit 97;;
esac
SH
  run bash "$V" detach-cdroms -n vm-01
  [ "$status" -eq 0 ]; [ "$(cat detached)" = $'sda\nsdb' ]
}

