#!/usr/bin/env bats
# tests/answer.bats — test suite for baggage/native/answer.sh
#
# answer.sh is a dispatcher: it runs autoinstall.sh (the gate), reads the
# family from its stdout and forwards all flags to the matching generator.
#
# Contract (verified against the sources):
#   exit 0 — generator completed successfully
#   exit 1 — any refusal: bad flags, missing ISO, gate said "not supported"
#            (old Ubiquity, legacy format < 20.04.3, unknown distro),
#            unknown family, missing generator
#   NOTE: no exit 2 anywhere — die() always exits 1.
#
# Dispatcher tests use a stub tree (stub gate + stub generator), so they
# need no loop mounts and no real ISOs. Integration tests need sudo and
# real ISOs, passed via env vars (both optional):
#   TEST_ISO     — supported ISO: Ubuntu 20.04.3+ / 22.04 / 24.04
#                  (NOT 20.04.1 — it is refused by design as "legacy format")
#   TEST_BAD_ISO — ISO without native autoinstall support
#                  (e.g. 18.04 Desktop or 20.04.1 live-server)
#
# Example:
#   sudo TEST_ISO=/ISO/ubuntu-24.04-live-server-amd64.iso \
#        TEST_BAD_ISO=/ISO/ubuntu-20.04.1-live-server-amd64.iso bats tests/answer.bats

ANSWER="$BATS_TEST_DIRNAME/../baggage/native/answer.sh"
SEEDS_DIR="$BATS_TEST_DIRNAME/../seeds"
SEED_FILE="vm-check-seed.iso"   # <name>-seed.iso, per gen-ubuntu-answer.sh

setup() {
    TMP="$(mktemp -d)"

    # Fixture: fake ISO — a plain file, not a filesystem
    printf 'this is not an iso' > "$TMP/fake.iso"

    # --- Stub tree for dispatcher tests (no mounting, no real ISO needed) ---
    # Copy answer.sh into a temp tree; replace the gate (autoinstall.sh,
    # one level above the script) and the generator with controllable stubs.
    STUB="$(mktemp -d)"
    mkdir -p "$STUB/native/gen-answers"
    cp "$ANSWER" "$STUB/native/answer.sh"

    # Stub gate: behavior via env vars
    #   GATE_EXIT=1    -> refuse (exit 1, "not supported" message on stderr)
    #   GATE_FAMILY=X  -> print X to stdout, exit 0
    cat > "$STUB/autoinstall.sh" <<'EOF'
#!/usr/bin/env bash
if [ -n "${GATE_EXIT:-}" ]; then
    echo "ERROR: ISO does not support autoinstall (stubbed gate)" >&2
    exit "$GATE_EXIT"
fi
echo "${GATE_FAMILY:-ubuntu}"
EOF

    # Stub generator: records forwarded args and marks success.
    # Artifacts land in the generator's directory ($0 = the script itself,
    # so dirname "$0" is gen-answers/).
    cat > "$STUB/native/gen-answers/gen-ubuntu-answer.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$(dirname "$0")/forwarded.args"
touch "$(dirname "$0")/seed.done"
EOF

    chmod +x "$STUB/autoinstall.sh" "$STUB/native/gen-answers/gen-ubuntu-answer.sh"
    DISPATCH_ANSWER="$STUB/native/answer.sh"

    # Shared artifact paths for the stub-based assertions
    SEED_ARTIFACT="$STUB/native/gen-answers/seed.done"
    ARGS_FILE="$STUB/native/gen-answers/forwarded.args"

    # Clean leftovers from previous runs so integration tests see fresh state
    rm -f "${SEEDS_DIR:?}/$SEED_FILE"

    # Fail fast with a clear message instead of silent exit-127 sweeps
    [ -f "$ANSWER" ] || fail "answer.sh not found at: $ANSWER"
}

teardown() {
    rm -rf "$TMP" "$STUB"
    rm -f "${SEEDS_DIR:?}/$SEED_FILE" 2>/dev/null || true
}

# --- CLI parsing (real script; the gate is never reached here) ---

@test "missing -s: exit 1 with the '--iso is required' message" {
    run bash "$ANSWER"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--iso is required"* ]]
}

@test "--help: exit 0, usage shown" {
    run bash "$ANSWER" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage:"* ]]
}

@test "nonexistent ISO: exit 1, path mentioned in the message" {
    run bash "$ANSWER" -s "$TMP/absent.iso"
    [ "$status" -eq 1 ]
    [[ "$output" == *"absent.iso"* ]]
}

@test "gate itself missing/not executable: exit 1 before dispatching" {
    # The stub tree has no gate after removal, so the dispatcher must die
    # with the 'checker not found' error before touching any ISO
    rm -f "$STUB/autoinstall.sh"
    run bash "$DISPATCH_ANSWER" -s "$TMP/fake.iso"
    [ "$status" -eq 1 ]
    [[ "$output" == *"checker not found"* ]]
}

# --- Gate interaction (stubbed gate; env vars exported via `env`) ---

@test "gate refuses: dispatcher propagates exit 1, generator NOT run" {
    run env GATE_EXIT=1 bash "$DISPATCH_ANSWER" -s "$TMP/fake.iso" -n vm-01 -p x
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not support autoinstall"* ]]
    [ ! -f "$SEED_ARTIFACT" ]
}

@test "gate says ubuntu: dispatcher picks gen-ubuntu-answer.sh" {
    run env GATE_FAMILY=ubuntu bash "$DISPATCH_ANSWER" -s "$TMP/fake.iso" -n vm-01
    [ "$status" -eq 0 ]
    [ -f "$SEED_ARTIFACT" ]
}

@test "dispatcher forwards ISO and all extra flags untouched" {
    run env GATE_FAMILY=ubuntu bash "$DISPATCH_ANSWER" \
        -s "$TMP/fake.iso" -n vm-01 -p '$6$salt$hash' \
        -i 192.168.122.10/24 -g 192.168.122.1
    [ "$status" -eq 0 ]
    [ -f "$ARGS_FILE" ]
    grep -qx -- "-n"  "$ARGS_FILE" && grep -qx "vm-01"             "$ARGS_FILE"
    grep -qx -- "-p"  "$ARGS_FILE" && grep -qx '$6$salt$hash'      "$ARGS_FILE"
    grep -qx -- "-i"  "$ARGS_FILE" && grep -qx "192.168.122.10/24" "$ARGS_FILE"
    grep -qx -- "-g"  "$ARGS_FILE" && grep -qx "192.168.122.1"     "$ARGS_FILE"
}

@test "call with ONLY -s: no crash on empty FORWARD_ARGS (set -u trap)" {
    # Safe on bash >= 4.4; would abort with 'unbound variable' on bash < 4.4
    run env GATE_FAMILY=ubuntu bash "$DISPATCH_ANSWER" -s "$TMP/fake.iso"
    [ "$status" -eq 0 ]
}

@test "gate returns unknown family: dispatcher dies with a clear error" {
    run env GATE_FAMILY=weirdos bash "$DISPATCH_ANSWER" -s "$TMP/fake.iso"
    [ "$status" -eq 1 ]
    [[ "$output" == *"unknown family"* ]]
}

@test "family ok but generator missing: exit 1, path in the message" {
    rm -f "$STUB/native/gen-answers/gen-ubuntu-answer.sh"
    run env GATE_FAMILY=ubuntu bash "$DISPATCH_ANSWER" -s "$TMP/fake.iso"
    [ "$status" -eq 1 ]
    [[ "$output" == *"generator not found"* ]]
}

# --- Integration: real gate, real generator (needs sudo, real ISOs) ---

@test "real unsupported ISO: clean refusal, exit 1, no seed" {
    [ -n "$TEST_BAD_ISO" ] || skip "TEST_BAD_ISO not set"
    [ -f "$TEST_BAD_ISO" ] || skip "TEST_BAD_ISO not found: $TEST_BAD_ISO"
    run bash "$ANSWER" -s "$TEST_BAD_ISO" -n vm-check -p x -o "$SEEDS_DIR"
    [ "$status" -eq 1 ]
    [[ "$output" == *"autoinstall"* ]]
    [ ! -f "$SEEDS_DIR/$SEED_FILE" ]
}

@test "real supported ISO: seed is generated" {
    [ -n "$TEST_ISO" ] || skip "TEST_ISO not set"
    [ -f "$TEST_ISO" ] || skip "TEST_ISO not found: $TEST_ISO"
    run bash "$ANSWER" -s "$TEST_ISO" -n vm-check \
        -p '$6$rounds=4096$salt$fakehash' -o "$SEEDS_DIR"
    [ "$status" -eq 0 ]
    [ -f "$SEEDS_DIR/$SEED_FILE" ]
}

