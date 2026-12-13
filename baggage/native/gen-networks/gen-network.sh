#!/usr/bin/env bash
#
# baggage/native/gen-networks/gen-network.sh — universal network
# generator of kvm-airport.
#
# Detects the network stack of the installer ISO (via detect-stack.sh,
# living in the same directory) and renders a COMPLETE cloud-init
# 'network-config' file for THAT stack. The output is always self-
# contained — never a fragment to embed into user-data.
#
#   netplan        -> version: 2 YAML; routing syntax forked by the
#                     netplan version recorded by the detector:
#                     < 0.103  -> gateway4: <gw>
#                     >= 0.103 -> routes: [{to: default, via: <gw>}]
#   networkd       -> version: 2 YAML (cloud-init renders .network units)
#   networkmanager -> version: 2 YAML (cloud-init renders NM keyfiles)
#   ifupdown       -> eni format (cloud-init eni renderer); requires -I
#                     (eni has no match/set-name, the interface name
#                     must be explicit)
#
# Output location: the rendered file is a DERIVED artifact, never a
# project source. Without -o it lands in a fresh mktemp -d directory
# — the consumer (answer.sh assembling the cidata) picks it up from
# the OK: line and moves it into the seed; the temp dir is disposable.
# Pass -o explicitly only for hands-on experiments.
#
# The detection result is cached per ISO by detect-stack.sh; -f forces
# re-detection and passes through to it (ONLY when set — never pass a
# bare "no" down as an argument).
#
# NOTE on shell mechanics: die() inside a $(...) capture cannot abort
# the MAIN script — the capture result is checked via the return code
# in the main shell.
#
# stdout contract: exactly one line "OK: <path-to-network-config>".
# Diagnostics go to stderr.
#
# Usage:
#   sudo gen-network.sh -s ISO -i IP/PREFIX -g GW \
#       [-I IFACE] [-d DNS] [-o OUTFILE] [-f]

set -uo pipefail

die(){ echo "ERROR: $*" >&2; exit 1; }
say(){ echo "$*" >&2; }

CACHE_DIR="${KVM_AIRPORT_CACHE:-/var/cache/kvm-airport}"
DETECT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/detect-stack.sh"

usage(){
    cat <<EOF
gen-network.sh — render a cloud-init network-config for the detected stack

Usage:
  sudo gen-network.sh -s INSTALLER.iso -i IP/PREFIX -g GW \\
      [-I IFACE] [-d DNS] [-o OUTFILE] [-f]

  -s PATH    installer ISO (never modified); used only for stack and
             netplan version detection
  -i IP/PREFIX  static address, e.g. 192.168.122.10/24
  -g GW      gateway (also the default DNS if -d is not given)
  -I IFACE   interface name; netplan/networkd/NM: default match "en*";
             ifupdown: REQUIRED (eni has no matching)
  -d DNS     comma-separated DNS servers (default: the gateway)
  -o PATH    output file; DEFAULT: a fresh temp dir (the file is a
             derived artifact — the seed assembler consumes it from
             the OK: line; give -o only for manual experiments)
  -f         force stack re-detection (passed to detect-stack.sh)
  -h|--help  this help

stdout contract: "OK: <path>"
EOF
    exit 0
}

need_arg(){ [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# route_style_for VERSION -> "routes" or "gateway4"
# netplan 0.103 (2021-01) deprecated gateway4 in favor of routes.
route_style_for() {
    if printf '%s\n' "0.103" "$1" | sort -V | head -1 | grep -q '^0\.103$'; then
        echo "routes"
    else
        echo "gateway4"
    fi
}

# prefix_to_mask P -> "255.255.x.x" for the eni renderer
prefix_to_mask() {
    local p="$1" v
    if (( p < 0 || p > 32 )); then return 1; fi
    if (( p == 0 )); then v=0; else v=$(( (0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF )); fi
    printf '%d.%d.%d.%d\n' $(( (v>>24)&255 )) $(( (v>>16)&255 )) $(( (v>>8)&255 )) $(( v&255 ))
}

# render_v2 OUT KEY IFACE IP GW DNS STYLE
# IFACE: exact name or empty (match all en*). KEY: ethernets key name.
# STYLE: "gateway4" | "routes".
render_v2() {
    local out="$1" key="$2" iface="$3" ip="$4" gw="$5" dns="$6" style="$7"
    {
        echo "version: 2"
        echo "ethernets:"
        echo "  $key:"
        echo "    match:"
        if [[ -n "$iface" ]]; then
            echo "      name: \"$iface\""
            echo "    set-name: $iface"
        else
            echo "      name: \"en*\""
        fi
        echo "    addresses: [$ip]"
        if [[ "$style" == "gateway4" ]]; then
            echo "    gateway4: $gw"
        else
            echo "    routes:"
            echo "      - to: default"
            echo "        via: $gw"
        fi
        echo "    nameservers:"
        echo "      addresses: [$dns]"
    } > "$out"
}

# render_eni OUT IFACE IP GW DNS
render_eni() {
    local out="$1" iface="$2" ip="$3" gw="$4" dns="$5"
    local prefix mask
    prefix="${ip##*/}"
    [[ "$prefix" =~ ^[0-9]+$ ]] || die "cannot parse the prefix from: $ip"
    mask="$(prefix_to_mask "$prefix")" || die "bad prefix: /$prefix"
    {
        echo "auto $iface"
        echo "iface $iface inet static"
        echo "    address ${ip%%/*}"
        echo "    netmask $mask"
        echo "    gateway $gw"
        echo "    dns-nameservers $dns"
    } > "$out"
}

# --- CLI ------------------------------------------------------------------------------------

ISO="" ADDRESS="" GATEWAY="" IFACE="" DNS="" OUT="" FORCE="no"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s) need_arg "$@"; ISO="$2"; shift 2 ;;
        -i) need_arg "$@"; ADDRESS="$2"; shift 2 ;;
        -g) need_arg "$@"; GATEWAY="$2"; shift 2 ;;
        -I) need_arg "$@"; IFACE="$2"; shift 2 ;;
        -d) need_arg "$@"; DNS="$2"; shift 2 ;;
        -o) need_arg "$@"; OUT="$2"; shift 2 ;;
        -f) FORCE="yes"; shift ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

[[ -n "$ISO" ]] || die "-s INSTALLER.iso is required"
[[ -f "$ISO" ]] || die "installer ISO not found: $ISO"
[[ -n "$ADDRESS" ]] || die "-i IP/PREFIX is required"
[[ -n "$GATEWAY" ]] || die "-g GW is required"
[[ "$ADDRESS" == */* ]] || die "-i must be IP/PREFIX, e.g. 192.168.122.10/24"
[[ -n "$DNS" ]] || DNS="$GATEWAY"
[[ $EUID -eq 0 ]] || die "detection uses loop mounts; run as root or with sudo"

# --- derived artifact, not a project source: default is a temp dir -----------
if [[ -z "$OUT" ]]; then
    out_dir="$(mktemp -d)" || die "cannot create a temp dir for the output"
    OUT="$out_dir/network-config"
else
    mkdir -p "$(dirname "$OUT")" || die "cannot create the output dir: $(dirname "$OUT")"
fi

# --- detect the stack --------------------------------------------------------

[[ -x "$DETECT" ]] || die "missing sibling detector: $DETECT"

# build the detector argv explicitly: -f goes down ONLY when forced
DETECT_ARGS=( -s "$ISO" -c "$CACHE_DIR" )
if [[ "$FORCE" == "yes" ]]; then DETECT_ARGS+=( -f ); fi

out="$("$DETECT" "${DETECT_ARGS[@]}")" \
    || { echo "$out" >&2; die "stack detection failed"; }
if [[ "$out" != OK:* ]]; then
    echo "$out" >&2
    die "detect-stack.sh did not honor the OK: contract"
fi
stack="${out#OK: }"
say "detected network stack: $stack"

# netplan version comes from the detector's cache (same key derivation)
version=""
if [[ "$stack" == "netplan" ]]; then
    key="$(stat -c '%n:%s:%Y' "$ISO" 2>/dev/null | md5sum | cut -c1-12)" \
        || die "cannot stat the ISO: $ISO"
    version="$(sed -n 's/^VERSION=//p' "$CACHE_DIR/$key.stack" 2>/dev/null)"
    if [[ -z "$version" ]]; then
        die "netplan stack detected, but the version is not in the cache; run with -f"
    fi
fi

# --- render ------------------------------------------------------------------

case "$stack" in
    netplan)
        style="$(route_style_for "$version")"
        render_v2 "$OUT" "${IFACE:-any-iface}" "$IFACE" "$ADDRESS" "$GATEWAY" "$DNS" "$style"
        say "rendered: netplan backend, version $version, route style $style"
        ;;
    networkd|networkmanager)
        render_v2 "$OUT" "${IFACE:-any-iface}" "$IFACE" "$ADDRESS" "$GATEWAY" "$DNS" "routes"
        say "rendered: $stack backend (cloud-init version-2 config)"
        ;;
    ifupdown)
        [[ -n "$IFACE" ]] || die "the ifupdown backend has no matching; pass -I IFACE explicitly"
        render_eni "$OUT" "$IFACE" "$ADDRESS" "$GATEWAY" "$DNS"
        say "rendered: ifupdown backend (eni format), interface $IFACE"
        ;;
    *)
        die "unknown stack from the detector: $stack"
        ;;
esac

say "network-config ready: $OUT"
echo "OK: $OUT"

