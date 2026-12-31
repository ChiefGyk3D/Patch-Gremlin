#!/usr/bin/env bats
# Tests for setup-unattended-upgrades.sh, driven through PATCH_GREMLIN_ROOT
# so a full install is staged into a sandbox instead of the live system.

load test_helper

setup() {
    setup_sandbox
    ROOTDIR="$SANDBOX/root"
    mkdir -p "$ROOTDIR"
    export ROOTDIR
}
teardown() { teardown_sandbox; }

# Force the Debian branch regardless of the host running the suite. Without
# this every apt-path assertion below silently depended on the CI image's
# family, and they all failed on Fedora and Rocky.
install_debian() {
    run env PATH="$HELPERS:$PATH" \
        PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_NON_INTERACTIVE=true \
        PATCH_GREMLIN_OS_TYPE=debian \
        "$@" \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive
}

install_rhel() {
    run env PATH="$HELPERS:$PATH" \
        PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_NON_INTERACTIVE=true \
        PATCH_GREMLIN_OS_TYPE=rhel \
        "$@" \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive
}

base_env() {
    echo UPDATE_TYPE=security
    echo UPDATE_SCHEDULE=daily
    echo UPDATE_TIME=02:00
    echo SECRET_MODE=local
    echo VERBOSE_LOGGING=false
    echo AUTO_REBOOT=true
    echo LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
}

default_install() {
    # shellcheck disable=SC2046
    install_debian $(base_env) "$@"
}

# --------------------------------------------------------------------------
# CLI surface
# --------------------------------------------------------------------------

@test "setup: --help works without root" {
    run bash "$REPO_ROOT/setup-unattended-upgrades.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage"* ]]
    [[ "$output" == *"--non-interactive"* ]]
}

@test "setup: --version works" {
    run bash "$REPO_ROOT/setup-unattended-upgrades.sh" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ [0-9]+\.[0-9]+\.[0-9]+ ]]
}

@test "setup: unknown option exits 2" {
    run bash "$REPO_ROOT/setup-unattended-upgrades.sh" --bogus
    [ "$status" -eq 2 ]
}

@test "setup: proxmox profile uses a late drop-in and preserves the packaged conffile" {
    mkdir -p "$ROOTDIR/etc/apt/apt.conf.d"
    printf '%s\n' '// packaged sentinel' > "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=all UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:00 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -eq 0 ]
    grep -Fxq '// packaged sentinel' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
    config="$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox"
    [ -f "$config" ]
    [ "$(stat -c '%a' "$config")" = 644 ]
    grep -Fxq '#clear Unattended-Upgrade::Allowed-Origins;' "$config"
    grep -Fxq '#clear Unattended-Upgrade::Origins-Pattern;' "$config"
    grep -Fq 'origin=Debian,codename=${distro_codename}-security,label=Debian-Security' "$config"
    ! grep -Ei 'origin=.*(proxmox|pve-(enterprise|no-subscription))' "$config"
    grep -Fxq 'Unattended-Upgrade::Automatic-Reboot "false";' "$config"
    grep -Fxq 'Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";' "$config"
    grep -Fxq 'Unattended-Upgrade::Remove-Unused-Dependencies "false";' "$config"
    grep -Fxq 'Unattended-Upgrade::Remove-New-Unused-Dependencies "false";' "$config"
}

@test "setup: proxmox profile rejects non-Debian systems" {
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=rhel UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:00 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -ne 0 ]
    [[ "$output" == *"Debian"* ]]
    [ ! -e "$ROOTDIR/etc/dnf/automatic.conf" ]
}

@test "setup: stagger offsets the timer with no random overlap" {
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive \
        --profile proxmox --stagger-minutes 75 --stagger-index 2
    [ "$status" -eq 0 ]
    timer="$ROOTDIR/etc/systemd/system/apt-daily-upgrade.timer.d/patch-gremlin.conf"
    grep -Fxq 'OnCalendar=*-*-* 05:00:00' "$timer"
    grep -Fxq 'RandomizedDelaySec=0' "$timer"
    grep -Fxq 'OnCalendar=*-*-* 07:00:00' "$ROOTDIR/etc/systemd/system/update-notifier.timer"
    [ "$(stat -c '%a' "$timer")" = 644 ]
    [ -z "$(find "$(dirname "$timer")" -name '*.tmp.*' -print -quit)" ]
}

@test "setup: proxmox profile serializes clustered upgrades and constrains needrestart" {
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -eq 0 ]

    timer="$ROOTDIR/etc/systemd/system/apt-daily-upgrade.timer.d/patch-gremlin.conf"
    service="$ROOTDIR/etc/systemd/system/apt-daily-upgrade.service.d/patch-gremlin.conf"
    needrestart="$ROOTDIR/etc/needrestart/conf.d/99zz-patch-gremlin-proxmox.conf"
    lock="$ROOTDIR/usr/local/libexec/patch-gremlin-proxmox-lock"
    grep -Fxq 'Persistent=false' "$timer"
    grep -Fxq 'Environment=NEEDRESTART_MODE=l' "$service"
    grep -Fxq 'ExecCondition=/usr/local/libexec/patch-gremlin-proxmox-lock acquire' "$service"
    grep -Fxq 'ExecStopPost=/usr/local/libexec/patch-gremlin-proxmox-lock release' "$service"
    for unit in corosync pve-cluster pveproxy pvedaemon pvestatd; do
        grep -Fq "$unit" "$needrestart"
    done

    cluster_root="$(mktemp -d "$BATS_TEST_TMPDIR/cluster-lock.XXXXXX")"
    cluster_run_root="$(mktemp -d "$BATS_TEST_TMPDIR/cluster-run.XXXXXX")"
    mkdir -p "$cluster_root/priv"
    : > "$cluster_root/corosync.conf"
    run env INVOCATION_ID=inv-setup-1 PATCH_GREMLIN_PVE_ROOT="$cluster_root" \
        PATCH_GREMLIN_RUN_ROOT="$cluster_run_root" "$lock" acquire
    [ "$status" -eq 0 ]
    [ -f "$cluster_root/priv/patch-gremlin-upgrade.lock/created" ]
    run env INVOCATION_ID=inv-setup-2 PATCH_GREMLIN_PVE_ROOT="$cluster_root" \
        PATCH_GREMLIN_RUN_ROOT="$cluster_run_root" "$lock" acquire
    [ "$status" -ne 0 ]
    [[ "$output" == *"another cluster node"* ]]
    run env INVOCATION_ID=inv-setup-1 PATCH_GREMLIN_PVE_ROOT="$cluster_root" \
        PATCH_GREMLIN_RUN_ROOT="$cluster_run_root" "$lock" release
    [ "$status" -eq 0 ]
    [ ! -e "$cluster_root/priv/patch-gremlin-upgrade.lock" ]

    mkdir "$cluster_root/priv/patch-gremlin-upgrade.lock"
    printf '1\n' > "$cluster_root/priv/patch-gremlin-upgrade.lock/created"
    run env INVOCATION_ID=inv-setup-3 PATCH_GREMLIN_PVE_ROOT="$cluster_root" \
        PATCH_GREMLIN_RUN_ROOT="$cluster_run_root" "$lock" acquire
    [ "$status" -eq 0 ]
    [[ "$output" == *"stale"* ]]
    run env INVOCATION_ID=inv-setup-3 PATCH_GREMLIN_PVE_ROOT="$cluster_root" \
        PATCH_GREMLIN_RUN_ROOT="$cluster_run_root" "$lock" release
    [ "$status" -eq 0 ]

    noncluster_root="$(mktemp -d "$BATS_TEST_TMPDIR/noncluster-lock.XXXXXX")"
    run env PATCH_GREMLIN_PVE_ROOT="$noncluster_root" \
        PATCH_GREMLIN_RUN_ROOT="$cluster_run_root" "$lock" acquire
    [ "$status" -eq 0 ]
    [[ "$output" == *"not clustered"* ]]
    : > "$noncluster_root/corosync.conf"
    run env PATCH_GREMLIN_PVE_ROOT="$noncluster_root" \
        PATCH_GREMLIN_RUN_ROOT="$cluster_run_root" "$lock" acquire
    [ "$status" -ne 0 ]
    [[ "$output" == *"lock path is absent"* ]]
    [[ "$output" == *"refusing unserialized upgrade"* ]]

    proxmox_root="$ROOTDIR"
    ROOTDIR="$(mktemp -d "$BATS_TEST_TMPDIR/default-profile.XXXXXX")"
    export ROOTDIR
    default_install
    [ "$status" -eq 0 ]
    refute grep -Fq 'Persistent=false' \
        "$ROOTDIR/etc/systemd/system/apt-daily-upgrade.timer.d/patch-gremlin.conf"
    [ ! -e "$ROOTDIR/etc/needrestart/conf.d/99zz-patch-gremlin-proxmox.conf" ]
    ROOTDIR="$proxmox_root"
    export ROOTDIR
}

stage_proxmox_lock_helper() {
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -eq 0 ]
}

@test "setup: proxmox lock is reacquired after its owner crashes and the stale age passes" {
    stage_proxmox_lock_helper

    lock="$ROOTDIR/usr/local/libexec/patch-gremlin-proxmox-lock"
    cluster_root="$(mktemp -d "$BATS_TEST_TMPDIR/crashed-cluster-lock.XXXXXX")"
    first_boot_root="$(mktemp -d "$BATS_TEST_TMPDIR/node-a-first-boot.XXXXXX")"
    rebooted_root="$(mktemp -d "$BATS_TEST_TMPDIR/node-a-rebooted.XXXXXX")"
    mkdir -p "$cluster_root/priv"
    : > "$cluster_root/corosync.conf"

    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$first_boot_root" \
        "$lock" acquire
    [ "$status" -eq 0 ]
    owner_before="$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")"
    [[ "$owner_before" == node-a:* ]]
    rm -f "$first_boot_root/patch-gremlin-proxmox-lock.marker"
    printf '%s\n' "$(( $(date +%s) - 86401 ))" \
        > "$cluster_root/priv/patch-gremlin-upgrade.lock/created"

    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$rebooted_root" \
        "$lock" acquire
    [ "$status" -eq 0 ]
    owner_after="$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")"
    [[ "$owner_after" == node-a:* ]]
    [ "$owner_after" != "$owner_before" ]
    [[ "$output" == *"previous owner $owner_before"* ]]
    [[ "$output" == *"new owner $owner_after"* ]]
}

@test "setup: proxmox live lock held by another node stays refused" {
    stage_proxmox_lock_helper

    lock="$ROOTDIR/usr/local/libexec/patch-gremlin-proxmox-lock"
    cluster_root="$(mktemp -d "$BATS_TEST_TMPDIR/live-cluster-lock.XXXXXX")"
    node_a_root="$(mktemp -d "$BATS_TEST_TMPDIR/node-a-run.XXXXXX")"
    node_b_root="$(mktemp -d "$BATS_TEST_TMPDIR/node-b-run.XXXXXX")"
    mkdir -p "$cluster_root/priv"
    : > "$cluster_root/corosync.conf"

    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$node_a_root" \
        "$lock" acquire
    [ "$status" -eq 0 ]
    owner_before="$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")"

    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-b \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$node_b_root" \
        "$lock" acquire
    [ "$status" -ne 0 ]
    [ "$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")" = "$owner_before" ]
}

@test "setup: proxmox owning node releases its lock after its marker is lost" {
    stage_proxmox_lock_helper

    lock="$ROOTDIR/usr/local/libexec/patch-gremlin-proxmox-lock"
    cluster_root="$(mktemp -d "$BATS_TEST_TMPDIR/owner-release-lock.XXXXXX")"
    node_a_root="$(mktemp -d "$BATS_TEST_TMPDIR/node-a-run.XXXXXX")"
    mkdir -p "$cluster_root/priv"
    : > "$cluster_root/corosync.conf"

    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a INVOCATION_ID=inv-marker-lost \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$node_a_root" \
        "$lock" acquire
    [ "$status" -eq 0 ]
    rm -f "$node_a_root/patch-gremlin-proxmox-lock.marker"

    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a INVOCATION_ID=inv-marker-lost \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$node_a_root" \
        "$lock" release
    [ "$status" -eq 0 ]
    [ ! -e "$cluster_root/priv/patch-gremlin-upgrade.lock" ]
    [ ! -e "$node_a_root/patch-gremlin-proxmox-lock.marker" ]
}

@test "setup: proxmox node cannot release another node's live lock" {
    stage_proxmox_lock_helper

    lock="$ROOTDIR/usr/local/libexec/patch-gremlin-proxmox-lock"
    cluster_root="$(mktemp -d "$BATS_TEST_TMPDIR/foreign-release-lock.XXXXXX")"
    node_a_root="$(mktemp -d "$BATS_TEST_TMPDIR/node-a-run.XXXXXX")"
    node_b_root="$(mktemp -d "$BATS_TEST_TMPDIR/node-b-run.XXXXXX")"
    mkdir -p "$cluster_root/priv"
    : > "$cluster_root/corosync.conf"

    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$node_a_root" \
        "$lock" acquire
    [ "$status" -eq 0 ]
    owner_before="$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")"

    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-b \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$node_b_root" \
        "$lock" release
    [ "$status" -eq 0 ]
    [ -d "$cluster_root/priv/patch-gremlin-upgrade.lock" ]
    [ "$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")" = "$owner_before" ]
}

@test "setup: proxmox profile verifies the final effective APT security policy" {
    mkdir -p "$ROOTDIR/etc/apt/apt.conf.d"
    cat > "$ROOTDIR/etc/apt/apt.conf.d/98-hostile-earlier" <<'EOF'
Unattended-Upgrade::Origins-Pattern { "origin=Proxmox"; };
Unattended-Upgrade::Automatic-Reboot "true";
APT::Get::AllowUnauthenticated "true";
EOF
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -eq 0 ]
    [[ "$output" == *"Effective Proxmox unattended-upgrades policy:"* ]]
    [[ "$output" == *'origin=Debian,codename=${distro_codename}-security'* ]]
    [[ "$output" != *'origin=Proxmox'* ]]
    config="$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox"
    [ -f "$config" ]
    grep -Fxq 'APT::Get::AllowUnauthenticated "false";' "$config"
    [ ! -e "$ROOTDIR/etc/apt/apt.conf.d/52patch-gremlin-proxmox" ]

    cat > "$ROOTDIR/etc/apt/apt.conf.d/99zzz-hostile-later" <<'EOF'
Unattended-Upgrade::Origins-Pattern { "origin=Proxmox"; };
EOF
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -ne 0 ]
    [[ "$output" == *"effective unattended-upgrades origins are not limited to Debian security"* ]]

    proxmox_root="$ROOTDIR"
    ROOTDIR="$(mktemp -d "$BATS_TEST_TMPDIR/default-apt.XXXXXX")"
    export ROOTDIR
    default_install
    [ "$status" -eq 0 ]
    [[ "$output" != *"Effective Proxmox unattended-upgrades policy:"* ]]
    ROOTDIR="$proxmox_root"
    export ROOTDIR
}

@test "setup: proxmox policy rejects a later .conf fragment" {
    mkdir -p "$ROOTDIR/etc/apt/apt.conf.d"
    cat > "$ROOTDIR/etc/apt/apt.conf.d/99zzz-hostile.conf" <<'EOF'
Unattended-Upgrade::Allowed-Origins { "Debian:stable"; };
EOF

    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -ne 0 ]
    [[ "$output" == *"effective unattended-upgrades Allowed-Origins is not empty"* ]]
}

@test "setup: proxmox policy rejects effective Allowed-Origins entries" {
    mkdir -p "$ROOTDIR/etc/apt/apt.conf.d"
    cat > "$ROOTDIR/etc/apt/apt.conf.d/99zzz-hostile" <<'EOF'
Unattended-Upgrade::Allowed-Origins { "Debian:stable"; };
EOF

    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -ne 0 ]
    [[ "$output" == *"effective unattended-upgrades Allowed-Origins is not empty"* ]]
}

@test "setup: stagger validates pairs, minimum spacing, and daily range" {
    for args in '--stagger-minutes 60' '--stagger-index 1' \
        '--stagger-minutes sixty --stagger-index 1' \
        '--stagger-minutes 59 --stagger-index 1' \
        '--stagger-minutes 800 --stagger-index 2'; do
        # shellcheck disable=SC2086
        run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
            PATCH_GREMLIN_OS_TYPE=debian bash "$REPO_ROOT/setup-unattended-upgrades.sh" \
            --non-interactive --profile proxmox $args
        [ "$status" -eq 2 ]
        [[ "$output" == *"stagger"* ]]
    done
}

# --------------------------------------------------------------------------
# Regression: weekly preset without UPDATE_DAY
# --------------------------------------------------------------------------

@test "setup: weekly schedule without UPDATE_DAY does not abort" {
    # Used to die with "UPDATE_DAY: unbound variable" mid-install, after the
    # apt config had already been rewritten.
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=weekly UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    [[ "$output" != *"unbound variable"* ]]
    grep -q 'OnCalendar=Sat \*-\*-\* 02:00:00' \
        "$ROOTDIR/etc/systemd/system/apt-daily-upgrade.timer.d/patch-gremlin.conf"
}

@test "setup: weekly schedule honours an explicit UPDATE_DAY" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=weekly UPDATE_DAY=Wed \
        UPDATE_TIME=05:15 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q 'OnCalendar=Wed \*-\*-\* 05:15:00' \
        "$ROOTDIR/etc/systemd/system/apt-daily-upgrade.timer.d/patch-gremlin.conf"
}

# --------------------------------------------------------------------------
# Preset validation
# --------------------------------------------------------------------------

@test "setup: rejects a malformed UPDATE_TIME instead of writing it into a unit" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME="25:99" \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"UPDATE_TIME"* ]]
    [ ! -f "$ROOTDIR/etc/systemd/system/apt-daily-upgrade.timer.d/patch-gremlin.conf" ]
}

@test "setup: rejects an injection attempt in UPDATE_TIME" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME='02:00
ExecStart=/bin/evil' \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
}

@test "setup: rejects a bad UPDATE_DAY" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=weekly UPDATE_DAY=Funday \
        UPDATE_TIME=02:00 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"UPDATE_DAY"* ]]
}

@test "setup: rejects a bad UPDATE_TYPE" {
    install_debian UPDATE_TYPE=everything UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"UPDATE_TYPE"* ]]
}

# --------------------------------------------------------------------------
# Non-interactive completeness
# --------------------------------------------------------------------------

@test "setup: local mode with no endpoints fails fast instead of hanging on a prompt" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true
    [ "$status" -ne 0 ]
    [[ "$output" == *"LOCAL_"* ]]
}

@test "setup: doppler mode without a token fails fast" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=doppler VERBOSE_LOGGING=false AUTO_REBOOT=true
    [ "$status" -ne 0 ]
    [[ "$output" == *"DOPPLER_TOKEN"* ]]
}

@test "setup: a full non-interactive local install succeeds" {
    default_install
    [ "$status" -eq 0 ]
    [ -f "$ROOTDIR/usr/local/bin/update-notifier.sh" ]
    [ -f "$ROOTDIR/etc/systemd/system/update-notifier.service" ]
    [ -f "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]
}

@test "setup: unset AUTO_REBOOT is false in non-interactive mode" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q 'Automatic-Reboot "false"' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
    refute grep -q 'Automatic-Reboot "true"' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
}

# --------------------------------------------------------------------------
# Security
# --------------------------------------------------------------------------

@test "setup: secrets file is mode 600" {
    default_install
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$ROOTDIR/etc/update-notifier/secrets.conf")" = "600" ]
}

@test "setup: doppler token lands in a 600 env file, never in the unit" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=doppler DOPPLER_TOKEN=dp.st.SECRETVALUE \
        VERBOSE_LOGGING=false AUTO_REBOOT=true
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$ROOTDIR/etc/update-notifier/env")" = "600" ]
    grep -q 'DOPPLER_TOKEN=dp.st.SECRETVALUE' "$ROOTDIR/etc/update-notifier/env"
    # The token must not appear in any world-readable file.
    ! grep -rl 'dp.st.SECRETVALUE' "$ROOTDIR/etc/systemd" 2>/dev/null
    ! grep -rl 'dp.st.SECRETVALUE' "$ROOTDIR/etc/apt" 2>/dev/null
}

@test "setup: no world-readable file anywhere contains the token" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=doppler DOPPLER_TOKEN=dp.st.LEAKCANARY \
        VERBOSE_LOGGING=false AUTO_REBOOT=true
    [ "$status" -eq 0 ]
    while IFS= read -r f; do
        mode="$(stat -c '%a' "$f")"
        if [[ "${mode: -1}" =~ [4567] ]] && grep -q 'dp.st.LEAKCANARY' "$f" 2>/dev/null; then
            echo "token leaked into world-readable $f (mode $mode)" >&2
            return 1
        fi
    done < <(find "$ROOTDIR" -type f)
}

@test "setup: config.sh command substitution is refused, not executed" {
    cat > "$SANDBOX/config.sh" <<'EOF'
export DOPPLER_DISCORD_SECRET="$(touch /tmp/pg-pwned-$$)"
export DOPPLER_SLACK_SECRET="LEGIT_NAME"
EOF
    cp "$REPO_ROOT/setup-unattended-upgrades.sh" "$SANDBOX/setup.sh"
    cp "$REPO_ROOT/update-notifier.sh" "$SANDBOX/update-notifier.sh"
    cp "$REPO_ROOT/health-check.sh" "$SANDBOX/health-check.sh"
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_NON_INTERACTIVE=true \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$SANDBOX/setup.sh" --non-interactive
    [ "$status" -eq 0 ]
    [[ "$output" == *"shell metacharacters"* ]]
    # The legitimate value still loaded.
    [[ "$output" == *"Loaded"* ]]
}

# --------------------------------------------------------------------------
# Generated configuration
# --------------------------------------------------------------------------

@test "setup: reboot time is derived from UPDATE_TIME, not hardcoded 03:00" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=04:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q 'Automatic-Reboot-Time "05:00"' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
}

@test "setup: reboot time wraps past midnight" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=23:30 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q 'Automatic-Reboot-Time "00:30"' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
}

@test "setup: Automatic-Reboot-WithUsers defaults to false" {
    default_install
    [ "$status" -eq 0 ]
    grep -q 'Automatic-Reboot-WithUsers "false"' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
}

@test "setup: security-only mode includes Ubuntu ESM origins" {
    default_install
    [ "$status" -eq 0 ]
    grep -q 'UbuntuESMApps' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
    grep -q 'UbuntuESM,' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
}

@test "setup: security-only mode excludes non-security origins" {
    default_install
    [ "$status" -eq 0 ]
    ! grep -q 'archive=${distro_codename}-updates' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
}

@test "setup: 'all' mode includes the updates origins" {
    install_debian UPDATE_TYPE=all UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q 'archive=${distro_codename}-updates' "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
}

# --------------------------------------------------------------------------
# Units and hooks
# --------------------------------------------------------------------------

@test "setup: notification hangs off the upgrade unit, not a racing timer" {
    default_install
    [ "$status" -eq 0 ]
    drop_in="$ROOTDIR/etc/systemd/system/apt-daily-upgrade.service.d/patch-gremlin.conf"
    [ -f "$drop_in" ]
    [ "$(stat -c '%a' "$drop_in")" = "644" ]
    grep -Fxq 'ExecStartPost=-/usr/bin/systemctl start --no-block update-notifier.service' "$drop_in"
    ! grep -Fq 'ExecStartPost=-/usr/local/bin/update-notifier.sh' "$drop_in"
}

@test "setup: writes no Dpkg::Post-Invoke hook" {
    # The v1 hook fired after EVERY dpkg invocation, so `apt install htop`
    # sent a notification, and it ran apt inside an in-progress transaction.
    default_install
    [ "$status" -eq 0 ]
    [ ! -f "$ROOTDIR/etc/apt/apt.conf.d/99patch-gremlin-notification" ]
}

@test "setup: removes a legacy v1 APT hook on upgrade" {
    mkdir -p "$ROOTDIR/etc/apt/apt.conf.d"
    echo 'Dpkg::Post-Invoke { "... DOPPLER_TOKEN=dp.st.old ..."; };' \
        > "$ROOTDIR/etc/apt/apt.conf.d/99patch-gremlin-notification"
    default_install
    [ "$status" -eq 0 ]
    [ ! -f "$ROOTDIR/etc/apt/apt.conf.d/99patch-gremlin-notification" ]
    [[ "$output" == *"legacy APT"* ]]
}

@test "setup: timer has no Requires= in [Unit]" {
    # Requires= there makes systemd start the service the moment the timer
    # starts, firing a notification on every boot.
    default_install
    [ "$status" -eq 0 ]
    ! grep -q '^Requires=' "$ROOTDIR/etc/systemd/system/update-notifier.timer"
    grep -q '^Unit=update-notifier.service' "$ROOTDIR/etc/systemd/system/update-notifier.timer"
}

@test "setup: heartbeat timer is disabled by default" {
    default_install
    [ "$status" -eq 0 ]
    grep -q 'systemctl disable update-notifier.timer' "$ROOTDIR/systemctl.log"
}

@test "setup: heartbeat timer can be enabled and is offset from the upgrade window" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true ENABLE_HEARTBEAT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q 'OnCalendar=\*-\*-\* 04:00:00' "$ROOTDIR/etc/systemd/system/update-notifier.timer"
    grep -q 'systemctl enable --now update-notifier.timer' "$ROOTDIR/systemctl.log"
}

@test "setup: new observability backends are disabled by default" {
    default_install
    [ "$status" -eq 0 ]
    [ ! -e "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.timer" ]
    ! grep -q '^PATCH_GREMLIN_EVENTS_FILE=/var/log' "$ROOTDIR/etc/update-notifier/env"
}

@test "setup: explicit Prometheus and events opt-in installs exact settings" {
    default_install ENABLE_PROMETHEUS=true ENABLE_EVENTS=true \
        PROMETHEUS_TEXTFILE_DIR=/var/lib/node_exporter/textfile_collector \
        EVENTS_FILE=/var/log/patch-gremlin/events.jsonl EVENTS_MAX_BYTES=2048
    [ "$status" -eq 0 ]
    [ -x "$ROOTDIR/usr/local/bin/patch-gremlin-prometheus-textfile.sh" ]
    [ -d "$ROOTDIR/var/lib/node_exporter/textfile_collector" ]
    [ ! -L "$ROOTDIR/var/lib/node_exporter/textfile_collector" ]
    [ "$(stat -c '%a' "$ROOTDIR/var/lib/node_exporter/textfile_collector")" = "755" ]
    [ -d "$ROOTDIR/var/log/patch-gremlin" ]
    [ ! -L "$ROOTDIR/var/log/patch-gremlin" ]
    [ "$(stat -c '%a' "$ROOTDIR/var/log/patch-gremlin")" = "750" ]
    grep -Fq 'OnUnitActiveSec=5min' "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.timer"
    grep -Fxq 'ProtectSystem=strict' "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.service"
    grep -Fxq 'ReadWritePaths=/var/lib/node_exporter/textfile_collector' "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.service"
    grep -Fxq 'PrivateTmp=true' "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.service"
    grep -Fxq 'NoNewPrivileges=true' "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.service"
    grep -Fxq 'ProtectHome=true' "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.service"
    grep -Fxq 'PATCH_GREMLIN_EVENTS_FILE=/var/log/patch-gremlin/events.jsonl' "$ROOTDIR/etc/update-notifier/env"
    grep -Fq 'ReadWritePaths=/var/lib/patch-gremlin /run /var/log/patch-gremlin' "$ROOTDIR/etc/systemd/system/update-notifier.service"
}

@test "setup: refuses symlinked PROMETHEUS_TEXTFILE_DIR and EVENTS_FILE parent directory" {
    mkdir -p "$ROOTDIR/var/lib/node_exporter" "$SANDBOX/prom-real"
    ln -s "$SANDBOX/prom-real" "$ROOTDIR/var/lib/node_exporter/textfile_collector"
    default_install ENABLE_PROMETHEUS=true \
        PROMETHEUS_TEXTFILE_DIR=/var/lib/node_exporter/textfile_collector
    [ "$status" -ne 0 ]
    [[ "$output" == *"symlink"* ]]
    [ ! -e "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.service" ]

    rm -f "$ROOTDIR/var/lib/node_exporter/textfile_collector"
    mkdir -p "$ROOTDIR/var/log" "$SANDBOX/events-real"
    ln -s "$SANDBOX/events-real" "$ROOTDIR/var/log/patch-gremlin"
    default_install ENABLE_EVENTS=true \
        EVENTS_FILE=/var/log/patch-gremlin/events.jsonl
    [ "$status" -ne 0 ]
    [[ "$output" == *"symlink"* ]]
    [ ! -e "$ROOTDIR/etc/systemd/system/update-notifier.service" ]
}

@test "setup: refuses writable or sticky events parent, writable target, and oversized EVENTS_MAX_BYTES" {
    mkdir -p "$ROOTDIR/var/log/patch-gremlin"
    chmod 777 "$ROOTDIR/var/log/patch-gremlin"
    default_install ENABLE_EVENTS=true EVENTS_FILE=/var/log/patch-gremlin/events.jsonl
    [ "$status" -ne 0 ]
    [[ "$output" == *"unsafe permissions"* ]]

    chmod 750 "$ROOTDIR/var/log/patch-gremlin"
    : > "$ROOTDIR/var/log/patch-gremlin/events.jsonl"
    chmod 666 "$ROOTDIR/var/log/patch-gremlin/events.jsonl"
    default_install ENABLE_EVENTS=true EVENTS_FILE=/var/log/patch-gremlin/events.jsonl
    [ "$status" -ne 0 ]
    [[ "$output" == *"unsafe permissions"* ]]

    chmod 600 "$ROOTDIR/var/log/patch-gremlin/events.jsonl"
    default_install ENABLE_EVENTS=true EVENTS_FILE=/var/log/patch-gremlin/events.jsonl \
        EVENTS_MAX_BYTES=18446744073709551616
    [ "$status" -ne 0 ]
    [[ "$output" == *"EVENTS_MAX_BYTES"* ]]
}

@test "setup: refuses root '/' and dot path segments in PROMETHEUS_TEXTFILE_DIR and EVENTS_FILE" {
    default_install ENABLE_PROMETHEUS=true PROMETHEUS_TEXTFILE_DIR=/
    [ "$status" -ne 0 ]
    [[ "$output" == *"must not be '/'"* ]]
    [ ! -e "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.service" ]

    default_install ENABLE_PROMETHEUS=true PROMETHEUS_TEXTFILE_DIR=///
    [ "$status" -ne 0 ]
    [[ "$output" == *"must not be '/'"* ]]

    default_install ENABLE_EVENTS=true EVENTS_FILE=/events.jsonl
    [ "$status" -ne 0 ]
    [[ "$output" == *"must not be '/'"* ]]
    [ ! -e "$ROOTDIR/etc/systemd/system/update-notifier.service" ]

    default_install ENABLE_PROMETHEUS=true \
        PROMETHEUS_TEXTFILE_DIR=/var/lib/./node_exporter/textfile_collector
    [ "$status" -ne 0 ]
    [[ "$output" == *"path segments"* ]]

    default_install ENABLE_PROMETHEUS=true \
        PROMETHEUS_TEXTFILE_DIR=/var/lib/node_exporter/.
    [ "$status" -ne 0 ]
    [[ "$output" == *"path segments"* ]]

    default_install ENABLE_EVENTS=true \
        EVENTS_FILE=/var/log/./patch-gremlin/events.jsonl
    [ "$status" -ne 0 ]
    [[ "$output" == *"path segments"* ]]
}

@test "setup: refuses non-sticky group-writable ancestors while allowing sticky or stock /var/log" {
    mkdir -p "$ROOTDIR/opt/untrusted"
    if [[ $EUID -eq 0 ]]; then
        chgrp 65534 "$ROOTDIR/opt/untrusted"
    fi
    chmod 775 "$ROOTDIR/opt/untrusted"
    default_install ENABLE_EVENTS=true EVENTS_FILE=/opt/untrusted/patch-gremlin/events.jsonl
    [ "$status" -ne 0 ]
    [[ "$output" == *"unsafe permissions"* ]]

    # Sticky bit protects child entries in a group-writable ancestor.
    chmod 1775 "$ROOTDIR/opt/untrusted"
    default_install ENABLE_EVENTS=true EVENTS_FILE=/opt/untrusted/patch-gremlin/events.jsonl
    [ "$status" -eq 0 ]

    if [[ $EUID -eq 0 ]]; then
        # Root-owned gid 0 group-writable ancestor is permitted.
        mkdir -p "$ROOTDIR/opt/rootgrp"
        chgrp 0 "$ROOTDIR/opt/rootgrp"
        chmod 775 "$ROOTDIR/opt/rootgrp"
        default_install ENABLE_EVENTS=true EVENTS_FILE=/opt/rootgrp/patch-gremlin/events.jsonl
        [ "$status" -eq 0 ]

        # Ubuntu stock root:adm (or root:syslog) /var/log is permitted as ancestor.
        if getent group adm >/dev/null 2>&1; then
            mkdir -p "$ROOTDIR/var/log"
            chgrp adm "$ROOTDIR/var/log"
            chmod 775 "$ROOTDIR/var/log"
            default_install ENABLE_EVENTS=true EVENTS_FILE=/var/log/patch-gremlin/events.jsonl
            [ "$status" -eq 0 ]
        fi

        # Non-stock group on /var/log is still refused.
        mkdir -p "$ROOTDIR/var/log"
        chgrp 65534 "$ROOTDIR/var/log"
        chmod 775 "$ROOTDIR/var/log"
        default_install ENABLE_EVENTS=true EVENTS_FILE=/var/log/patch-gremlin/events.jsonl
        [ "$status" -ne 0 ]
        [[ "$output" == *"unsafe permissions"* ]]
    fi
}

@test "setup: requires python3 when ENABLE_EVENTS=true" {
    nopy_bin="$SANDBOX/nopy-bin"
    mkdir -p "$nopy_bin"
    for d in /usr/bin /bin; do
        [[ -d "$d" ]] || continue
        for tool in "$d"/*; do
            [[ -x "$tool" ]] || continue
            name="${tool##*/}"
            [[ "$name" == python3* ]] && continue
            [[ -e "$nopy_bin/$name" || -L "$nopy_bin/$name" ]] || ln -s "$tool" "$nopy_bin/$name"
        done
    done
    run env PATH="$HELPERS:$nopy_bin" \
        PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_NON_INTERACTIVE=true \
        PATCH_GREMLIN_OS_TYPE=debian \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        ENABLE_EVENTS=true EVENTS_FILE=/var/log/patch-gremlin/events.jsonl \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive
    [ "$status" -ne 0 ]
    [[ "$output" == *"python3"* ]]
    [ ! -e "$ROOTDIR/etc/systemd/system/update-notifier.service" ]

    run env PATH="$HELPERS:$nopy_bin" \
        PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_NON_INTERACTIVE=true \
        PATCH_GREMLIN_OS_TYPE=debian \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        ENABLE_PROMETHEUS=true PROMETHEUS_TEXTFILE_DIR=/var/lib/node_exporter/textfile_collector \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive
    [ "$status" -ne 0 ]
    [[ "$output" == *"python3"* ]]
    [ ! -e "$ROOTDIR/etc/systemd/system/patch-gremlin-prometheus.service" ]
}

@test "setup: rejects insecure health-check URL and incomplete Pushover credentials" {
    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_HEALTHCHECK_PING_URL=http://example.invalid/ping
    [ "$status" -ne 0 ]; [[ "$output" == *'must use HTTPS'* ]]
    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_PUSHOVER_TOKEN=secret LOCAL_PUSHOVER_USER=
    [ "$status" -ne 0 ]; [[ "$output" == *'requires both'* ]]
}

@test "setup: service uses EnvironmentFile and is hardened" {
    default_install
    [ "$status" -eq 0 ]
    grep -q 'EnvironmentFile=/etc/update-notifier/env' "$ROOTDIR/etc/systemd/system/update-notifier.service"
    grep -q 'NoNewPrivileges=true' "$ROOTDIR/etc/systemd/system/update-notifier.service"
    grep -q 'ProtectSystem=strict' "$ROOTDIR/etc/systemd/system/update-notifier.service"
    ! grep -q 'WantedBy=multi-user.target' "$ROOTDIR/etc/systemd/system/update-notifier.service"
}

# --------------------------------------------------------------------------
# Installed artefacts
# --------------------------------------------------------------------------

@test "setup: installs the health-check script the monitoring hooks expect" {
    default_install
    [ "$status" -eq 0 ]
    [ -x "$ROOTDIR/usr/local/bin/patch-gremlin-health-check.sh" ]
}

@test "setup: backups go to /var/backups, not into apt.conf.d" {
    mkdir -p "$ROOTDIR/etc/apt/apt.conf.d"
    echo "// pre-existing" > "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades"
    default_install
    [ "$status" -eq 0 ]
    ls "$ROOTDIR/var/backups/patch-gremlin/" | grep -q '50unattended-upgrades'
    ! ls "$ROOTDIR/etc/apt/apt.conf.d/" | grep -q 'backup'
}

@test "setup: relocates stray v1 backups out of apt.conf.d" {
    mkdir -p "$ROOTDIR/etc/apt/apt.conf.d"
    echo "// old" > "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades.backup.20240101-000000"
    default_install
    [ "$status" -eq 0 ]
    ! ls "$ROOTDIR/etc/apt/apt.conf.d/" | grep -q 'backup'
}

@test "setup: timezone preset is actually applied" {
    # SYSTEM_TIMEZONE was documented but the preset path was a silent no-op.
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        SYSTEM_TIMEZONE=America/New_York \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q 'America/New_York' "$ROOTDIR/etc/timezone"
}

@test "setup: rejects a bogus timezone" {
    install_debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        SYSTEM_TIMEZONE='../../etc/passwd' \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
}

@test "setup: --update-only refreshes scripts without touching config" {
    default_install
    [ "$status" -eq 0 ]
    echo "SENTINEL" >> "$ROOTDIR/etc/update-notifier/secrets.conf"
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --update-only
    [ "$status" -eq 0 ]
    grep -q SENTINEL "$ROOTDIR/etc/update-notifier/secrets.conf"
    [ -x "$ROOTDIR/usr/local/bin/update-notifier.sh" ]
}

@test "setup: install is idempotent" {
    default_install
    [ "$status" -eq 0 ]
    first="$(cat "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades")"
    default_install
    [ "$status" -eq 0 ]
    second="$(cat "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades")"
    [ "$first" = "$second" ]
}

# --------------------------------------------------------------------------
# RHEL branch - previously untested, and the reason the Fedora/Rocky CI jobs
# were only ever exercising half the installer.
# --------------------------------------------------------------------------

rhel_env() {
    echo UPDATE_TYPE=security
    echo UPDATE_SCHEDULE=daily
    echo UPDATE_TIME=02:00
    echo SECRET_MODE=local
    echo VERBOSE_LOGGING=false
    echo AUTO_REBOOT=true
    echo LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
}

default_rhel_install() {
    # shellcheck disable=SC2046
    install_rhel $(rhel_env) "$@"
}

@test "setup(rhel): a full non-interactive install succeeds" {
    default_rhel_install
    [ "$status" -eq 0 ]
    [ -f "$ROOTDIR/etc/dnf/automatic.conf" ]
    [ -f "$ROOTDIR/usr/local/bin/update-notifier.sh" ]
    [ -f "$ROOTDIR/usr/local/bin/patch-gremlin-health-check.sh" ]
    [ -f "$ROOTDIR/etc/systemd/system/update-notifier.service" ]
    # No apt artefacts on the RHEL branch
    [ ! -e "$ROOTDIR/etc/apt" ]
}

@test "setup(rhel): security mode sets upgrade_type = security" {
    default_rhel_install
    [ "$status" -eq 0 ]
    grep -q '^upgrade_type = security' "$ROOTDIR/etc/dnf/automatic.conf"
}

@test "setup(rhel): 'all' mode sets upgrade_type = default" {
    install_rhel UPDATE_TYPE=all UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q '^upgrade_type = default' "$ROOTDIR/etc/dnf/automatic.conf"
}

@test "setup(rhel): auto-reboot maps onto dnf-automatic's reboot setting" {
    default_rhel_install
    [ "$status" -eq 0 ]
    grep -q '^reboot = when-needed' "$ROOTDIR/etc/dnf/automatic.conf"

    install_rhel UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q '^reboot = never' "$ROOTDIR/etc/dnf/automatic.conf"
}

@test "setup(rhel): notification hangs off dnf-automatic.service" {
    default_rhel_install
    [ "$status" -eq 0 ]
    drop_in="$ROOTDIR/etc/systemd/system/dnf-automatic.service.d/patch-gremlin.conf"
    [ -f "$drop_in" ]
    [ "$(stat -c '%a' "$drop_in")" = "644" ]
    grep -Fxq 'ExecStartPost=-/usr/bin/systemctl start --no-block update-notifier.service' "$drop_in"
    ! grep -Fq 'ExecStartPost=-/usr/local/bin/update-notifier.sh' "$drop_in"
    # and the token is NOT exported into the upgrade process.
    # Anchor the match: the file carries a comment explaining the absence.
    ! grep -q '^EnvironmentFile=' "$drop_in"
}

@test "setup(rhel): weekly schedule lands in the dnf-automatic timer override" {
    install_rhel UPDATE_TYPE=security UPDATE_SCHEDULE=weekly UPDATE_DAY=Tue \
        UPDATE_TIME=04:45 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    grep -q 'OnCalendar=Tue \*-\*-\* 04:45:00' \
        "$ROOTDIR/etc/systemd/system/dnf-automatic.timer.d/patch-gremlin.conf"
}

@test "setup(rhel): secrets file is mode 600 and holds no token in the unit" {
    install_rhel UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=doppler DOPPLER_TOKEN=dp.st.RHELCANARY \
        VERBOSE_LOGGING=false AUTO_REBOOT=true
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$ROOTDIR/etc/update-notifier/env")" = "600" ]
    while IFS= read -r f; do
        mode="$(stat -c '%a' "$f")"
        if [[ "${mode: -1}" =~ [4567] ]] && grep -q 'dp.st.RHELCANARY' "$f" 2>/dev/null; then
            echo "token leaked into world-readable $f (mode $mode)" >&2
            return 1
        fi
    done < <(find "$ROOTDIR" -type f)
}

@test "setup(rhel): install is idempotent" {
    default_rhel_install
    [ "$status" -eq 0 ]
    first="$(cat "$ROOTDIR/etc/dnf/automatic.conf")"
    default_rhel_install
    [ "$status" -eq 0 ]
    [ "$first" = "$(cat "$ROOTDIR/etc/dnf/automatic.conf")" ]
}

@test "setup: an invalid PATCH_GREMLIN_OS_TYPE is rejected" {
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=plan9 \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive
    [ "$status" -ne 0 ]
    [[ "$output" == *"PATCH_GREMLIN_OS_TYPE"* ]]
}

# --------------------------------------------------------------------------
# dnf5-automatic unit naming
#
# Fedora 41+ installs dnf5-automatic, which ships dnf5-automatic.service and
# dnf5-automatic.timer. The installer used to hardcode dnf-automatic.*, so on
# those hosts the ExecStartPost hook and the schedule override were written
# for units that do not exist and no notification was ever sent.
# --------------------------------------------------------------------------

@test "setup(rhel): dnf5-automatic hosts get dnf5-automatic drop-ins" {
    install_rhel STUB_DNF5_AVAILABLE=1 \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    drop_in="$ROOTDIR/etc/systemd/system/dnf5-automatic.service.d/patch-gremlin.conf"
    [ -f "$drop_in" ]
    [ "$(stat -c '%a' "$drop_in")" = "644" ]
    grep -Fxq 'ExecStartPost=-/usr/bin/systemctl start --no-block update-notifier.service' "$drop_in"
    ! grep -Fq 'ExecStartPost=-/usr/local/bin/update-notifier.sh' "$drop_in"
    [ -f "$ROOTDIR/etc/systemd/system/dnf5-automatic.timer.d/patch-gremlin.conf" ]
    # and nothing is stranded on the unit that does not exist there
    [ ! -e "$ROOTDIR/etc/systemd/system/dnf-automatic.service.d" ]
    [ ! -e "$ROOTDIR/etc/systemd/system/dnf-automatic.timer.d" ]
    grep -q 'systemctl enable --now dnf5-automatic.timer' "$ROOTDIR/systemctl.log"
}

@test "setup(rhel): EL9 without dnf5-automatic still targets dnf-automatic" {
    default_rhel_install
    [ "$status" -eq 0 ]
    [ -f "$ROOTDIR/etc/systemd/system/dnf-automatic.service.d/patch-gremlin.conf" ]
    [ ! -e "$ROOTDIR/etc/systemd/system/dnf5-automatic.service.d" ]
    grep -q 'systemctl enable --now dnf-automatic.timer' "$ROOTDIR/systemctl.log"
}

@test "setup(rhel): PATCH_GREMLIN_AUTOMATIC_UNIT overrides detection" {
    install_rhel PATCH_GREMLIN_AUTOMATIC_UNIT=dnf5-automatic \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    [ -f "$ROOTDIR/etc/systemd/system/dnf5-automatic.service.d/patch-gremlin.conf" ]
}

@test "uninstall: removes drop-ins for both dnf spellings" {
    install_rhel STUB_DNF5_AVAILABLE=1 \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    [ -f "$ROOTDIR/etc/systemd/system/dnf5-automatic.service.d/patch-gremlin.conf" ]

    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        bash "$REPO_ROOT/uninstall.sh" --non-interactive
    [ "$status" -eq 0 ]
    [ ! -e "$ROOTDIR/etc/systemd/system/dnf5-automatic.service.d/patch-gremlin.conf" ]
    [ ! -e "$ROOTDIR/etc/systemd/system/dnf5-automatic.timer.d" ]
}

# --------------------------------------------------------------------------
# Issue #82: Proxmox auto-detection, Package-Blacklist, 52pve preservation,
# precheck wiring, and Pushover summary setup
# --------------------------------------------------------------------------

@test "setup: auto-detects Proxmox via pveversion binary and selects proxmox profile" {
    fake_pve="$SANDBOX/pveversion"
    printf '#!/bin/bash\necho "pve-manager/8.3.0"\n' > "$fake_pve"
    chmod +x "$fake_pve"

    install_debian PATCH_GREMLIN_PVE_VERSION_BIN="$fake_pve" \
        UPDATE_TYPE=all UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    [[ "$output" == *"Detected Proxmox VE host; automatically selecting --profile proxmox"* ]]
    [ -f "$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox" ]
    grep -Fxq 'Unattended-Upgrade::Automatic-Reboot "false";' "$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox"
}

@test "setup: auto-detects Proxmox via dpkg-query when pve-manager is installed" {
    fake_dq="$SANDBOX/dpkg-query"
    printf '#!/bin/bash\necho "install ok installed"\n' > "$fake_dq"
    chmod +x "$fake_dq"

    install_debian PATCH_GREMLIN_DPKG_QUERY_BIN="$fake_dq" \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    [[ "$output" == *"automatically selecting --profile proxmox"* ]]
    [ -f "$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox" ]
}

@test "setup: explicit --profile default on Proxmox fails closed unless override env is set" {
    fake_pve="$SANDBOX/pveversion"
    printf '#!/bin/bash\necho "pve-manager/8.3.0"\n' > "$fake_pve"
    chmod +x "$fake_pve"

    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian PATCH_GREMLIN_PVE_VERSION_BIN="$fake_pve" \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile default
    [ "$status" -ne 0 ]
    [[ "$output" == *"PATCH_GREMLIN_ALLOW_DEFAULT_ON_PROXMOX=true"* ]]
    [ ! -e "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]

    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian PATCH_GREMLIN_PVE_VERSION_BIN="$fake_pve" \
        PATCH_GREMLIN_ALLOW_DEFAULT_ON_PROXMOX=true \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile default
    [ "$status" -eq 0 ]
    [[ "$output" == *"PATCH_GREMLIN_ALLOW_DEFAULT_ON_PROXMOX=true"* ]]
    [ -f "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]
}

@test "setup: proxmox profile writes defense-in-depth Package-Blacklist and preserves 52pve-autodeploy-unattended" {
    mkdir -p "$ROOTDIR/etc/apt/apt.conf.d"
    pve_auto="$ROOTDIR/etc/apt/apt.conf.d/52pve-autodeploy-unattended"
    cat > "$pve_auto" <<'EOF'
// Managed by pve-autodeploy - do not modify
Unattended-Upgrade::Allowed-Origins {
        "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::Package-Blacklist {
        "custom-local-pkg";
};
Unattended-Upgrade::Automatic-Reboot "true";
EOF
    before_sha="$(sha256sum "$pve_auto")"

    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -eq 0 ]
    [ "$(sha256sum "$pve_auto")" = "$before_sha" ]

    config="$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox"
    for pattern in 'pve-*' 'proxmox-*' 'libpve-*' 'corosync*' 'ceph*' 'qemu-*' 'zfs*'; do
        grep -Fq "\"${pattern}\";" "$config"
    done

    # A later fragment clearing Package-Blacklist must fail policy verification.
    cat > "$ROOTDIR/etc/apt/apt.conf.d/99zzz-clear-blacklist" <<'EOF'
#clear Unattended-Upgrade::Package-Blacklist;
EOF
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -ne 0 ]
    [[ "$output" == *"Package-Blacklist is missing"* ]]
}

@test "setup: installs patch-gremlin-precheck and wires ExecStartPre on Debian and Proxmox" {
    default_install
    [ "$status" -eq 0 ]
    [ -x "$ROOTDIR/usr/local/libexec/patch-gremlin-precheck" ]
    grep -Fxq 'ExecStartPre=/usr/local/libexec/patch-gremlin-precheck' \
        "$ROOTDIR/etc/systemd/system/apt-daily-upgrade.service.d/patch-gremlin.conf"

    proxmox_root="$(mktemp -d "$BATS_TEST_TMPDIR/proxmox-precheck.XXXXXX")"
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$proxmox_root" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -eq 0 ]
    [ -x "$proxmox_root/usr/local/libexec/patch-gremlin-precheck" ]
    drop_in="$proxmox_root/etc/systemd/system/apt-daily-upgrade.service.d/patch-gremlin.conf"
    grep -Fxq 'ExecCondition=/usr/local/libexec/patch-gremlin-proxmox-lock acquire' "$drop_in"
    grep -Fxq 'ExecStartPre=/usr/local/libexec/patch-gremlin-precheck' "$drop_in"
    grep -Fxq 'ExecStopPost=/usr/local/libexec/patch-gremlin-proxmox-lock release' "$drop_in"
    grep -Fxq 'ExecStartPost=-/usr/bin/systemctl start --no-block update-notifier.service' "$drop_in"
}

@test "setup: Pushover summary mode, quiet-on-no-change, device, and user-key alias" {
    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_PUSHOVER_TOKEN=tok123 \
        LOCAL_PUSHOVER_USER_KEY=usr456 PUSHOVER_MODE=summary \
        PUSHOVER_QUIET_ON_NO_CHANGE=true PUSHOVER_DEVICE=phone_1
    [ "$status" -eq 0 ]
    secrets="$ROOTDIR/etc/update-notifier/secrets.conf"
    grep -Fxq 'PUSHOVER_USER="usr456"' "$secrets"
    grep -Fxq 'PUSHOVER_MODE="summary"' "$secrets"
    grep -Fxq 'PUSHOVER_QUIET_ON_NO_CHANGE="true"' "$secrets"
    grep -Fxq 'PUSHOVER_DEVICE="phone_1"' "$secrets"

    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_PUSHOVER_TOKEN=tok123 \
        LOCAL_PUSHOVER_USER=usr456 PUSHOVER_MODE=invalid
    [ "$status" -ne 0 ]
    [[ "$output" == *"PUSHOVER_MODE"* ]]

    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_PUSHOVER_TOKEN=tok123 \
        LOCAL_PUSHOVER_USER=usr456 PUSHOVER_DEVICE='bad&device'
    [ "$status" -ne 0 ]
    [[ "$output" == *"PUSHOVER_DEVICE"* ]]

    # Priority-2 API bounds: retry >= 30, expire <= 10800.
    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_PUSHOVER_TOKEN=tok123 \
        LOCAL_PUSHOVER_USER=usr456 LOCAL_PUSHOVER_PRIORITY=2 \
        LOCAL_PUSHOVER_RETRY=29 LOCAL_PUSHOVER_EXPIRE=3600
    [ "$status" -ne 0 ]
    [[ "$output" == *">= 30"* ]]

    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_PUSHOVER_TOKEN=tok123 \
        LOCAL_PUSHOVER_USER=usr456 LOCAL_PUSHOVER_PRIORITY=2 \
        LOCAL_PUSHOVER_RETRY=30 LOCAL_PUSHOVER_EXPIRE=10801
    [ "$status" -ne 0 ]
    [[ "$output" == *"<= 10800"* ]]

    # Overflowing 64-bit integer must be rejected without wraparound.
    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_PUSHOVER_TOKEN=tok123 \
        LOCAL_PUSHOVER_USER=usr456 LOCAL_PUSHOVER_PRIORITY=2 \
        LOCAL_PUSHOVER_RETRY=30 LOCAL_PUSHOVER_EXPIRE=18446744073709551616
    [ "$status" -ne 0 ]
    [[ "$output" == *"<= 10800"* ]]

    default_install LOCAL_DISCORD_WEBHOOK= LOCAL_PUSHOVER_TOKEN=tok123 \
        LOCAL_PUSHOVER_USER=usr456 LOCAL_PUSHOVER_PRIORITY=2 \
        LOCAL_PUSHOVER_RETRY=30 LOCAL_PUSHOVER_EXPIRE=10800
    [ "$status" -eq 0 ]
}

@test "setup: fails closed when dpkg-query Proxmox probe is indeterminate and ignores stderr warnings" {
    # Stderr warning alongside stdout "install ok installed" must still detect Proxmox.
    fake_dq_warn="$SANDBOX/dpkg-query-warn"
    printf '#!/bin/bash\necho "dpkg-query: warning: benign warning" >&2\necho "install ok installed"\nexit 0\n' > "$fake_dq_warn"
    chmod +x "$fake_dq_warn"

    install_debian PATCH_GREMLIN_DPKG_QUERY_BIN="$fake_dq_warn" \
        UPDATE_TYPE=all UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    [[ "$output" == *"automatically selecting --profile proxmox"* ]]
    [ -f "$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox" ]

    # Ambiguous stdout on exit 0 must fail closed as indeterminate.
    fake_dq_ambig="$SANDBOX/dpkg-query-ambig"
    printf '#!/bin/bash\necho "garbled output"\nexit 0\n' > "$fake_dq_ambig"
    chmod +x "$fake_dq_ambig"

    ROOTDIR="$(mktemp -d "$BATS_TEST_TMPDIR/ambig-dq.XXXXXX")"
    export ROOTDIR
    install_debian PATCH_GREMLIN_DPKG_QUERY_BIN="$fake_dq_ambig" \
        UPDATE_TYPE=all UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"indeterminate"* ]]
    [ ! -e "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]

    fake_dq_err="$SANDBOX/dpkg-query-err"
    printf '#!/bin/bash\necho "dpkg-query: error: failed to open status file" >&2\necho "dpkg-query: no packages found matching pve-manager" >&2\nexit 2\n' > "$fake_dq_err"
    chmod +x "$fake_dq_err"

    install_debian PATCH_GREMLIN_DPKG_QUERY_BIN="$fake_dq_err" \
        UPDATE_TYPE=all UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"indeterminate"* ]]
    [ ! -e "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]

    fake_dq_notfound="$SANDBOX/dpkg-query-notfound"
    printf '#!/bin/bash\necho "dpkg-query: no packages found matching pve-manager" >&2\nexit 1\n' > "$fake_dq_notfound"
    chmod +x "$fake_dq_notfound"

    # Extra blank stderr line on exit 1 must still fail closed as indeterminate.
    fake_dq_extra_nl="$SANDBOX/dpkg-query-extra-nl"
    printf '#!/bin/bash\nprintf "dpkg-query: no packages found matching pve-manager\\n\\n" >&2\nexit 1\n' > "$fake_dq_extra_nl"
    chmod +x "$fake_dq_extra_nl"

    install_debian PATCH_GREMLIN_DPKG_QUERY_BIN="$fake_dq_extra_nl" \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"indeterminate"* ]]
    [ ! -e "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]

    install_debian PATCH_GREMLIN_DPKG_QUERY_BIN="$fake_dq_notfound" \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    [ -f "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]
}

@test "setup: fails closed when PATCH_GREMLIN_PVE_VERSION_BIN override is empty or non-executable" {
    install_debian PATCH_GREMLIN_PVE_VERSION_BIN="" \
        UPDATE_TYPE=all UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"indeterminate"* ]]
    [[ "$output" == *"PATCH_GREMLIN_PVE_VERSION_BIN"* ]]
    [ ! -e "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]

    install_debian PATCH_GREMLIN_PVE_VERSION_BIN="$SANDBOX/nonexistent-pveversion" \
        UPDATE_TYPE=all UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=true \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -ne 0 ]
    [[ "$output" == *"indeterminate"* ]]
    [ ! -e "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]

    # Explicit --profile proxmox or PATCH_GREMLIN_ALLOW_DEFAULT_ON_PROXMOX=true succeeds cleanly.
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian PATCH_GREMLIN_PVE_VERSION_BIN="" \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -eq 0 ]
    [ -f "$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox" ]

    ROOTDIR="$(mktemp -d "$BATS_TEST_TMPDIR/pve-bin-override.XXXXXX")"
    export ROOTDIR
    install_debian PATCH_GREMLIN_PVE_VERSION_BIN="" \
        PATCH_GREMLIN_ALLOW_DEFAULT_ON_PROXMOX=true \
        UPDATE_TYPE=security UPDATE_SCHEDULE=daily UPDATE_TIME=02:00 \
        SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc
    [ "$status" -eq 0 ]
    [ -f "$ROOTDIR/etc/apt/apt.conf.d/50unattended-upgrades" ]
}

@test "setup: proxmox lock fails closed when /etc/corosync/corosync.conf exists without /etc/pve/corosync.conf" {
    stage_proxmox_lock_helper
    lock="$ROOTDIR/usr/local/libexec/patch-gremlin-proxmox-lock"
    empty_pve="$(mktemp -d "$BATS_TEST_TMPDIR/empty-pve.XXXXXX")"
    run_root="$(mktemp -d "$BATS_TEST_TMPDIR/corosync-fallback-run.XXXXXX")"
    fallback_corosync="$BATS_TEST_TMPDIR/corosync.conf"
    : > "$fallback_corosync"

    run env PATCH_GREMLIN_PVE_ROOT="$empty_pve" \
        PATCH_GREMLIN_COROSYNC_CONF="$fallback_corosync" \
        PATCH_GREMLIN_RUN_ROOT="$run_root" "$lock" acquire
    [ "$status" -ne 0 ]
    [[ "$output" == *"refusing unserialized upgrade"* ]]
}

@test "setup: --update-only refreshes Proxmox APT blacklist, lock helper, and ExecStartPre drop-in" {
    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian UPDATE_TYPE=security UPDATE_SCHEDULE=daily \
        UPDATE_TIME=02:30 SECRET_MODE=local VERBOSE_LOGGING=false AUTO_REBOOT=false \
        LOCAL_DISCORD_WEBHOOK=https://discord.com/api/webhooks/1/abc \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --non-interactive --profile proxmox
    [ "$status" -eq 0 ]
    echo "SENTINEL" >> "$ROOTDIR/etc/update-notifier/secrets.conf"

    # Simulate an older pre-#82 Proxmox install missing Package-Blacklist and ExecStartPre.
    cat > "$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox" <<'EOF'
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
        "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
        "origin=Debian,codename=${distro_codename}-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Automatic-Reboot-Time "03:30";
APT::Get::AllowUnauthenticated "false";
Unattended-Upgrade::Verbose "false";
EOF
    cat > "$ROOTDIR/etc/systemd/system/apt-daily-upgrade.service.d/patch-gremlin.conf" <<'EOF'
[Service]
ExecCondition=/usr/local/libexec/patch-gremlin-proxmox-lock acquire
ExecStopPost=/usr/local/libexec/patch-gremlin-proxmox-lock release
ExecStartPost=-/usr/bin/systemctl start --no-block update-notifier.service
EOF

    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --update-only
    [ "$status" -eq 0 ]
    grep -q SENTINEL "$ROOTDIR/etc/update-notifier/secrets.conf"
    grep -Fxq 'ExecStartPre=/usr/local/libexec/patch-gremlin-precheck' \
        "$ROOTDIR/etc/systemd/system/apt-daily-upgrade.service.d/patch-gremlin.conf"
    grep -Fq '"pve-*";' "$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox"
    grep -Fxq 'Unattended-Upgrade::Automatic-Reboot-Time "03:30";' \
        "$ROOTDIR/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox"
}

@test "setup: proxmox lock release does not remove another systemd invocation's lock on the same host" {
    stage_proxmox_lock_helper
    lock="$ROOTDIR/usr/local/libexec/patch-gremlin-proxmox-lock"
    cluster_root="$(mktemp -d "$BATS_TEST_TMPDIR/same-host-lock.XXXXXX")"
    run_root="$(mktemp -d "$BATS_TEST_TMPDIR/same-host-run.XXXXXX")"
    mkdir -p "$cluster_root/priv"
    : > "$cluster_root/corosync.conf"

    # Invocation A acquires the lock.
    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a INVOCATION_ID=inv-aaaa \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$run_root" \
        "$lock" acquire
    [ "$status" -eq 0 ]
    owner_a="$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")"
    [[ "$owner_a" == node-a:inv-aaaa:* ]]

    # Invocation B on the same host fails acquire; its ExecStopPost release must NOT delete A's lock.
    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a INVOCATION_ID=inv-bbbb \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$run_root" \
        "$lock" acquire
    [ "$status" -ne 0 ]
    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a INVOCATION_ID=inv-bbbb \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$run_root" \
        "$lock" release
    [ "$status" -eq 0 ]
    [ -d "$cluster_root/priv/patch-gremlin-upgrade.lock" ]
    [ "$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")" = "$owner_a" ]

    # Invocation A can still release its own lock cleanly.
    run env PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a INVOCATION_ID=inv-aaaa \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$run_root" \
        "$lock" release
    [ "$status" -eq 0 ]
    [ ! -e "$cluster_root/priv/patch-gremlin-upgrade.lock" ]

    # Without INVOCATION_ID, manual invocation B cannot delete manual invocation A's lock via plain release.
    run env -u INVOCATION_ID PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$run_root" \
        "$lock" acquire
    [ "$status" -eq 0 ]
    owner_manual="$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")"
    [[ "$owner_manual" == node-a:manual:* ]]

    run env -u INVOCATION_ID PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$run_root" \
        "$lock" release
    [ "$status" -eq 0 ]
    [ -d "$cluster_root/priv/patch-gremlin-upgrade.lock" ]
    [ "$(cat "$cluster_root/priv/patch-gremlin-upgrade.lock/owner")" = "$owner_manual" ]

    # Foreign node cannot delete A's lock even with --force.
    run env -u INVOCATION_ID PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-b \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$run_root" \
        "$lock" release --force
    [ "$status" -eq 0 ]
    [ -d "$cluster_root/priv/patch-gremlin-upgrade.lock" ]

    # Explicit release --force on the owning node succeeds for manual recovery.
    run env -u INVOCATION_ID PATH="$HELPERS:$PATH" STUB_HOSTNAME=node-a \
        PATCH_GREMLIN_PVE_ROOT="$cluster_root" PATCH_GREMLIN_RUN_ROOT="$run_root" \
        "$lock" release --force
    [ "$status" -eq 0 ]
    [ ! -e "$cluster_root/priv/patch-gremlin-upgrade.lock" ]
}

@test "setup: proxmox lock canonicalizes PATCH_GREMLIN_PVE_ROOT=/etc/pve// without disabling corosync fallback" {
    stage_proxmox_lock_helper
    lock="$ROOTDIR/usr/local/libexec/patch-gremlin-proxmox-lock"
    run_root="$(mktemp -d "$BATS_TEST_TMPDIR/double-slash-run.XXXXXX")"
    run env -u PATCH_GREMLIN_COROSYNC_CONF PATCH_GREMLIN_PVE_ROOT="/etc/pve//" \
        PATCH_GREMLIN_RUN_ROOT="$run_root" bash -x "$lock" acquire
    [[ "$output" == *"pve_root=/etc/pve"* ]]
    [[ "$output" == *"corosync_conf=/etc/corosync/corosync.conf"* ]]
}

@test "setup: --update-only refreshes installed Prometheus textfile collector without ENABLE_PROMETHEUS" {
    default_install ENABLE_PROMETHEUS=true
    [ "$status" -eq 0 ]
    collector="$ROOTDIR/usr/local/bin/patch-gremlin-prometheus-textfile.sh"
    [ -x "$collector" ]
    printf '#!/bin/bash\necho stale-collector\n' > "$collector"

    run env PATH="$HELPERS:$PATH" PATCH_GREMLIN_ROOT="$ROOTDIR" \
        PATCH_GREMLIN_OS_TYPE=debian \
        bash "$REPO_ROOT/setup-unattended-upgrades.sh" --update-only
    [ "$status" -eq 0 ]
    ! grep -q 'stale-collector' "$collector"
    grep -q 'patch_gremlin_precheck_ok' "$collector"
    grep -q 'patch_gremlin_reboot_required_since_timestamp_seconds' "$collector"
}
