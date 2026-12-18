#!/usr/bin/env bats
load helper.bash
setup() {
  airport_setup
  N="$ROOT/baggage/native/network"
  out="$WORK/network-config"
  netargs=(-s "$ISO" -i 192.0.2.130/25 -g 192.0.2.129 -o "$out")
}
cache_stack() {
  local key
  key="$(stat -c '%n:%s:%Y' "$ISO" | md5sum | cut -c1-12)"
  printf 'STACK=%s\nVERSION=%s\nDETECTOR_VERSION=3\n' "$1" "${2:-}" > "$KVM_AIRPORT_CACHE/$key.stack"
}
@test "detector: missing ISO fails before cache or mount" {
  fails_with 'installer ISO not found' bash "$N/detect-network.sh" -s absent.iso
}
@test "detector: reuse cached stack without mounting ISO" {
  needs_root; cache_stack networkd
  run --separate-stderr bash "$N/detect-network.sh" -s "$ISO" -c "$KVM_AIRPORT_CACHE"
  [ "$status" -eq 0 ]; [ "$output" = 'OK: networkd' ]
}
@test "network desk: ifupdown needs interface and converts CIDR into a netmask" {
  needs_root; cache_stack ifupdown
  fails_with 'requires -I IFACE' bash "$N/gen-network.sh" "${netargs[@]}"
  run --separate-stderr bash "$N/gen-network.sh" "${netargs[@]}" -I ens3 -d 192.0.2.53
  [ "$status" -eq 0 ]; [ "$output" = "OK: $out" ]
  grep -Fx 'iface ens3 inet static' "$out"; grep -Fx '    address 192.0.2.130' "$out"
  grep -Fx '    netmask 255.255.255.128' "$out"; grep -Fx '    gateway 192.0.2.129' "$out"
  grep -Fx '    dns-nameservers 192.0.2.53' "$out"
}
@test "network desk: netplan switches default-route syntax at 0.103" {
  needs_root
  for version in 0.102 0.103; do
    cache_stack netplan "$version"
    run --separate-stderr bash "$N/gen-network.sh" "${netargs[@]}"
    [ "$status" -eq 0 ]; [ "$output" = "OK: $out" ]; grep -F '192.0.2.130/25' "$out"
    if [[ $version == 0.102 ]]; then grep -F 'gateway4: 192.0.2.129' "$out"
    else grep -F 'to: default' "$out"; grep -F 'via: 192.0.2.129' "$out"; fi
  done
}

@test "network: netcfg must never be packed into a cloud-init seed" {
  needs_root; cache_stack netcfg
  fails_with 'cannot pack' "$N/gen-network.sh" "${netargs[@]}" --format cloud-init
  "$N/gen-network.sh" "${netargs[@]}"
  grep -Fx 'd-i netcfg/get_ipaddress string 192.0.2.130' "$out"
}
