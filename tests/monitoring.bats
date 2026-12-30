#!/usr/bin/env bats
# Tests for health-check.sh and the monitoring integrations.

load test_helper

setup() {
    setup_sandbox
    FAKEBIN="$SANDBOX/bin"
    mkdir -p "$FAKEBIN"
    export FAKEBIN
    # systemctl stub driven by STUB_ACTIVE / STUB_ENABLED / STUB_KNOWN
    cat > "$FAKEBIN/systemctl" <<'EOF'
#!/bin/bash
case "$1" in
  is-active)      [[ "${STUB_ACTIVE:-yes}" == "yes" ]] && exit 0 || exit 3 ;;
  is-enabled)     [[ "${STUB_ENABLED:-yes}" == "yes" ]] && exit 0 || exit 1 ;;
  list-unit-files) [[ "${STUB_KNOWN:-yes}" == "yes" ]] && exit 0 || exit 1 ;;
  show)           echo "Environment=SECRET_MODE=local" ;;
esac
exit 0
EOF
    chmod +x "$FAKEBIN/systemctl"
    export PATH="$FAKEBIN:$PATH"
}
teardown() { teardown_sandbox; }

# --------------------------------------------------------------------------
# health-check.sh
# --------------------------------------------------------------------------

hc() {
    run env PATH="$FAKEBIN:$HELPERS:$PATH" \
        PATCH_GREMLIN_NOTIFIER="$1" \
        PATCH_GREMLIN_SERVICE_DIR="$SANDBOX/systemd" \
        "${@:2}" \
        bash "$REPO_ROOT/health-check.sh"
}

install_fake_install() {
    mkdir -p "$SANDBOX/systemd" "$SANDBOX/bin"
    touch "$SANDBOX/systemd/update-notifier.service" \
          "$SANDBOX/systemd/update-notifier.timer"
    cat > "$SANDBOX/bin/notifier" <<EOF
#!/bin/bash
exit ${1:-0}
EOF
    chmod +x "$SANDBOX/bin/notifier"
}

@test "health-check: reports HEALTHY and exits 0 on a good install" {
    install_fake_install 0
    hc "$SANDBOX/bin/notifier"
    [ "$status" -eq 0 ]
    [[ "$output" == *"HEALTHY"* ]]
}

@test "health-check: does not abort on the first error - prints a summary" {
    # Regression: ((ERRORS++)) returns 1 when the counter goes 0->1, which
    # under `set -e` killed the script before it printed anything.
    hc "$SANDBOX/bin/missing-notifier"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Health Check Summary"* ]]
    [[ "$output" == *"CRITICAL"* ]]
}

@test "health-check: counts every missing file, not just the first" {
    hc "$SANDBOX/bin/missing-notifier"
    [ "$status" -eq 2 ]
    # notifier + service + timer = at least 3 errors
    errors=$(echo "$output" | sed -n 's/.*Errors: \([0-9]*\).*/\1/p' | tail -1)
    [ "$errors" -ge 3 ]
}

@test "health-check: inactive timer is a WARNING (exit 1), not CRITICAL" {
    install_fake_install 0
    hc "$SANDBOX/bin/notifier" STUB_ACTIVE=no STUB_KNOWN=yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"WARNING"* ]]
}

@test "health-check: never executes the notifier" {
    install_fake_install
    cat > "$SANDBOX/bin/notifier" <<'EOF'
#!/bin/bash
touch "${PATCH_GREMLIN_STATE_DIR}/notifier-ran"
exit 0
EOF
    chmod +x "$SANDBOX/bin/notifier"
    hc "$SANDBOX/bin/notifier"
    [ "$status" -eq 0 ]
    [ ! -e "$PATCH_GREMLIN_STATE_DIR/notifier-ran" ]
}

@test "health-check: hostile state is never evaluated" {
    install_fake_install 0
    mkdir -p "$PATCH_GREMLIN_STATE_DIR"
    cat > "$PATCH_GREMLIN_STATE_DIR/state" <<EOF
last_run_epoch=\$(touch $SANDBOX/pwned-health)
last_status=no-updates
EOF
    hc "$SANDBOX/bin/notifier"
    [ ! -e "$SANDBOX/pwned-health" ]
}

@test "health-check: --help works" {
    run bash "$REPO_ROOT/health-check.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage"* ]]
}

# --------------------------------------------------------------------------
# monitoring/nagios-check.sh
# --------------------------------------------------------------------------

nagios() {
    run env PATH="$FAKEBIN:$HELPERS:$PATH" \
        PATCH_GREMLIN_HEALTH_SCRIPT="$SANDBOX/bin/health" \
        PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        bash "$REPO_ROOT/monitoring/nagios-check.sh"
}

fake_health() {
    mkdir -p "$SANDBOX/bin"
    cat > "$SANDBOX/bin/health" <<EOF
#!/bin/bash
echo "health output"
exit $1
EOF
    chmod +x "$SANDBOX/bin/health"
}

fresh_state() {
    mkdir -p "$PATCH_GREMLIN_STATE_DIR"
    cat > "$PATCH_GREMLIN_STATE_DIR/state" <<EOF
last_run_epoch=$(date +%s)
last_status=no-updates
notification_sent=true
EOF
}

@test "nagios: propagates WARNING (exit 1) from the health script" {
    # Regression: \$? inside `if ! cmd; then` is the status of the negation
    # (always 0), so this check could only ever report UNKNOWN.
    fake_health 1
    fresh_state
    nagios
    [ "$status" -eq 1 ]
    [[ "$output" == WARNING* ]]
}

@test "nagios: propagates CRITICAL (exit 2) from the health script" {
    fake_health 2
    fresh_state
    nagios
    [ "$status" -eq 2 ]
    [[ "$output" == CRITICAL* ]]
}

@test "nagios: reports OK when healthy and recently run" {
    fake_health 0
    fresh_state
    nagios
    [ "$status" -eq 0 ]
    [[ "$output" == OK* ]]
}

@test "nagios: hostile state is never evaluated" {
    fake_health 0
    mkdir -p "$PATCH_GREMLIN_STATE_DIR"
    cat > "$PATCH_GREMLIN_STATE_DIR/state" <<EOF
last_run_epoch=\$(touch $SANDBOX/pwned-nagios)
last_status=no-updates
EOF
    nagios
    [ ! -e "$SANDBOX/pwned-nagios" ]
    [ "$status" -eq 1 ]
}

@test "nagios: warns when the last run is too old" {
    fake_health 0
    mkdir -p "$PATCH_GREMLIN_STATE_DIR"
    cat > "$PATCH_GREMLIN_STATE_DIR/state" <<EOF
last_run_epoch=$(( $(date +%s) - 300000 ))
last_status=no-updates
notification_sent=true
EOF
    nagios
    [ "$status" -eq 1 ]
    [[ "$output" == WARNING* ]]
}

@test "nagios: UNKNOWN when the health script is missing" {
    rm -f "$SANDBOX/bin/health"
    nagios
    [ "$status" -eq 3 ]
    [[ "$output" == UNKNOWN* ]]
}

# --------------------------------------------------------------------------
# monitoring/prometheus-exporter.sh
# --------------------------------------------------------------------------

@test "prometheus: emits well-formed metrics" {
    fake_health 0
    fresh_state
    run env PATH="$FAKEBIN:$HELPERS:$PATH" \
        PATCH_GREMLIN_HEALTH_SCRIPT="$SANDBOX/bin/health" \
        PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        bash "$REPO_ROOT/monitoring/prometheus-exporter.sh"
    [ "$status" -eq 0 ]
    # Every non-comment line must be exactly "metric_name <number>"
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" =~ ^[a-z_]+(\{[^}]*\})?\ -?[0-9]+(\.[0-9]+)?$ ]] || {
            echo "malformed metric line: [$line]" >&2
            return 1
        }
    done <<< "$output"
    [[ "$output" == *"patch_gremlin_health 1"* ]]
}

@test "prometheus: no duplicate metric values on a missing counter" {
    # Regression: `grep -c ... || echo 0` printed "0" twice, producing an
    # unparseable metric line.
    rm -rf "$PATCH_GREMLIN_STATE_DIR"
    fake_health 1
    run env PATH="$FAKEBIN:$HELPERS:$PATH" \
        PATCH_GREMLIN_HEALTH_SCRIPT="$SANDBOX/bin/health" \
        PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        bash "$REPO_ROOT/monitoring/prometheus-exporter.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"0
0"* ]]
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" =~ ^[a-z_]+(\{[^}]*\})?\ -?[0-9]+(\.[0-9]+)?$ ]] || return 1
    done <<< "$output"
}

@test "prometheus: hostile state is never evaluated" {
    fake_health 0
    mkdir -p "$PATCH_GREMLIN_STATE_DIR"
    cat > "$PATCH_GREMLIN_STATE_DIR/state" <<EOF
last_run_epoch=\$(touch $SANDBOX/pwned-prometheus)
last_status=\$(touch $SANDBOX/pwned-status)
pending_total=not-a-number
EOF
    run env PATH="$FAKEBIN:$HELPERS:$PATH" \
        PATCH_GREMLIN_HEALTH_SCRIPT="$SANDBOX/bin/health" \
        PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        bash "$REPO_ROOT/monitoring/prometheus-exporter.sh"
    [ "$status" -eq 0 ]
    [ ! -e "$SANDBOX/pwned-prometheus" ]
    [ ! -e "$SANDBOX/pwned-status" ]
    [[ "$output" == *"patch_gremlin_last_run_timestamp_seconds 0"* ]]
    [[ "$output" == *'patch_gremlin_status_info{status="unknown"} 1'* ]]
}

@test "prometheus textfile: writes required metrics atomically and unknown is one-hot" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    metric="$out/patch_gremlin.prom"; [ -f "$metric" ]
    grep -Fxq 'patch_gremlin_last_run_status{status="unknown"} 1' "$metric"
    grep -Fxq 'patch_gremlin_last_run_status{status="failed"} 0' "$metric"
    grep -Fq 'patch_gremlin_pending_packages{kind="proxmox"}' "$metric"
    grep -Fq 'node_reboot_required ' "$metric"
    [ -z "$(find "$out" -name '*.tmp.*' -print -quit)" ]
}

@test "prometheus textfile: output is readable by node_exporter" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"; chmod 755 "$out"
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$out/patch_gremlin.prom")" = 644 ]
}

@test "prometheus textfile: refuses a symlinked textfile directory" {
    mkdir -p "$SANDBOX/real-textfiles"
    ln -s "$SANDBOX/real-textfiles" "$SANDBOX/textfiles-link"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$SANDBOX/textfiles-link" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -ne 0 ]
    [ ! -e "$SANDBOX/real-textfiles/patch_gremlin.prom" ]
}

@test "prometheus textfile: refuses a symlinked output file" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    target="$SANDBOX/target"; printf 'unchanged\n' > "$target"
    ln -s "$target" "$out/patch_gremlin.prom"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -ne 0 ]
    [ "$(cat "$target")" = unchanged ]
}

@test "prometheus textfile: refuses a world-writable textfile directory" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"; chmod 777 "$out"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -ne 0 ]
    [ ! -e "$out/patch_gremlin.prom" ]
}

@test "prometheus textfile: hostile state is not executed" {
    mkdir -p "$PATCH_GREMLIN_STATE_DIR" "$SANDBOX/textfiles"
    printf 'last_status=$(touch %s)\n' "$SANDBOX/pwned-textfile" > "$PATCH_GREMLIN_STATE_DIR/state"
    chmod 600 "$PATCH_GREMLIN_STATE_DIR/state"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$SANDBOX/textfiles" bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]; [ ! -e "$SANDBOX/pwned-textfile" ]
    grep -Fxq 'patch_gremlin_last_run_status{status="unknown"} 1' "$SANDBOX/textfiles/patch_gremlin.prom"
}

@test "prometheus textfile: splits apt origins and held-back packages" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-simulation.txt" \
        PATCH_GREMLIN_APT_POLICY_FILE="$FIXTURES/apt-policy.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_pending_packages{kind="all"} 3' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_pending_packages{kind="security"} 1' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_pending_packages{kind="proxmox"} 1' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_held_back_packages 1' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: derives candidate origins strictly from apt policy" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    marker="$SANDBOX/policy-was-evaluated"
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-simulation-policy.txt" \
        PATCH_GREMLIN_APT_POLICY_FILE="$FIXTURES/apt-policy-proxmox.txt" \
        PATCH_GREMLIN_TEST_MARKER="$marker" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_pending_packages{kind="all"} 4' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_pending_packages{kind="security"} 1' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_pending_packages{kind="proxmox"} 1' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_held_back_packages 2' "$out/patch_gremlin.prom"
    [ ! -e "$marker" ]
}

@test "prometheus textfile: malformed policy never becomes a trusted origin" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    policy="$SANDBOX/policy"
    cat > "$policy" <<'EOF'
pve-manager:
  Candidate: 9.0.10
  Version table:
     9.0.10 500
        500 http://download.proxmox.com/debian/pve trixie/pve-no-subscription amd64 Packages extra
EOF
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-simulation-policy.txt" \
        PATCH_GREMLIN_APT_POLICY_FILE="$policy" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_pending_packages{kind="proxmox"} 0' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: reboot files emit boolean signals and package count" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    reboot="$SANDBOX/reboot-required"; pkgs="$SANDBOX/reboot-required.pkgs"
    printf 'restart required\n' > "$reboot"
    printf 'linux-image-amd64\nlibc6\n\n' > "$pkgs"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        PATCH_GREMLIN_APT_POLICY_FILE="$FIXTURES/apt-policy-proxmox.txt" \
        PATCH_GREMLIN_REBOOT_REQUIRED_FILE="$reboot" \
        PATCH_GREMLIN_REBOOT_REQUIRED_PKGS_FILE="$pkgs" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'node_reboot_required 1' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_reboot_required 1' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_reboot_required_packages 2' "$out/patch_gremlin.prom"
    [ -f "$reboot" ]; [ -f "$pkgs" ]
}

@test "prometheus textfile: absent reboot files emit zero and are not created" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    reboot="$SANDBOX/missing-reboot"; pkgs="$SANDBOX/missing-pkgs"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        PATCH_GREMLIN_APT_POLICY_FILE="$FIXTURES/apt-policy-proxmox.txt" \
        PATCH_GREMLIN_REBOOT_REQUIRED_FILE="$reboot" \
        PATCH_GREMLIN_REBOOT_REQUIRED_PKGS_FILE="$pkgs" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'node_reboot_required 0' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_reboot_required_packages 0' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_reboot_required_since_timestamp_seconds 0' "$out/patch_gremlin.prom"
    [ ! -e "$reboot" ]; [ ! -e "$pkgs" ]
}

@test "prometheus textfile: reboot_required_since emits mtime for regular file and 0 for symlink or future mtime" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    reboot="$SANDBOX/reboot-required"
    printf 'restart required\n' > "$reboot"
    touch -d '@1700000000' "$reboot"

    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        PATCH_GREMLIN_REBOOT_REQUIRED_FILE="$reboot" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq '# TYPE patch_gremlin_reboot_required_since_timestamp_seconds gauge' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_reboot_required_since_timestamp_seconds 1700000000' "$out/patch_gremlin.prom"

    # Future mtime must clamp to 0.
    future_ts=$(( $(date +%s) + 86400 ))
    touch -d "@${future_ts}" "$reboot"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        PATCH_GREMLIN_REBOOT_REQUIRED_FILE="$reboot" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_reboot_required_since_timestamp_seconds 0' "$out/patch_gremlin.prom"

    # Symlinked reboot-required must not be followed.
    ln -sf "$reboot" "$SANDBOX/reboot-link"
    touch -d '@1700000000' "$reboot"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        PATCH_GREMLIN_REBOOT_REQUIRED_FILE="$SANDBOX/reboot-link" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_reboot_required 0' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_reboot_required_since_timestamp_seconds 0' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: precheck and proxmox quorum metrics follow strict state parsing" {
    out="$SANDBOX/textfiles"; mkdir -p "$out" "$PATCH_GREMLIN_STATE_DIR"

    # No precheck file yet -> both metrics omitted.
    run env PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    refute grep -Fq 'patch_gremlin_precheck_ok' "$out/patch_gremlin.prom"
    refute grep -Fq 'patch_gremlin_proxmox_quorum' "$out/patch_gremlin.prom"

    # Non-clustered ok -> precheck_ok=1, proxmox_quorum omitted.
    cat > "$PATCH_GREMLIN_STATE_DIR/precheck" <<'EOF'
precheck_status=ok
precheck_reason=ok
precheck_epoch=1700000000
quorum_status=na
quorum_ok=na
EOF
    chmod 600 "$PATCH_GREMLIN_STATE_DIR/precheck"
    run env PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_precheck_ok 1' "$out/patch_gremlin.prom"
    refute grep -Fq 'patch_gremlin_proxmox_quorum' "$out/patch_gremlin.prom"

    # Clustered quorum lost -> precheck_ok=0 and proxmox_quorum=0.
    cat > "$PATCH_GREMLIN_STATE_DIR/precheck" <<EOF
precheck_status=blocked
precheck_reason=\$(touch $SANDBOX/pwned-precheck)
precheck_epoch=1700000000
quorum_status=lost
quorum_ok=0
EOF
    chmod 600 "$PATCH_GREMLIN_STATE_DIR/precheck"
    run env PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    [ ! -e "$SANDBOX/pwned-precheck" ]
    grep -Fxq 'patch_gremlin_precheck_ok 0' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_proxmox_quorum 0' "$out/patch_gremlin.prom"

    # World-writable precheck file is ignored.
    chmod 666 "$PATCH_GREMLIN_STATE_DIR/precheck"
    run env PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    refute grep -Fq 'patch_gremlin_precheck_ok' "$out/patch_gremlin.prom"
    refute grep -Fq 'patch_gremlin_proxmox_quorum' "$out/patch_gremlin.prom"

    # Symlinked precheck file is ignored.
    mv "$PATCH_GREMLIN_STATE_DIR/precheck" "$SANDBOX/precheck-real"
    chmod 600 "$SANDBOX/precheck-real"
    ln -s "$SANDBOX/precheck-real" "$PATCH_GREMLIN_STATE_DIR/precheck"
    run env PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    refute grep -Fq 'patch_gremlin_precheck_ok' "$out/patch_gremlin.prom"
}
