#!/usr/bin/env bash
# kvm-airport: Debian Installer preseed generator (not cloud-init).
# Core interface: -n NAME -H HASH [-w NETCFG_PATH] -o OUT
# -w must be the fragment from gen-network.sh --format preseed.
# stdout is empty on success; diagnostics go to stderr (answer.sh contract).
# Explicit --disk selects destructive automatic partitioning; without it,
# disk selection/partitioning remains interactive. No installer detection here.
# The caller must deliver /preseed.cfg before netcfg runs (e.g. in initrd).
# A cidata ISO alone is NOT a Debian Installer answer transport.
set -euo pipefail
umask 077

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*" >&2; }
usage() {
    cat <<'HELP'
Usage:
  gen-debian-answer.sh -n NAME -H HASH [-w NETCFG_PATH] -o OUT [OPTIONS]

  -n NAME              Hostname (single DNS label).
  -H HASH              SHA-512 crypt password hash ($6$...), never plaintext.
  -w NETCFG_PATH       Network fragment from gen-network.sh --format preseed.
                       Default: DHCP and automatic interface selection.
  -o OUT               Output preseed.cfg (not user-data).
  -u USER              Local user (default: debian); root login is disabled.
  --domain DOMAIN      DNS domain (default: localdomain).
  --locale LOCALE      Installer/target locale (default: en_US.UTF-8).
  --keyboard LAYOUT    XKB layout, e.g. us or ru (default: us).
  --timezone ZONE      Time zone (default: UTC).
  --disk DEVICE        ERASES THIS DISK, e.g. /dev/vda. Whole disk only.
                       Without --disk: partitioning remains interactive.
  --mirror-host HOST   HTTP mirror hostname (default: deb.debian.org).
  --mirror-dir PATH    Mirror directory (default: /debian).
  -h, --help           Show this help.

With --disk: regular atomic partition recipe; no LVM/encryption; existing
LVM/MD metadata on the selected disk may be removed by the installer.
The generated configuration requests standard + SSH server, then poweroff.
Password SSH login is not force-enabled; the distribution's SSH policy applies.

This is a Debian Installer profile, not a Calamares/live installer profile.
It is not a tested Astra profile; do not assume Debian mirrors/tasks apply.
Embedding this file in initrd needs early boot arguments such as:
  auto=true priority=critical preseed/file=/preseed.cfg
Loading it only after netcfg has run cannot configure the initial network.
HELP
}
need_arg() { [[ $# -ge 2 && -n "$2" ]] || die "flag $1 requires a value"; }
ipv4() {
    local x="$1" part
    [[ "$x" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    local -a octets
    IFS=. read -r -a octets <<< "$x"
    for part in "${octets[@]}"; do (( 10#$part <= 255 )) || return 1; done
}
dns_name() {
    local label
    [[ ${#1} -le 253 && "$1" != *..* && "$1" != .* && "$1" != *. ]] || return 1
    local -a labels
    IFS=. read -r -a labels <<< "$1"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
    done
}
NAME='' HASH='' NETCFG='' OUT='' USER_NAME=debian DOMAIN=localdomain
LOCALE=en_US.UTF-8 KEYBOARD=us TIMEZONE=UTC DISK=''
MIRROR_HOST=deb.debian.org MIRROR_DIR=/debian
while (( $# )); do
    case "$1" in
        -n) need_arg "$@"; NAME="$2"; shift 2 ;;
        -H) need_arg "$@"; HASH="$2"; shift 2 ;;
        -w) need_arg "$@"; NETCFG="$2"; shift 2 ;;
        -o) need_arg "$@"; OUT="$2"; shift 2 ;;
        -u) need_arg "$@"; USER_NAME="$2"; shift 2 ;;
        --domain) need_arg "$@"; DOMAIN="$2"; shift 2 ;;
        --locale) need_arg "$@"; LOCALE="$2"; shift 2 ;;
        --keyboard) need_arg "$@"; KEYBOARD="$2"; shift 2 ;;
        --timezone) need_arg "$@"; TIMEZONE="$2"; shift 2 ;;
        --disk) need_arg "$@"; DISK="$2"; shift 2 ;;
        --mirror-host) need_arg "$@"; MIRROR_HOST="$2"; shift 2 ;;
        --mirror-dir) need_arg "$@"; MIRROR_DIR="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done
[[ -n "$NAME" && -n "$HASH" && -n "$OUT" ]] || die '-n NAME, -H HASH and -o OUT are required'
[[ ${#NAME} -le 63 && "$NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || die 'invalid hostname; use a single DNS label'
[[ "$USER_NAME" =~ ^[a-z][a-z0-9_-]{0,30}$ && "$USER_NAME" != root ]] || die 'invalid local username'
[[ "$HASH" =~ ^\$6\$(rounds=[0-9]+\$)?[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}$ ]] || die '-H must be a complete SHA-512 crypt hash'
dns_name "$DOMAIN" || die 'invalid domain'
dns_name "$MIRROR_HOST" || die 'invalid mirror hostname'
[[ "$MIRROR_DIR" =~ ^/[A-Za-z0-9_./-]*$ && "$MIRROR_DIR" != *..* ]] || die 'invalid mirror directory'
[[ "$LOCALE" =~ ^[A-Za-z][A-Za-z0-9_.@-]*$ ]] || die 'invalid locale'
[[ "$KEYBOARD" =~ ^[a-z][a-z0-9_-]*$ ]] || die 'invalid keyboard layout'
[[ "$TIMEZONE" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] || die 'invalid timezone'
if [[ -n "$DISK" ]]; then
    [[ "$DISK" =~ ^/dev/(vd[a-z]+|sd[a-z]+|hd[a-z]+|xvd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$ ]] || die '--disk must name a supported whole disk, not a partition'
fi
[[ "$OUT" != *$'\n'* && "$OUT" != *$'\r'* ]] || die 'newline in output path'
[[ ! -L "$OUT" && ! -d "$OUT" ]] || die 'output cannot be a symlink or directory'
[[ -z "$NETCFG" || ! "$OUT" -ef "$NETCFG" ]] || die 'output is the input network fragment'
[[ ! "$OUT" -ef "${BASH_SOURCE[0]}" ]] || die 'output is this script'

# Parse the fragment as DATA, never source/eval it. Only known netcfg keys
# and types are accepted; a full preseed, YAML, ENI or command hook is rejected.
declare -A NET=()
if [[ -n "$NETCFG" ]]; then
    [[ -f "$NETCFG" && -r "$NETCFG" && -s "$NETCFG" ]] || die '-w must name a readable, nonempty fragment'
    line_no=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_no=$((line_no + 1))
        [[ "$line" =~ ^[[:blank:]]*(#.*)?$ ]] && continue
        [[ "$line" != *$'\r'* && "$line" != *\\* ]] || die "invalid network fragment at line $line_no"
        [[ "$line" =~ ^d-i[[:blank:]]+netcfg/([a-z_]+)[[:blank:]]+(select|boolean|string)[[:blank:]]+(.+)$ ]] || die "not a netcfg preseed entry at line $line_no"
        key="${BASH_REMATCH[1]}"; kind="${BASH_REMATCH[2]}"; value="${BASH_REMATCH[3]}"
        [[ ! ${NET[$key]+present} ]] || die "duplicate netcfg key: $key"
        case "$key" in
            choose_interface)
                [[ "$kind" == select && "$value" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,14}$ ]] || die 'invalid netcfg interface' ;;
            disable_autoconfig|disable_dhcp|confirm_static)
                [[ "$kind" == boolean && "$value" =~ ^(true|false)$ ]] || die "invalid netcfg boolean: $key" ;;
            get_ipaddress|get_netmask|get_gateway)
                [[ "$kind" == string ]] && ipv4 "$value" || die "invalid netcfg IPv4: $key" ;;
            get_nameservers)
                [[ "$kind" == string && "$value" =~ ^[0-9.]+([[:blank:]]+[0-9.]+)*$ ]] || die 'invalid IPv4 DNS list'
                read -r -a servers <<< "$value"
                for server in "${servers[@]}"; do ipv4 "$server" || die 'invalid DNS server'; done ;;
            *) die "unsupported netcfg key: $key" ;;
        esac
        NET[$key]="$value"
    done < "$NETCFG"
    [[ -n ${NET[choose_interface]:-} && -n ${NET[disable_autoconfig]:-} && -n ${NET[disable_dhcp]:-} ]] || die 'network fragment lacks interface or DHCP policy'
    [[ "${NET[disable_autoconfig]}" == "${NET[disable_dhcp]}" ]] || die 'inconsistent network DHCP policy'
    if [[ "${NET[disable_autoconfig]}" == true ]]; then
        for key in get_ipaddress get_netmask get_gateway get_nameservers confirm_static; do
            [[ -n ${NET[$key]:-} ]] || die "static network fragment lacks $key"
        done
        [[ "${NET[confirm_static]}" == true ]] || die 'static network must be confirmed'
    else
        for key in get_ipaddress get_netmask get_gateway get_nameservers confirm_static; do
            [[ ! ${NET[$key]+present} ]] || die 'DHCP fragment contains static settings'
        done
    fi
else
    NET[choose_interface]=auto; NET[disable_autoconfig]=false; NET[disable_dhcp]=false
fi

emit() { printf '%s %s %s %s\n' "$1" "$2" "$3" "$4"; }
di() { emit d-i "$1" "$2" "$3"; }
render() {
    local k
    printf '# kvm-airport: Debian Installer answers; contains a password hash.\n'
    di debian-installer/locale string "$LOCALE"
    di keyboard-configuration/xkb-keymap select "$KEYBOARD"
    di netcfg/get_hostname string "$NAME"
    di netcfg/hostname string "$NAME"
    di netcfg/get_domain string "$DOMAIN"
    for k in choose_interface disable_autoconfig disable_dhcp get_ipaddress get_netmask get_gateway get_nameservers confirm_static; do
        [[ ${NET[$k]+present} ]] || continue
        case "$k" in
            choose_interface) emit d-i "netcfg/$k" select "${NET[$k]}" ;;
            disable_autoconfig|disable_dhcp|confirm_static) emit d-i "netcfg/$k" boolean "${NET[$k]}" ;;
            *) emit d-i "netcfg/$k" string "${NET[$k]}" ;;
        esac
    done
    di hw-detect/load_firmware boolean true
    di mirror/country string manual
    di mirror/protocol string http
    di mirror/http/hostname string "$MIRROR_HOST"
    di mirror/http/directory string "$MIRROR_DIR"
    di mirror/http/proxy string ''
    di apt-setup/cdrom/set-first boolean false
    di apt-setup/disable-cdrom-entries boolean true
    di passwd/root-login boolean false
    di passwd/make-user boolean true
    di passwd/user-fullname string "$USER_NAME"
    di passwd/username string "$USER_NAME"
    di passwd/user-password-crypted password "$HASH"
    di passwd/user-default-groups string 'audio cdrom video sudo'
    di clock-setup/utc boolean true
    di time/zone string "$TIMEZONE"
    di clock-setup/ntp boolean true
    if [[ -n "$DISK" ]]; then
        printf '# DESTRUCTIVE: explicit --disk requests automatic partitioning.\n'
        di partman-auto/disk string "$DISK"
        di partman-auto/method string regular
        di partman-auto/choose_recipe select atomic
        di partman-lvm/device_remove_lvm boolean true
        di partman-md/device_remove_md boolean true
        di partman-lvm/confirm boolean true
        di partman-lvm/confirm_nooverwrite boolean true
        di partman-partitioning/confirm_write_new_label boolean true
        di partman/choose_partition select finish
        di partman/confirm boolean true
        di partman/confirm_nooverwrite boolean true
        di grub-installer/bootdev string "$DISK"
    else
        printf '# No --disk: partitioning intentionally remains interactive.\n'
    fi
    emit tasksel tasksel/first multiselect 'standard, ssh-server'
    di pkgsel/include string 'openssh-server sudo'
    di pkgsel/upgrade select none
    emit popularity-contest popularity-contest/participate boolean false
    di grub-installer/only_debian boolean true
    di grub-installer/with_other_os boolean false
    di cdrom-detect/eject boolean false
    di finish-install/reboot_in_progress note ''
    di debian-installer/exit/poweroff boolean true
}

mkdir -p -- "$(dirname -- "$OUT")" || die 'cannot create output directory'
staging=''
cleanup() { if [[ -n "$staging" ]]; then rm -f -- "$staging"; fi; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
staging="$(mktemp "$(dirname -- "$OUT")/.preseed.XXXXXX")" || die 'cannot create output file'
# Explicitly check rendering; never publish partial output on write failure.
render > "$staging"
[[ -s "$staging" ]] || die 'empty preseed'
chmod 600 -- "$staging"
mv -fT -- "$staging" "$OUT" || die 'cannot publish preseed'
staging=''
[[ -n "$DISK" ]] || say 'WARNING: no --disk; partitioning remains interactive'
say "Debian Installer preseed ready: $OUT"
