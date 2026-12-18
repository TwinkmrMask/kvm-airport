#!/usr/bin/env bats
load helper.bash
setup() {
  airport_setup
  A="$ROOT/baggage/native/answer.sh"
  args=(-f autoinstall -n vm-01 -o "$WORK/seed dir")
  HASH='$6$salt$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
}
@test "boarding pass: format, VM name and credentials are required" {
  fails_with '-f FORMAT is required' bash "$A"
  fails_with '-n NAME is required' bash "$A" -f autoinstall
  fails_with 'credentials required' bash "$A" "${args[@]}"
  fails_with 'not both' bash "$A" "${args[@]}" -P demo -p "$HASH"
  fails_with 'no generator' bash "$A" -f absent -n vm-01 -p "$HASH"
}
@test "boarding pass: reject invalid static addressing before detection" {
  fails_with '-i requires -g' bash "$A" "${args[@]}" -s "$ISO" -i 192.0.2.5/24
  fails_with 'bad -i' bash "$A" "${args[@]}" -s "$ISO" -i 300.0.0.1/24 -g 192.0.2.1
  fails_with '-g requires -i' bash "$A" "${args[@]}" -g 192.0.2.1
}
@test "DHCP seed: hash plaintext and pack user-data and meta-data under cidata" {
  stub "$BIN/openssl" <<'SH'
[[ $# == 3 && $1 == passwd && $2 == -6 && $3 == -stdin && $(cat) == 'fixture password' ]]
printf '%s\n' '$6$salt$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
SH
  stub "$BIN/genisoimage" <<'SH'
[[ $# == 9 && $1 == -quiet && $2 == -output && $4 == -volid && $5 == cidata ]]
[[ ${8##*/} == user-data && ${9##*/} == meta-data ]]
cp "$8" "$WORK/user-data"; cp "$9" "$WORK/meta-data"; printf 'fixture' > "$3"
SH
  run --separate-stderr bash "$A" "${args[@]}" -P 'fixture password'
  [ "$status" -eq 0 ]; [ "$output" = "OK: $WORK/seed dir/vm-01-seed.iso" ]
  [ -s "${output#OK: }" ]; grep -Fx 'instance-id: vm-01' meta-data
  grep -Fx 'local-hostname: vm-01' meta-data; grep -F "password: \"$HASH\"" user-data
  ! grep -F 'fixture password' user-data
}
@test "regression: failed packer must not issue a boarding pass" {
  stub "$BIN/genisoimage" <<'SH'
exit 42
SH
  run --separate-stderr bash "$A" "${args[@]}" -p "$HASH"
  [ "$status" -ne 0 ]; [[ "$output" != *'OK: '* ]]
}

@test "preseed: static netcfg and disk in one private file, no cidata" {
  run --separate-stderr "$A" -f preseed -n vm-01 -p "$HASH" -i 192.0.2.130/25 -g 192.0.2.129 --disk /dev/vda
  [ "$status" = 0 ]; cfg="$WORK/seeds/vm-01/preseed.cfg"; [ "$output" = "OK: $cfg" ]
  [ "$(stat -c %a "$cfg")" = 600 ]; grep -Fx 'd-i netcfg/get_netmask string 255.255.255.128' "$cfg"
  grep -Fx 'd-i partman-auto/disk string /dev/vda' "$cfg"
  grep -Fx 'd-i debian-installer/exit/poweroff boolean true' "$cfg"
  grep -Fx "d-i passwd/user-password-crypted password $HASH" "$cfg"
}
@test "standalone preseed: DHCP and no destructive partitioning by default" {
  "$A" -f preseed -n vm-01 -p "$HASH"
  grep -Fx 'd-i netcfg/disable_autoconfig boolean false' seeds/vm-01/preseed.cfg
  ! grep -q '^d-i partman' seeds/vm-01/preseed.cfg
  fails_with 'cannot publish' "$A" -f preseed -n vm-01 -p "$HASH"
}
@test "preseed: reject partitions as whole disks" {
  fails_with 'whole disk' "$A" -f preseed -n vm-01 -p "$HASH" --disk /dev/vda1
}
