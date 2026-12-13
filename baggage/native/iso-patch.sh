#!/usr/bin/env bash
#
# baggage/native/iso-patch.sh — boot-line patcher of kvm-airport.
#
# Adds 'autoinstall' to the kernel command line of an Ubuntu live-server
# ISO. Without this keyword subiquity detects the autoinstall config but
# stops at the interactive confirmation prompt:
#     'Continue with autoinstall installation?'
# waiting for Enter — a blocker for a fully unattended pipeline.
#
# What is patched:
#   - isolinux/*.cfg : 'append ...' lines  (BIOS boot)
#   - boot/grub/grub.cfg : 'linux ...' lines (UEFI boot)
# 'autoinstall' is inserted BEFORE the '---' separator, so it lands in
# the installer environment cmdline, not in the installed system's.
#
# The result is a remastered COPY; the original ISO is never modified.
# A remastered ISO is cached and reused while it is newer than the
# source ISO.
#
# stdout contract: exactly one line "OK: <path-to-remastered-iso>".
# Diagnostics go to stderr.

set -uo pipefail

die(){ echo "ERROR: $*" >&2; exit 1; }
say(){ echo "$*" >&2; }

usage(){
    cat <<EOF
iso-patch.sh — add 'autoinstall' to the kernel cmdline of an Ubuntu ISO

Usage:
  sudo iso-patch.sh -i SOURCE.iso -o REMASTERED.iso [-f]

  -i PATH    source Ubuntu live-server ISO (not modified)
  -o PATH    remastered ISO to produce (cached: reused if newer than
             the source)
  -f         force remaster even if the cache is up to date
  -h|--help  this help

stdout contract: "OK: <path>"
EOF
    exit 0
}

need_arg(){ [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# patch_boot_file FILE FORMAT  (FORMAT: grub | isolinux)
# Inserts ' autoinstall' before the ' ---' separator (so it stays in the
# installer environment cmdline); appends at the end when there is no
# separator. Idempotent: lines already containing 'autoinstall' are
# skipped. Reports 'patched' only when the file actually changed.
patch_boot_file() {
    local f="$1" fmt="$2"
    [[ -f "$f" ]] || return 0
    awk -v fmt="$fmt" '
    {
        line = $0
        if (line !~ /autoinstall/) {
            if (fmt == "grub" && line ~ /^[[:space:]]*linux[[:space:]]/ && line ~ /casper\/vmlinuz/) {
                if (match(line, / +---/)) sub(/ +---/, " autoinstall ---", line)
                else line = line " autoinstall"
            } else if (fmt == "isolinux" && line ~ /^[[:space:]]*append[[:space:]]/) {
                if (match(line, / +---/)) sub(/ +---/, " autoinstall ---", line)
                else if (line ~ /initrd=/) line = line " autoinstall"
            }
        }
        print line
    }' "$f" > "$f.patched"
    # 'patched' only if the keyword really landed in the result
    if grep -q 'autoinstall' "$f.patched"; then
        mv "$f.patched" "$f"
        say "patched ($fmt): $f"
    else
        rm -f "$f.patched"
        say "no change ($fmt): $f"
    fi
}

# --- CLI -----------------------------------------------------------------------------------

ISO="" OUT="" FORCE="no"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -i) need_arg "$@"; ISO="$2"; shift 2 ;;
        -o) need_arg "$@"; OUT="$2"; shift 2 ;;
        -f) FORCE="yes"; shift ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

[[ -n "$ISO" ]] || die "-i SOURCE.iso is required"
[[ -f "$ISO" ]] || die "source ISO not found: $ISO"
[[ -n "$OUT" ]] || die "-o REMASTERED.iso is required"
[[ "$ISO" -ef "$OUT" ]] && die "-o must differ from -i"

# cache: reuse the remastered ISO while it is newer than the source
if [[ -f "$OUT" && "$FORCE" != "yes" && "$OUT" -nt "$ISO" ]]; then
    say "remastered ISO is up to date: $OUT"
    echo "OK: $OUT"
    exit 0
fi

[[ $EUID -eq 0 ]] || die "extraction uses a loop mount; run as root or with sudo"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# --- extract the ISO tree -------------------------------------------------------------------

mnt="$work/mnt"
mkdir -p "$mnt"
mounted=no
for attempt in 1 2 3; do
    if mount -o loop,ro "$ISO" "$mnt" 2>/dev/null; then mounted=yes; break; fi
    say "mount attempt $attempt/3 failed for: $ISO"
    sleep 1
done
[[ "$mounted" == yes ]] || die "cannot loop-mount: $ISO"

say "extracting the ISO tree (~1GB, be patient)"
mkdir -p "$work/tree"
cp -a "$mnt/." "$work/tree/"
umount "$mnt" || say "WARNING: umount failed for the source ISO"

# --- patch boot entries ---------------------------------------------------------------------

patched=no
for f in "$work/tree"/isolinux/*.cfg; do
    if grep -q 'casper/vmlinuz' "$f" 2>/dev/null; then
        patch_boot_file "$f" isolinux
        patched=yes
    fi
done
for f in "$work/tree"/boot/grub/grub.cfg; do
    if grep -q 'casper/vmlinuz' "$f" 2>/dev/null; then
        patch_boot_file "$f" grub
        patched=yes
    fi
done
[[ "$patched" == yes ]] || die "no boot entries found to patch (not an Ubuntu live ISO?)"

grep -r -l 'autoinstall' "$work/tree/isolinux" "$work/tree/boot/grub" >/dev/null 2>&1 \
    || die "patch produced no 'autoinstall' entries; aborting"

# --- rebuild ---------------------------------------------------------------------------------

LABEL="$(blkid -o value -s LABEL "$ISO" 2>/dev/null)"
[[ -n "$LABEL" ]] || LABEL="Ubuntu-Server"

# El Torito boot args: BIOS branch always; EFI branch only if the EFI
# boot image exists on this ISO (it does on 20.04+ live-server).
EFI_ARGS=""
if [[ -f "$work/tree/boot/grub/efi.img" ]]; then
    EFI_ARGS="-eltorito-alt-boot -e boot/grub/efi.img -no-emul-boot"
fi

say "rebuilding the ISO (label: $LABEL)"
mkdir -p "$(dirname "$OUT")"
if command -v xorriso >/dev/null 2>&1; then
    xorriso -as mkisofs -quiet -r -J -joliet-long \
        -V "$LABEL" \
        -b isolinux/isolinux.bin -c isolinux/boot.cat \
        -no-emul-boot -boot-load-size 4 -boot-info-table \
        $EFI_ARGS \
        -o "$OUT" "$work/tree"
elif command -v genisoimage >/dev/null 2>&1; then
    genisoimage -quiet -r -J -joliet-long \
        -V "$LABEL" \
        -b isolinux/isolinux.bin -c isolinux/boot.cat \
        -no-emul-boot -boot-load-size 4 -boot-info-table \
        $EFI_ARGS \
        -o "$OUT" "$work/tree"
else
    die "need xorriso or genisoimage to rebuild the ISO"
fi

say "remastered ISO ready: $OUT"
echo "OK: $OUT"

