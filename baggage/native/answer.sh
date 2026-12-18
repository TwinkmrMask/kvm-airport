#!/usr/bin/env bash
# Tower: choose an answer format, never a distribution. stdout: OK: PATH.
set -euo pipefail
umask 077
NATIVE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
die() { echo "ERROR: $*" >&2; exit 1; }
usage() {
    cat <<'EOF'
Usage: answer.sh -f preseed|autoinstall -n NAME (-p HASH|-P PW)
                 [-i IP/PREFIX -g GATEWAY] [-s ISO] [-o DIR] [--disk /dev/vda]
Preseed: standalone NAME/preseed.cfg, interactive partitioning unless --disk.
Autoinstall: NAME-seed.iso (cidata); -s required for static network detection.
EOF
    exit 0
}
need_arg() { [[ $# -ge 2 && -n $2 ]] || die "missing argument for $1"; }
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
    if command -v openssl >/dev/null; then
        printf '%s\n' "$1" | openssl passwd -6 -stdin
    else
        printf '%s\n' "$1" | mkpasswd -s -m sha-512
    fi
}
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

DISK="" NAME="" ISO="" FORMAT="" PASSWORD="" PASSWORD_HASH="" ADDRESS="" GATEWAY="" OUT_DIR="./seeds"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s) need_arg "$@"; ISO="$2"; shift 2 ;;
        -n) need_arg "$@"; NAME="$2"; shift 2 ;;
        --disk) need_arg "$@"; DISK="$2"; shift 2 ;;
        -f|--automation) need_arg "$@"; FORMAT="$2"; shift 2 ;;
        -P) need_arg "$@"; PASSWORD="$2"; shift 2 ;;
        -p) need_arg "$@"; PASSWORD_HASH="$2"; shift 2 ;;
        -i) need_arg "$@"; ADDRESS="$2"; shift 2 ;;
        -g) need_arg "$@"; GATEWAY="$2"; shift 2 ;;
        -o) need_arg "$@"; OUT_DIR="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done
[[ -n $FORMAT ]] || die '-f FORMAT is required'
case $FORMAT in
    preseed) network=preseed ;;
    autoinstall) network=cloud-init; [[ -z $DISK ]] || die '--disk is preseed only' ;;
    *) die "no generator for automation: $FORMAT" ;;
esac
[[ -n $NAME ]] || die '-n NAME is required'
[[ $NAME =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die 'bad VM name: expected one hostname label'
if [[ -n $ADDRESS ]]; then
    [[ -n $GATEWAY ]] || die '-i requires -g'
    is_addr_prefix "$ADDRESS" || die 'bad -i'
    is_ipv4 "$GATEWAY" || die 'bad -g'
    [[ $network == preseed || -f $ISO ]] || die 'static autoinstall requires -s ISO'
elif [[ -n $GATEWAY ]]; then die '-g requires -i'; fi
if [[ -n $PASSWORD ]]; then
    [[ -z $PASSWORD_HASH ]] || die 'pass -P or -p, not both'
    PASSWORD_HASH=$(hash_password "$PASSWORD") || die 'password hashing failed'
    unset PASSWORD
fi
[[ -n $PASSWORD_HASH ]] || die 'credentials required: -P PW or -p HASH'
[[ $PASSWORD_HASH =~ ^\$6\$(rounds=[0-9]+\$)?[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}$ ]] || die 'expected SHA-512 crypt hash'
[[ $OUT_DIR != *$'\n'* ]] || die 'newline in output path'
mkdir -p -- "$OUT_DIR"
OUT_DIR=$(cd -- "$OUT_DIR" && pwd -P)
work=$(mktemp -d "$OUT_DIR/.answer.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
args=(-n "$NAME" -H "$PASSWORD_HASH")
files=("$work/user-data" "$work/meta-data")
if [[ -n $ADDRESS ]]; then
    net=(-i "$ADDRESS" -g "$GATEWAY" --format "$network" -o "$work/network-config")
    if [[ $network == cloud-init ]]; then net+=(-s "$ISO"); fi
    result=$("$NATIVE_DIR/network/gen-network.sh" "${net[@]}") || die 'network generation failed'
    [[ $result == "OK: $work/network-config" && -s $work/network-config ]] || die 'invalid network result'
    args+=(-w "$work/network-config")
    files+=("$work/network-config")
fi
render() { "$NATIVE_DIR/gen-answers/gen-$FORMAT.sh" "${args[@]}" -o "$1"; }
case $FORMAT in
    preseed)
        if [[ -n $DISK ]]; then args+=(--disk "$DISK"); fi
        render "$work/preseed.cfg"
        [[ ! -L $OUT_DIR/$NAME ]] || die 'unsafe output directory'
        mkdir -p -- "$OUT_DIR/$NAME"
        src=$work/preseed.cfg; out=$OUT_DIR/$NAME/preseed.cfg ;;
    autoinstall)
        render "$work/user-data"
        [[ -s $work/user-data ]] || die 'empty user-data'
        printf 'instance-id: %s\nlocal-hostname: %s\n' "$NAME" "$NAME" > "$work/meta-data"
        src=$work/seed.iso; out=$OUT_DIR/$NAME-seed.iso
        build_seed_iso "$src" "${files[@]}" >&2 || die 'seed packing failed' ;;
esac
[[ -s $src ]] || die 'empty boarding pass'
[[ -z $ISO || ! $ISO -ef $out ]] || die 'refusing to replace installer ISO'
chmod 600 "$src"
# Do not replace baggage that another VM may still have attached.
ln -T -- "$src" "$out" || die "cannot publish $out (already exists?)"
printf 'OK: %s\n' "$out"
