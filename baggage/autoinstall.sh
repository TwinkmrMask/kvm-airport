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

  ubuntu        — subiquity present in ANY live/installer squashfs of
                  the ISO (probed at the snapd store, the snapd seed and
                  the deb/python layouts, with a find-based catch-all),
                  autoinstall format >= 20.04 (a warning is emitted for
                  20.04.x < 20.04.3: legacy schema quirks)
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
  autoinstall.sh -s iso/ubuntu-20.04.1-live-server-amd64.iso      # -> ubuntu (warn)
  autoinstall.sh -s iso/ubuntu-20.04.2.0-desktop-amd64.iso        # exit 1
EOF
    exit 0
}

need_arg() { [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# mount_retry SRC MNT — loop-mount with retries; loop setup can take a
# beat and transiently fail.
mount_retry() {
    local src="$1" m="$2" a
    for a in 1 2 3; do
        if mount -o loop,ro "$src" "$m" 2>/dev/null; then return 0; fi
        sleep 1
    done
    return 1
}

# umount_detach MNT — plain attempts first, then a lazy umount (scratch
# mounts can stay busy on a lingering holder). Never fails the script.
umount_detach() {
    local m="$1" a
    for a in 1 2 3; do
        if umount "$m" 2>/dev/null; then return 0; fi
        sleep 1
    done
    umount -l "$m" 2>/dev/null || true
    return 0
}

# subiquity_in ROOT -> rc 0 if a subiquity installation is found in a
# mounted live root. Probed locations, in order:
#   var/lib/snapd/snaps/subiquity_*.snap    the snap package itself
#   var/lib/snapd/seed/snaps/subiquity_*.snap  the snapd SEED — on live
#                                           images the snap often lives
#                                           here, installed at boot
#   snap/subiquity/                         the snap mountpoint layout
#   usr/bin|sbin/subiquity                  deb-era / direct binaries
#   usr/lib/python3/dist-packages/subiquity the python package
# Catch-all: any path containing "subiquity" anywhere in the root
# (find with -quit stops at the first hit, so success is cheap).
subiquity_in() {
    local root="$1" hit
    ls "$root"/var/lib/snapd/snaps/subiquity_*.snap >/dev/null 2>&1 && return 0
    ls "$root"/var/lib/snapd/seed/snaps/subiquity_*.snap >/dev/null 2>&1 && return 0
    [[ -d "$root/snap/subiquity" ]] && return 0
    [[ -e "$root/usr/bin/subiquity" || -e "$root/usr/sbin/subiquity" ]] && return 0
    [[ -d "$root/usr/lib/python3/dist-packages/subiquity" ]] && return 0
    hit="$(find "$root" -iname '*subiquity*' -print -quit 2>/dev/null)"
    [[ -n "$hit" ]]
}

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
    say "gate-sensor: rev 3 (multi-squashfs probe, seed dir, find fallback)"
    local mnt sq info family ver major minor patch cand found_root probed

    mnt="$(mktemp -d)"

    cleanup() {
        umount_detach "${mnt:-}"
        rmdir "${mnt:-}" 2>/dev/null || true
        return 0
    }
    trap cleanup EXIT

    if ! mount_retry "$iso" "$mnt"; then
        die "cannot loop-mount ISO: $iso"
    fi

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
            # Probe EVERY live/installer squashfs the ISO carries. The
            # first-found mount is NOT enough: on 20.04.x the minimal
            # installer environment (installer.squashfs) does NOT ship
            # subiquity — the snap lives in the LIVE session squashfs
            # (filesystem.squashfs), typically in the snapd seed dir.
            found_root=""
            probed=""
            for cand in \
                "$mnt/casper/installer.squashfs" \
                "$mnt/casper/filesystem.squashfs" \
                "$mnt/live/filesystem.squashfs" \
                "$mnt/LiveOS/squashfs.img"; do
                [[ -f "$cand" ]] || continue
                sq="$(mktemp -d)"
                if ! mount_retry "$cand" "$sq"; then
                    rmdir "$sq" 2>/dev/null
                    say "WARNING: could not mount for probing: $cand"
                    continue
                fi
                if subiquity_in "$sq"; then
                    found_root="$cand"
                    say "subiquity found in: $cand"
                    umount_detach "$sq"; rmdir "$sq" 2>/dev/null
                    break
                fi
                umount_detach "$sq"; rmdir "$sq" 2>/dev/null
                probed="$probed${cand#$mnt/}; "
            done

            if [[ -z "$found_root" ]]; then
                say "probed (no subiquity): ${probed:-none}"
                die "native autoinstall NOT supported: subiquity not found in \"$info\" (old Ubiquity installer)"
            fi

            ver="$(printf '%s\n' "$info" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)"
            [[ -n "$ver" ]] || die "cannot parse Ubuntu version from: \"$info\""
            IFS='.' read -r major minor patch <<<"$ver"
            patch="${patch:-0}"
            # autoinstall exists since 20.04 GA — the subiquity presence above
            # is the real gate; the version is a sanity floor. Below 20.04.3
            # the schema predates the documented format: warn, not die.
            if (( 10#$major > 20 )) || (( 10#$major == 20 && 10#$minor >= 4 )); then
                if (( 10#$major == 20 && 10#$minor == 4 && 10#$patch < 3 )); then
                    say "WARNING: Ubuntu $ver predates 20.04.3 — autoinstall works, but the schema is the legacy one"
                fi
                say "native autoinstall supported: subiquity, $ver"
            else
                die "native autoinstall NOT supported: Ubuntu $ver predates 20.04 (autoinstall appeared in 20.04)"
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

