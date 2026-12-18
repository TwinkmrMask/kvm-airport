#!/usr/bin/env bats
load helper.bash
setup() { airport_setup; P="$ROOT/baggage/native/maintenance.sh"; }
@test "boot image: protect source even when output is a hard link" {
  ln "$ISO" alias.iso; fails_with 'must differ' bash "$P" -i "$ISO" -o alias.iso
}
@test "boot image: reuse a newer remaster without mounts or rebuilding" {
  printf 'cached' > boot.iso; touch -t 200101010000 "$ISO"; touch -t 203501010000 boot.iso
  run --separate-stderr bash "$P" -i "$ISO" -o boot.iso
  [ "$status" -eq 0 ]; [ "$output" = "OK: $WORK/boot.iso" ]; [ "$(cat boot.iso)" = cached ]
}
@test "boot image: patch the GRUB and isolinux entries, not the source tree" {
  needs_root
  mkdir -p tree/{boot/grub,isolinux}
  printf '%s\n' 'linux /casper/vmlinuz quiet ---' > tree/boot/grub/grub.cfg
  printf '%s\n' 'kernel /casper/vmlinuz' 'append initrd=/casper/initrd ---' > tree/isolinux/live.cfg
  stub "$BIN/mount" <<< 'cp -a "$WORK/tree/." "${!#}/"'
  stub "$BIN/umount" <<< 'exit 0'; stub "$BIN/blkid" <<< 'echo UBUNTU'
  stub "$BIN/xorriso" <<'SH'
while (($#)); do
  case $1 in
    -map) mkdir -p "$WORK/patched${3%/*}"; cp "$2" "$WORK/patched$3"; shift 3;;
    -outdev) printf 'fixture' > "$2"; shift 2;;
    *) shift;;
  esac
done
SH
  run --separate-stderr bash "$P" -i "$ISO" -o "$WORK/boot.iso"
  [ "$status" -eq 0 ]; [ "$output" = "OK: $WORK/boot.iso" ]; [ -s boot.iso ]
  grep -Fx 'linux /casper/vmlinuz quiet autoinstall ---' patched/boot/grub/grub.cfg
  grep -Fx 'append initrd=/casper/initrd autoinstall ---' patched/isolinux/live.cfg
  grep -Fx 'linux /casper/vmlinuz quiet ---' tree/boot/grub/grub.cfg
}
