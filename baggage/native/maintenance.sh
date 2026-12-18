#!/usr/bin/env bash
#
# baggage/native/maintenance.sh — boot-line patcher of kvm-airport.
#
# Adds the standalone "autoinstall" kernel parameter to Ubuntu live
# installer entries in:
#   boot/grub/*.cfg       (searched recursively)
#   isolinux/*.cfg        (searched recursively, when present)
#
# The parameter is inserted before "---", or appended when the
# separator is absent. Existing kernel parameters are preserved.
#
# The original ISO is never modified.
# xorriso imports the original ISO, replaces configuration files,
# and replays its boot equipment instead of assuming an ISOLINUX
# or EFI image layout.
#
# stdout contract: exactly one line:
#   OK: <path-to-remastered-iso>
#
# Diagnostics go to stderr.

set -euo pipefail

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

say() {
    printf '%s\n' "$*" >&2
}

usage() {
    cat <<'EOF'
maintenance.sh — add "autoinstall" to Ubuntu installer boot entries

Usage:
  sudo maintenance.sh -i SOURCE.iso -o REMASTERED.iso [-f]

  -i PATH    source Ubuntu live-server ISO; never modified
  -o PATH    remastered ISO to produce
  -f         force remaster instead of reusing the cache
  -h|--help  show this help

Requires:
  xorriso, mount, umount, awk, find, md5sum, readlink

The cache is reused only when the output is newer than both the
source ISO and this script.

stdout contract:
  OK: <path>
EOF
    exit 0
}

need_arg() {
    [[ $# -ge 2 && -n "$2" ]] \
        || die "flag $1 requires an argument (see --help)"
}

ISO=""
OUT=""
FORCE=no

while [[ $# -gt 0 ]]; do
    case "$1" in
        -i)
            need_arg "$@"
            ISO="$2"
            shift 2
            ;;
        -o)
            need_arg "$@"
            OUT="$2"
            shift 2
            ;;
        -f)
            FORCE=yes
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            die "unknown argument: $1 (see --help)"
            ;;
    esac
done

[[ -n "$ISO" ]] || die "-i SOURCE.iso is required"
[[ -f "$ISO" ]] || die "source ISO not found: $ISO"
[[ -n "$OUT" ]] || die "-o REMASTERED.iso is required"

for cmd in xorriso mount umount awk find md5sum readlink; do
    command -v "$cmd" >/dev/null 2>&1 \
        || die "required command not found: $cmd"
done

ISO="$(readlink -f -- "$ISO")" \
    || die "cannot resolve source ISO path"

SCRIPT="$(readlink -f -- "${BASH_SOURCE[0]}")" \
    || die "cannot resolve script path"

OUT_DIR="$(dirname -- "$OUT")"
OUT_NAME="$(basename -- "$OUT")"

[[ "$OUT_NAME" != "." && "$OUT_NAME" != ".." ]] \
    || die "-o must name an output ISO file"

mkdir -p -- "$OUT_DIR"
OUT_DIR="$(cd -- "$OUT_DIR" && pwd -P)"
OUT="$OUT_DIR/$OUT_NAME"

[[ ! -d "$OUT" ]] || die "output path is a directory: $OUT"
[[ "$ISO" != "$OUT" ]] || die "-o must differ from -i"

if [[ -e "$OUT" && "$ISO" -ef "$OUT" ]]; then
    die "-o must differ from -i"
fi

if [[ -s "$OUT" &&
      "$FORCE" != yes &&
      "$OUT" -nt "$ISO" &&
      "$OUT" -nt "$SCRIPT" ]]; then
    say "remastered ISO is up to date: $OUT"
    printf 'OK: %s\n' "$OUT"
    exit 0
fi

[[ $EUID -eq 0 ]] \
    || die "reading the ISO uses a loop mount; run with sudo"

work=""
stage=""
mnt=""
mounted=no

cleanup() {
    local rc=$?
    trap - EXIT

    if [[ "$mounted" == yes ]]; then
        if umount "$mnt"; then
            mounted=no
        else
            say "WARNING: cannot unmount: $mnt"
            say "WARNING: temporary directory kept: $work"
            [[ "$rc" -ne 0 ]] || rc=1
        fi
    fi

    # Never recursively remove a directory with a mounted source ISO.
    if [[ "$mounted" == no && -n "$work" ]]; then
        rm -rf -- "$work" \
            || say "WARNING: cannot remove temporary directory: $work"
    fi

    if [[ -n "$stage" ]]; then
        rm -rf -- "$stage" \
            || say "WARNING: cannot remove staging directory: $stage"
    fi

    exit "$rc"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

work="$(mktemp -d)"
mnt="$work/mnt"
mkdir -p -- "$mnt" "$work/changes"

for attempt in 1 2 3; do
    if mount -o loop,ro "$ISO" "$mnt" 2>/dev/null; then
        mounted=yes
        break
    fi
    say "mount attempt $attempt/3 failed for: $ISO"
    sleep 1
done

[[ "$mounted" == yes ]] || die "cannot loop-mount: $ISO"

declare -a MAP_ARGS=()
declare -a PATCHED_PATHS=()
BOOT_FILES=0

# Returns:
#   0: at least one installer entry was processed
#   3: no matching installer entries in this file
# Other failures are fatal.
#
# Only active GRUB linux/linuxefi lines and ISOLINUX append lines
# referring to casper are modified. Comments are not counted.
patch_boot_file() {
    local src="$1"
    local rel="$2"
    local fmt="$3"
    local dst="$work/changes/$rel"
    local rc

    mkdir -p -- "$(dirname -- "$dst")"

    if awk -v fmt="$fmt" '
        function is_target(s) {
            if (fmt == "grub") {
                return (s ~ /^[[:space:]]*linux(efi)?[[:space:]]+/ && s ~ /\/casper\/vmlinuz([[:space:]]|$)/)
            }

            return (s ~ /^[[:space:]]*append[[:space:]]+/ && s ~ /casper\//)
        }

        {
            line = $0

            if (is_target(line)) {
                entries++

                if (line !~ /(^|[[:space:]])autoinstall([[:space:]]|$)/) {
                    if (line ~ /[[:space:]]+---([[:space:]]|$)/) {
                        sub(/[[:space:]]+---/, " autoinstall ---", line)
                    } else {
                        line = line " autoinstall"
                    }
                }

                if (line !~ /(^|[[:space:]])autoinstall([[:space:]]|$)/) {
                    bad = 1
                }
            }

            print line
        }

        END {
            if (bad) exit 4
            if (!entries) exit 3
        }
    ' "$src" > "$dst"; then
        :
    else
        rc=$?
        rm -f -- "$dst"

        if [[ "$rc" -eq 3 ]]; then
            return 0
        fi

        die "cannot patch or verify boot configuration: $rel"
    fi

    BOOT_FILES=$((BOOT_FILES + 1))

    MAP_ARGS+=(-map "$dst" "/$rel")
    PATCHED_PATHS+=("$rel")

    say "verified ($fmt): $rel"
}

say "reading boot configuration from the source ISO"

# Build a file list explicitly so a find failure is not hidden in
# a process substitution.
for rel_dir in boot/grub isolinux; do
    [[ -d "$mnt/$rel_dir" ]] || continue

    case "$rel_dir" in
        boot/grub) fmt=grub ;;
        isolinux)  fmt=isolinux ;;
    esac

    find "$mnt/$rel_dir" -type f -name '*.cfg' -print0 \
        > "$work/config-list" \
        || die "cannot enumerate configuration files: $rel_dir"

    while IFS= read -r -d '' src; do
        rel="${src#"$mnt"/}"
        patch_boot_file "$src" "$rel" "$fmt"
    done < "$work/config-list"
done

[[ "$BOOT_FILES" -gt 0 ]] \
    || die "no Ubuntu casper boot entries found to patch"

# Update existing checksum records for the replaced configuration
# files. Other records and their formatting are left unchanged.
if [[ -f "$mnt/md5sum.txt" ]]; then
    manifest="$work/changes/md5sum.txt"
    cp -- "$mnt/md5sum.txt" "$manifest"

    for rel in "${PATCHED_PATHS[@]}"; do
        hash="$(md5sum -- "$work/changes/$rel")"
        hash="${hash%% *}"

        awk -v path="$rel" -v hash="$hash" '
            {
                name = $2
                sub(/^\*/, "", name)
                sub(/^\.\//, "", name)

                if (name == path) {
                    print hash "  " $2
                } else {
                    print $0
                }
            }
        ' "$manifest" > "$manifest.new"

        mv -- "$manifest.new" "$manifest"
    done

    MAP_ARGS+=(-map "$manifest" /md5sum.txt)
    say "updated existing boot-file records in md5sum.txt"
fi

umount "$mnt" || die "cannot unmount source ISO: $mnt"
mounted=no

# Build alongside the destination so the final rename is on the
# same filesystem. A failed rebuild never replaces the existing ISO.
stage="$(mktemp -d "$OUT_DIR/.iso-patch.XXXXXX")"
NEW_ISO="$stage/remastered.iso"

say "rebuilding the ISO with its original boot equipment"

if ! xorriso \
    -indev "$ISO" \
    -outdev "$NEW_ISO" \
    -abort_on FAILURE \
    -return_with SORRY 32 \
    -overwrite on \
    "${MAP_ARGS[@]}" \
    -boot_image any replay \
    -commit \
    -end \
    >&2; then
    die "xorriso failed; destination ISO was not replaced"
fi

[[ -s "$NEW_ISO" ]] \
    || die "xorriso did not produce a non-empty ISO"

mv -f -- "$NEW_ISO" "$OUT" \
    || die "cannot publish remastered ISO: $OUT"

say "remastered ISO ready: $OUT"
printf 'OK: %s\n' "$OUT"
