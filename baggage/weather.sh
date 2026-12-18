#!/usr/bin/env bash
# Customs. Detect actual installer payloads, never infer them from the ISO name.
set -euo pipefail
export LC_ALL=C
umask 077
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'EOF'
Usage: weather.sh -s INSTALLER.iso [-q]
       weather.sh --tree EXTRACTED_ISO [-q]
Print installer=... and automation=... (one pair only). Detection is not
an implementation guarantee. --tree takes a trusted, unpacked ISO root.
EOF
}
iso='' root='' quiet=no mounted=no
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        -q|--quiet) quiet=yes; shift ;;
        -s|--iso) iso=${2:?missing ISO}; shift 2 ;;
        --tree) root=${2:?missing directory}; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
if [[ -z $root ]]; then
    [[ -n $iso ]] || die '--iso is required'
    [[ -f $iso ]] || die "ISO not found: $iso"
    [[ $EUID == 0 ]] || die 'loop mounts require root'
    iso=$(realpath -- "$iso")
else
    [[ -z $iso && -d $root ]] || die 'expected one ISO or one directory'
    root=$(realpath -- "$root")
fi
work=$(mktemp -d)
cleanup() {
    if [[ $mounted == yes ]] && ! umount "$root"; then
        printf 'ERROR: unmount manually: %s\n' "$root" >&2
        exit 1
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ -n $iso ]]; then
    root=$work/iso; mkdir "$root"
    for attempt in 1 2 3; do
        if mount -o loop,ro,nodev,nosuid,noexec "$iso" "$root"; then mounted=yes; break; fi
        if (( attempt < 3 )); then sleep 1; fi
    done
    [[ $mounted == yes ]] || die 'cannot loop-mount ISO'
fi

# Keep the flight plan short. Only the amd64 text-mode pair has a direct
# boot route today. Never mix a kernel from one directory with another initrd.
routes=()
shopt -s nullglob
for kernel in "$root"/install*/vmlinuz; do
    dir=${kernel%/*}
    [[ -f $kernel && -f $dir/initrd.gz ]] || continue
    lsinitramfs "$dir/initrd.gz" > "$work/initrd" || die "cannot inspect $dir/initrd.gz"
    grep -Eq '(^|/)(debian-installer(-startup\.d)?/|var/lib/dpkg/info/main-menu\.)' "$work/initrd" || continue
    grep -Eq '(^|/)(initrd-preseed([./]|$)|[^/]*initrd[_-]preseed|[^/]*preseed_initrd)' "$work/initrd" || continue
    [[ $dir == "$root/install.amd" ]] || die "unsupported d-i boot layout: ${dir##*/}"
    routes+=(debian-installer:preseed)
done

# Inspect every live layer; the snap need not be in the largest one.
if [[ -f $root/casper/vmlinuz && -f $root/casper/initrd ]]; then
    find "$root/casper" -type f -name '*.squashfs' -print0 > "$work/images"
    while IFS= read -r -d '' image; do
        unsquashfs -ls "$image" > "$work/list" || die "cannot inspect $image"
        if grep -Eq '/(var/lib/snapd/(seed/)?snaps/subiquity(_[^/]*)?\.snap|usr/(s?bin/subiquity|lib/python3/dist-packages/subiquity)|snap/subiquity)$' "$work/list"; then
            routes+=(subiquity:autoinstall)
            break
        fi
    done < "$work/images"
fi

# Stage2 + a matching pxeboot pair and Anaconda metadata. Recognition only.
if [[ -f $root/images/pxeboot/vmlinuz && -f $root/images/pxeboot/initrd.img &&
      ( -f $root/images/install.img || -f $root/LiveOS/squashfs.img ) && -f $root/.treeinfo ]] &&
    grep -Eiq '^\[(anaconda|stage2)\]' "$root/.treeinfo"; then
    routes+=(anaconda:kickstart)
fi
((${#routes[@]})) || die 'installer NOT supported: no confirmed route'
((${#routes[@]} == 1)) || die "ambiguous installer: ${routes[*]}"
[[ $quiet == yes ]] || printf 'customs: %s\n' "${routes[0]}" >&2
printf 'installer=%s\nautomation=%s\n' "${routes[0]%:*}" "${routes[0]#*:}"
