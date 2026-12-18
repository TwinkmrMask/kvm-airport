#!/usr/bin/env bash
# One flight per invocation. Only validated installer/automation pairs fly.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BAGGAGE="$ROOT/baggage"
BAGGAGE_NATIVE="$BAGGAGE/native"
VM_SCRIPT="$ROOT/vm.sh"

die(){ echo "ERROR: $*" >&2; exit 1; }
say(){ echo "$*" >&2; }

usage(){
    cat <<EOF
dispatcher.sh — gate, answer, boot media, VM, cleanup

Usage:
  sudo ./dispatcher.sh --auto -n NAME -s INSTALLER.iso \\
      (-P PW | -p HASH) [-i IP/PREFIX -g GW] [-o DIR] \\
      [--vcpus N] [--memory MiB] [--disk-size GiB] \\
      [--save-xml] [--keep-seed] [--keep-cdroms]

  -s PATH        installer ISO (original; never modified)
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
  --keep-seed    keep the answer artifact after landing
  --keep-cdroms  keep media and leave the guest off
  -h|--help      this help

stdout contract: "OK: <path-or-vm-name>"
EOF
    exit 0
}

need_arg(){ [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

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

[[ $AUTO == yes ]] || die 'pass --auto to authorize unattended installation'
[[ $NAME =~ ^[A-Za-z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die 'bad VM name'
for number in "$MEMORY" "$VCPUS" "$DISK_SIZE"; do
    [[ $number =~ ^[1-9][0-9]*$ ]] || die 'resources must be positive integers'
done
INSTALLER=$(realpath -- "$INSTALLER")
[[ $INSTALLER != *,* && $INSTALLER != *$'\n'* ]] || die 'invalid ISO path'
plan=$("$BAGGAGE/weather.sh" -s "$INSTALLER") || die 'customs refused the flight'
answer_opts=()
case $plan in
    $'installer=debian-installer\nautomation=preseed')
        format=preseed
        # vm.sh creates exactly one virtio system disk. Never use a host path.
        answer_opts=(--disk /dev/vda)
        expected=$NAME/preseed.cfg ;;
    $'installer=subiquity\nautomation=autoinstall')
        format=autoinstall
        expected=$NAME-seed.iso ;;
    $'installer=anaconda\nautomation=kickstart') die 'Kickstart detected; no generator or delivery yet' ;;
    *) die 'invalid installer/automation pair' ;;
esac
mkdir -p -- "$SEEDS_DIR"
SEEDS_DIR=$(realpath -- "$SEEDS_DIR")
[[ $SEEDS_DIR != *,* && $SEEDS_DIR != *$'\n'* ]] || die 'invalid output path'
PASS=$SEEDS_DIR/$expected
say "tower: preparing $format"
reply=$("$BAGGAGE_NATIVE/answer.sh" -s "$INSTALLER" -n "$NAME" -f "$format" \
    "${CRED_ARGS[@]}" "${NET_ARGS[@]}" "${answer_opts[@]}" -o "$SEEDS_DIR") || die 'answer generation failed'
[[ $reply == "OK: $PASS" && -s $PASS ]] || die 'answer.sh violated OK: contract'
unset PASSWORD CRED_ARGS PASSWORD_HASH
boot=$INSTALLER
if [[ $format == autoinstall ]]; then
    key=$(stat -Lc '%d:%i:%s:%y:%z' -- "$INSTALLER" | sha256sum | cut -c1-24)
    boot=$SEEDS_DIR/.boot/$key-autoinstall.iso
    mkdir -p -- "$SEEDS_DIR/.boot"
    reply=$("$BAGGAGE_NATIVE/maintenance.sh" -i "$INSTALLER" -o "$boot") || die 'boot preparation failed'
    [[ $reply == "OK: $boot" && -s $boot ]] || die 'invalid boot ISO result'
    media=(-e "$PASS")
else
    media=(--initrd-inject "$PASS" --kernel install.amd/vmlinuz --initrd install.amd/initrd.gz
           --extra-args 'auto=true priority=critical ---')
fi
if [[ $KEEP_CDROMS == yes ]]; then media+=(--keep-cdroms --no-start); KEEP_SEED=yes; fi
"$VM_SCRIPT" --auto -n "$NAME" -s "$boot" "${media[@]}" \
    --vcpus "$VCPUS" --memory "$MEMORY" --disk-size "$DISK_SIZE" >&2 \
    || die 'runway failed; no cleanup performed'
if [[ $KEEP_SEED == no ]]; then
    rm -f -- "$PASS"
    if [[ $format == preseed ]]; then rmdir -- "$SEEDS_DIR/$NAME" 2>/dev/null || :; fi
fi
result=$NAME
if [[ $SAVE_XML == yes ]]; then
    result=$SEEDS_DIR/$NAME.xml
    (set -C; virsh --connect "${KVM_AIRPORT_URI:-qemu:///system}" dumpxml "$NAME" > "$result") || die 'cannot save XML'
fi
printf 'OK: %s\n' "$result"
