#!/usr/bin/env bash
# baggage/native/gen-networks/detect-stack.sh — kvm-airport
# Inspect ISO contents: Debian Installer netcfg or a live network stack.
# Never guess from the distribution name or ISO filename.
# Netplan is a configuration interface and takes precedence over its renderers.
# Otherwise: enabled units, configuration files, installed components.
# Conflicting candidates at the same tier are an error, not an arbitrary choice.
# Symlinks are resolved within the inspected root, never against the host root.
# This detects the LIVE environment, not packages selected for a future install.
# netcfg is an installer mechanism, NOT a service of the future installed OS.
# Confirm it in initrd; the coordinator then invokes gen-preseed.sh automatically.
# Probe all *.squashfs / squashfs.img files, plus nested LiveOS/rootfs.img.
# Probe initrd*/initramfs* using host lsinitramfs (no extraction or guest execution).
# Mixed/conflicting mechanisms are rejected, never selected arbitrarily.
# CLI and stdout remain compatible: exactly "OK: <stack>" on success.
# Cache key remains md5(path:size:mtime), first 12 characters.
# Cache schema: STACK, VERSION, DETECTOR_VERSION (old cache is re-detected).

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
  netcfg | netplan | networkd | networkmanager | ifupdown
EOF
    exit 0
}

need_arg(){ [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# umount_detach MOUNTPOINT — plain retries first; on a persistently busy
# mount fall back to a lazy umount. Return failure if both methods fail.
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
    return 1
}

# --- mounts ---------------------------------------------------------------------------------

WORK=""
ISO_MNT="" SQ_MNT="" ROOT_MNT="" ROOT=""
iso_mounted="no" sq_mounted="no" root_mounted="no"

# Only mount the ISO here: a Debian netinst need not contain SquashFS.
mount_all() {
    ISO_MNT="$WORK/iso"; SQ_MNT="$WORK/sq"; ROOT_MNT="$WORK/root"
    mkdir -p "$ISO_MNT" "$SQ_MNT" "$ROOT_MNT" || die 'cannot create mount directories'
    mount -o loop,ro,nosuid,nodev,noexec "$1" "$ISO_MNT" || die "cannot mount ISO: $1"
    iso_mounted=yes
}

unmount_live() {
    if [[ "$root_mounted" == yes ]]; then
        umount_detach "$ROOT_MNT" || return 1
        root_mounted=no
    fi
    if [[ "$sq_mounted" == yes ]]; then
        umount_detach "$SQ_MNT" || return 1
        sq_mounted=no
    fi
}

# List only: never extract an untrusted initrd as root, run its binaries,
# source its scripts, or follow its archive symlinks on the host.
initrd_has_netcfg() {
    local image="$1" listing="$WORK/initrd.list"
    command -v lsinitramfs >/dev/null 2>&1 || {
        say 'ERROR: install initramfs-tools-core (lsinitramfs) to inspect installer initrd'
        return 2
    }
    if ! lsinitramfs "$image" > "$listing"; then
        say "ERROR: cannot inspect initrd: $image"
        return 2
    fi
    awk '
        { p=$0; sub(/^\.\//,"",p); sub(/^\//,"",p) }
        p ~ /^(usr\/)?(sbin|bin)\/netcfg$/ { binary=1 }
        p ~ /^(usr\/)?lib\/debian-installer(\/|$)/ ||
        p ~ /^var\/lib\/dpkg\/info\/netcfg[.]/ ||
        p == "var/lib/cdebconf/templates.dat" { installer=1 }
        END { exit !(binary && installer) }
    ' "$listing"
}

# All recognized roots must agree. A medium containing d-i and a live
# installer has no single answer until the boot-entry selection is known.
inspect_iso() {
    local image out candidate candidate_version rc
    local chosen='' chosen_version='' failed=no
    local -a initrds=() roots=()
    find "$ISO_MNT" -type f         \( -iname 'initrd*' -o -iname 'initramfs*' \) -print0 > "$WORK/initrds" || return 1
    mapfile -d '' -t initrds < "$WORK/initrds"
    for image in "${initrds[@]}"; do
        if initrd_has_netcfg "$image"; then
            say "signal: Debian Installer netcfg in ${image#"$ISO_MNT/"}"
            chosen=netcfg
        else
            rc=$?
            [[ $rc -ne 2 ]] || failed=yes
        fi
    done
    find "$ISO_MNT" -type f         \( -iname '*.squashfs' -o -name 'squashfs.img' \) -print0 > "$WORK/roots" || return 1
    mapfile -d '' -t roots < "$WORK/roots"
    for image in "${roots[@]}"; do
        say "inspect squashfs: ${image#"$ISO_MNT/"}"
        if ! mount -o loop,ro,nosuid,nodev,noexec "$image" "$SQ_MNT"; then
            say "ERROR: cannot mount squashfs: $image"; failed=yes; continue
        fi
        sq_mounted=yes; ROOT="$SQ_MNT"
        if [[ -f "$SQ_MNT/LiveOS/rootfs.img" ]]; then
            if ! mount -o loop,ro,nosuid,nodev,noexec "$SQ_MNT/LiveOS/rootfs.img" "$ROOT_MNT"; then
                say 'ERROR: cannot mount nested rootfs'; return 1
            fi
            root_mounted=yes; ROOT="$ROOT_MNT"
        fi
        if out="$(detect_stack "$ROOT")"; then
            read -r candidate candidate_version <<< "$out"
            if [[ -n "$chosen" && "$candidate" != "$chosen" ]]; then
                say "ERROR: conflicting ISO mechanisms: $chosen and $candidate; boot-entry context required"
                return 2
            fi
            if [[ -n "$chosen_version" && -n "$candidate_version" && "$chosen_version" != "$candidate_version" ]]; then
                say 'ERROR: conflicting Netplan versions in ISO roots'; return 2
            fi
            chosen="$candidate"; chosen_version="${candidate_version:-$chosen_version}"
        else
            rc=$?
            [[ $rc -ne 2 ]] || return 2
            # A layer without network components is not itself a competing stack.
        fi
        unmount_live || return 1
    done
    [[ "$failed" == no ]] || { say 'ERROR: incomplete ISO inspection; refusing to guess'; return 1; }
    [[ -n "$chosen" ]] || { say 'ERROR: neither d-i netcfg nor a supported live stack found'; return 1; }
    printf '%s %s\n' "$chosen" "$chosen_version"
}

# unmount_all — reverse order: nested rootfs, squashfs, ISO.
unmount_all() {
    # Do not detach a parent when its child failed to detach.
    if [[ "$root_mounted" == yes ]]; then
        umount_detach "$ROOT_MNT" || return 1
        root_mounted="no"
    fi
    if [[ "$sq_mounted" == yes ]]; then
        umount_detach "$SQ_MNT" || return 1
        sq_mounted="no"
    fi
    if [[ "$iso_mounted" == yes ]]; then
        umount_detach "$ISO_MNT" || return 1
        iso_mounted="no"
    fi
}

CACHE_TMP=""
cleanup() {
    if ! unmount_all; then
        say "WARNING: keeping working directory with attached mounts: $WORK"
        return 1
    fi
    if [[ -n "$WORK" ]]; then
        rm -rf -- "$WORK" || return 1
        WORK=""
    fi
    if [[ -n "$CACHE_TMP" ]]; then
        rm -f -- "$CACHE_TMP" || return 1
        CACHE_TMP=""
    fi
    return 0
}
on_exit() {
    local rc=$?
    trap - EXIT
    cleanup || { [[ $rc -ne 0 ]] || rc=1; }
    exit "$rc"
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
    [[ -d "$root/var/lib/rpm" ]] || return 1
    command -v rpm >/dev/null 2>&1 || return 1
    rpm -q --dbpath "$root/var/lib/rpm" "$pkg" >/dev/null 2>&1
}

# --- root-relative filesystem inspection ----------------------------------------------------

# Resolve every component, including /lib -> /usr/lib and absolute unit links.
# '..' is clamped at the guest root. Broken links/loops are not evidence.
root_path() {
    local root="${1%/}" path="$2" part next target hops=0
    local -a todo=() done_parts=() extra=()
    IFS=/ read -r -a todo <<< "$path"
    while ((${#todo[@]})); do
        part="${todo[0]}"; todo=("${todo[@]:1}")
        case "$part" in
            ''|.) continue ;;
            ..) if ((${#done_parts[@]})); then unset 'done_parts[-1]'; fi; continue ;;
        esac
        next="$root"
        if ((${#done_parts[@]})); then
            next+="/$(IFS=/; printf '%s' "${done_parts[*]}")"
        fi
        next+="/$part"
        if [[ -L "$next" ]]; then
            hops=$((hops + 1)); ((hops <= 40)) || return 1
            target="$(readlink -- "$next")" || return 1
            [[ "$target" != /* ]] || done_parts=()
            IFS=/ read -r -a extra <<< "$target"
            todo=("${extra[@]}" "${todo[@]}")
        else
            [[ -e "$next" ]] || return 1
            # A non-directory cannot have remaining path components.
            if ((${#todo[@]})) && [[ ! -d "$next" ]]; then return 1; fi
            done_parts+=("$part")
        fi
    done
    printf '%s/%s\n' "$root" "$(IFS=/; printf '%s' "${done_parts[*]}")"
}
root_file() {
    local p
    p="$(root_path "$1" "$2")" || return 1
    [[ -f "$p" ]]
}
nonempty_config() {
    local root="$1" dir="$2" pattern="$3" d f resolved
    d="$(root_path "$root" "$dir")" || return 1
    [[ -d "$d" ]] || return 1
    for f in "$d"/$pattern; do
        resolved="$(root_path "$root" "${f#"${root%/}"/}")" || continue
        [[ -f "$resolved" && -s "$resolved" ]] && return 0
    done
    return 1
}
unit_enabled() {
    local root="$1" unit="$2" base d link unit_path
    # A higher-priority /etc mask also overrides vendor wants links.
    for base in etc/systemd/system usr/lib/systemd/system lib/systemd/system; do
        link="$root/$base/$unit"
        if [[ -L "$link" || -e "$link" ]]; then
            unit_path="$(root_path "$root" "$base/$unit")" || return 1
            [[ "$unit_path" != "${root%/}/dev/null" && -f "$unit_path" ]] || return 1
            break
        fi
    done
    for base in etc/systemd/system usr/lib/systemd/system lib/systemd/system; do
        d="$(root_path "$root" "$base")" || continue
        for link in "$d"/*.wants/"$unit" "$d"/*.requires/"$unit"; do
            [[ -L "$link" || -f "$link" ]] || continue
            unit_path="$(root_path "$root" "${link#"${root%/}"/}")" || continue
            [[ "$unit_path" != "${root%/}/dev/null" && -f "$unit_path" ]] && return 0
        done
    done
    return 1
}

# Print one candidate; distinguish ambiguity (2) from no evidence (1).
choose_candidate() {
    local tier="$1"; shift
    if (($# == 0)); then return 1; fi
    if (($# > 1)); then
        say "ambiguous network stack ($tier): $*"
        return 2
    fi
    say "signal: $tier -> $1"
    printf '%s \n' "$1"
}

detect_stack() {
    local root="$1" version="" rc pkg
    local -a candidates=()
    # Netplan describes the config syntax even when networkd/NM is its renderer.
    if dpkg_present "$root" netplan.io; then
        version="$(dpkg_version "$root" netplan.io)"
    fi
    if dpkg_present "$root" netplan.io \
        || rpm_present "$root" netplan.io || rpm_present "$root" netplan \
        || root_file "$root" usr/sbin/netplan || root_file "$root" usr/bin/netplan \
        || root_file "$root" sbin/netplan \
        || nonempty_config "$root" etc/netplan '*.yaml' \
        || nonempty_config "$root" etc/netplan '*.yml'; then
        say "signal: netplan configuration interface${version:+, version $version}"
        printf 'netplan %s\n' "$version"
        return 0
    fi

    if unit_enabled "$root" systemd-networkd.service \
        || unit_enabled "$root" systemd-networkd.socket; then candidates+=(networkd); fi
    if unit_enabled "$root" NetworkManager.service; then candidates+=(networkmanager); fi
    if unit_enabled "$root" networking.service; then candidates+=(ifupdown); fi
    choose_candidate 'enabled units' "${candidates[@]}"; rc=$?
    [[ $rc -eq 1 ]] || return "$rc"

    candidates=()
    if nonempty_config "$root" etc/systemd/network '*.network'; then candidates+=(networkd); fi
    if nonempty_config "$root" etc/NetworkManager/system-connections '*.nmconnection'; then
        candidates+=(networkmanager)
    fi
    # Ignore an interfaces file containing only comments/loopback stanzas.
    local interfaces
    interfaces="$(root_path "$root" etc/network/interfaces)" || interfaces=""
    if [[ -f "$interfaces" ]] && awk '
        $1 == "iface" && $2 != "lo" { found=1 }
        $1 == "source" || $1 == "source-directory" { found=1 }
        END { exit !found }
    ' "$interfaces"; then candidates+=(ifupdown); fi
    choose_candidate 'configuration files' "${candidates[@]}"; rc=$?
    [[ $rc -eq 1 ]] || return "$rc"

    candidates=()
    if root_file "$root" usr/lib/systemd/systemd-networkd \
        || root_file "$root" lib/systemd/systemd-networkd \
        || dpkg_present "$root" systemd-networkd || rpm_present "$root" systemd-networkd; then
        candidates+=(networkd)
    fi
    if root_file "$root" usr/bin/nmcli || root_file "$root" usr/sbin/NetworkManager \
        || dpkg_present "$root" network-manager || rpm_present "$root" NetworkManager; then
        candidates+=(networkmanager)
    fi
    if root_file "$root" usr/sbin/ifup || root_file "$root" sbin/ifup \
        || dpkg_present "$root" ifupdown || dpkg_present "$root" ifupdown2 \
        || rpm_present "$root" ifupdown; then candidates+=(ifupdown); fi
    choose_candidate 'installed components (fallback)' "${candidates[@]}"; rc=$?
    if [[ $rc -eq 1 ]]; then say "no supported network stack evidence in: $root"; fi
    return "$rc"
}

valid_stack() {
    case "$1" in netcfg|netplan|networkd|networkmanager|ifupdown) return 0 ;; *) return 1 ;; esac
}
valid_version() {
    [[ -z "$2" ]] && return 0
    [[ "$1" == netplan && "$2" =~ ^[0-9][A-Za-z0-9.+:~_-]*$ ]]
}
load_cache() {
    local -a lines=()
    mapfile -t lines < "$1" || return 1
    [[ ${#lines[@]} -eq 3 ]] || return 1
    [[ "${lines[0]}" == STACK=* && "${lines[1]}" == VERSION=* \
        && "${lines[2]}" == DETECTOR_VERSION=3 ]] || return 1
    stack="${lines[0]#STACK=}"; version="${lines[1]#VERSION=}"
    valid_stack "$stack" && valid_version "$stack" "$version"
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

# Old cache entries must not preserve the old detector's precedence decisions.
if [[ -s "$cache_file" && "$FORCE" != yes ]]; then
    if load_cache "$cache_file"; then
        say "stack (cached): $stack${version:+, netplan $version}"
        echo "OK: $stack"
        exit 0
    fi
    say "cache invalid or from an older detector, re-detecting"
fi

WORK="$(mktemp -d)" || die "cannot create working directory"
umask 077
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
mount_all "$ISO"

# Mount flags must remain in the main shell so EXIT can clean every mount.
# Command substitution would lose sq_mounted/root_mounted on errors.
if inspect_iso > "$WORK/result"; then
    read -r stack version < "$WORK/result"
else
    die 'network mechanism detection failed; see diagnostics above'
fi
valid_stack "$stack" && valid_version "$stack" "$version" \
    || die "invalid detector result"

# No successful output or cache publication while mounts remain attached.
cleanup || die "cleanup failed; working directory preserved if mounts remain"
CACHE_TMP="$(mktemp "$CACHE_DIR/.${key}.stack.XXXXXX")" || die "cannot create cache temporary file"
printf 'STACK=%s\nVERSION=%s\nDETECTOR_VERSION=3\n' "$stack" "$version" > "$CACHE_TMP" \
    || die "cannot write cache: $CACHE_TMP"
mv -f -- "$CACHE_TMP" "$cache_file" || die "cannot publish cache: $cache_file"
CACHE_TMP=""
say "stack: $stack${version:+, netplan $version}"
echo "OK: $stack"
