#!/usr/bin/env bats
load helper.bash
setup() {
  airport_setup
  D="$WORK/terminal/dispatcher.sh"; native="${D%/*}/baggage/native"
  mkdir -p "$native/gen-answers" "$WORK/seeds"; cp "$ROOT/dispatcher.sh" "$D"
  args=(--auto -n vm-01 -s "$ISO" -P 'fixture password' -o "$WORK/seeds" --keep-cdroms)
  stub "$BIN/sudo" <<< 'exec "$@"'
  stub "${native%/*}/autoinstall.sh" <<'SH'
echo gate >> "$WORK/order"; echo "${FAMILY:-ubuntu}"
SH
  stub "$native/gen-answers/gen-ubuntu-answer.sh" <<< 'exit 97'
  stub "$native/answer.sh" <<'SH'
echo answer >> "$WORK/order"; printf '%s\n' "$@" > "$WORK/answer.args"
touch "$WORK/seeds/pass.iso"; echo "${ANSWER_REPLY:-OK: $WORK/seeds/pass.iso}"
SH
  stub "$native/iso-patch.sh" <<'SH'
echo patch >> "$WORK/order"; [[ $1 == -i && $2 == "$ISO" && $3 == -o ]]
touch "$4"; echo "OK: $4"
SH
  stub "${D%/*}/vm.sh" <<'SH'
echo runway >> "$WORK/order"; printf '%s\n' "$@" > "$WORK/vm.args"; exit "${VM_RC:-0}"
SH
}
@test "dispatcher: gate, seed, boot image, runway; remove seed only after landing" {
  needs_root
  run --separate-stderr bash "$D" "${args[@]}" -i 192.0.2.4/24 -g 192.0.2.1
  [ "$status" -eq 0 ]; [ "$output" = 'OK: vm-01' ]
  [ "$(cat order)" = $'gate\nanswer\npatch\nrunway' ]
  diff -u <(printf '%s\n' -s "$ISO" -n vm-01 -f ubuntu -P 'fixture password' -i 192.0.2.4/24 -g 192.0.2.1 -o "$WORK/seeds") answer.args
  boot="$WORK/seeds/.boot/installer image-boot.iso"
  diff -u <(printf '%s\n' --auto -n vm-01 -s "$boot" -e "$WORK/seeds/pass.iso" --vcpus 2 --memory 4096 --disk-size 25 --keep-cdroms) vm.args
  [ -f "$boot" ]; [ ! -e "$WORK/seeds/pass.iso" ]
}
@test "dispatcher: recognized family without a desk cannot proceed" {
  needs_root
  fails_with 'no generator' env FAMILY=debian bash "$D" "${args[@]}"
  [ "$(cat order)" = gate ]
}
@test "dispatcher: malformed answer stops before patching" {
  needs_root
  fails_with 'OK: contract' env ANSWER_REPLY=invalid bash "$D" "${args[@]}"
  [ "$(cat order)" = $'gate\nanswer' ]; [ -e "$WORK/seeds/pass.iso" ]
}
@test "dispatcher: runway failure preserves seed for debugging" {
  needs_root
  fails_with 'no cleanup performed' env VM_RC=7 bash "$D" "${args[@]}"
  [ -f "$WORK/seeds/pass.iso" ]; [ -f "$WORK/seeds/.boot/installer image-boot.iso" ]
}

