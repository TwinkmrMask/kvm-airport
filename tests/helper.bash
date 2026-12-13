# Shared Bats fixtures. No writes to the checkout.
airport_setup() {
  bats_require_minimum_version 1.5.0
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export WORK="$BATS_TEST_TMPDIR/flight deck" BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$WORK" "$BIN"
  export TMPDIR="$WORK/tmp" KVM_AIRPORT_CACHE="$WORK/cache" KVM_AIRPORT_IMAGES="$WORK/images"
  mkdir -p "$TMPDIR" "$KVM_AIRPORT_CACHE"
  export PATH="$BIN:$PATH" ISO="$WORK/installer image.iso"
  : > "$ISO"
  cd "$WORK"
  for cmd in sudo mount umount virsh virt-install qemu-img genisoimage xorriso; do
    stub "$BIN/$cmd" <<'SH'
echo "unexpected external command: $0" >&2
printf '%s\n' "$0" >> "$WORK/unexpected"
exit 97
SH
  done
}
stub() {
  mkdir -p "$(dirname "$1")"
  { printf '#!/usr/bin/env bash\nset -eu\n'; cat; } > "$1"
  chmod +x "$1"
}
teardown() { [ ! -e "$WORK/unexpected" ]; }
needs_root() { [ "$EUID" -eq 0 ] || skip 'script checks EUID; run in a disposable container as root'; }
fails_with() {
  local message="$1"; shift
  run --separate-stderr "$@"
  [ "$status" -eq 1 ] && [[ "$stderr" == *"$message"* ]]
}

