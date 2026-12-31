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

    # Provide hermetic APT list freshness fixtures by default so prometheus
    # textfile tests never depend on host /var/lib/apt state.
    APT_LISTS_DIR="$SANDBOX/apt-lists"
    APT_STAMP_FILE="$SANDBOX/apt-stamp"
    mkdir -p "$APT_LISTS_DIR"
    : > "$APT_LISTS_DIR/security.debian.org_debian-security_dists_bookworm-security_InRelease"
    printf 'Package: base-files\n' > "$APT_LISTS_DIR/security.debian.org_debian-security_dists_bookworm-security_main_binary-amd64_Packages"
    : > "$APT_STAMP_FILE"
    export PATCH_GREMLIN_APT_LISTS_DIR="$APT_LISTS_DIR"
    export PATCH_GREMLIN_APT_STAMP_FILE="$APT_STAMP_FILE"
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

    # An unrecognized or hostile Inst package token must never execute and must fail closed.
    hostile_sim="$SANDBOX/hostile-sim.txt"
    cp "$FIXTURES/apt-simulation-policy.txt" "$hostile_sim"
    printf '\nInst evil$(touch${IFS}$PATCH_GREMLIN_TEST_MARKER) [1] (2 Unknown:stable [amd64])\n' >>"$hostile_sim"
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$hostile_sim" \
        PATCH_GREMLIN_APT_POLICY_FILE="$FIXTURES/apt-policy-proxmox.txt" \
        PATCH_GREMLIN_TEST_MARKER="$marker" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    [ ! -e "$marker" ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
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
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"

    # When all pending packages have valid rows and pve-manager also carries a
    # malformed Proxmox line, the malformed line is never trusted.
    policy_valid="$SANDBOX/policy-valid"
    cat > "$policy_valid" <<'EOF'
base-files:
  Candidate: 13.8+deb13u2
  Version table:
     13.8+deb13u2 500
        500 http://deb.debian.org/debian trixie/main amd64 Packages
linux-libc-dev:
  Candidate: 6.12.57-1
  Version table:
     6.12.57-1 500
        500 http://security.debian.org/debian-security trixie-security/main amd64 Packages
hostile-name:
  Candidate: 2
  Version table:
     2 500
        500 http://deb.debian.org/debian trixie/main amd64 Packages
pve-manager:
  Candidate: 9.0.10
  Version table:
     9.0.10 500
        500 http://download.proxmox.com/debian/pve trixie/pve-no-subscription amd64 Packages extra
        500 http://deb.debian.org/debian trixie/main amd64 Packages
EOF
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-simulation-policy.txt" \
        PATCH_GREMLIN_APT_POLICY_FILE="$policy_valid" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 1' "$out/patch_gremlin.prom"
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
    empty_lists="$SANDBOX/empty-apt-lists"
    mkdir -p "$empty_lists"
    run env PATCH_GREMLIN_STATE_DIR="$PATCH_GREMLIN_STATE_DIR" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$empty_lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    [ ! -e "$SANDBOX/pwned-precheck" ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_held_back_packages' "$out/patch_gremlin.prom"
    grep -Fxq '# TYPE patch_gremlin_precheck_ok gauge' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_precheck_ok 0' "$out/patch_gremlin.prom"
    grep -Fxq '# TYPE patch_gremlin_proxmox_quorum gauge' "$out/patch_gremlin.prom"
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

@test "prometheus textfile: apt-list freshness uses older of stamp and oldest security release" {
    out="$SANDBOX/textfiles"; lists="$SANDBOX/fresh-lists"; stamp="$SANDBOX/fresh-stamp"
    mkdir -p "$out" "$lists"
    now="$(date +%s)"
    t_main=$((now - 900))
    t_sec_old=$((now - 600))
    t_sec_new=$((now - 300))
    t_stamp_newer=$((now - 200))
    t_stamp_older=$((now - 700))

    : > "$lists/deb.debian.org_debian_dists_bookworm_InRelease"
    : > "$lists/security.debian.org_debian-security_dists_bookworm-security_InRelease"
    : > "$lists/security.ubuntu.com_ubuntu_dists_noble-security_Release"
    printf 'Package: base-files\n' > "$lists/security.debian.org_debian-security_dists_bookworm-security_main_binary-amd64_Packages"
    : > "$stamp"
    touch -d "@$t_main" "$lists/deb.debian.org_debian_dists_bookworm_InRelease"
    touch -d "@$t_sec_old" "$lists/security.debian.org_debian-security_dists_bookworm-security_InRelease"
    touch -d "@$t_sec_new" "$lists/security.ubuntu.com_ubuntu_dists_noble-security_Release"
    touch -d "@$t_stamp_newer" "$stamp"

    # Security release (t_sec_old) is older than stamp (t_stamp_newer) and
    # preferred over even older non-security release (t_main).
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 1' "$out/patch_gremlin.prom"
    grep -Fxq "patch_gremlin_apt_lists_timestamp_seconds $t_sec_old" "$out/patch_gremlin.prom"
    age="$(awk '/^patch_gremlin_apt_lists_age_seconds / { print $2 }' "$out/patch_gremlin.prom")"
    [ "$age" -ge 599 ] && [ "$age" -le 660 ]

    # When stamp is older than the security release, effective timestamp is stamp.
    touch -d "@$t_stamp_older" "$stamp"
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 1' "$out/patch_gremlin.prom"
    grep -Fxq "patch_gremlin_apt_lists_timestamp_seconds $t_stamp_older" "$out/patch_gremlin.prom"
}

@test "prometheus textfile: missing stamp falls back to oldest release file" {
    out="$SANDBOX/textfiles"; lists="$SANDBOX/nonsec-lists"
    mkdir -p "$out" "$lists"
    now="$(date +%s)"
    t_old=$((now - 500))
    t_new=$((now - 100))
    : > "$lists/deb.debian.org_debian_dists_bookworm_InRelease"
    : > "$lists/deb.debian.org_debian_dists_bookworm-updates_Release"
    printf 'Package: base-files\n' > "$lists/deb.debian.org_debian_dists_bookworm_main_binary-amd64_Packages.lz4"
    touch -d "@$t_old" "$lists/deb.debian.org_debian_dists_bookworm_InRelease"
    touch -d "@$t_new" "$lists/deb.debian.org_debian_dists_bookworm-updates_Release"

    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 1' "$out/patch_gremlin.prom"
    grep -Fxq "patch_gremlin_apt_lists_timestamp_seconds $t_old" "$out/patch_gremlin.prom"
    grep -q '^patch_gremlin_apt_lists_age_seconds [0-9][0-9]*$' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: missing or empty apt lists fail closed and omit pending counts" {
    out="$SANDBOX/textfiles"; empty_lists="$SANDBOX/empty-lists"
    mkdir -p "$out" "$empty_lists"

    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$empty_lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_apt_lists_timestamp_seconds 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_apt_lists_age_seconds' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_held_back_packages' "$out/patch_gremlin.prom"
    grep -Fq 'node_reboot_required ' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_last_run_status{status="unknown"} 1' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: symlinked or future-dated apt lists and stamp fail closed" {
    out="$SANDBOX/textfiles"; real_lists="$SANDBOX/real-lists"
    mkdir -p "$out" "$real_lists"
    : > "$real_lists/security.debian.org_dists_bookworm-security_InRelease"
    printf 'Package: base-files\n' > "$real_lists/security.debian.org_dists_bookworm-security_main_binary-amd64_Packages"

    # Symlinked lists dir (both without and with trailing slash)
    ln -s "$real_lists" "$SANDBOX/lists-link"
    for bad_dir in "$SANDBOX/lists-link" "$SANDBOX/lists-link/" "$real_lists/"; do
        run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
            PATCH_GREMLIN_APT_LISTS_DIR="$bad_dir" \
            PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
            PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
            bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
        [ "$status" -eq 0 ]
        grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
        grep -Fxq 'patch_gremlin_apt_lists_timestamp_seconds 0' "$out/patch_gremlin.prom"
        refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
    done

    # Symlinked release file inside lists dir
    bad_lists="$SANDBOX/bad-lists"; mkdir -p "$bad_lists"
    : > "$SANDBOX/target-release"
    ln -s "$SANDBOX/target-release" "$bad_lists/security.debian.org_dists_bookworm-security_InRelease"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$bad_lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"

    # Future-dated release file (> now + 60)
    future_lists="$SANDBOX/future-lists"; mkdir -p "$future_lists"
    future_ts=$(( $(date +%s) + 3600 ))
    : > "$future_lists/security.debian.org_dists_bookworm-security_InRelease"
    printf 'Package: base-files\n' > "$future_lists/security.debian.org_dists_bookworm-security_main_binary-amd64_Packages"
    touch -d "@$future_ts" "$future_lists/security.debian.org_dists_bookworm-security_InRelease"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$future_lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_apt_lists_timestamp_seconds 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"

    # Symlinked stamp file
    : > "$SANDBOX/real-stamp"
    ln -s "$SANDBOX/real-stamp" "$SANDBOX/stamp-link"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$real_lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/stamp-link" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"

    # Future-dated stamp file
    touch -d "@$future_ts" "$SANDBOX/real-stamp"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$real_lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/real-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: failing apt-get -s upgrade fails closed and omits pending metrics" {
    out="$SANDBOX/textfiles"; badbin="$SANDBOX/badbin"
    mkdir -p "$out" "$badbin"
    cat > "$badbin/apt-get" <<'EOF'
#!/bin/bash
echo "E: dpkg was interrupted" >&2
exit 100
EOF
    chmod +x "$badbin/apt-get"

    run env PATH="$badbin:$PATH" \
        PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_held_back_packages' "$out/patch_gremlin.prom"
    grep -Fq 'patch_gremlin_apt_lists_timestamp_seconds ' "$out/patch_gremlin.prom"
    grep -Fq 'patch_gremlin_reboot_required ' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_last_run_status{status="unknown"} 1' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: failing apt-cache policy fails closed and omits pending metrics" {
    out="$SANDBOX/textfiles"; badbin="$SANDBOX/badbin-cache"
    mkdir -p "$out" "$badbin"
    cat > "$badbin/apt-cache" <<'EOF'
#!/bin/bash
echo "E: cache unreadable" >&2
exit 100
EOF
    chmod +x "$badbin/apt-cache"

    run env PATH="$badbin:$PATH" \
        PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-simulation.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_held_back_packages' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: empty or incomplete apt-cache policy output fails closed" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    empty_pol="$SANDBOX/empty-policy.txt"
    : > "$empty_pol"
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-simulation.txt" \
        PATCH_GREMLIN_APT_POLICY_FILE="$empty_pol" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_held_back_packages' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: invalid non-security release file fails closed alongside security release" {
    out="$SANDBOX/textfiles"; mixed="$SANDBOX/mixed-lists"
    mkdir -p "$out" "$mixed"
    : > "$mixed/security.debian.org_debian-security_dists_bookworm-security_InRelease"
    printf 'Package: base-files\n' > "$mixed/security.debian.org_debian-security_dists_bookworm-security_main_binary-amd64_Packages"
    : > "$SANDBOX/sym-target"
    ln -s "$SANDBOX/sym-target" "$mixed/deb.debian.org_debian_dists_bookworm_InRelease"

    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$mixed" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_apt_lists_timestamp_seconds 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: stale apt lists beyond max age fail closed while reporting age" {
    out="$SANDBOX/textfiles"; stale_lists="$SANDBOX/stale-lists"
    mkdir -p "$out" "$stale_lists"
    stale_ts=$(( $(date +%s) - 432000 ))
    : > "$stale_lists/security.debian.org_debian-security_dists_bookworm-security_InRelease"
    printf 'Package: base-files\n' > "$stale_lists/security.debian.org_debian-security_dists_bookworm-security_main_binary-amd64_Packages"
    touch -d "@$stale_ts" "$stale_lists/security.debian.org_debian-security_dists_bookworm-security_InRelease"

    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$stale_lists" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    grep -Fxq "patch_gremlin_apt_lists_timestamp_seconds $stale_ts" "$out/patch_gremlin.prom"
    grep -q '^patch_gremlin_apt_lists_age_seconds [0-9][0-9]*$' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_held_back_packages' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: missing, empty, or symlinked package indexes fail closed" {
    out="$SANDBOX/textfiles"; no_pkg="$SANDBOX/no-pkg-lists"
    mkdir -p "$out" "$no_pkg"
    : > "$no_pkg/security.debian.org_debian-security_dists_bookworm-security_InRelease"

    # Release file present without any *_Packages index must fail closed.
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$no_pkg" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"

    # Only a zero-byte *_Packages file must fail closed.
    : > "$no_pkg/security.debian.org_debian-security_dists_bookworm-security_main_binary-amd64_Packages"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$no_pkg" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"

    # Symlinked *_Packages file must fail closed even alongside a real one.
    printf 'Package: base-files\n' > "$no_pkg/security.debian.org_debian-security_dists_bookworm-security_main_binary-amd64_Packages"
    printf 'Package: curl\n' > "$SANDBOX/real-pkg"
    ln -s "$SANDBOX/real-pkg" "$no_pkg/deb.debian.org_debian_dists_bookworm_main_binary-amd64_Packages"
    run env PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_LISTS_DIR="$no_pkg" \
        PATCH_GREMLIN_APT_STAMP_FILE="$SANDBOX/no-such-stamp" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-empty.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 0' "$out/patch_gremlin.prom"
    refute grep -q '^patch_gremlin_pending_packages' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: classifies Ubuntu security and ESM origins alongside Debian and Proxmox" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    sim="$SANDBOX/ubuntu-sim.txt"
    pol="$SANDBOX/ubuntu-pol.txt"
    cat > "$sim" <<'EOF'
Inst pkg-sec-ubuntu [1.0] (1.1 Ubuntu:24.04/noble-security [amd64])
Inst pkg-ports-ubuntu [1.0] (1.1 Ubuntu:24.04/noble-security [arm64])
Inst pkg-archive-sec [1.0] (1.1 Ubuntu:22.04/jammy-security [amd64])
Inst pkg-esm-infra [1.0] (1.1 UbuntuESM:22.04/jammy-infra-security [amd64])
Inst pkg-esm-apps [1.0] (1.1 UbuntuESMApps:22.04/jammy-esm-apps [amd64])
Inst pkg-ubuntu-updates [1.0] (1.1 Ubuntu:24.04/noble-updates [amd64])
Inst pkg-debian-sec [1.0] (1.1 Debian-Security:12/bookworm-security [amd64])
Inst pkg-proxmox [1.0] (1.1 Proxmox:bookworm/pve-no-subscription [amd64])
EOF
    cat > "$pol" <<'EOF'
pkg-sec-ubuntu:
  Installed: 1.0
  Candidate: 1.1
  Version table:
     1.1 500
        500 http://archive.ubuntu.com/ubuntu noble-updates/main amd64 Packages
        500 http://security.ubuntu.com/ubuntu noble-security/main amd64 Packages
pkg-ports-ubuntu:
  Installed: 1.0
  Candidate: 1.1
  Version table:
     1.1 500
        500 http://ports.ubuntu.com/ubuntu-ports noble-security/main arm64 Packages
pkg-archive-sec:
  Installed: 1.0
  Candidate: 1.1
  Version table:
     1.1 500
        500 https://archive.ubuntu.com/ubuntu jammy-security/universe amd64 Packages
pkg-esm-infra:
  Installed: 1.0
  Candidate: 1.1
  Version table:
     1.1 510
        510 https://esm.ubuntu.com/infra/ubuntu jammy-infra-security/main amd64 Packages
pkg-esm-apps:
  Installed: 1.0
  Candidate: 1.1
  Version table:
     1.1 510
        510 https://esm.ubuntu.com/apps/ubuntu jammy-esm-apps/main amd64 Packages
pkg-ubuntu-updates:
  Installed: 1.0
  Candidate: 1.1
  Version table:
     1.1 500
        500 http://archive.ubuntu.com/ubuntu noble-updates/main amd64 Packages
 *** 1.0 500
        500 http://security.ubuntu.com/ubuntu noble-security/main amd64 Packages
        100 /var/lib/dpkg/status
pkg-debian-sec:
  Installed: 1.0
  Candidate: 1.1
  Version table:
     1.1 500
        500 http://security.debian.org/debian-security bookworm-security/main amd64 Packages
pkg-proxmox:
  Installed: 1.0
  Candidate: 1.1
  Version table:
     1.1 500
        500 https://download.proxmox.com/debian/pve bookworm/pve-no-subscription amd64 Packages
EOF
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$sim" \
        PATCH_GREMLIN_APT_POLICY_FILE="$pol" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'patch_gremlin_collector_success 1' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_pending_packages{kind="all"} 8' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_pending_packages{kind="security"} 6' "$out/patch_gremlin.prom"
    grep -Fxq 'patch_gremlin_pending_packages{kind="proxmox"} 1' "$out/patch_gremlin.prom"
}

@test "prometheus textfile: emits exactly one HELP and TYPE header per emitted metric" {
    out="$SANDBOX/textfiles"; mkdir -p "$out"
    run env PATCH_GREMLIN_STATE_DIR="$SANDBOX/missing" \
        PATCH_GREMLIN_TEXTFILE_DIR="$out" \
        PATCH_GREMLIN_APT_SIMULATION_FILE="$FIXTURES/apt-simulation.txt" \
        PATCH_GREMLIN_APT_POLICY_FILE="$FIXTURES/apt-policy.txt" \
        bash "$REPO_ROOT/monitoring/prometheus-textfile.sh"
    [ "$status" -eq 0 ]
    python3 - "$out/patch_gremlin.prom" <<'PY'
import re
import sys

helps = {}
types = {}
metrics = set()
with open(sys.argv[1], encoding="utf-8") as fh:
    for raw in fh:
        line = raw.rstrip("\n")
        if not line:
            continue
        m_help = re.match(r"^# HELP ([a-z_]+) .+$", line)
        if m_help:
            name = m_help.group(1)
            helps[name] = helps.get(name, 0) + 1
            continue
        m_type = re.match(r"^# TYPE ([a-z_]+) gauge$", line)
        if m_type:
            name = m_type.group(1)
            types[name] = types.get(name, 0) + 1
            continue
        m_val = re.match(r"^([a-z_]+)(\{[^}]*\})? -?[0-9]+(\.[0-9]+)?$", line)
        assert m_val, f"unexpected line: {line!r}"
        metrics.add(m_val.group(1))

assert metrics, "no metrics emitted"
assert set(helps.keys()) == metrics, f"HELP mismatch: {set(helps) ^ metrics}"
assert set(types.keys()) == metrics, f"TYPE mismatch: {set(types) ^ metrics}"
assert all(v == 1 for v in helps.values()), f"duplicate HELP: {helps}"
assert all(v == 1 for v in types.values()), f"duplicate TYPE: {types}"
PY
}
