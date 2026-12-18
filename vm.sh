#!/usr/bin/env bash
#
# vm.sh - kvm-airport runway
#
# Create a KVM virtual machine, run (auto|manual) OS installation,
# and hand the machine over to the installed system.
#
# Design notes:
#   - vm.sh knows nothing about OS families. It accepts any installer ISO
#     and either a seed ISO or an injected file plus relative kernel/initrd paths.
#   - Success contract (auto mode): the answer file ends the installation
#     with a poweroff, so "shut off" in virsh means "installation finished".
#     After that the CD-ROMs are detached and the system boots from disk.
#
set -euo pipefail

SCRIPT_NAME="vm.sh"
VERSION="0.1.0"
URI="${KVM_AIRPORT_URI:-qemu:///system}"

# Values: CLI flags > --config > defaults
MODE=""
NAME=""
ISO=""
SEED=""
INJECT="" KERNEL="" INITRD="" EXTRA=""
VCPUS=2
MEMORY=2048
DISK_SIZE=20
DISK_DIR="${KVM_AIRPORT_IMAGES:-/var/lib/libvirt/images/kvm-airport}"
NETWORK="network=default,model=virtio"
TIMEOUT=3600
UEFI=0
TPM=0
NO_START=0
KEEP_CDROMS=0
OVERWRITE=0
CONFIG=""

log()  { printf '[runway] %s\n' "$*"; }
warn() { printf '[runway] WARNING: %s\n' "$*" >&2; }
die()  { printf '[runway] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
cat <<EOF
$SCRIPT_NAME $VERSION - kvm-airport runway

Usage:
  sudo $SCRIPT_NAME --auto        -n NAME -s INSTALLER.iso (-e SEED.iso | --initrd-inject FILE --kernel PATH --initrd PATH [--extra-args ARGS]) [options]
  sudo $SCRIPT_NAME --manual      -n NAME -s INSTALLER.iso [options]
  sudo $SCRIPT_NAME detach-cdroms -n NAME

Modes:
  --auto            Unattended installation: attach the installer ISO and the
                    answer (seed ISO or initrd injection), wait for the installer to power off (the success
                    contract), detach the CD-ROMs and boot the installed
                    system from disk.
  --manual          Interactive installation: attach the installer ISO only
                    and hand the console over to the user. After installation
                    run '$SCRIPT_NAME detach-cdroms -n NAME' so the next boot
                    cannot fall back into the installer.
  detach-cdroms     Maintenance action: detach all CD-ROMs of an existing VM.

Options:
  -n NAME           libvirt domain name (required)
  -s PATH           installer ISO (required)
  -e PATH           seed ISO (alternative to --initrd-inject)
  --vcpus N         number of vCPUs (default: $VCPUS)
  --memory MB       memory in MiB (default: $MEMORY)
  --disk-size GB    disk size in GiB (default: $DISK_SIZE)
  --network SPEC    libvirt network spec (default: network=default,model=virtio)
  --dir PATH        directory for disk images (default: $DISK_DIR)
  --config FILE     JSON file with VM parameters (requires jq);
                    explicit flags take precedence over the file
  --uefi            use UEFI firmware
  --tpm             attach an emulated vTPM 2.0 device (required by Windows 11,
                    pair with --uefi)
  --timeout SEC     --auto: seconds to wait for installation (default: $TIMEOUT)
  --no-start        --auto: do not boot the system after detaching the media
  --keep-cdroms     --auto: debugging aid - do not detach CD-ROMs after the
                    install finishes. Do not use in normal operation: the next
                    boot can fall back into the installer.
  --overwrite       replace an existing disk image file
  -h, --help        show this help

Environment:
  KVM_AIRPORT_URI       libvirt URI (default: qemu:///system)
  KVM_AIRPORT_IMAGES    default directory for disk images

Examples:
  sudo $SCRIPT_NAME --auto -n vm-01 \\
      -s ubuntu-24.04-live-server-amd64.iso \\
      -e seeds/vm-01-seed.iso \\
      --vcpus 2 --memory 4096 --disk-size 25

  sudo $SCRIPT_NAME --manual -n vm-02 -s windows-11.iso --uefi --tpm
EOF
}

need_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "this action requires root; run with sudo"
}

need_tools() {
  local t
  for t in virsh virt-install; do
    command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
  done
}

abs_path() {
  # echo the absolute path of $1 if it exists
  [[ -f $1 ]] && readlink -f -- "$1" 2>/dev/null || return 1
}

# ---------------------------------------------------------------
# Config file support (JSON, parsed with jq).
# Called before the CLI flag loop, so explicit flags override it.
# ---------------------------------------------------------------
load_config() {
  command -v jq >/dev/null 2>&1 || die "--config requires jq to be installed"
  [[ -r "$CONFIG" ]] || die "config file not found or not readable: $CONFIG"

  local v key

  for key in name iso seed network disk_dir; do
    v=$(jq -r ".$key // empty" "$CONFIG")
    case "$key" in
      name)     [[ -n "$v" ]] && NAME="$v" ;;
      iso)      [[ -n "$v" ]] && ISO="$v" ;;
      seed)     [[ -n "$v" ]] && SEED="$v" ;;
      network)  [[ -n "$v" ]] && NETWORK="$v" ;;
      disk_dir) [[ -n "$v" ]] && DISK_DIR="$v" ;;
    esac
  done

  for key in vcpus memory disk_size timeout; do
    v=$(jq -r ".$key // empty" "$CONFIG")
    case "$key" in
      vcpus)     [[ -n "$v" ]] && VCPUS="$v" ;;
      memory)    [[ -n "$v" ]] && MEMORY="$v" ;;
      disk_size) [[ -n "$v" ]] && DISK_SIZE="$v" ;;
      timeout)   [[ -n "$v" ]] && TIMEOUT="$v" ;;
    esac
  done

  for key in uefi tpm no_start keep_cdroms overwrite; do
    v=$(jq -r ".$key // false" "$CONFIG")
    [[ "$v" == "true" ]] || continue
    case "$key" in
      uefi)        UEFI=1 ;;
      tpm)         TPM=1 ;;
      no_start)    NO_START=1 ;;
      keep_cdroms) KEEP_CDROMS=1 ;;
      overwrite)   OVERWRITE=1 ;;
    esac
  done

  log "loaded config: $CONFIG"
}

parse_args() {
  if [[ $# -gt 0 && "$1" == "detach-cdroms" ]]; then
    MODE="detach-cdroms"
    shift
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --auto)        MODE="auto" ;;
      --manual)      MODE="manual" ;;
      -n)            NAME="${2:?}"; shift ;;
      -s)            ISO="${2:?}";  shift ;;
      -e)            SEED="${2:?}"; shift ;;
      --initrd-inject) INJECT="${2:?}"; shift ;;
      --kernel)        KERNEL="${2:?}"; shift ;;
      --initrd)        INITRD="${2:?}"; shift ;;
      --extra-args)    EXTRA="${2:?}"; shift ;;
      --vcpus)       VCPUS="${2:?}"; shift ;;
      --memory)      MEMORY="${2:?}"; shift ;;
      --disk-size)   DISK_SIZE="${2:?}"; shift ;;
      --network)     NETWORK="${2:?}"; shift ;;
      --dir)         DISK_DIR="${2:?}"; shift ;;
      --config)      CONFIG="${2:?}"; shift ;;
      --uefi)        UEFI=1 ;;
      --tpm)         TPM=1 ;;
      --timeout)     TIMEOUT="${2:?}"; shift ;;
      --no-start)    NO_START=1 ;;
      --keep-cdroms) KEEP_CDROMS=1 ;;
      --overwrite)   OVERWRITE=1 ;;
      -h|--help)     usage; exit 0 ;;
      --)            shift; break ;;
      *)             usage; die "unknown option: $1" ;;
    esac
    shift
  done
}

# ---------------------------------------------------------------
# detach-cdroms: maintenance action on an existing VM
# ---------------------------------------------------------------
action_detach() {
  [[ -n "$NAME" ]] || die "detach-cdroms requires -n NAME"
  need_root
  need_tools

  virsh --connect "$URI" dominfo "$NAME" >/dev/null 2>&1 \
    || die "domain not found: $NAME (URI: $URI)"

  local targets
  targets=$(virsh --connect "$URI" domblklist "$NAME" --details \
            | awk '$2=="cdrom" {print $3}')

  if [[ -z "$targets" ]]; then
    log "no CD-ROMs attached to '$NAME' - nothing to do"
    return 0
  fi

  local t
  for t in $targets; do
    if virsh --connect "$URI" detach-disk "$NAME" --config "$t" >/dev/null; then
      log "detached cdrom: $t"
    else
      die "failed to detach cdrom: $t"
    fi
  done
  log "done. The VM will boot from disk on the next start."
}

# ---------------------------------------------------------------
# auto: unattended installation
# ---------------------------------------------------------------
wait_for_landing() {
  local deadline=$(( SECONDS + TIMEOUT ))
  local prev="" state

  while (( SECONDS < deadline )); do
    state=$(LC_ALL=C virsh --connect "$URI" domstate "$NAME" 2>/dev/null || echo "unknown")
    if [[ "$state" != "$prev" ]]; then
      log "state: $state"
      prev="$state"
    fi
    if [[ "$state" == "shut off" ]]; then
      return 0
    fi
    sleep 10
  done
  return 1
}

detach_cdroms_of_running_vm() {
  local targets t
  targets=$(virsh --connect "$URI" domblklist "$NAME" --details \
            | awk '$2=="cdrom" {print $3}')
  for t in $targets; do
    if virsh --connect "$URI" detach-disk "$NAME" --config "$t" >/dev/null; then
      log "detached cdrom: $t"
    else
      die "failed to detach cdrom: $t (remove it manually: virsh detach-disk $NAME --config $t)"
    fi
  done
}

action_auto() {
  [[ -n "$NAME" ]] || die "--auto requires -n NAME"
  [[ -n "$ISO"  ]] || die "--auto requires -s INSTALLER.iso"
  local iso answer
  local -a media
  iso=$(abs_path "$ISO") || die "installer ISO not found: $ISO"
  [[ $iso != *,* ]] || die 'commas are unsupported in ISO paths'
  if [[ -n $INJECT ]]; then
    [[ -z $SEED ]] || die 'choose either -e or --initrd-inject'
    for item in "$KERNEL" "$INITRD"; do
      [[ $item =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*$ && $item != *..* ]] || die 'expected relative --kernel and --initrd paths'
    done
    answer=$(abs_path "$INJECT") || die "missing injection: $INJECT"
    media=(--location "$iso,kernel=$KERNEL,initrd=$INITRD" --initrd-inject "$answer")
    if [[ -n $EXTRA ]]; then media+=(--extra-args "$EXTRA"); fi
  else
    [[ -n $SEED ]] || die '--auto requires -e SEED.iso or --initrd-inject'
    [[ -z $KERNEL$INITRD$EXTRA ]] || die 'direct boot options require --initrd-inject'
    answer=$(abs_path "$SEED") || die "seed ISO not found: $SEED"
    [[ $answer != *,* ]] || die 'commas are unsupported in seed paths'
    media=(--cdrom "$iso" --disk "path=$answer,device=cdrom")
  fi
  need_root
  need_tools

  mkdir -p "$DISK_DIR"
  local disk="$DISK_DIR/$NAME.qcow2"

  if virsh --connect "$URI" dominfo "$NAME" >/dev/null 2>&1; then
    die "domain already exists: $NAME (destroy/undefine it or pick another name)"
  fi
  if [[ -e "$disk" && $OVERWRITE -eq 0 ]]; then
    die "disk image already exists: $disk (remove it or pass --overwrite)"
  fi
  [[ $OVERWRITE -eq 1 ]] && rm -f "$disk"

  log "creating VM: name=$NAME vcpus=$VCPUS memory=${MEMORY}MiB disk=${DISK_SIZE}GiB"
  log "installer: $iso"
  log "answer:    $answer"

  local -a cmd=(virt-install
    --connect "$URI"
    --name "$NAME"
    --vcpus "$VCPUS"
    --memory "$MEMORY"
    --disk "path=$disk,format=qcow2,bus=virtio,size=$DISK_SIZE"
    "${media[@]}"
    --noreboot
    --network "$NETWORK"
    --graphics spice
    --console "pty,target_type=serial"
    --osinfo "detect=on,require=off"
    --noautoconsole
  )

  [[ $UEFI -eq 1 ]] && cmd+=(--boot uefi)
  [[ $TPM  -eq 1 ]] && cmd+=(--tpm "backend.type=emulator,backend.version=2.0,model=tpm-crb")

  log "starting installation..."
  "${cmd[@]}"

  log "waiting for landing (installer poweroff, timeout ${TIMEOUT}s)..."
  if wait_for_landing; then
    log "landing confirmed: installer powered off"
  else
    die "installation did not finish within ${TIMEOUT}s.
Check the console to see what happened:
  virt-viewer --connect $URI $NAME
  virsh --connect $URI console $NAME
(If the seed was not picked up, debug with: $SCRIPT_NAME --auto ... --keep-cdroms)"
  fi

  if [[ $KEEP_CDROMS -eq 1 ]]; then
    warn "--keep-cdroms: CD-ROMs left attached (debugging). Do not start this VM."
  else
    detach_cdroms_of_running_vm
  fi

  if [[ $KEEP_CDROMS -eq 1 ]]; then return 0; fi
  if [[ $NO_START -eq 1 ]]; then
    log "done. Start the VM manually: virsh --connect $URI start $NAME"
  else
    log "booting the installed system..."
    virsh --connect "$URI" start "$NAME" >/dev/null \
      || die "failed to start '$NAME' after installation"
    log "VM is up. Connect with: virt-viewer --connect $URI $NAME"
  fi
}

# ---------------------------------------------------------------
# manual: interactive installation
# ---------------------------------------------------------------
action_manual() {
  [[ -n "$NAME" ]] || die "--manual requires -n NAME"
  [[ -n "$ISO"  ]] || die "--manual requires -s INSTALLER.iso"

  need_root
  need_tools

  local iso
  iso=$(abs_path "$ISO") || die "installer ISO not found: $ISO"

  mkdir -p "$DISK_DIR"
  local disk="$DISK_DIR/$NAME.qcow2"

  if virsh --connect "$URI" dominfo "$NAME" >/dev/null 2>&1; then
    die "domain already exists: $NAME (destroy/undefine it or pick another name)"
  fi
  if [[ -e "$disk" && $OVERWRITE -eq 0 ]]; then
    die "disk image already exists: $disk (remove it or pass --overwrite)"
  fi
  [[ $OVERWRITE -eq 1 ]] && rm -f "$disk"

  log "creating VM (manual install): name=$NAME vcpus=$VCPUS memory=${MEMORY}MiB disk=${DISK_SIZE}GiB"
  log "installer: $iso"
  log "boot order: cdrom (1) -> disk (2)"

  local -a cmd=(virt-install
    --connect "$URI"
    --name "$NAME"
    --vcpus "$VCPUS"
    --memory "$MEMORY"
    --disk "path=$disk,format=qcow2,size=$DISK_SIZE,boot.order=2"
    --disk "path=$iso,device=cdrom,boot.order=1"
    --network "$NETWORK"
    --graphics spice
    --console "pty,target_type=serial"
    --osinfo "detect=on,require=off"
  )

  [[ $UEFI -eq 1 ]] && cmd+=(--boot uefi)
  [[ $TPM  -eq 1 ]] && cmd+=(--tpm "backend.type=emulator,backend.version=2.0,model=tpm-crb")

  log "starting VM - the console is yours now (Ctrl+] to detach)"
  "${cmd[@]}"

  log "reminder: after the installation finishes, run:"
  log "  sudo $SCRIPT_NAME detach-cdroms -n $NAME"
  log "so the next boot cannot fall back into the installer."
}

main() {
  # pre-scan for --config so it is applied before the rest of the flags
  local args=("$@") i
  for ((i=0; i<${#args[@]}; i++)); do
    if [[ "${args[$i]}" == "--config" ]]; then
      CONFIG="${args[$((i+1))]:-}"
      [[ -n "$CONFIG" ]] || die "--config requires a file path"
      load_config
      break
    fi
  done

  parse_args "$@"
  [[ -n "$MODE" ]] || { usage; die "select a mode: --auto, --manual or detach-cdroms"; }

  case "$MODE" in
    auto)          action_auto ;;
    manual)        action_manual ;;
    detach-cdroms) action_detach ;;
    *)             usage; die "unknown mode: $MODE" ;;
  esac
}

main "$@"
