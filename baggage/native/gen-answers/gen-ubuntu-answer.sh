#!/usr/bin/env bash
#
# gen-ubuntu-answer.sh — build the Ubuntu autoinstall answer files
# (NoCloud seed: user-data, meta-data) as a cidata ISO, from CLI flags
# or from a user-supplied template.
#
# Called by ../../answer.sh (native path) or directly:
#   - password hash is mandatory when rendering from flags (the user
#     configures the VM from console); with --template it is not required;
#   - SSH key is optional;
#   - network is optional (DHCP by default, static if --ip is given);
#   - --packages DIR stages local files into the seed ISO under packages/
#     via graft points (read directly from DIR, no intermediate copy) and,
#     in flag-render mode, injects late-commands that install them;
#   - --template FILE replaces the rendered user-data entirely;
#   - installation ends with poweroff, so the wrapper detects success
#     via "virsh domstate" -> "shut off". Disable with --no-shutdown.
#   - the installer ISO is validated here: must be Ubuntu with subiquity
#     (autoinstall) support, otherwise exit 1.
#
# This script ONLY creates the answer files and their delivery media
# (the cidata ISO); running the VM is the wrapper's job.

set -euo pipefail

# --- defaults ----------------------------------------------------------------
NAME=""
USERNAME="admin"
PASSWORD_HASH=""
SSH_KEY=""
IP=""
GATEWAY=""
DNS=""
IFACE="ens3"
STORAGE_LAYOUT=""      # empty -> autoinstall default (LVM); "direct" -> plain partitions
NO_SHUTDOWN="no"
OUT_DIR="./seeds"
ISO=""
TEMPLATE=""
PACKAGES_DIR=""

die() { echo "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
gen-ubuntu-answer.sh — build Ubuntu autoinstall answer files (cidata seed ISO)

Creates <out>/<name>-seed.iso (volume label "cidata") with user-data and
meta-data, rendered entirely from CLI flags — or taken as-is from a
template with --template. Local files from --packages DIR are placed
into the ISO under packages/ via graft points: read directly from DIR,
no intermediate copy (SEED_DIR holds only user-data and meta-data).

The installer ISO is validated first: must be Ubuntu with subiquity
(autoinstall support), otherwise the script exits with status 1.

The VM is expected to power off after installation: the wrapper detects
success via "virsh domstate" -> "shut off" (see --no-shutdown to disable).

Can be called directly or via answer.sh (which forwards --iso and all
flags untouched).

Usage:
  gen-ubuntu-answer.sh --name NAME --iso PATH [options]

Required:
  -n, --name NAME            VM/hostname name (goes into user-data and meta-data)
  -s, --iso PATH             installer ISO to validate (Ubuntu live-server
                             20.04.3+, 22.04, 24.04; desktop 23.04+)

Options:
  -u, --username NAME        user to create (default: admin)
  -p, --password-hash HASH   crypt password hash, generate with:
                             openssl passwd -6
                             (not required with --template)
  -k, --ssh-key KEY          authorized SSH key (optional; without it no
                             ssh block is rendered and openssh-server
                             is not installed)
  -i, --ip CIDR              static IPv4 with prefix, e.g. 192.168.122.10/24
                             (optional; omitted -> DHCP)
  -g, --gateway ADDR         default gateway (required with --ip)
  -d, --dns LIST             comma-separated DNS servers
                             (default: the gateway)
  -f, --iface NAME           interface name for static config (default: ens3)
  -t, --template FILE        use FILE as user-data as-is: no flags are
                             merged into it (identity, network, storage,
                             shutdown, packages installation are the
                             template author's business).
                             --name is still used for meta-data; the
                             template must be valid YAML
  -P, --packages DIR         stage every file from DIR into the seed ISO
                             under packages/. In flag-render mode this
                             also injects late-commands that copy them
                             from the ISO to /target and install with
                             dpkg -i at the end of installation
                             (apt-get -f install -y as dependency
                             fallback, needs network). File names must
                             not contain spaces. In template mode files
                             are only staged — installing them is the
                             template's job
      --direct               disable default LVM storage (plain partitions)
      --no-shutdown          do not power off after install (debug mode:
                             VM stays in the installer)
  -o, --out DIR              output directory (default: ./seeds)
  -h, --help                 show this help

Examples:
  # minimal: DHCP, console access by password, poweroff on success
  gen-ubuntu-answer.sh -n vm-01 \
      -p '$6$rounds=4096$abc$xyz...' \
      -s /path/to/ubuntu-20.04.6-live-server-amd64.iso

  # static network + SSH key, debug mode (VM stays in installer)
  gen-ubuntu-answer.sh -n vm-02 \
      -p "$(openssl passwd -6)" \
      -s /path/to/ubuntu-24.04-live-server-amd64.iso \
      -i 192.168.122.10/24 -g 192.168.122.1 -d 192.168.122.1,1.1.1.1 \
      -k "$(cat ~/.ssh/id_ed25519.pub)" \
      --no-shutdown

  # custom user-data template + local packages staged into the ISO
  gen-ubuntu-answer.sh -n vm-03 \
      -s /path/to/ubuntu-24.04-live-server-amd64.iso \
      -t /path/to/templates/user-data.yaml \
      -P /path/to/packages

Exit status:
  0    seed ISO built successfully
  1    error: bad flags, missing ISO, non-Ubuntu ISO, or ISO without
       subiquity / with legacy autoinstall format (>= 20.04.3 required)

Note: ISO validation uses loop mounts, so run the script as root (or with
sudo), even if the output directory is writable by your user.
EOF
    exit 0
}

need_arg() { [[ $# -ge 2 ]] || die "flag $1 requires an argument (see --help)"; }

# --- CLI parsing ---------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --name|-n)          need_arg "$@"; NAME="$2"; shift 2 ;;
        --username|-u)      need_arg "$@"; USERNAME="$2"; shift 2 ;;
        --password-hash|-p) need_arg "$@"; PASSWORD_HASH="$2"; shift 2 ;;
        --ssh-key|-k)       need_arg "$@"; SSH_KEY="$2"; shift 2 ;;
        --ip|-i)            need_arg "$@"; IP="$2"; shift 2 ;;
        --gateway|-g)       need_arg "$@"; GATEWAY="$2"; shift 2 ;;
        --dns|-d)           need_arg "$@"; DNS="$2"; shift 2 ;;
        --iface|-f)         need_arg "$@"; IFACE="$2"; shift 2 ;;
        --template|-t)      need_arg "$@"; TEMPLATE="$2"; shift 2 ;;
        --packages|-P)      need_arg "$@"; PACKAGES_DIR="$2"; shift 2 ;;
        --iso|-s)           need_arg "$@"; ISO="$2"; shift 2 ;;
        --direct)           STORAGE_LAYOUT="direct"; shift ;;
        --no-shutdown)      NO_SHUTDOWN="yes"; shift ;;
        --out|-o)           need_arg "$@"; OUT_DIR="$2"; shift 2 ;;
        -h|--help)          usage ;;
        --)                 shift; break ;;
        *)                  die "unknown argument: $1 (see --help)" ;;
    esac
done

# --- validation ------------------------------------------------------------------
[[ -n "$NAME" ]] || die "--name is required"
[[ -n "$ISO" ]] || die "--iso is required (path to the Ubuntu installer ISO)"
[[ -n "$PASSWORD_HASH" || -n "$TEMPLATE" ]] \
    || die "--password-hash is required (generate with: openssl passwd -6), or use --template"

if [[ -n "$PASSWORD_HASH" ]]; then
    case "$PASSWORD_HASH" in
        '$'*) ;;
        *) die "--password-hash must be a crypt hash like \$6\$... (see: openssl passwd -6)" ;;
    esac
    [[ "$PASSWORD_HASH" != *"'"* ]] || die "password hash must not contain a single quote"
fi

if [[ -n "$TEMPLATE" ]]; then
    [[ -f "$TEMPLATE" ]] || die "template not found: $TEMPLATE"
    [[ -n "$PASSWORD_HASH" ]] && echo "NOTE: --password-hash ignored in template mode" >&2
fi

if [[ -n "$PACKAGES_DIR" ]]; then
    [[ -d "$PACKAGES_DIR" ]] || die "packages directory not found: $PACKAGES_DIR"
    # Symlinks inside DIR stay symlinks in the ISO (-rock); if a target is
    # outside DIR, the ISO will contain a broken link. Warn, do not resolve.
    while IFS= read -r -d '' lnk; do
        echo "WARNING: symlink in packages dir: $lnk -> $(readlink "$lnk") (kept as-is in ISO; use -follow-links via editing if you need resolution)" >&2
    done < <(find -L "$PACKAGES_DIR" -type l -print0 2>/dev/null | sort -z | uniq -z0)
fi

if [[ -n "$IP" ]]; then
    [[ -n "$GATEWAY" ]] || die "--ip requires --gateway"
    [[ "$IP" == */* ]] || die "--ip must be CIDR, e.g. 192.168.122.10/24"
    [[ -n "$DNS" ]] || DNS="$GATEWAY"
fi

check_yaml() {
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
        python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$1" \
            || die "not valid YAML: $1"
    fi
}

# ---------------------------------------------------------------------------
# ISO validation: Ubuntu only, with subiquity (autoinstall) support.
# Exits 1 on any failure.
# ---------------------------------------------------------------------------
check_iso() {
    local iso="$1"
    [[ -f "$iso" ]] || die "ISO not found: $iso"
    [[ $EUID -eq 0 ]] || die "checking the ISO requires root (loop mount); run as root or with sudo"

    local mnt sq
    mnt="$(mktemp -d)"
    sq="$(mktemp -d)"
    cleanup() {
        umount "$sq" 2>/dev/null || true
        umount "$mnt" 2>/dev/null || true
        rmdir "$sq" "$mnt" 2>/dev/null || true
    }
    trap cleanup EXIT

    [[ -f "$mnt/.disk/info" ]] || die "no .disk/info — not an Ubuntu-style ISO: $iso"
    local info
    info="$(cat "$mnt/.disk/info")"
    echo "$info" | grep -qE '\bUbuntu' \
        || die "not Ubuntu: \"$info\""

    [[ -f "$mnt/casper/filesystem.squashfs" ]] \
        || die "no casper/filesystem.squashfs — not a live installer ISO: $iso"
    mount -o loop,ro "$mnt/casper/filesystem.squashfs" "$sq" \
        || die "cannot loop-mount casper/filesystem.squashfs"
    if ! ls "$sq"/snap/ 2>/dev/null | grep -qi subiquity \
       && ! ls "$sq"/var/lib/snapd/snaps/ 2>/dev/null | grep -qi subiquity; then
        die "subiquity not found in the ISO — this edition does not support autoinstall: \"$info\""
    fi

    local ver major minor patch
    ver="$(printf '%s\n' "$info" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1)"
    [[ -n "$ver" ]] || die "cannot parse Ubuntu version from: \"$info\""
    IFS='.' read -r major minor patch <<<"$ver"
    patch="${patch:-0}"
    minor=$((10#$minor)); patch=$((10#$patch))
    if (( major > 20 )); then
        :
    elif (( major == 20 && minor == 4 && patch >= 3 )); then
        :
    else
        die "Ubuntu $ver uses the legacy autoinstall format; need >= 20.04.3 (e.g. 20.04.6, 22.04, 24.04)"
    fi

    echo "ISO check OK: $info"
}

# --- render user-data ----------------------------------------------------------------
render_userdata() {
    if [[ -n "$TEMPLATE" ]]; then
        cat "$TEMPLATE"
        return
    fi

    cat <<EOF
#cloud-config
autoinstall:
  version: 1
  locale: en_US.UTF-8
  keyboard:
    layout: us
  identity:
    hostname: ${NAME}
    username: ${USERNAME}
    password: '${PASSWORD_HASH}'
EOF

    if [[ -n "$SSH_KEY" ]]; then
        cat <<EOF
  ssh:
    install-server: true
    authorized-keys:
      - ${SSH_KEY}
EOF
    fi

    if [[ "$STORAGE_LAYOUT" == "direct" ]]; then
        cat <<'EOF'
  storage:
    layout:
      name: direct
EOF
    fi

    if [[ "$NO_SHUTDOWN" != "yes" ]]; then
        echo "  shutdown: poweroff"
    fi

    if [[ -n "$PACKAGES_DIR" ]]; then
        cat <<'EOF'
  late-commands:
    - |
      mkdir -p /mnt/cidata
      if mount -o ro /dev/disk/by-label/cidata /mnt/cidata; then
        mkdir -p /target/opt/packages
        cp -r /mnt/cidata/packages/. /target/opt/packages/
        umount /mnt/cidata
      else
        echo "cidata not found; skipping package staging" >&2
      fi
    - |
      if [ -d /target/opt/packages ]; then
        curtin in-target -- sh -c 'DEBIAN_FRONTEND=noninteractive dpkg -i /opt/packages/*.deb || DEBIAN_FRONTEND=noninteractive apt-get -f install -y'
      fi
EOF
    fi

    if [[ -n "$IP" ]]; then
        cat <<EOF
network:
  version: 2
  ethernets:
    ${IFACE}:
      dhcp4: false
      addresses: [${IP}]
      routes:
        - to: default
          via: ${GATEWAY}
      nameservers:
        addresses: [${DNS}]
EOF
    fi
}

# --- render meta-data -------------------------------------------------------------------
render_metadata() {
    local uuid
    uuid="$(cat /proc/sys/kernel/random/uuid)"
    cat <<EOF
instance-id: ${NAME}-${uuid}
local-hostname: ${NAME}
EOF
}

# --- build -------------------------------------------------------------------------------
check_iso "$ISO"
[[ -n "$TEMPLATE" ]] && check_yaml "$TEMPLATE"

mkdir -p "$OUT_DIR"
SEED_DIR="${OUT_DIR%/}/${NAME}-seed"
ISO_PATH="${OUT_DIR%/}/${NAME}-seed.iso"
rm -rf "$SEED_DIR"
mkdir -p "$SEED_DIR"

render_userdata > "$SEED_DIR/user-data"
render_metadata > "$SEED_DIR/meta-data"
check_yaml "$SEED_DIR/user-data"

# Graft-point build: user-data/meta-data from SEED_DIR, packages pulled
# directly from PACKAGES_DIR (no intermediate copy). SEED_DIR is not a
# full mirror of the ISO when --packages is used.
ISO_ARGS=(
    -quiet
    -output "$ISO_PATH"
    -volid cidata
    -joliet
    -rock
    -graft-points
    "user-data=$SEED_DIR/user-data"
    "meta-data=$SEED_DIR/meta-data"
)
[[ -n "$PACKAGES_DIR" ]] && ISO_ARGS+=("packages=${PACKAGES_DIR%/}/")

if command -v genisoimage >/dev/null 2>&1; then
    genisoimage "${ISO_ARGS[@]}"
elif command -v xorriso >/dev/null 2>&1; then
    xorriso -as mkisofs "${ISO_ARGS[@]}"
else
    die "neither genisoimage nor xorriso found — install one of them"
fi

# --- summary ---------------------------------------------------------------------------------
echo "Done:"
echo "  seed ISO   : $ISO_PATH"
echo "  raw files  : $SEED_DIR/ (user-data, meta-data)"
if [[ -n "$TEMPLATE" ]]; then
    echo "  user-data  : from template $TEMPLATE (flags not merged)"
else
    echo "  user-data  : rendered from flags"
fi
if [[ -n "$PACKAGES_DIR" ]]; then
    echo "  packages   : grafted from $PACKAGES_DIR into ISO:packages/"
    if [[ -z "$TEMPLATE" ]]; then
        echo "               will be installed via late-commands (dpkg -i, apt-get -f fallback)"
    else
        echo "               NOT auto-installed: template mode — add late-commands to the template"
    fi
fi
if [[ -n "$IP" ]]; then
    echo "  network    : static ${IP} (gw ${GATEWAY}, dns ${DNS})"
else
    echo "  network    : DHCP (default)"
fi
if [[ "$NO_SHUTDOWN" == "yes" ]]; then
    echo "  shutdown   : DISABLED (--no-shutdown, VM will stay in the installer)"
else
    echo "  shutdown   : poweroff after install"
fi

