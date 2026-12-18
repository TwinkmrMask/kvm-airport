#!/usr/bin/env bash
#
# answers/gen-autoinstall.sh — Ubuntu (subiquity) user-data
# generator of kvm-airport.
#
# Contract (called by answer.sh):
#   gen-autoinstall.sh -n NAME -H HASH [-w NETCFG_PATH] -o OUT
#     -n NAME          VM/hostname
#     -H HASH          SHA-512 crypt hash ($6$...), ready to embed
#     -w NETCFG_PATH   path of the network-config file shipped in the
#                      same cidata (informational here: subiquity reads
#                      network-config from the seed as a SEPARATE file,
#                      so the network block is NOT embedded in
#                      user-data — one config, one place)
#     -o OUT           where to write the user-data file
#   rc 0 on success; diagnostics on stderr.
#
# printf-only rendering: the SHA-512 hash contains '$' and must never
# pass through an expanding heredoc.

set -euo pipefail
umask 077

die(){ echo "ERROR: $*" >&2; exit 1; }

usage(){
    cat <<EOF
gen-autoinstall.sh — Ubuntu (subiquity) user-data generator

Usage:
  gen-autoinstall.sh -n NAME -H HASH [-w NETCFG_PATH] -o OUT
EOF
    exit 0
}

need_arg(){ [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

NAME="" HASH="" NETCFG="" OUT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -n) need_arg "$@"; NAME="$2"; shift 2 ;;
        -H) need_arg "$@"; HASH="$2"; shift 2 ;;
        -w) need_arg "$@"; NETCFG="$2"; shift 2 ;;
        -o) need_arg "$@"; OUT="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

[[ -n "$NAME" ]] || die "-n NAME is required"
[[ -n "$HASH" ]] || die "-H HASH is required"
[[ -n "$OUT" ]]  || die "-o OUT is required"
if [[ -n "$NETCFG" && ! -f "$NETCFG" ]]; then
    die "network-config passed via -w does not exist: $NETCFG"
fi

mkdir -p "$(dirname "$OUT")" || die "cannot create the output dir: $(dirname "$OUT")"

{
    printf '#cloud-config\n'
    printf 'autoinstall:\n'
    printf '  version: 1\n'
    printf '  shutdown: poweroff\n'
    printf '  locale: en_US.UTF-8\n'
    printf '  keyboard:\n'
    printf '    layout: us\n'
    printf '  identity:\n'
    printf '    hostname: %s\n' "$NAME"
    printf '    username: ubuntu\n'
    printf '    password: "%s"\n' "$HASH"
    printf '  ssh:\n'
    printf '    install-server: true\n'
    printf '    allow-pw: true\n'
    if [[ -n "$NETCFG" ]]; then
        printf '  # network: shipped as the separate cidata file "network-config"\n'
        printf '  # (rendered by network for the ISO-detected stack)\n'
    fi
    printf '  storage:\n'
    printf '    layout:\n'
    printf '      name: lvm\n'
    printf '  # Universal form for ALL subiquity versions — 20.04 GA requires\n'
    printf '  # the explicit --target. Add your commands below, always as:\n'
    printf '  #   curtin in-target --target=/target -- <command...>\n'
    printf '  late-commands:\n'
    printf '    - curtin in-target --target=/target -- true\n'
} > "$OUT"
