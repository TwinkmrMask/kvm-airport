#!/usr/bin/env bash
#
# autoinstall.sh — check whether an installer ISO supports NATIVE
# autoinstallation, and report the distro family.
#
# On success prints the family to stdout (one line: ubuntu | rhel-family
# | debian) and exits 0. On failure prints the reason to stderr and
# exits 1. Never runs generators and never renders anything.
#
# Usage:
#   autoinstall.sh --iso /path/to/installer.iso [--quiet]
#
# Exit status:
#   0    native autoinstallation is supported; family printed to stdout
#   1    not supported (non-native installer, old format, unknown distro)

set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<EOF
autoinstall.sh — native autoinstallation capability check

Checks whether the installer ISO supports native autoinstallation
out of the box and reports the distro family on stdout:

  ubuntu        — subiquity present in casper/filesystem.squashfs,
                  autoinstall format >= 20.04.3
  rhel-family   — anaconda environment present (kickstart is native)
  debian        — debian-installer present (preseed is native)

Usage:
  autoinstall.sh --iso PATH [--quiet]

  -s, --iso PATH   installer ISO to check
  -q, --quiet      suppress informational messages (the family line on
                   stdout is still printed — that is the output contract)

Exit status:
  0    supported, family printed to stdout
  1    not supported; reason on stderr

Note: uses loop mounts, run as root (or with sudo).

Examples:
  autoinstall.sh -s iso/ubuntu-24.04-live-server-amd64.iso        # -> ubuntu
  autoinstall.sh -s iso/ubuntu-20.04.2.0-desktop-amd64.iso        # exit 1
EOF
    exit 0
}

need_arg() { [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

QUIET="no"
ISO=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --iso|-s)  need_arg "$@"; ISO="$2"; shift 2 ;;
        -q|--quiet) QUIET="yes"; shift ;;
        -h|--help) usage ;;
        *)         die "unknown argument: $1 (see --help)" ;;
    esac
done

[[ -n "$ISO" ]] || die "--iso is required (path to the installer ISO)"
[[ -f "$ISO" ]] || die "ISO not found: $ISO"
[[ $EUID -eq 0 ]] || die "checking requires root (loop mount); run as root or with sudo"

say() { [[ "$QUIET" == "yes" ]] || echo "$*"; }

check() {
    local iso="$1"
    local mnt sq="" info family ver major minor patch
    mnt="$(mktemp -d)"
    cleanup() {
        [[ -n "$sq" ]] && umount "$sq" 2>/dev/null
        umount "$mnt" 2>/dev/null || true
        [[ -n "$sq" ]] && rmdir "$sq" 2>/dev/null
        rmdir "$mnt" 2>/dev/null || true
    }
    trap cleanup EXIT

    mount -o loop,ro "$iso" "$mnt" || die "cannot loop-mount ISO: $iso"

    # --- family detection --------------------------------------------------
    if [[ -f "$mnt/.treeinfo" ]]; then
        family="rhel-family"
    elif [[ -f "$mnt/.disk/info" ]]; then
        info="$(cat "$mnt/.disk/info")"
        case "$info" in
            *Ubuntu*) family="ubuntu" ;;
            *Debian*) family="debian" ;;
            *)        die "unsupported distro: \"$info\"" ;;
        esac
    else
        die "unrecognized ISO: no .treeinfo and no .disk/info"
    fi

    # --- native capability per family --------------------------------------
    case "$family" in
        ubuntu)
            [[ -f "$mnt/casper/filesystem.squashfs" ]] \
                || die "native autoinstall NOT supported: no casper/filesystem.squashfs — not a live installer ISO: \"$info\""
            sq="$(mktemp -d)"
            mount -o loop,ro "$mnt/casper/filesystem.squashfs" "$sq" \
                || die "cannot loop-mount casper/filesystem.squashfs"
            if ! ls "$sq"/snap/ 2>/dev/null | grep -qi subiquity \
               && ! ls "$sq"/var/lib/snapd/snaps/ 2>/dev/null | grep -qi subiquity; then
                die "native autoinstall NOT supported: subiquity not found in \"$info\" (old Ubiquity installer)"
            fi
            ver="$(printf '%s\n' "$info" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)"
            [[ -n "$ver" ]] || die "cannot parse Ubuntu version from: \"$info\""
            IFS='.' read -r major minor patch <<<"$ver"
            patch="${patch:-0}"
            if (( 10#$major > 20 )) || (( 10#$major == 20 && 10#$minor == 4 && 10#$patch >= 3 )); then
                say "native autoinstall supported: subiquity, $ver"
            else
                die "native autoinstall NOT supported: Ubuntu $ver uses the legacy format (need >= 20.04.3)"
            fi
            ;;
        rhel-family)
            [[ -f "$mnt/LiveOS/squashfs.img" ]] \
                || die "native autoinstall NOT supported: no LiveOS/squashfs.img (no anaconda installer environment)"
            [[ -d "$mnt/images/pxeboot" ]] \
                || die "native autoinstall NOT supported: no images/pxeboot (cannot direct-boot the installer)"
            say "native autoinstall supported: anaconda/kickstart"
            ;;
        debian)
            if ls "$mnt"/install*/vmlinuz >/dev/null 2>&1 \
               || grep -qi 'debian-installer' "$mnt/boot/grub/grub.cfg" 2>/dev/null; then
                say "native autoinstall supported: debian-installer/preseed"
            else
                die "native autoinstall NOT supported: debian-installer not found on this media"
            fi
            ;;
    esac

    # --- report the family (the only stdout output besides `say` lines) ----
    printf '%s\n' "$family"
}

check "$ISO"

