#!/usr/bin/env bats
# Tests for scripts/patch-gremlin-precheck.sh

load test_helper

setup() {
    setup_sandbox
    FAKEBIN="$SANDBOX/bin"
    mkdir -p "$FAKEBIN" "$SANDBOX/rootfs" "$SANDBOX/bootfs" "$SANDBOX/pve"
    export FAKEBIN

    cat > "$FAKEBIN/df" <<'EOF'
#!/bin/bash
target="${@: -1}"
if [[ "$target" == *"boot"* ]]; then
    avail="${STUB_BOOT_AVAIL_MIB:-500}"
else
    avail="${STUB_ROOT_AVAIL_MIB:-4096}"
fi
if [[ "${STUB_DF_FAIL:-false}" == "true" ]]; then
    exit 1
fi
printf 'Filesystem 1048576-blocks Used Available Capacity Mounted on\n'
printf '/dev/fake 10000 5000 %s 50%% %s\n' "$avail" "$target"
EOF
    chmod +x "$FAKEBIN/df"

    cat > "$FAKEBIN/dpkg" <<'EOF'
#!/bin/bash
if [[ -n "${STUB_DPKG_AUDIT_OUT:-}" ]]; then
    printf '%s\n' "$STUB_DPKG_AUDIT_OUT"
fi
exit "${STUB_DPKG_AUDIT_RC:-0}"
EOF
    chmod +x "$FAKEBIN/dpkg"

    cat > "$FAKEBIN/pvecm" <<'EOF'
#!/bin/bash
if [[ "${STUB_PVECM_RC:-0}" -ne 0 ]]; then
    printf 'Cannot initialize CMAP service\n' >&2
    exit "$STUB_PVECM_RC"
fi
printf 'Quorum information\n------------------\nQuorate:          %s\n' "${STUB_PVECM_QUORATE:-Yes}"
EOF
    chmod +x "$FAKEBIN/pvecm"

    cat > "$FAKEBIN/systemctl" <<'EOF'
#!/bin/bash
printf 'systemctl %s\n' "$*" >> "${STUB_SYSTEMCTL_LOG:?}"
exit 0
EOF
    chmod +x "$FAKEBIN/systemctl"
}

teardown() { teardown_sandbox; }

run_precheck() {
    run env PATH="$FAKEBIN:$HELPERS:$PATH" \
        STUB_SYSTEMCTL_LOG="$SANDBOX/systemctl.log" \
        PATCH_GREMLIN_STATE_DIR="$SANDBOX/state" \
        PATCH_GREMLIN_RUN_DIR="$SANDBOX/run" \
        PATCH_GREMLIN_ROOT_FS="$SANDBOX/rootfs" \
        PATCH_GREMLIN_BOOT_FS="$SANDBOX/bootfs" \
        PATCH_GREMLIN_PVE_ROOT="$SANDBOX/pve" \
        PATCH_GREMLIN_FORCE_SYSTEMCTL=true \
        "$@" \
        bash "$REPO_ROOT/scripts/patch-gremlin-precheck.sh"
}

@test "precheck: --help and --version work and unknown option exits 2" {
    run bash "$REPO_ROOT/scripts/patch-gremlin-precheck.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage"* ]]

    run bash "$REPO_ROOT/scripts/patch-gremlin-precheck.sh" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ [0-9]+\.[0-9]+\.[0-9]+ ]]

    run bash "$REPO_ROOT/scripts/patch-gremlin-precheck.sh" --bogus
    [ "$status" -eq 2 ]
}

@test "precheck: passes on healthy non-clustered host and writes mode-600 state" {
    run_precheck
    [ "$status" -eq 0 ]
    [ -f "$SANDBOX/state/precheck" ]
    [ "$(stat -c '%a' "$SANDBOX/state/precheck")" = "600" ]
    grep -Fxq 'precheck_status=ok' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_status=na' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_ok=na' "$SANDBOX/state/precheck"
    [ ! -e "$SANDBOX/systemctl.log" ]
    [ -z "$(find "$SANDBOX/state" -name '.precheck.tmp.*' -print -quit)" ]
}

@test "precheck: blocks and triggers notifier when root filesystem is below threshold" {
    run_precheck STUB_ROOT_AVAIL_MIB=1024 PATCH_GREMLIN_MIN_ROOT_MIB=2048
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'insufficient free space on / (1024 MiB available, need 2048 MiB)' "$SANDBOX/state/precheck"
    grep -Fxq 'systemctl start --no-block update-notifier.service' "$SANDBOX/systemctl.log"
}

@test "precheck: blocks and triggers notifier when /boot is below threshold" {
    run_precheck STUB_BOOT_AVAIL_MIB=120 PATCH_GREMLIN_MIN_BOOT_MIB=200
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'insufficient free space on /boot (120 MiB available, need 200 MiB)' "$SANDBOX/state/precheck"
    grep -Fxq 'systemctl start --no-block update-notifier.service' "$SANDBOX/systemctl.log"
}

@test "precheck: skips /boot check cleanly when /boot does not exist" {
    rmdir "$SANDBOX/bootfs"
    run_precheck STUB_BOOT_AVAIL_MIB=1
    [ "$status" -eq 0 ]
    grep -Fxq 'precheck_status=ok' "$SANDBOX/state/precheck"
}

@test "precheck: blocks when dpkg --audit reports broken packages or exits non-zero" {
    run_precheck STUB_DPKG_AUDIT_OUT='The following packages are in a mess'
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'dpkg --audit reported package database issues' "$SANDBOX/state/precheck"
    grep -Fxq 'systemctl start --no-block update-notifier.service' "$SANDBOX/systemctl.log"

    rm -f "$SANDBOX/systemctl.log"
    run_precheck STUB_DPKG_AUDIT_RC=2
    [ "$status" -ne 0 ]
    grep -Fq 'dpkg --audit failed (exit 2)' "$SANDBOX/state/precheck"
    grep -Fxq 'systemctl start --no-block update-notifier.service' "$SANDBOX/systemctl.log"
}

@test "precheck: checks pvecm status on clustered Proxmox node (quorate vs lost)" {
    : > "$SANDBOX/pve/corosync.conf"

    run_precheck STUB_PVECM_QUORATE=Yes
    [ "$status" -eq 0 ]
    grep -Fxq 'precheck_status=ok' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_status=ok' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_ok=1' "$SANDBOX/state/precheck"

    run_precheck STUB_PVECM_QUORATE=No
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_status=lost' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_ok=0' "$SANDBOX/state/precheck"
    grep -Fq 'Proxmox cluster quorum lost' "$SANDBOX/state/precheck"
    grep -Fxq 'systemctl start --no-block update-notifier.service' "$SANDBOX/systemctl.log"

    rm -f "$SANDBOX/systemctl.log"
    run_precheck STUB_PVECM_RC=1
    [ "$status" -ne 0 ]
    grep -Fxq 'quorum_status=lost' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_ok=0' "$SANDBOX/state/precheck"
}

@test "precheck: refuses symlinked state file or world-writable state dir without clobbering" {
    mkdir -p "$SANDBOX/state"
    target="$SANDBOX/victim"
    printf 'untouched\n' > "$target"
    ln -s "$target" "$SANDBOX/state/precheck"

    run_precheck
    [ "$status" -ne 0 ]
    [ "$(cat "$target")" = "untouched" ]

    rm -f "$SANDBOX/state/precheck"
    chmod 777 "$SANDBOX/state"
    run_precheck
    [ "$status" -ne 0 ]
    [ ! -e "$SANDBOX/state/precheck" ]
}

@test "precheck: fails closed on invalid threshold configuration" {
    run_precheck PATCH_GREMLIN_MIN_ROOT_MIB="not-a-number"
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'invalid PATCH_GREMLIN_MIN_ROOT_MIB' "$SANDBOX/state/precheck"
}

@test "precheck: checks symlinked /boot target and fails closed on dangling /boot symlink" {
    mkdir -p "$SANDBOX/real-boot-mount"
    ln -s "$SANDBOX/real-boot-mount" "$SANDBOX/boot-link"
    run_precheck PATCH_GREMLIN_BOOT_FS="$SANDBOX/boot-link" STUB_BOOT_AVAIL_MIB=50 PATCH_GREMLIN_MIN_BOOT_MIB=200
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'insufficient free space on /boot (50 MiB available, need 200 MiB)' "$SANDBOX/state/precheck"

    ln -s "$SANDBOX/does-not-exist" "$SANDBOX/boot-dangling"
    run_precheck PATCH_GREMLIN_BOOT_FS="$SANDBOX/boot-dangling"
    [ "$status" -ne 0 ]
    grep -Fq '/boot symlink target is missing' "$SANDBOX/state/precheck"
}

@test "precheck: falls back to runtime dir when primary state dir is unwritable" {
    # A path beneath a regular file cannot be created or written even as root.
    : > "$SANDBOX/state-blocker"
    run_precheck PATCH_GREMLIN_STATE_DIR="$SANDBOX/state-blocker/state" STUB_ROOT_AVAIL_MIB=100 PATCH_GREMLIN_MIN_ROOT_MIB=2048
    [ "$status" -ne 0 ]
    [ ! -e "$SANDBOX/state-blocker/state/precheck" ]
    [ -f "$SANDBOX/run/precheck" ]
    [ "$(stat -c '%a' "$SANDBOX/run/precheck")" = "600" ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/run/precheck"
    grep -Fq 'insufficient free space on /' "$SANDBOX/run/precheck"
    grep -Fxq 'systemctl start --no-block update-notifier.service' "$SANDBOX/systemctl.log"
}

@test "precheck: fails closed when timeout command is unavailable" {
    notimeout="$SANDBOX/notimeout"
    mkdir -p "$notimeout"
    for b in bash date tr sed cut awk stat id mktemp chmod mv rm mkdir install realpath grep logger; do
        p="$(command -v "$b" 2>/dev/null || true)"
        [[ -n "$p" ]] && ln -sf "$p" "$notimeout/$b"
    done
    cp "$FAKEBIN/df" "$FAKEBIN/dpkg" "$FAKEBIN/systemctl" "$notimeout/"
    run env PATH="$notimeout" \
        STUB_SYSTEMCTL_LOG="$SANDBOX/systemctl.log" \
        PATCH_GREMLIN_STATE_DIR="$SANDBOX/state" \
        PATCH_GREMLIN_RUN_DIR="$SANDBOX/run" \
        PATCH_GREMLIN_ROOT_FS="$SANDBOX/rootfs" \
        PATCH_GREMLIN_BOOT_FS="$SANDBOX/bootfs" \
        PATCH_GREMLIN_PVE_ROOT="$SANDBOX/pve" \
        PATCH_GREMLIN_FORCE_SYSTEMCTL=true \
        bash "$REPO_ROOT/scripts/patch-gremlin-precheck.sh"
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'timeout command not found' "$SANDBOX/state/precheck"
    [ ! -e "$SANDBOX/systemctl.log" ]
}

@test "precheck: ignores /etc/corosync/corosync.conf on non-Proxmox Debian hosts" {
    # Build a PATH without pvecm to simulate a non-Proxmox Corosync/Pacemaker host.
    nonpve_bin="$SANDBOX/nonpve-bin"
    mkdir -p "$nonpve_bin"
    for b in bash timeout date tr sed cut awk stat id mktemp chmod mv rm mkdir install realpath grep logger; do
        p="$(command -v "$b" 2>/dev/null || true)"
        [[ -n "$p" ]] && ln -sf "$p" "$nonpve_bin/$b"
    done
    cp "$FAKEBIN/df" "$FAKEBIN/dpkg" "$FAKEBIN/systemctl" "$nonpve_bin/"
    : > "$SANDBOX/nonpve-corosync.conf"

    run env PATH="$nonpve_bin" \
        STUB_SYSTEMCTL_LOG="$SANDBOX/systemctl.log" \
        PATCH_GREMLIN_STATE_DIR="$SANDBOX/state" \
        PATCH_GREMLIN_RUN_DIR="$SANDBOX/run" \
        PATCH_GREMLIN_ROOT_FS="$SANDBOX/rootfs" \
        PATCH_GREMLIN_BOOT_FS="$SANDBOX/bootfs" \
        PATCH_GREMLIN_PVE_ROOT="$SANDBOX/no-pve-dir" \
        PATCH_GREMLIN_PVE_VERSION_BIN="$SANDBOX/no-pveversion" \
        PATCH_GREMLIN_COROSYNC_CONF="$SANDBOX/nonpve-corosync.conf" \
        PATCH_GREMLIN_FORCE_SYSTEMCTL=true \
        bash "$REPO_ROOT/scripts/patch-gremlin-precheck.sh"
    [ "$status" -eq 0 ]
    grep -Fxq 'precheck_status=ok' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_status=na' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_ok=na' "$SANDBOX/state/precheck"

    # When /etc/pve exists (pmxcfs unmounted on a Proxmox host), /etc/corosync/corosync.conf still fails closed.
    run_precheck PATCH_GREMLIN_COROSYNC_CONF="$SANDBOX/nonpve-corosync.conf" STUB_PVECM_RC=1
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_status=lost' "$SANDBOX/state/precheck"
    grep -Fxq 'quorum_ok=0' "$SANDBOX/state/precheck"
}

@test "precheck: rejects leading-zero octal-looking thresholds and fails closed" {
    run_precheck STUB_DF_ROOT_AVAIL=4 PATCH_GREMLIN_MIN_ROOT_MIB=08
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'invalid PATCH_GREMLIN_MIN_ROOT_MIB' "$SANDBOX/state/precheck"

    run_precheck STUB_DF_BOOT_AVAIL=4 PATCH_GREMLIN_MIN_BOOT_MIB=08
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'invalid PATCH_GREMLIN_MIN_BOOT_MIB' "$SANDBOX/state/precheck"
}

@test "precheck: canonicalizes PATCH_GREMLIN_PVE_ROOT=/etc/pve// without disabling corosync fallback" {
    run env -u PATCH_GREMLIN_COROSYNC_CONF PATCH_GREMLIN_PVE_ROOT="/etc/pve//" \
        bash -x "$REPO_ROOT/scripts/patch-gremlin-precheck.sh" --version
    [ "$status" -eq 0 ]
    [[ "$output" == *"PVE_ROOT=/etc/pve"* ]]
    [[ "$output" == *"COROSYNC_CONF=/etc/corosync/corosync.conf"* ]]
}

@test "precheck: blocks when a separately configured /boot mount in fstab is unmounted" {
    fstab="$SANDBOX/fstab"
    mounts="$SANDBOX/mounts"
    cat > "$fstab" <<EOF
UUID=root-1 / ext4 defaults 0 1
UUID=boot-1 $SANDBOX/bootfs// ext4 defaults 0 2
EOF
    cat > "$mounts" <<'EOF'
/dev/sda2 / ext4 rw,relatime 0 0
EOF

    run_precheck PATCH_GREMLIN_FSTAB_FILE="$fstab" PATCH_GREMLIN_MOUNTS_FILE="$mounts"
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'configured in fstab as a separate mount but is not mounted' "$SANDBOX/state/precheck"

    # Once mounted, the precheck passes cleanly.
    printf '/dev/sda1 %s ext4 rw,relatime 0 0\n' "$SANDBOX/bootfs" >> "$mounts"
    run_precheck PATCH_GREMLIN_FSTAB_FILE="$fstab" PATCH_GREMLIN_MOUNTS_FILE="$mounts"
    [ "$status" -eq 0 ]
    grep -Fxq 'precheck_status=ok' "$SANDBOX/state/precheck"

    # An fstab with only / and /boot/efi (no separate /boot) does not false-positive.
    cat > "$fstab" <<EOF
UUID=root-1 / ext4 defaults 0 1
UUID=efi-1 $SANDBOX/bootfs/efi vfat defaults 0 2
EOF
    cat > "$mounts" <<'EOF'
/dev/sda2 / ext4 rw,relatime 0 0
EOF
    run_precheck PATCH_GREMLIN_FSTAB_FILE="$fstab" PATCH_GREMLIN_MOUNTS_FILE="$mounts"
    [ "$status" -eq 0 ]
    grep -Fxq 'precheck_status=ok' "$SANDBOX/state/precheck"

    # Symlinked /boot pointing to another dir: fstab lists the symlink path, must verify canonical target is mounted.
    real_boot_target="$SANDBOX/srv-boot"
    mkdir -p "$real_boot_target"
    boot_link="$SANDBOX/boot-link"
    ln -s "$real_boot_target" "$boot_link"
    cat > "$fstab" <<EOF
UUID=root-1 / ext4 defaults 0 1
UUID=boot-1 $boot_link ext4 defaults 0 2
EOF
    cat > "$mounts" <<'EOF'
/dev/sda2 / ext4 rw,relatime 0 0
EOF
    run_precheck PATCH_GREMLIN_BOOT_FS="$boot_link" \
        PATCH_GREMLIN_FSTAB_FILE="$fstab" PATCH_GREMLIN_MOUNTS_FILE="$mounts"
    [ "$status" -ne 0 ]
    grep -Fxq 'precheck_status=blocked' "$SANDBOX/state/precheck"
    grep -Fq 'configured in fstab as a separate mount but is not mounted' "$SANDBOX/state/precheck"

    # Once canonical target is mounted, symlinked /boot passes cleanly.
    printf '/dev/sda1 %s ext4 rw,relatime 0 0\n' "$real_boot_target" >> "$mounts"
    run_precheck PATCH_GREMLIN_BOOT_FS="$boot_link" \
        PATCH_GREMLIN_FSTAB_FILE="$fstab" PATCH_GREMLIN_MOUNTS_FILE="$mounts"
    [ "$status" -eq 0 ]
    grep -Fxq 'precheck_status=ok' "$SANDBOX/state/precheck"
}
