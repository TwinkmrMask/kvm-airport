#!/usr/bin/env bash
#
# baggage/native/gen-networks/detect-stack.sh — network stack detector
# of kvm-airport.
#
# Answers ONE question by DIRECT observation of the installer ISO
# contents: which network stack is the installer environment built
# around? Not "which distro is it, therefore guess" — the actual stack
# found inside the live root filesystem (squashfs).
#
# Signals checked (any one is sufficient), most reliable first:
#   1. package database of the live root:
#        Debian family: var/lib/dpkg/status
#             Package: netplan.io / network-manager / ifupdown
#        RHEL family:   var/lib/rpm exists -> rpm -qa via --dbpath
#   2. binaries (both sbin and bin are probed; the netplan binary
#      moved from /usr/sbin to /usr/bin across releases):
#        usr/sbin/netplan, usr/bin/netplan       -> netplan
#        usr/lib/systemd/systemd-networkd        -> networkd
#        usr/bin/nmcli                           -> networkmanager
#        usr/sbin/ifup, sbin/ifup                -> ifupdown
#   3. enabled systemd wiring (what actually starts at boot):
#        etc/systemd/system/sockets.target.wants/systemd-networkd.socket
#        etc/systemd/system/multi-user.target.wants/NetworkManager.service
#   4. config artifacts: etc/netplan/ dir, etc/network/interfaces
#
# Precedence: netplan > networkd > networkmanager > ifupdown.
# Netplan wins over networkd because netplan IS the config interface
# (networkd is merely one of its renderers), and the installer applies
# netplan configs during installation — that is the syntax to generate.
#
# For netplan the embedded package version is recorded too: it decides
# the routing syntax in the generator (gateway4 before 0.103,
# routes/default after). The version is taken from the package
# database, not from the binary path.
#
# Cross-run cache: per ISO (md5 of path+size+mtime), file contains:
#   STACK=<stack>
#   VERSION=<netplan version; empty for other stacks>
#
# Live layouts supported:
#   Ubuntu/Debian: casper/installer.squashfs, casper/filesystem.squashfs,
#                  live/filesystem.squashfs
#   RHEL-family:   LiveOS/squashfs.img (two-stage: LiveOS/rootfs.img
#                  inside is mounted as well)
#
# Unmounting: scratch mounts in a temp dir can stay busy (a holder that
# outlives our readers); after plain retries we fall back to a LAZY
# umount (umount -l) — the mountpoint leaves the namespace immediately
# and the kernel frees the resources when the last reference closes.
# For a temp-dir mount this is safe; the WARNING line stays only as
# diagnostics for genuinely stuck holders.
#
# NOTE on shell mechanics: die() inside a process substitution or a
# $(...) capture cannot abort the MAIN script — the caller therefore
# checks the return code in the main shell (the bug that once produced
# an empty "OK:" line).
#
# stdout contract: exactly one line "OK: <stack>". Diagnostics to stderr.

set -uo pipefail

die(){ echo "ERROR: $*" >&2; exit 1; }
say(){ echo "$*" >&2; }

CACHE_DIR="${KVM_AIRPORT_CACHE:-/var/cache/kvm-airport}"

usage(){
    cat <<EOF
detect-stack.sh — detect the network stack inside an installer ISO

Usage:
  sudo detect-stack.sh -s INSTALLER.iso [--detect-only] [-f] [-c DIR]

  -s PATH        installer ISO (never modified)
  --detect-only  print the findings, change nothing (except the cache)
  -f             ignore the cache, re-detect
  -c DIR         cache directory (default: /var/cache/kvm-airport)
  -h|--help      this help

stdout contract: "OK: <stack>", stack is one of:
  netplan | networkd | networkmanager | ifupdown
EOF
    exit 0
}

need_arg(){ [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# umount_detach MOUNTPOINT — plain retries first; on a persistently busy
# mount fall back to a lazy umount (leaves the namespace immediately,
# kernel cleanup deferred). Never fails the script.
umount_detach() {
    local m="$1" attempt
    for attempt in 1 2 3; do
        if umount "$m" 2>/dev/null; then return 0; fi
        sleep 1
    done
    if umount -l "$m" 2>/dev/null; then
        say "lazy-detached (was busy): $m"
        return 0
    fi
    say "WARNING: umount failed even lazily for: $m"
    return 0
}

# --- mounts ---------------------------------------------------------------------------------

WORK=""
ISO_MNT="" SQ_MNT="" ROOT_MNT="" ROOT=""
iso_mounted="no" sq_mounted="no" root_mounted="no"

# mount_all ISO
# Mounts the ISO, finds the live squashfs, mounts it (and the nested
# rootfs.img for RHEL-style two-stage images). Sets ROOT to the root
# filesystem tree to inspect.
mount_all() {
    local iso="$1" candidate sq="" attempt

    ISO_MNT="$WORK/iso"; SQ_MNT="$WORK/sq"
    mkdir -p "$ISO_MNT" "$SQ_MNT"

    for attempt in 1 2 3; do
        if mount -o loop,ro "$iso" "$ISO_MNT" 2>/dev/null; then iso_mounted="yes"; break; fi
        say "iso mount attempt $attempt/3 failed for: $iso"
        sleep 1
    done
    [[ "$iso_mounted" == yes ]] || die "cannot loop-mount the ISO: $iso"

    for candidate in \
        "$ISO_MNT/casper/installer.squashfs" \
        "$ISO_MNT/casper/filesystem.squashfs" \
        "$ISO_MNT/live/filesystem.squashfs" \
        "$ISO_MNT/LiveOS/squashfs.img"; do
        if [[ -f "$candidate" ]]; then sq="$candidate"; break; fi
    done
    [[ -n "$sq" ]] || die "no live squashfs found in: $iso (looked in casper/, live/, LiveOS/)"
    say "squashfs: $sq"

    for attempt in 1 2 3; do
        if mount -o loop,ro "$sq" "$SQ_MNT" 2>/dev/null; then sq_mounted="yes"; break; fi
        say "squashfs mount attempt $attempt/3 failed for: $sq"
        sleep 1
    done
    [[ "$sq_mounted" == yes ]] || die "cannot loop-mount: $sq"

    # RHEL-style two-stage image: squashfs.img holds LiveOS/rootfs.img
    ROOT="$SQ_MNT"
    if [[ -f "$SQ_MNT/LiveOS/rootfs.img" ]]; then
        ROOT_MNT="$WORK/root"
        mkdir -p "$ROOT_MNT"
        for attempt in 1 2 3; do
            if mount -o loop,ro "$SQ_MNT/LiveOS/rootfs.img" "$ROOT_MNT" 2>/dev/null; then
                root_mounted="yes"; break
            fi
            say "rootfs mount attempt $attempt/3 failed"
            sleep 1
        done
        [[ "$root_mounted" == yes ]] || die "cannot loop-mount the nested rootfs.img"
        ROOT="$ROOT_MNT"
    fi
}

# unmount_all — reverse order: nested rootfs, squashfs, ISO.
unmount_all() {
    if [[ "$root_mounted" == yes ]]; then
        umount_detach "$ROOT_MNT"
    fi
    if [[ "$sq_mounted" == yes ]]; then
        umount_detach "$SQ_MNT"
    fi
    if [[ "$iso_mounted" == yes ]]; then
        umount_detach "$ISO_MNT"
    fi
    return 0
}

# --- package database -----------------------------------------------------------------------

# dpkg_version ROOT PACKAGE -> version or empty
dpkg_version() {
    local root="$1" pkg="$2"
    awk -v want="$pkg" '
        /^Package: / { cur = substr($0, 10) }
        cur == want && /^Version: / { print substr($0, 10); exit }
    ' "$root/var/lib/dpkg/status" 2>/dev/null
}

# dpkg_present ROOT PACKAGE -> rc 0 if the package is installed
dpkg_present() {
    local root="$1" pkg="$2"
    awk -v want="$pkg" '
        /^Package: / { cur = substr($0, 10) }
        cur == want && /^Status: install ok installed/ { found=1; exit }
        END { exit !found }
    ' "$root/var/lib/dpkg/status" 2>/dev/null
}

# rpm_present ROOT PACKAGE -> rc 0 if installed (needs rpm on the host)
rpm_present() {
    local root="$1" pkg="$2"
    command -v rpm >/dev/null 2>&1 || return 1
    rpm -q --dbpath "$root/var/lib/rpm" "$pkg" >/dev/null 2>&1
}

# --- detection ------------------------------------------------------------------------------

# detect_stack ROOT -> echoes "<stack> <version>"; version empty if N/A
# Runs INSIDE a command substitution: never die() here — return 1 and
# let the caller abort in the main shell.
detect_stack() {
    local root="$1"
    local stack="" version=""

    # --- 1. package database (most authoritative) ---------------------------
    if [[ -f "$root/var/lib/dpkg/status" ]]; then
        if dpkg_present "$root" "netplan.io"; then
            stack="netplan"
            version="$(dpkg_version "$root" "netplan.io")"
            say "signal: dpkg package netplan.io installed${version:+, version $version}"
        fi
    elif [[ -d "$root/var/lib/rpm" ]]; then
        if rpm_present "$root" "NetworkManager"; then
            stack="networkmanager"
            say "signal: rpm package NetworkManager installed"
        elif rpm_present "$root" "netplan.io" || rpm_present "$root" "netplan"; then
            stack="netplan"
            say "signal: rpm package netplan installed"
        fi
    fi

    # --- 2. binaries (sbin and bin both probed) -----------------------------
    if [[ -z "$stack" ]]; then
        if [[ -e "$root/usr/sbin/netplan" || -e "$root/usr/bin/netplan" || -e "$root/sbin/netplan" ]] \
           || [[ -d "$root/etc/netplan" ]]; then
            stack="netplan"
            say "signal: netplan binary and/or /etc/netplan present"
        fi
    fi
    if [[ -z "$stack" ]]; then
        if [[ -e "$root/usr/lib/systemd/systemd-networkd" || -e "$root/lib/systemd/systemd-networkd" ]] \
           || [[ -e "$root/etc/systemd/system/sockets.target.wants/systemd-networkd.socket" ]] \
           || [[ -e "$root/usr/lib/systemd/sockets.target.wants/systemd-networkd.socket" ]]; then
            stack="networkd"
            say "signal: systemd-networkd binary and/or enabled socket"
        fi
    fi
    if [[ -z "$stack" ]]; then
        if [[ -e "$root/usr/bin/nmcli" ]] \
           || [[ -e "$root/etc/systemd/system/multi-user.target.wants/NetworkManager.service" ]] \
           || [[ -e "$root/usr/lib/systemd/system/multi-user.target.wants/NetworkManager.service" ]]; then
            stack="networkmanager"
            say "signal: NetworkManager binary and/or enabled unit"
        fi
    fi
    if [[ -z "$stack" ]]; then
        if [[ -e "$root/usr/sbin/ifup" || -e "$root/sbin/ifup" ]] \
           || [[ -e "$root/etc/network/interfaces" ]]; then
            stack="ifupdown"
            say "signal: ifup binary and/or /etc/network/interfaces"
        fi
    fi

    # --- 3. config artifacts as the last resort ------------------------------
    if [[ -z "$stack" ]]; then
        if [[ -e "$root/etc/network/interfaces" ]]; then
            stack="ifupdown"
            say "signal: /etc/network/interfaces present"
        fi
    fi

    if [[ -z "$stack" ]]; then
        say "root inspected: $root"
        say "checked: dpkg status, rpm db, netplan/systemd-networkd/nmcli/ifup binaries,"
        say "         enabled systemd units, /etc/netplan, /etc/network/interfaces"
        return 1
    fi

    echo "$stack $version"
    return 0
}

# --- CLI ------------------------------------------------------------------------------------

ISO="" DETECT_ONLY="no" FORCE="no"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s) need_arg "$@"; ISO="$2"; shift 2 ;;
        --detect-only) DETECT_ONLY="yes"; shift ;;
        -f) FORCE="yes"; shift ;;
        -c) need_arg "$@"; CACHE_DIR="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

[[ -n "$ISO" ]] || die "-s INSTALLER.iso is required"
[[ -f "$ISO" ]] || die "installer ISO not found: $ISO"
[[ $EUID -eq 0 ]] || die "detection uses loop mounts; run as root or with sudo"

key="$(stat -c '%n:%s:%Y' "$ISO" 2>/dev/null | md5sum | cut -c1-12)" \
    || die "cannot stat the ISO: $ISO"
mkdir -p "$CACHE_DIR" || die "cannot create the cache dir: $CACHE_DIR"
cache_file="$CACHE_DIR/$key.stack"

# cache hit: reuse while the source ISO has not changed
if [[ -s "$cache_file" && "$FORCE" != "yes" ]]; then
    stack="$(sed -n 's/^STACK=//p' "$cache_file")"
    version="$(sed -n 's/^VERSION=//p' "$cache_file")"
    if [[ -n "$stack" ]]; then
        say "stack (cached): $stack${version:+, netplan $version}"
        echo "OK: $stack"
        exit 0
    fi
    say "cache file unreadable, re-detecting"
fi

WORK="$(mktemp -d)"
trap 'unmount_all; rm -rf "$WORK"' EXIT

mount_all "$ISO"

# capture in the MAIN shell; die() inside $(...) cannot abort us
if ! out="$(detect_stack "$ROOT")"; then
    echo "$out" >&2
    die "no network stack recognized in the live root filesystem (no netplan, networkd, NetworkManager or ifupdown artifacts)"
fi
read -r stack version <<< "$out"

unmount_all

tmp="$cache_file.$$"
printf 'STACK=%s\nVERSION=%s\n' "$stack" "$version" > "$tmp" && mv "$tmp" "$cache_file"

say "stack: $stack${version:+, netplan $version}"
echo "OK: $stack"

