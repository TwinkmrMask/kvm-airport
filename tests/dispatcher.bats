#!/usr/bin/env bats
load helper.bash
setup() {
  airport_setup
  D="$WORK/terminal/dispatcher.sh"; native="${D%/*}/baggage/native"
  mkdir -p "$native/gen-answers" "$WORK/seeds"; cp "$ROOT/dispatcher.sh" "$D"
  args=(--auto -n vm-01 -s "$ISO" -P 'fixture password' -o "$WORK/seeds")
  stub "${native%/*}/weather.sh" <<'SH'
echo gate >> "$WORK/order"
printf 'installer=%s\nautomation=%s\n' "${ENGINE:-subiquity}" "${FORMAT:-autoinstall}"
SH
  stub "$native/answer.sh" <<'SH'
echo answer >> "$WORK/order"; printf '%s\n' "$@" > "$WORK/answer.args"
pass=$WORK/seeds/vm-01-seed.iso
if [[ $6 == preseed ]]; then mkdir -p "$WORK/seeds/vm-01"; pass=$WORK/seeds/vm-01/preseed.cfg; fi
echo data > "$pass"; echo "${ANSWER_REPLY:-OK: $pass}"
SH
  stub "$native/maintenance.sh" <<'SH'
echo patch >> "$WORK/order"; [[ $1 == -i && $2 == "$ISO" && $3 == -o ]]
echo data > "$4"; echo "OK: $4"
SH
  stub "${D%/*}/vm.sh" <<'SH'
echo runway >> "$WORK/order"; printf '%s\n' "$@" > "$WORK/vm.args"; exit "${VM_RC:-0}"
SH
}
@test "dispatcher: autoinstall uses patched ISO and seed; removes seed after landing" {
  needs_root
  run --separate-stderr bash "$D" "${args[@]}" -i 192.0.2.4/24 -g 192.0.2.1
  [ "$status" -eq 0 ]; [ "$output" = 'OK: vm-01' ]
  [ "$(cat order)" = $'gate\nanswer\npatch\nrunway' ]
  diff -u <(printf '%s\n' -s "$ISO" -n vm-01 -f autoinstall -P 'fixture password' -i 192.0.2.4/24 -g 192.0.2.1 -o "$WORK/seeds") answer.args
  grep -Fx -- '-e' vm.args; grep -Fx "$WORK/seeds/vm-01-seed.iso" vm.args
  grep -Fx "$WORK"/seeds/.boot/*-autoinstall.iso vm.args
  [ ! -e "$WORK/seeds/vm-01-seed.iso" ]
}
@test "dispatcher: no remaster or cidata for preseed" {
  needs_root
  run env ENGINE=debian-installer FORMAT=preseed bash "$D" "${args[@]}" --keep-seed
  [ "$status" = 0 ]; [ "$(cat order)" = $'gate\nanswer\nrunway' ]
  grep -Fx /dev/vda answer.args; grep -Fx -- '--initrd-inject' vm.args
  grep -Fx "$ISO" vm.args; grep -Fx 'install.amd/initrd.gz' vm.args
  [ -s seeds/vm-01/preseed.cfg ]; ! grep -Fx -- '-e' vm.args
}
@test "dispatcher: Kickstart detection is not support" {
  needs_root
  fails_with 'no generator' env ENGINE=anaconda FORMAT=kickstart bash "$D" "${args[@]}"
  [ "$(cat order)" = gate ]
}
@test "dispatcher: reject mismatched pairs before creating files" {
  needs_root
  fails_with 'invalid installer' env FORMAT=preseed bash "$D" "${args[@]}"
  [ "$(cat order)" = gate ]
}
@test "dispatcher: malformed answer stops before patching" {
  needs_root
  fails_with 'OK: contract' env ANSWER_REPLY=invalid bash "$D" "${args[@]}"
  [ "$(cat order)" = $'gate\nanswer' ]; [ -e "$WORK/seeds/vm-01-seed.iso" ]
}
@test "dispatcher: runway failure preserves seed for debugging" {
  needs_root
  fails_with 'no cleanup performed' env VM_RC=7 bash "$D" "${args[@]}"
  [ -f "$WORK/seeds/vm-01-seed.iso" ]; ls "$WORK"/seeds/.boot/*-autoinstall.iso
}
