#!/usr/bin/env bats
# tests/autoinstall.bats — capability gate tests (no generation involved)
#
# autoinstall.sh (baggage/autoinstall.sh) checks whether an installer ISO
# supports NATIVE autoinstallation and reports the distro family. It never
# renders anything and never runs generators.
#
# Contract (verified against the source):
#   supported ISO   -> exit 0, family line on stdout (EXACTLY one line)
#   unsupported ISO -> exit 1, reason on stderr
#
# The "exactly one line on stdout" assertion is what enforces the output
# contract: answer.sh captures the gate's entire stdout as the family
# value, so any informational `say` line on stdout breaks the dispatcher.
#
# Run: sudo bats tests/autoinstall.bats
# Real-ISO tests need env vars (both optional):
#   TEST_ISO     — supported ISO: Ubuntu 20.04.3+ / 22.04 / 24.04
#                  (NOT 20.04.1 — refused by design as "legacy format")
#   TEST_BAD_ISO — real ISO without native autoinstall support
#                  (18.04 Desktop or 20.04.1 live-server)
#
# Example:
#   sudo TEST_BAD_ISO=/ISO/ubuntu-20.04.1-live-server-amd64.iso \
#        bats tests/autoinstall.bats

GATE="$BATS_TEST_DIRNAME/../baggage/autoinstall.sh"

setup() {
    TMP="$(mktemp -d)"
    # Fixture: fake ISO — a plain file, not a filesystem
    printf 'this is not an iso' > "$TMP/fake.iso"
    [ -x "$GATE" ] || fail "autoinstall.sh not found at: $GATE"
}

teardown() {
    rm -rf "$TMP"
}

# --- CLI parsing (no mount happens before these errors fire) ---

@test "missing --iso: exit 1 with the '--iso is required' message" {
    run bash "$GATE"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--iso is required"* ]]
}

@test "--help: exit 0, usage shown" {
    run bash "$GATE" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage:"* ]]
}

@test "nonexistent ISO: exit 1, path mentioned in the message" {
    run bash "$GATE" -s "$TMP/absent.iso"
    [ "$status" -eq 1 ]
    [[ "$output" == *"absent.iso"* ]]
}

@test "garbage file: exit 1, clean mount error (not a crash)" {
    run bash "$GATE" -s "$TMP/fake.iso"
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot loop-mount"* ]]
}

# --- Real ISOs (needs sudo; gate does loop mounts) ---

@test "supported real ISO: exit 0, single family line on stdout" {
    [ -n "$TEST_ISO" ] || skip "TEST_ISO not set (20.04.3+/22.04/24.04)"
    [ -f "$TEST_ISO" ] || skip "TEST_ISO not found: $TEST_ISO"
    run bash "$GATE" -s "$TEST_ISO" -q
    [ "$status" -eq 0 ]
    # Output contract: stdout carries ONLY the family line. If say()
    # messages leak into stdout, this assertion catches it.
    [ "$(wc -l <<<"$output")" -eq 1 ]
    [ "$output" = "ubuntu" ]
}

@test "real unsupported ISO: exit 1, reason on stderr" {
    [ -n "$TEST_BAD_ISO" ] || skip "TEST_BAD_ISO not set"
    [ -f "$TEST_BAD_ISO" ] || skip "TEST_BAD_ISO not found: $TEST_BAD_ISO"
    run bash "$GATE" -s "$TEST_BAD_ISO"
    [ "$status" -eq 1 ]
    [[ "$output" == *"NOT supported"* ]]
}

