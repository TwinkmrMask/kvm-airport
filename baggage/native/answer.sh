#!/usr/bin/env bash
#
# answer.sh — native/ dispatcher: pick the answer-file generator for the
# detected distro and forward all CLI flags to it.
#
# Assumes the ISO already passed the native-autoinstallation gate:
# autoinstall.sh (root level, one directory above) is called here as a
# gate — if it exits 1, answer.sh exits 1 and no generator is run.
#
# Every gen-<os>-answer.sh in gen-answers/ creates ONLY answer files for
# its installer (autoinstall / kickstart / preseed); packaging them for
# delivery is each generator's own detail.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTOINSTALL="${SCRIPT_DIR}/../autoinstall.sh"
GEN_DIR="${SCRIPT_DIR}/gen-answers"

die() { echo "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<EOF
answer.sh — dispatch to the answer-file generator matching the ISO's distro

Calls autoinstall.sh first (the native-autoinstallation gate, located one
directory above): if it fails, exits 1 without running anything. Otherwise
picks the generator from ${GEN_DIR}/ and forwards all flags untouched:

  family        generator
  ------------  -------------------------------------------------
  ubuntu        gen-answers/gen-ubuntu-answer.sh
  rhel-family   gen-answers/gen-rhel-answer.sh   (not yet implemented)
  debian        gen-answers/gen-debian-answer.sh (not yet implemented)

Usage:
  answer.sh --iso PATH [any flags accepted by the target generator]

  -s, --iso PATH   installer ISO
  -h, --help       show this help

Examples:
  answer.sh -s iso/ubuntu-24.04-live-server-amd64.iso \\
      -n vm-01 -p '\$6\$rounds=...' -i 192.168.122.10/24 -g 192.168.122.1

Exit status:
  0    the generator completed successfully
  1    autoinstall.sh said "not supported", or flags/ISO/generator are bad
EOF
    exit 0
}

need_arg() { [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# --- CLI parsing ----------------------------------------------------------------
ISO=""
HELP_ONLY="no"
FORWARD_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --iso|-s)  need_arg "$@"; ISO="$2"; shift 2 ;;
        -h|--help) HELP_ONLY="yes"; shift ;;
        *)         FORWARD_ARGS+=("$1"); shift ;;
    esac
done

if [[ "$HELP_ONLY" == "yes" ]]; then
    usage
fi

[[ -n "$ISO" ]] || die "--iso is required (path to the installer ISO)"
[[ -f "$ISO" ]] || die "ISO not found: $ISO"
[[ -x "$AUTOINSTALL" ]] || die "checker not found or not executable: $AUTOINSTALL"

# --- gate: native autoinstallation support, BEFORE dispatching --------------------
FAMILY="$("$AUTOINSTALL" -s "$ISO")"

echo "Native autoinstallation: supported (family: $FAMILY)"
echo "Dispatching -> ${GEN_DIR}/"

# --- pick the generator ----------------------------------------------------------
case "$FAMILY" in
    ubuntu)      GEN="${GEN_DIR}/gen-ubuntu-answer.sh" ;;
    rhel-family) GEN="${GEN_DIR}/gen-rhel-answer.sh" ;;
    debian)      GEN="${GEN_DIR}/gen-debian-answer.sh" ;;
    *)           die "autoinstall.sh returned unknown family: '$FAMILY'" ;;
esac

[[ -x "$GEN" ]] || die "generator not found or not executable: $GEN"

# --- forward all flags to the generator --------------------------------------------
exec "$GEN" -s "$ISO" "${FORWARD_ARGS[@]}"

