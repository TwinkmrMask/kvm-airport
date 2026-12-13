#!/usr/bin/env bash
#
# dispatcher.sh — orchestrator of kvm-airport.
#
# Pipeline:
#   step 0/5  autoinstall.sh  GATE: is NATIVE autoinstallation supported
#                            by the ISO at all, and is the distro family
#                            supported by THIS project?
#                            - Capability (fact about the ISO): subiquity/
#                              anaconda/debian-installer — detected by the
#                              sensor, reported as a family name.
#                            - Policy (project decision): the family must
#                              have a matching generator in
#                              baggage/native/gen-answers/ (gen-<family>-
#                              answer.sh). Adding a generator file is all
#                              it takes to extend the supported set.
#                            Aborts here if either fails.
#   step 1/5  answer.sh      build the cloud-init seed ISO (cidata)
#   step 2/5  iso-patch.sh   remaster the installer ISO with the native
#                            autoinstall cmdline (cached per source ISO)
#   step 3/5  vm.sh          create and start the VM, wait for landing
#                            (installer poweroff)
#   step 4/5  cleanup        eject the cdroms so the VM boots from disk on
#                            the next start; remove the seed unless
#                            --keep-seed; dump the domain XML on request
#
# Layout:
#   dispatcher.sh   (project root — orchestration and POLICY: the only
#                    place where the pipeline is allowed to abort by rule)
#   vm.sh           (project root — builds/starts the VM from a given
#                    config; knows nothing about seeds or ISO patching)
#   baggage/        (capability layer: autoinstall.sh gate-sensor,
#                    native/ artifact builders: answer.sh, iso-patch.sh,
#                    gen-answers/, gen-networks/, templates/)
#
# Helper contracts: each helper prints exactly one "OK: <...>" line on
# stdout (diagnostics go to stderr). autoinstall.sh prints the FAMILY
# on stdout instead. Contract checks happen in the MAIN shell: die()
# inside a $(...) substitution cannot abort the dispatcher, so checks
# are done outside the substitution. On any helper failure the
# dispatcher aborts WITHOUT cleanup — artifacts stay behind for
# debugging.
#
# Usage:
#   sudo ./dispatcher.sh --auto -n NAME -s INSTALLER.iso \
#       (-P PW | -p HASH) [-i IP/PREFIX -g GW] [-o DIR] \
#       [--vcpus N] [--memory MiB] [--disk-size GiB] \
#       [--save-xml] [--keep-seed] [--keep-cdroms]

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BAGGAGE="$ROOT/baggage"
BAGGAGE_NATIVE="$BAGGAGE/native"
GEN_ANSWERS="$BAGGAGE_NATIVE/gen-answers"
GEN_NETWORKS="$BAGGAGE_NATIVE/gen-networks"
VM_SCRIPT="$ROOT/vm.sh"

die(){ echo "ERROR: $*" >&2; exit 1; }
say(){ echo "$*" >&2; }

usage(){
    cat <<EOF
dispatcher.sh — gate, seed, patched ISO, VM, cleanup

Usage:
  sudo ./dispatcher.sh --auto -n NAME -s INSTALLER.iso \\
      (-P PW | -p HASH) [-i IP/PREFIX -g GW] [-o DIR] \\
      [--vcpus N] [--memory MiB] [--disk-size GiB] \\
      [--save-xml] [--keep-seed] [--keep-cdroms]

  -s PATH        Ubuntu live-server ISO (original; never modified)
  -n NAME        VM name
  -P PW          plaintext password (hashed by answer.sh)
  -p HASH        pre-computed SHA-512 crypt hash (\$6\$...)
  -i IP/PREFIX   static address, e.g. 192.168.122.10/24 (needs -g)
  -g GW          gateway, also used as DNS (needs -i)
  -o DIR         seeds directory (default: ./seeds)

  --vcpus N      VM vCPUs (default: 2)
  --memory MiB   VM memory (default: 4096)
  --disk-size G  VM disk size (default: 25)

  --save-xml     dump the final domain XML to <seeds>/<name>.xml
  --keep-seed    keep the seed ISO after landing
  --keep-cdroms  do not eject the cdroms after landing
  -h|--help      this help

stdout contract: "OK: <path-or-vm-name>"
EOF
    exit 0
}

need_arg(){ [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# contract_path RAW_OUTPUT -> echoes the path; rc 1 if not honored.
# NOTE: never call die() inside a $(...) substitution — that exits only
# the subshell. The caller checks the return code in the main shell.
contract_path() {
    if [[ "$1" == *"OK: "* ]]; then
        echo "${1##*OK: }"
        return 0
    fi
    return 1
}

# family_generator FAMILY -> generator basename; rc 1 for unknown family.
# This mapping is the POLICY table: a family is supported by the project
# iff its generator exists (and is executable) in gen-answers/.
family_generator() {
    case "$1" in
        ubuntu)      echo "gen-ubuntu-answer.sh" ;;
        debian)      echo "gen-debian-answer.sh" ;;
        rhel-family) echo "gen-rhel-answer.sh" ;;
        *)           return 1 ;;
    esac
}

# eject_all_cdroms NAME SEED_PATH INSTALLER_ISO BOOT_ISO
# Ejects every cdrom whose source file matches one of the given paths.
# Parsed from the live domain XML — no assumptions about device names.
eject_all_cdroms() {
    local name="$1" xml dev src
    xml="$(virsh dumpxml "$name" 2>/dev/null)" || { say "WARNING: cannot dump the domain XML of $name"; return 0; }

    while IFS=$'\t' read -r dev src; do
        if [[ -n "$src" && "$src" == *"$SEED"* ]] \
           || [[ -n "$src" && -n "$INSTALLER" && "$src" == *"$INSTALLER"* ]] \
           || [[ -n "$src" && -n "$BOOT_ISO" && "$src" == *"$BOOT_ISO"* ]]; then
            if virsh change-media "$name" --dev "$dev" --eject >/dev/null 2>&1; then
                say "ejected cdrom $dev (was: $src)"
            else
                say "WARNING: could not eject cdrom $dev (was: $src)"
            fi
        fi
    done < <(echo "$xml" | awk '
        /<disk type=.*device=.cdrom./ { incd=1; src=""; dev="" }
        incd && /<source file=/ {
            s=$0; sub(/.*file=./,"",s); sub(/..*$/,"",s); src=s
        }
        incd && /<target dev=/ {
            s=$0; sub(/.*dev=./,"",s); sub(/..*$/,"",s); dev=s
        }
        incd && /<\/disk>/ { if (dev != "") print dev "\t" src; incd=0 }
    ')
}

# --- CLI -----------------------------------------------------------------------------------

NAME="" INSTALLER="" PASSWORD="" PASSWORD_HASH="" ADDRESS="" GATEWAY=""
SEEDS_DIR="$ROOT/seeds" VCPUS="2" MEMORY="4096" DISK_SIZE="25"
SAVE_XML="no" KEEP_SEED="no" KEEP_CDROMS="no" AUTO="no"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto) AUTO="yes"; shift ;;
        -n) need_arg "$@"; NAME="$2"; shift 2 ;;
        -s) need_arg "$@"; INSTALLER="$2"; shift 2 ;;
        -P) need_arg "$@"; PASSWORD="$2"; shift 2 ;;
        -p) need_arg "$@"; PASSWORD_HASH="$2"; shift 2 ;;
        -i) need_arg "$@"; ADDRESS="$2"; shift 2 ;;
        -g) need_arg "$@"; GATEWAY="$2"; shift 2 ;;
        -o) need_arg "$@"; SEEDS_DIR="$2"; shift 2 ;;
        --vcpus) need_arg "$@"; VCPUS="$2"; shift 2 ;;
        --memory) need_arg "$@"; MEMORY="$2"; shift 2 ;;
        --disk-size) need_arg "$@"; DISK_SIZE="$2"; shift 2 ;;
        --save-xml) SAVE_XML="yes"; shift ;;
        --keep-seed) KEEP_SEED="yes"; shift ;;
        --keep-cdroms) KEEP_CDROMS="yes"; shift ;;
        -h|--help) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done

[[ -n "$INSTALLER" ]] || die "-s PATH (installer ISO) is required"
[[ -f "$INSTALLER" ]] || die "installer ISO not found: $INSTALLER"
[[ -n "$NAME" ]]      || die "-n NAME is required"

if [[ -n "$PASSWORD" && -n "$PASSWORD_HASH" ]]; then die "pass EITHER -P OR -p, not both"; fi
if [[ -z "$PASSWORD" && -z "$PASSWORD_HASH" ]]; then die "credentials required: -P PW or -p HASH"; fi

if [[ -n "$ADDRESS" && -z "$GATEWAY" ]]; then die "-i requires -g"; fi
if [[ -z "$ADDRESS" && -n "$GATEWAY" ]]; then die "-g requires -i"; fi

[[ $EUID -eq 0 ]] || die "run as root or with sudo (helpers use loop mounts and libvirt)"

CRED_ARGS=()
if [[ -n "$PASSWORD" ]]; then CRED_ARGS=(-P "$PASSWORD"); else CRED_ARGS=(-p "$PASSWORD_HASH"); fi
NET_ARGS=()
if [[ -n "$ADDRESS" ]]; then NET_ARGS=(-i "$ADDRESS" -g "$GATEWAY"); fi

SEED=""
BOOT_ISO=""

abort_without_cleanup() {
    say "pipeline failed — no cleanup performed (artifacts kept for debugging)"
    exit 1
}

# --- step 0/5: the gate --------------------------------------------------------------------

say "step 0/5: gate — native autoinstallation capability and project support"
if ! out="$(sudo "$BAGGAGE/autoinstall.sh" -s "$INSTALLER")"; then
    echo "$out" >&2
    say "gate: the installer ISO does not support native autoinstallation — aborting"
    abort_without_cleanup
fi
family="$(echo "$out" | tail -n1)"
case "$family" in
    ubuntu|debian|rhel-family) ;;
    *) die "gate: autoinstall.sh reported an unexpected family: \"$family\"" ;;
esac
say "gate: detected family: $family"

gen="$(family_generator "$family")" \
    || die "gate: unknown distro family \"$family\""
if [[ ! -x "$GEN_ANSWERS/$gen" ]]; then
    die "gate: the project does not support \"$family\" yet — no generator: $GEN_ANSWERS/$gen"
fi
say "gate: project support confirmed: $family via $gen"

# --- step 1/5: seed ------------------------------------------------------------------------

say "step 1/5: building the seed ISO via answer.sh"
out="$(sudo "$BAGGAGE_NATIVE/answer.sh" \
        -s "$INSTALLER" -n "$NAME" -f "$family" \
        "${CRED_ARGS[@]}" "${NET_ARGS[@]+"${NET_ARGS[@]}"}" \
        -o "$SEEDS_DIR")" || { echo "$out" >&2; abort_without_cleanup; }
if ! SEED="$(contract_path "$out")"; then
    echo "$out" >&2
    die "answer.sh did not honor the OK: contract"
fi
say "step 1/5: seed ready: $SEED"

# --- step 2/5: remastered boot ISO -----------------------------------------------------------

say "step 2/5: preparing the boot ISO with the native autoinstall cmdline"
[[ -x "$BAGGAGE_NATIVE/iso-patch.sh" ]] || die "missing helper: $BAGGAGE_NATIVE/iso-patch.sh"
iso_base="$(basename "$INSTALLER")"
iso_key="${iso_base%.*}"
BOOT_CACHE="$SEEDS_DIR/.boot/$iso_key-boot.iso"
mkdir -p "$SEEDS_DIR/.boot" || abort_without_cleanup

out="$(sudo "$BAGGAGE_NATIVE/iso-patch.sh" -i "$INSTALLER" -o "$BOOT_CACHE")" \
    || { echo "$out" >&2; abort_without_cleanup; }
if ! BOOT_ISO="$(contract_path "$out")"; then
    echo "$out" >&2
    die "iso-patch.sh did not honor the OK: contract"
fi
say "step 2/5: boot ISO ready: $BOOT_ISO"

# --- step 3/5: the VM -----------------------------------------------------------------------

say "step 3/5: starting the VM via vm.sh"
[[ -x "$VM_SCRIPT" ]] || die "missing: $VM_SCRIPT"

VM_ARGS=( --auto
          -n "$NAME"
          -s "$BOOT_ISO"
          -e "$SEED"
          --vcpus "$VCPUS" --memory "$MEMORY" --disk-size "$DISK_SIZE" )
if [[ "$KEEP_CDROMS" == "yes" ]]; then VM_ARGS+=( --keep-cdroms ); fi

out="$(sudo "$VM_SCRIPT" "${VM_ARGS[@]}")" \
    || { echo "$out" >&2; abort_without_cleanup; }
say "step 3/5: VM landed (installer powered off, system booted from disk)"

# --- step 4/5: cleanup ----------------------------------------------------------------------

say "step 4/5: cleanup"

if [[ "$KEEP_CDROMS" != "yes" ]]; then
    eject_all_cdroms "$NAME" "$SEED" "$INSTALLER" "$BOOT_ISO"
else
    say "cleanup: cdroms kept (--keep-cdroms)"
fi

if [[ "$KEEP_SEED" != "yes" ]]; then
    rm -f "$SEED" && say "cleanup: seed removed: $SEED"
else
    say "cleanup: seed kept: $SEED"
fi

# the remastered ISO stays in the cache — it is per source ISO, not per VM

XML_PATH=""
if [[ "$SAVE_XML" == "yes" ]]; then
    XML_PATH="$SEEDS_DIR/$NAME.xml"
    virsh dumpxml "$NAME" > "$XML_PATH" 2>/dev/null \
        || die "cannot dump the domain XML of $NAME"
    say "cleanup: domain XML saved: $XML_PATH"
fi

if [[ -n "$XML_PATH" ]]; then
    echo "OK: $XML_PATH"
else
    echo "OK: $NAME"
fi

