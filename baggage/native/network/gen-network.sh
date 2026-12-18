#!/usr/bin/env bash
# kvm-airport: network coordinator and shared generator functions.
# When sourced, defines functions only; does not parse arguments or run detection.
# Requires Bash 4+, GNU coreutils. IPv4 only.

net_die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
net_warn() { printf 'WARNING: %s\n' "$*" >&2; }
net_arg() { [[ $# -ge 2 && -n "$2" ]] || net_die "missing argument for $1"; }
net_ipv4() {
    local a b c d oct
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for oct in "$a" "$b" "$c" "$d"; do (( 10#$oct <= 255 )) || return 1; done
    printf '%d.%d.%d.%d' "$((10#$a))" "$((10#$b))" "$((10#$c))" "$((10#$d))"
}
net_mask() {
    local v=0
    (( PREFIX == 0 )) || v=$(( (0xffffffff << (32-PREFIX)) & 0xffffffff ))
    printf '%d.%d.%d.%d' "$(((v>>24)&255))" "$(((v>>16)&255))" "$(((v>>8)&255))" "$((v&255))"
}
net_parse() {
    ISO='' ADDRESS='' GATEWAY='' DNS='' IFACE='' OUT=''
    FORMAT=auto DHCP=no FORCE=no VERSION='' RENDERER='' STANDALONE=no
    while (( $# )); do
        case "$1" in
            -s) net_arg "$@"; ISO="$2"; shift 2 ;;
            -i) net_arg "$@"; ADDRESS="$2"; shift 2 ;;
            -g) net_arg "$@"; GATEWAY="$2"; shift 2 ;;
            -d) net_arg "$@"; DNS="$2"; shift 2 ;;
            -I) net_arg "$@"; IFACE="$2"; shift 2 ;;
            -o) net_arg "$@"; OUT="$2"; shift 2 ;;
            --format) net_arg "$@"; FORMAT="$2"; shift 2 ;;
            --netplan-version) net_arg "$@"; VERSION="$2"; shift 2 ;;
            --renderer) net_arg "$@"; RENDERER="$2"; shift 2 ;;
            --standalone) STANDALONE=yes; shift ;;
            --dhcp) DHCP=yes; shift ;;
            -f) FORCE=yes; shift ;;
            -h|--help) usage; exit 0 ;;
            *) net_die "unknown argument: $1" ;;
        esac
    done
}
net_validate() {
    local raw_ip raw_prefix entry normalized
    local -a raw_dns
    if [[ -n "$IFACE" ]]; then
        [[ "$IFACE" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,14}$ && "$IFACE" != lo && "$IFACE" != auto ]] \
            || net_die 'invalid interface name; omit -I for automatic selection'
    fi
    DNS_LIST=()
    if [[ "$DHCP" == yes ]]; then
        [[ -z "$ADDRESS$GATEWAY$DNS" ]] || net_die '--dhcp conflicts with -i, -g and -d'
    else
        [[ -n "$ADDRESS" && -n "$GATEWAY" ]] || net_die 'static mode requires -i IP/PREFIX and -g GW'
        [[ "$ADDRESS" =~ ^([^/]+)/([0-9]{1,2})$ ]] || net_die 'expected IPv4/PREFIX'
        raw_ip="${BASH_REMATCH[1]}"; raw_prefix="${BASH_REMATCH[2]}"
        IP="$(net_ipv4 "$raw_ip")" || net_die 'invalid IPv4 address'
        PREFIX=$((10#$raw_prefix))
        (( PREFIX <= 32 )) || net_die 'prefix must be 0..32'
        ADDRESS="$IP/$PREFIX"
        GATEWAY="$(net_ipv4 "$GATEWAY")" || net_die 'invalid IPv4 gateway'
        DNS="${DNS:-$GATEWAY}"
        [[ "$DNS" != ,* && "$DNS" != *, && "$DNS" != *,,* ]] || net_die 'empty DNS entry'
        IFS=, read -r -a raw_dns <<< "$DNS"
        for entry in "${raw_dns[@]}"; do
            # Trim outer whitespace; never silently join digits separated by spaces.
            entry="${entry#"${entry%%[![:space:]]*}"}"
            entry="${entry%"${entry##*[![:space:]]}"}"
            normalized="$(net_ipv4 "$entry")" || net_die "invalid IPv4 DNS: $entry"
            DNS_LIST+=( "$normalized" )
        done
        DNS="$(IFS=,; printf '%s' "${DNS_LIST[*]}")"
    fi
}
net_check_output() {
    [[ -z "$ISO" || -f "$ISO" ]] || net_die "ISO not found: $ISO"
    [[ "$OUT" != *$'\n'* && "$OUT" != *$'\r'* ]] || net_die 'newline in output path'
    if [[ -n "$OUT" ]]; then
        [[ ! -L "$OUT" && ! -d "$OUT" ]] || net_die 'output cannot be a symlink or directory'
        [[ -z "$ISO" || ! "$OUT" -ef "$ISO" ]] || net_die 'output is the source ISO'
    fi
}
net_cleanup() {
    [[ -z "${STAGING:-}" ]] || rm -f -- "$STAGING"
    if [[ -n "${OWNED_DIR:-}" && ! -f "$OUT" ]]; then rmdir -- "$OWNED_DIR" 2>/dev/null || :; fi
    return 0
}
net_publish() {
    # The caller defines generate(). No file is published on generation failure.
    net_check_output
    OWNED_DIR='' STAGING=''
    trap net_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ -z "$OUT" ]]; then
        OWNED_DIR="$(mktemp -d)" || net_die 'cannot create private output directory'
        OUT="$OWNED_DIR/network-config"
    else
        mkdir -p -- "$(dirname -- "$OUT")" || net_die 'cannot create output directory'
    fi
    OUT="$(cd -- "$(dirname -- "$OUT")" && pwd -P)/$(basename -- "$OUT")"
    STAGING="$(mktemp "$(dirname -- "$OUT")/.network-config.XXXXXX")" || net_die 'cannot create staging file'
    generate > "$STAGING" || net_die 'generation failed'
    [[ -s "$STAGING" ]] || net_die 'generator produced an empty file'
    chmod 600 -- "$STAGING"
    mv -fT -- "$STAGING" "$OUT" || net_die 'cannot publish output'
    STAGING=''
    printf 'OK: %s\n' "$OUT"
}
net_leaf_check() {
    [[ -z "$ISO" && "$FORCE" == no && "$FORMAT" == auto ]] \
        || net_die 'use gen-network.sh for -s, -f or --format'
}
net_main() {
    set -euo pipefail
    umask 077
    usage() {
        cat <<'HELP'
Usage:
  gen-network.sh -s ISO -i IPv4/PREFIX -g GW [-d DNS,...] [-I IFACE] [-o FILE] [-f]
  gen-network.sh --format preseed --dhcp [-I IFACE] [-o FILE]
  gen-network.sh --format preseed -i IPv4/PREFIX -g GW [-d DNS,...] [-I IFACE] [-o FILE]
  gen-network.sh --format netplan --dhcp [--standalone] [-o FILE]

Default --format auto: inspect -s ISO and dispatch to the matching generator.
Debian Installer netcfg -> gen-netcfg.sh, automatically; no --format needed.
--format cloud-init remains an alias for auto for existing callers.
--format preseed: Debian Installer netcfg fragment, no detector or root needed.
--format netplan: explicit YAML v2 generation, no detector or ISO required.
Static mode: -i and -g required. DNS defaults to gateway. IPv4 only.
--dhcp conflicts with -i, -g and -d. -I is an exact interface name.
--netplan-version VERSION: routing syntax override (otherwise detected/cache).
--renderer networkd|NetworkManager: optional YAML renderer, never preseed/ENI.
--standalone: wrap YAML in network: for /etc/netplan/*.yaml; default is
cloud-init network-config with version: 2 at the document root.
-f: force detector refresh. Cache: KVM_AIRPORT_CACHE or /var/cache/kvm-airport.
Default output: private temporary directory/network-config. stdout: OK: PATH.
Preseed must be loaded before netcfg; a cidata disk alone does not deliver it.
HELP
    }
    net_parse "$@"
    case "$FORMAT" in auto|cloud-init|preseed|netplan) ;; *) net_die "unsupported format: $FORMAT" ;; esac
    net_validate
    net_check_output
    local here detector result stack=netplan key detected_version
    local -a args child
    here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
    if [[ "$FORMAT" == auto || "$FORMAT" == cloud-init ]]; then
        [[ -n "$ISO" ]] || net_die '-s ISO is required for detection'
        detector="$here/detect-network.sh"
        [[ -r "$detector" ]] || net_die "missing sibling: $detector"
        local cache="${KVM_AIRPORT_CACHE:-/var/cache/kvm-airport}"
        args=( -s "$ISO" -c "$cache" )
        [[ "$FORCE" != yes ]] || args+=( -f )
        result="$(bash "$detector" "${args[@]}")" || net_die 'network stack detection failed'
        case "$result" in
            'OK: netcfg') stack=netcfg ;;
            'OK: netplan') stack=netplan ;;
            'OK: networkd') stack=networkd ;;
            'OK: networkmanager') stack=networkmanager ;;
            'OK: ifupdown') stack=ifupdown ;;
            *) net_die "invalid detector response: $result" ;;
        esac
        if [[ "$stack" == netplan && -z "$VERSION" ]]; then
            key="$(stat -c '%n:%s:%Y' -- "$ISO" | md5sum | cut -c1-12)"
            if [[ -r "$cache/$key.stack" ]]; then
                detected_version="$(sed -n 's/^VERSION=//p' "$cache/$key.stack")"
                VERSION="$detected_version"
            fi
        fi
    elif [[ "$FORCE" == yes ]]; then
        net_die '-f is only valid with automatic ISO detection'
    fi
    if [[ "$FORMAT" == cloud-init && ( "$stack" == netcfg || "$stack" == ifupdown ) ]]; then
        net_die "cannot pack $stack as cloud-init network-config"
    fi
    if [[ "$FORMAT" == preseed || "$stack" == netcfg || "$stack" == ifupdown ]]; then
        [[ -z "$VERSION$RENDERER" && "$STANDALONE" == no ]] \
            || net_die 'Netplan options cannot be used with netcfg/preseed or ifupdown'
    fi
    if [[ "$FORMAT" == preseed || "$stack" == netcfg ]]; then
        child=( bash "$here/gen-netcfg.sh" )
    elif [[ "$stack" == ifupdown ]]; then
        # Compatibility branch. Native ENI is not Netplan or preseed.
        [[ -n "$IFACE" ]] || net_die 'ifupdown requires -I IFACE'
        generate() {
            printf 'auto lo\niface lo inet loopback\n\nauto %s\n' "$IFACE"
            if [[ "$DHCP" == yes ]]; then
                printf 'iface %s inet dhcp\n' "$IFACE"
            else
                printf 'iface %s inet static\n    address %s\n' "$IFACE" "$IP"
                printf '    netmask %s\n    gateway %s\n' "$(net_mask)" "$GATEWAY"
                printf '    dns-nameservers %s\n' "${DNS_LIST[*]}"
            fi
        }
        net_publish
        return
    else
        # Legacy networkd/NetworkManager branches still emit cloud-init YAML v2,
        # NOT native .network files or NetworkManager keyfiles.
        if [[ "$stack" != netplan ]]; then
            [[ "$STANDALONE" == no ]] || net_die '--standalone requires a Netplan target'
            [[ -z "$VERSION" ]] || net_die '--netplan-version requires a Netplan target'
            net_warn "legacy $stack route emits cloud-init YAML v2, not a native service configuration"
            VERSION=1.0
        fi
        child=( bash "$here/gen-netplan.sh" )
        [[ -z "$VERSION" ]] || child+=( --netplan-version "$VERSION" )
        [[ -z "$RENDERER" ]] || child+=( --renderer "$RENDERER" )
        [[ "$STANDALONE" != yes ]] || child+=( --standalone )
    fi
    [[ -r "${child[1]}" ]] || net_die "missing sibling: ${child[1]}"
    if [[ "$DHCP" == yes ]]; then child+=( --dhcp ); else child+=( -i "$ADDRESS" -g "$GATEWAY" -d "$DNS" ); fi
    [[ -z "$IFACE" ]] || child+=( -I "$IFACE" )
    [[ -z "$OUT" ]] || child+=( -o "$OUT" )
    "${child[@]}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    net_main "$@"
fi
