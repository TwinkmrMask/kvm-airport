#!/usr/bin/env bash
#
# baggage/native/answer.sh — seed assembler of kvm-airport.
#
# Family-AGNOSTIC: the distro family comes from the dispatcher (-f),
# which resolved it at the gate (autoinstall.sh + the generator table).
# The old embedded logic is gone:
#   - the "is this Ubuntu live media" gate lives in baggage/autoinstall.sh
#   - netplan detection and route-style picking live in
#     gen-networks/detect-stack.sh + gen-network.sh (cached per ISO)
#   - user-data rendering lives in gen-answers/gen-<family>-answer.sh
#
# What remains here — and only here:
#   1) argument validation, password hashing (-P -> SHA-512 crypt)
#   2) network: with -i/-g, delegate to gen-networks/gen-network.sh;
#      the rendered network-config is taken from the OK: line and lands
#      in cidata (derived artifact — never a project source)
#   3) content: delegate to gen-answers/gen-<family>-answer.sh
#   4) meta-data + cidata ISO packing (volid cidata)
#
# Generator contract (gen-answers/gen-<family>-answer.sh):
#   gen-<family>-answer.sh -n NAME -H HASH [-w NETCFG_PATH] -o OUT
#     -n NAME          VM/hostname
#     -H HASH          SHA-512 crypt hash ($6$...), ready to embed
#     -w NETCFG_PATH   rendered network-config; a family that ships the
#                      network inside user-data may embed it instead
#     -o OUT           where to write the user-data file
#   rc 0 on success; diagnostics on stderr; no stdout contract needed
#   (answer.sh checks the return code in the main shell).
#
# stdout contract: exactly one line "OK: <path-to-seed>".
#
# Usage:
#   sudo answer.sh -s INSTALLER.iso -n NAME -f FAMILY (-P PW | -p HASH) \
#       [-i IP/PREFIX -g GW] [-o DIR]

set -uo pipefail

NATIVE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEN_NETWORK="$NATIVE_DIR/gen-networks/gen-network.sh"

die(){ echo "ERROR: $*" >&2; exit 1; }
say(){ echo "$*" >&2; }

usage(){
    cat <<EOF
answer.sh — assemble the cloud-init seed ISO (cidata)

Usage:
  sudo answer.sh -s INSTALLER.iso -n NAME -f FAMILY (-P PW | -p HASH) \\
      [-i IP/PREFIX -g GW] [-o DIR]

  -s PATH        installer ISO; required when a static network is
                 requested (the stack is detected from the ISO by
                 gen-networks)
  -n NAME        VM name (letters, digits, dot, dash, underscore)
  -f FAMILY      distro family from the gate: ubuntu | debian | rhel-family
  -P PW          plaintext password, hashed to SHA-512 crypt here
  -p HASH        pre-computed SHA-512 crypt hash (\$6\$...)
  -i IP/PREFIX   static address, e.g. 192.168.122.10/24 (requires -g);
                 without it the family default applies (DHCP)
  -g GW          gateway, also used as the DNS server (requires -i)
  -o DIR         output directory for the seed (default: ./seeds)
  -h|--help      this help

stdout contract: "OK: <path-to-seed>"
EOF
    exit 0
}

need_arg(){ [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# contract_path RAW_OUTPUT -> echoes the path; rc 1 if not honored.
# Never die() inside a $(...) substitution — the caller checks rc in
# the main shell.
contract_path() {
    if [[ "$1" == *"OK: "* ]]; then
        echo "${1##*OK: }"
        return 0
    fi
    return 1
}

# --- validators -------------------------------------------------------------------------

is_ipv4() {
    local s="$1" o
    [[ "$s" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    for o in ${s//./ }; do
        (( 10#$o <= 255 )) || return 1
    done
}

is_addr_prefix() {
    local s="$1"
    [[ "$s" =~ ^([^/]+)/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
    is_ipv4 "${BASH_REMATCH[1]}"
}

hash_password() {
    local pw="$1"
    if command -v openssl >/dev/null 2>&1; then
        openssl passwd -6 "$pw"
    elif command -v mkpasswd >/dev/null 2>&1; then
        mkpasswd -m sha-512 "$pw"
    else
        die "need openssl or mkpasswd to hash -P (or pass -p HASH instead)"
    fi
}

# --- packing ------------------------------------------------------------------------------

# build_seed_iso OUT FILE... — cidata with volid 'cidata'
build_seed_iso() {
    local out="$1"; shift
    if command -v genisoimage >/dev/null 2>&1; then
        genisoimage -quiet -output "$out" -volid cidata -joliet -rock "$@"
    elif command -v xorriso >/dev/null 2>&1; then
        xorriso -as mkisofs -quiet -output "$out" -volid cidata -joliet -rock "$@"
    else
        die "need genisoimage or xorriso to build the seed ISO"
    fi
}

# --- CLI ------------------------------------------------------------------------------------

NAME="" ISO="" FAMILY="" PASSWORD="" PASSWORD_HASH="" ADDRESS="" GATEWAY="" OUT_DIR="./seeds"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s) need_arg "$@"; ISO="$2"; shift 2 ;;
        -n) need_arg "$@"; NAME="$2"; shift 2 ;;
        -f) need_arg "$@"; FAMILY="$2"; shift 2 ;;
        -P) need_arg "$@"; PASSWORD="$2"; shift 2 ;;
        -p) need_arg "$@"; PASSWORD_HASH="$2"; shift 2 ;;
        -i) need_arg "$@"; ADDRESS="$2"; shift 2 ;;
        -g) need_arg "$@"; GATEWAY="$2"; shift 2 ;;
        -o) need_arg "$@"; OUT_DIR="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

# --- validation ------------------------------------------------------------------------------

[[ -n "$FAMILY" ]] || die "-f FAMILY is required (comes from the gate)"
[[ -n "$NAME" ]]   || die "-n NAME is required"
[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
                   || die "bad VM name: '$NAME' (letters, digits, dot, dash, underscore)"

if [[ -n "$ADDRESS" ]]; then
    [[ -n "$ISO" ]]     || die "-s INSTALLER.iso is required together with -i (the stack is detected from the ISO)"
    [[ -f "$ISO" ]]     || die "installer ISO not found: $ISO"
    [[ -n "$GATEWAY" ]] || die "-i requires -g"
    is_addr_prefix "$ADDRESS" || die "bad -i (need IP/prefix, e.g. 192.168.122.10/24): $ADDRESS"
    is_ipv4 "$GATEWAY"        || die "bad -g (need IPv4): $GATEWAY"
fi
if [[ -z "$ADDRESS" && -n "$GATEWAY" ]]; then die "-g requires -i"; fi

if [[ -n "$PASSWORD" && -n "$PASSWORD_HASH" ]]; then
    die "pass EITHER -P (plaintext) OR -p (hash), not both"
fi
if [[ -z "$PASSWORD" && -z "$PASSWORD_HASH" ]]; then
    die "credentials required: -P PW (hashed here) or -p \$6\$..."
fi
if [[ -n "$PASSWORD_HASH" && "$PASSWORD_HASH" != "\$6\$"* ]]; then
    say "WARNING: -p does not look like a SHA-512 crypt hash (\$6\$...)"
fi

GEN_ANSWER="$NATIVE_DIR/gen-answers/gen-$FAMILY-answer.sh"
[[ -x "$GEN_ANSWER" ]] || die "no generator for family '$FAMILY': $GEN_ANSWER"

if [[ -n "$ADDRESS" && $EUID -ne 0 ]]; then
    die "the network layer uses loop mounts; run as root or with sudo"
fi

if [[ -n "$PASSWORD" ]]; then
    PASSWORD_HASH="$(hash_password "$PASSWORD")"
    PASSWORD=""
fi

# --- pipeline ---------------------------------------------------------------------------------

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

# 1) network layer (optional): render into a temp dir, take by contract
NETCFG=""
if [[ -n "$ADDRESS" ]]; then
    say "network: delegating to gen-networks/gen-network.sh"
    out="$("$GEN_NETWORK" -s "$ISO" -i "$ADDRESS" -g "$GATEWAY")" \
        || { echo "$out" >&2; die "network generation failed"; }
    if ! net_path="$(contract_path "$out")"; then
        echo "$out" >&2
        die "gen-network.sh did not honor the OK: contract"
    fi
    [[ -f "$net_path" ]] || die "gen-network.sh reported a missing file: $net_path"
    NETCFG="$workdir/network-config"
    cp "$net_path" "$NETCFG" || die "cannot take the rendered network-config: $net_path"
    say "network-config taken from: $net_path (temp; never stored in the project tree)"
fi

# 2) content layer: the family generator renders user-data
USER_DATA="$workdir/user-data"
GEN_ARGS=( -n "$NAME" -H "$PASSWORD_HASH" -o "$USER_DATA" )
if [[ -n "$NETCFG" ]]; then GEN_ARGS+=( -w "$NETCFG" ); fi

if ! "$GEN_ANSWER" "${GEN_ARGS[@]}"; then
    die "the $FAMILY answer generator failed: $GEN_ANSWER"
fi
[[ -s "$USER_DATA" ]] || die "the generator produced an empty user-data: $GEN_ANSWER"
say "user-data rendered by: gen-$FAMILY-answer.sh"

# 3) meta-data (family-neutral)
META_DATA="$workdir/meta-data"
printf 'instance-id: %s\n' "$NAME"    > "$META_DATA"
printf 'local-hostname: %s\n' "$NAME" >> "$META_DATA"

# 4) pack cidata: user-data, meta-data, network-config (when present)
mkdir -p "$OUT_DIR" || die "cannot create the seed directory: $OUT_DIR"
SEED="$OUT_DIR/$NAME-seed.iso"

CIDATA_FILES=( "$USER_DATA" "$META_DATA" )
if [[ -n "$NETCFG" ]]; then CIDATA_FILES+=( "$NETCFG" ); fi

build_seed_iso "$SEED" "${CIDATA_FILES[@]}" || die "failed to build seed ISO: $SEED"
say "cidata contents: ${CIDATA_FILES[*]}"
say "seed built: $SEED"
echo "OK: $SEED"

