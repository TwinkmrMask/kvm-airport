#!/usr/bin/env bats
load helper.bash
setup() { airport_setup; G="$ROOT/baggage/native/gen-answers/gen-autoinstall.sh"; }
@test "Autoinstall desk: write cloud-config to requested file and keep hash literal" {
  h='$6$rounds=4096$salt$sample'; out="$WORK/dir with spaces/user-data"
  run bash "$G" -n vm-01 -H "$h" -o "$out"
  [ "$status" -eq 0 ]; [ "$(head -1 "$out")" = '#cloud-config' ]
  grep -Fx 'autoinstall:' "$out"; grep -Fx '    hostname: vm-01' "$out"
  grep -Fx "    password: \"$h\"" "$out"
}
@test "Autoinstall desk: missing network-config cannot yield a boarding pass" {
  fails_with 'does not exist' bash "$G" -n vm-01 -H hash -o user-data -w missing
  [ ! -e user-data ]
}
