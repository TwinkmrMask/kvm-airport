#!/usr/bin/env bash
# Debian Installer network answers only. No ISO inspection, shell evaluation,
# hostname, user, partitioning or installer-route selection here.
set -euo pipefail
umask 077
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
[[ -r "$HERE/gen-network.sh" ]] || { printf 'ERROR: missing gen-network.sh\n' >&2; exit 1; }
source "$HERE/gen-network.sh"
usage() {
    cat <<'HELP'
Usage:
  gen-preseed.sh -i IPv4/PREFIX -g GW [-d DNS,...] [-I IFACE] [-o FILE]
  gen-preseed.sh --dhcp [-I IFACE] [-o FILE]

Generate only d-i netcfg/* answers for inclusion in preseed.cfg.
-I omitted: auto. DNS omitted in static mode: gateway. IPv4 only.
No detector, ISO, root, or installed-system backend selection is needed.
Load answers before netcfg runs (for example via initrd /preseed.cfg).
stdout on success: OK: absolute-path. Output permissions: 0600.
Install the coordinator and both generators in the same directory.
HELP
}
net_parse "$@"
net_leaf_check
[[ -z "$VERSION$RENDERER" && "$STANDALONE" == no ]] || net_die 'Netplan options are not valid for preseed'
net_validate
generate() {
    printf '# Debian Installer netcfg fragment; include in preseed.cfg before netcfg\n'
    printf 'd-i netcfg/choose_interface select %s\n' "${IFACE:-auto}"
    if [[ "$DHCP" == yes ]]; then
        printf 'd-i netcfg/disable_autoconfig boolean false\n'
        printf 'd-i netcfg/disable_dhcp boolean false\n'
    else
        printf 'd-i netcfg/disable_autoconfig boolean true\n'
        printf 'd-i netcfg/disable_dhcp boolean true\n'
        printf 'd-i netcfg/get_ipaddress string %s\n' "$IP"
        printf 'd-i netcfg/get_netmask string %s\n' "$(net_mask)"
        printf 'd-i netcfg/get_gateway string %s\n' "$GATEWAY"
        printf 'd-i netcfg/get_nameservers string %s\n' "${DNS_LIST[*]}"
        printf 'd-i netcfg/confirm_static boolean true\n'
    fi
}
net_publish
