#!/usr/bin/env bash
# YAML v2: cloud-init network-config by default; native Netplan with --standalone.
# No detector or ISO inspection here. Version is supplied by the coordinator.
set -euo pipefail
umask 077
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
[[ -r "$HERE/gen-network.sh" ]] || { printf 'ERROR: missing gen-network.sh\n' >&2; exit 1; }
source "$HERE/gen-network.sh"
usage() {
    cat <<'HELP'
Usage:
  gen-netplan.sh -i IPv4/PREFIX -g GW [-d DNS,...] [-I IFACE] [-o FILE] [OPTIONS]
  gen-netplan.sh --dhcp [-I IFACE] [-o FILE] [OPTIONS]

--netplan-version VERSION  Before 0.103: gateway4; since 0.103: routes/default.
                          Unknown version: conservative gateway4 with warning.
--renderer networkd|NetworkManager  Optional, not guessed by this generator.
--standalone              Add network: wrapper for /etc/netplan/*.yaml.
Default: cloud-init network-config (version: 2 at root, no network: wrapper).
-I omitted: match name "en*". -I is an exact interface, not a glob pattern.
This wildcard can match multiple NICs; use -I for deterministic static setup.
IPv4 only. DNS defaults to gateway. stdout on success: OK: absolute-path.
Install the coordinator and both generators in the same directory.
HELP
}
net_parse "$@"
net_leaf_check
case "$RENDERER" in ''|networkd|NetworkManager) ;; *) net_die 'invalid renderer' ;; esac
net_validate
STYLE=gateway4
if [[ -n "$VERSION" ]]; then
    if [[ "$VERSION" =~ ^([0-9]+:)?([0-9]{1,6})\.([0-9]{1,6})(\.[0-9]+)*([-+~][a-zA-Z0-9.+:~_-]+)?$ ]]; then
        major=$((10#${BASH_REMATCH[2]})); minor=$((10#${BASH_REMATCH[3]}))
        if (( major > 0 || minor >= 103 )); then STYLE=routes; fi
    else
        net_die "invalid Netplan version: $VERSION"
    fi
elif [[ "$DHCP" != yes ]]; then
    net_warn 'Netplan version unavailable; using legacy gateway4'
fi
yaml_body() {
    printf 'version: 2\n'
    [[ -z "$RENDERER" ]] || printf 'renderer: %s\n' "$RENDERER"
    printf 'ethernets:\n  primary:\n    match:\n      name: "%s"\n' "${IFACE:-en*}"
    if [[ "$DHCP" == yes ]]; then
        printf '    dhcp4: true\n'
    else
        printf '    dhcp4: false\n    addresses: [%s]\n' "$ADDRESS"
        if [[ "$STYLE" == routes ]]; then
            printf '    routes:\n      - to: default\n        via: %s\n' "$GATEWAY"
        else
            printf '    gateway4: %s\n' "$GATEWAY"
        fi
        printf '    nameservers:\n      addresses: [%s]\n' "$DNS"
    fi
}
generate() {
    if [[ "$STANDALONE" == yes ]]; then
        printf 'network:\n'
        yaml_body | sed 's/^/  /'
    else
        yaml_body
    fi
}
net_publish
