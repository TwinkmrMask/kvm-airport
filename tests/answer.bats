#!/usr/bin/env bats
load helper.bash
setup() {
  airport_setup
  A="$ROOT/baggage/native/answer.sh"
  args=(-f ubuntu -n vm-01 -o "$WORK/seed dir")
  HASH='$6$salt$sample'
}
@test "boarding pass: family, VM name and credentials are required" {
  fails_with '-f FAMILY is required' bash "$A"
  fails_with '-n NAME is required' bash "$A" -f ubuntu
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
[[ $# == 3 && $1 == passwd && $2 == -6 && $3 == 'fixture password' ]]
printf '%s\n' '$6$salt$sample'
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

