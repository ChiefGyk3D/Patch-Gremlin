#!/bin/bash
#
# Patch Gremlin - Pre-patch enterprise safety checks
# Verifies free disk space on / and /boot, dpkg database health, and Proxmox
# cluster quorum before unattended-upgrades applies packages.
# https://github.com/ChiefGyk3D/Patch-Gremlin

set -euo pipefail

PATCH_GREMLIN_VERSION="2.1.1"

STATE_DIR="${PATCH_GREMLIN_STATE_DIR:-/var/lib/patch-gremlin}"
STATE_DIR="${STATE_DIR%/}"
[[ -n "$STATE_DIR" ]] || STATE_DIR="/"
PRECHECK_FILE="${STATE_DIR}/precheck"

RUN_DIR="${PATCH_GREMLIN_RUN_DIR:-/run/patch-gremlin}"
RUN_DIR="${RUN_DIR%/}"
[[ -n "$RUN_DIR" ]] || RUN_DIR="/"
FALLBACK_PRECHECK_FILE="${RUN_DIR}/precheck"

ROOT_FS="${PATCH_GREMLIN_ROOT_FS:-/}"
BOOT_FS="${PATCH_GREMLIN_BOOT_FS:-/boot}"
normalize_path() {
    local raw="$1" out
    out="$(realpath -ms -- "$raw" 2>/dev/null || printf '%s' "$raw")"
    while [[ "$out" == *//* ]]; do
        out="${out//\/\//\/}"
    done
    while [[ "$out" != "/" && "$out" == */ ]]; do
        out="${out%/}"
    done
    printf '%s' "${out:-/}"
}

BOOT_FS_LEXICAL="$(normalize_path "$BOOT_FS")"
if [[ -n "${PATCH_GREMLIN_FSTAB_FILE+x}" ]]; then
    FSTAB_FILE="$PATCH_GREMLIN_FSTAB_FILE"
elif [[ "$BOOT_FS_LEXICAL" != "/boot" ]]; then
    FSTAB_FILE=""
else
    FSTAB_FILE="/etc/fstab"
fi
MOUNTS_FILE="${PATCH_GREMLIN_MOUNTS_FILE:-/proc/mounts}"

PVE_ROOT="$(normalize_path "${PATCH_GREMLIN_PVE_ROOT:-/etc/pve}")"
PVE_VERSION_BIN="${PATCH_GREMLIN_PVE_VERSION_BIN:-/usr/bin/pveversion}"
if [[ -n "${PATCH_GREMLIN_COROSYNC_CONF+x}" ]]; then
    COROSYNC_CONF="$PATCH_GREMLIN_COROSYNC_CONF"
elif [[ "$PVE_ROOT" != "/etc/pve" ]]; then
    COROSYNC_CONF=""
else
    COROSYNC_CONF="/etc/corosync/corosync.conf"
fi

MIN_ROOT_MIB="${PATCH_GREMLIN_MIN_ROOT_MIB:-2048}"
MIN_BOOT_MIB="${PATCH_GREMLIN_MIN_BOOT_MIB:-200}"
CMD_TIMEOUT="${PATCH_GREMLIN_PRECHECK_TIMEOUT:-15}"
FORCE_SYSTEMCTL="${PATCH_GREMLIN_FORCE_SYSTEMCTL:-false}"

PRECHECK_TMP=""
# shellcheck disable=SC2317,SC2329 # invoked via EXIT trap
cleanup() {
    if [[ -n "$PRECHECK_TMP" ]]; then
        rm -f -- "$PRECHECK_TMP"
    fi
}

usage() {
    cat <<EOF
Patch Gremlin pre-patch safety check v${PATCH_GREMLIN_VERSION}

Usage: patch-gremlin-precheck [OPTIONS]

Verifies free space on / and /boot, dpkg --audit cleanliness, and Proxmox VE
cluster quorum (when clustered) before unattended-upgrades runs.

Options:
  -h, --help      Show this help and exit
  -V, --version   Show the version and exit

Environment:
  PATCH_GREMLIN_MIN_ROOT_MIB=2048     Minimum free MiB on /
  PATCH_GREMLIN_MIN_BOOT_MIB=200      Minimum free MiB on /boot (if present)
  PATCH_GREMLIN_STATE_DIR=PATH        State directory (default: /var/lib/patch-gremlin)
  PATCH_GREMLIN_PRECHECK_TIMEOUT=15   Per-command timeout in seconds
EOF
}

log_msg() {
    logger -t "patch-gremlin-precheck" -- "$*" 2>/dev/null || true
    printf '%s\n' "$*" >&2
}

sanitize_reason() {
    printf '%s' "$1" |
        tr '\r\n\t' '   ' |
        tr -cd '[:print:]' |
        sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' |
        cut -c1-256
}

run_bounded() {
    timeout -k 5 "$CMD_TIMEOUT" "$@"
}

validate_dir_for_file() {
    local dir="$1" file="$2" resolved mode owner current_uid
    if [[ "$dir" != /* ]]; then
        log_msg "Refusing non-absolute state directory"
        return 1
    fi
    if [[ -L "$dir" ]]; then
        log_msg "Refusing symlinked state directory"
        return 1
    fi
    if [[ ! -e "$dir" ]]; then
        install -d -m 755 -- "$dir" || return 1
    fi
    if [[ ! -d "$dir" || -L "$dir" ]]; then
        log_msg "Refusing unsafe state directory"
        return 1
    fi
    resolved="$(realpath -e -- "$dir" 2>/dev/null)" || return 1
    if [[ "$resolved" != "$dir" ]]; then
        log_msg "Refusing state directory with symlinked path component"
        return 1
    fi
    mode="$(stat -c '%a' -- "$dir" 2>/dev/null)" || return 1
    owner="$(stat -c '%u' -- "$dir" 2>/dev/null)" || return 1
    current_uid="$(id -u)" || return 1
    if [[ "$owner" != "0" && "$owner" != "$current_uid" ]]; then
        log_msg "Refusing state directory with unexpected owner"
        return 1
    fi
    if (((8#$mode & 8#1022) != 0)); then
        log_msg "Refusing writable or sticky state directory"
        return 1
    fi
    if [[ -L "$file" ]]; then
        log_msg "Refusing symlinked precheck state file"
        return 1
    fi
    if [[ -e "$file" && ! -f "$file" ]]; then
        log_msg "Refusing non-regular precheck state file"
        return 1
    fi
    return 0
}

write_precheck_file_to() {
    local dir="$1" target="$2" status="$3" reason="$4" epoch="$5" quorum_status="$6" quorum_ok="$7"
    validate_dir_for_file "$dir" "$target" || return 1
    umask 077
    PRECHECK_TMP="$(mktemp "$dir/.precheck.tmp.XXXXXX")" || return 1
    chmod 600 -- "$PRECHECK_TMP" || return 1
    if ! {
        printf 'precheck_status=%s\n' "$status"
        printf 'precheck_reason=%s\n' "$reason"
        printf 'precheck_epoch=%s\n' "$epoch"
        printf 'quorum_status=%s\n' "$quorum_status"
        printf 'quorum_ok=%s\n' "$quorum_ok"
    } >"$PRECHECK_TMP"; then
        rm -f -- "$PRECHECK_TMP"
        PRECHECK_TMP=""
        return 1
    fi
    chmod 600 -- "$PRECHECK_TMP" || return 1
    if [[ -L "$target" ]]; then
        log_msg "Refusing symlinked precheck state file"
        rm -f -- "$PRECHECK_TMP"
        PRECHECK_TMP=""
        return 1
    fi
    if ! mv -f -- "$PRECHECK_TMP" "$target"; then
        rm -f -- "$PRECHECK_TMP"
        PRECHECK_TMP=""
        return 1
    fi
    PRECHECK_TMP=""
    return 0
}

clear_fallback_precheck() {
    if [[ -f "$FALLBACK_PRECHECK_FILE" && ! -L "$FALLBACK_PRECHECK_FILE" ]]; then
        if validate_dir_for_file "$RUN_DIR" "$FALLBACK_PRECHECK_FILE" >/dev/null 2>&1; then
            rm -f -- "$FALLBACK_PRECHECK_FILE" || true
        fi
    fi
}

write_precheck_state() {
    local status="$1" reason="$2" epoch="$3" quorum_status="$4" quorum_ok="$5"
    if write_precheck_file_to "$STATE_DIR" "$PRECHECK_FILE" "$status" "$reason" "$epoch" "$quorum_status" "$quorum_ok"; then
        clear_fallback_precheck
        return 0
    fi
    if [[ "$status" == "blocked" ]]; then
        if write_precheck_file_to "$RUN_DIR" "$FALLBACK_PRECHECK_FILE" "$status" "$reason" "$epoch" "$quorum_status" "$quorum_ok"; then
            log_msg "Recorded blocked precheck state in runtime fallback ${FALLBACK_PRECHECK_FILE}"
            return 0
        fi
    fi
    return 1
}

trigger_notifier() {
    if [[ -d /run/systemd/system || "$FORCE_SYSTEMCTL" == "true" ]]; then
        if command -v systemctl >/dev/null 2>&1; then
            if command -v timeout >/dev/null 2>&1; then
                run_bounded systemctl start --no-block update-notifier.service >/dev/null 2>&1 || true
            else
                log_msg "WARNING: skipping update-notifier.service trigger because timeout command is unavailable"
            fi
        fi
    fi
}

FAILURES=()
add_failure() {
    FAILURES+=("$1")
}

check_boot_mount() {
    local fstab_target="$1" mount_target="${2:-$1}" configured="" mounted=""
    [[ -n "$FSTAB_FILE" ]] || return 0
    if [[ ! -e "$FSTAB_FILE" ]]; then
        return 0
    fi
    if [[ ! -r "$FSTAB_FILE" ]]; then
        add_failure "cannot read fstab to verify /boot mount"
        return 1
    fi
    if ! configured="$(awk -v t1="$fstab_target" -v t2="$mount_target" '
        /^[[:space:]]*#/ || NF < 4 { next }
        {
            mp = $2
            gsub(/\/+/, "/", mp)
            if (mp != "/") sub(/\/$/, "", mp)
            if (mp == t1 || mp == t2) {
                print "yes"
                exit 0
            }
        }
    ' "$FSTAB_FILE" 2>/dev/null)"; then
        add_failure "cannot parse fstab to verify /boot mount"
        return 1
    fi
    [[ "$configured" == "yes" ]] || return 0
    if [[ ! -r "$MOUNTS_FILE" ]]; then
        add_failure "cannot read mounts table to verify /boot mount"
        return 1
    fi
    if ! mounted="$(awk -v target="$mount_target" '
        NF >= 2 {
            mp = $2
            gsub(/\/+/, "/", mp)
            if (mp != "/") sub(/\/$/, "", mp)
            if (mp == target) {
                print "yes"
                exit 0
            }
        }
    ' "$MOUNTS_FILE" 2>/dev/null)"; then
        add_failure "cannot parse mounts table to verify /boot mount"
        return 1
    fi
    if [[ "$mounted" != "yes" ]]; then
        add_failure "/boot is configured in fstab as a separate mount but is not mounted"
        return 1
    fi
    return 0
}

check_fs_space() {
    local label="$1" path="$2" min_mib="$3" df_out avail df_rc=0
    if [[ ! -d "$path" ]]; then
        add_failure "path missing for ${label} free space check"
        return 0
    fi
    if ! command -v df >/dev/null 2>&1; then
        add_failure "df command not found"
        return 0
    fi
    set +e
    df_out="$(run_bounded df -Pm -- "$path" 2>/dev/null)"
    df_rc=$?
    set -e
    if ((df_rc != 0)); then
        add_failure "cannot determine free space on ${label}"
        return 0
    fi
    avail="$(printf '%s\n' "$df_out" | awk 'NR == 2 { print $4 }')"
    if [[ ! "$avail" =~ ^[0-9]+$ ]]; then
        add_failure "cannot parse free space on ${label}"
        return 0
    fi
    if ((10#$avail < 10#$min_mib)); then
        add_failure "insufficient free space on ${label} (${avail} MiB available, need ${min_mib} MiB)"
    fi
}

check_dpkg_audit() {
    local audit_out audit_rc=0
    if ! command -v dpkg >/dev/null 2>&1; then
        add_failure "dpkg command not found"
        return 0
    fi
    set +e
    audit_out="$(run_bounded dpkg --audit 2>&1)"
    audit_rc=$?
    set -e
    if ((audit_rc != 0)); then
        add_failure "dpkg --audit failed (exit ${audit_rc})"
    elif [[ -n "${audit_out//[[:space:]]/}" ]]; then
        add_failure "dpkg --audit reported package database issues"
    fi
}

QUORUM_STATUS="na"
QUORUM_OK="na"

is_proxmox_node() {
    if command -v pvecm >/dev/null 2>&1; then
        return 0
    fi
    if [[ -n "$PVE_VERSION_BIN" && -f "$PVE_VERSION_BIN" && -x "$PVE_VERSION_BIN" ]]; then
        return 0
    fi
    if [[ -d "$PVE_ROOT" && ! -L "$PVE_ROOT" ]]; then
        return 0
    fi
    return 1
}

check_proxmox_quorum() {
    local clustered=false pvecm_out pvecm_rc=0
    if [[ -f "$PVE_ROOT/corosync.conf" ]]; then
        clustered=true
    elif [[ -n "$COROSYNC_CONF" && -f "$COROSYNC_CONF" ]] && is_proxmox_node; then
        clustered=true
    fi
    if [[ "$clustered" != "true" ]]; then
        QUORUM_STATUS="na"
        QUORUM_OK="na"
        return 0
    fi
    if ! command -v pvecm >/dev/null 2>&1; then
        QUORUM_STATUS="lost"
        QUORUM_OK="0"
        add_failure "Proxmox cluster configured but pvecm command not found"
        return 0
    fi
    set +e
    pvecm_out="$(run_bounded pvecm status 2>&1)"
    pvecm_rc=$?
    set -e
    if ((pvecm_rc == 0)) && grep -Eq '^[[:space:]]*Quorate:[[:space:]]+Yes[[:space:]]*$' <<<"$pvecm_out"; then
        QUORUM_STATUS="ok"
        QUORUM_OK="1"
    else
        QUORUM_STATUS="lost"
        QUORUM_OK="0"
        add_failure "Proxmox cluster quorum lost"
    fi
}

main() {
    trap cleanup EXIT
    if [[ $# -gt 0 ]]; then
        case "$1" in
            -h | --help)
                usage
                exit 0
                ;;
            -V | --version)
                printf 'patch-gremlin-precheck %s\n' "$PATCH_GREMLIN_VERSION"
                exit 0
                ;;
            *)
                printf 'Unknown option: %s\n' "$1" >&2
                usage >&2
                exit 2
                ;;
        esac
    fi

    local now
    now="$(date +%s)"

    if ! command -v timeout >/dev/null 2>&1; then
        add_failure "timeout command not found"
    else
        if [[ ! "$CMD_TIMEOUT" =~ ^[1-9][0-9]{0,3}$ ]]; then
            CMD_TIMEOUT=15
            add_failure "invalid PATCH_GREMLIN_PRECHECK_TIMEOUT configuration"
        fi
        if [[ ! "$MIN_ROOT_MIB" =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
            add_failure "invalid PATCH_GREMLIN_MIN_ROOT_MIB configuration"
        else
            check_fs_space "/" "$ROOT_FS" "$MIN_ROOT_MIB"
        fi
        if [[ ! "$MIN_BOOT_MIB" =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
            add_failure "invalid PATCH_GREMLIN_MIN_BOOT_MIB configuration"
        elif [[ -L "$BOOT_FS" ]]; then
            local resolved_boot
            resolved_boot="$(realpath -e -- "$BOOT_FS" 2>/dev/null || true)"
            if [[ -z "$resolved_boot" || ! -d "$resolved_boot" ]]; then
                add_failure "/boot symlink target is missing or not a directory"
            elif check_boot_mount "$BOOT_FS_LEXICAL" "$resolved_boot"; then
                check_fs_space "/boot" "$resolved_boot" "$MIN_BOOT_MIB"
            fi
        elif [[ -d "$BOOT_FS" ]]; then
            local resolved_boot_dir
            resolved_boot_dir="$(realpath -e -- "$BOOT_FS" 2>/dev/null || printf '%s' "$BOOT_FS_LEXICAL")"
            if check_boot_mount "$BOOT_FS_LEXICAL" "$resolved_boot_dir"; then
                check_fs_space "/boot" "$BOOT_FS" "$MIN_BOOT_MIB"
            fi
        elif [[ -e "$BOOT_FS" ]]; then
            add_failure "/boot exists but is not a directory"
        else
            check_boot_mount "$BOOT_FS_LEXICAL" "$BOOT_FS_LEXICAL" || true
        fi

        check_dpkg_audit
        check_proxmox_quorum
    fi

    if [[ ${#FAILURES[@]} -eq 0 ]]; then
        if ! write_precheck_state "ok" "ok" "$now" "$QUORUM_STATUS" "$QUORUM_OK"; then
            local state_err="unable to safely write precheck state"
            write_precheck_file_to "$RUN_DIR" "$FALLBACK_PRECHECK_FILE" "blocked" "$state_err" "$now" "$QUORUM_STATUS" "$QUORUM_OK" || true
            log_msg "Pre-patch safety checks blocked updates: ${state_err}"
            trigger_notifier
            exit 1
        fi
        log_msg "Pre-patch safety checks passed (quorum=${QUORUM_STATUS})"
        exit 0
    fi

    local joined="" item reason
    for item in "${FAILURES[@]}"; do
        if [[ -n "$joined" ]]; then
            joined+="; "
        fi
        joined+="$item"
    done
    reason="$(sanitize_reason "$joined")"
    [[ -n "$reason" ]] || reason="pre-patch safety check failed"

    if ! write_precheck_state "blocked" "$reason" "$now" "$QUORUM_STATUS" "$QUORUM_OK"; then
        log_msg "WARNING: unable to safely write blocked precheck state"
    fi
    log_msg "Pre-patch safety checks blocked updates: ${reason}"
    trigger_notifier
    exit 1
}

main "$@"
