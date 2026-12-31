#!/bin/bash
# Timer-driven Prometheus textfile collector for Patch Gremlin.
set -uo pipefail

STATE_FILE="${PATCH_GREMLIN_STATE_DIR:-/var/lib/patch-gremlin}/state"
PRECHECK_FILE="${PATCH_GREMLIN_STATE_DIR:-/var/lib/patch-gremlin}/precheck"
FALLBACK_PRECHECK_FILE="${PATCH_GREMLIN_RUN_DIR:-/run/patch-gremlin}/precheck"
TEXTFILE_DIR="${PATCH_GREMLIN_TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}"
OUTPUT_FILE="$TEXTFILE_DIR/patch_gremlin.prom"
STALE_SECONDS="${PATCH_GREMLIN_STATE_STALE_SECONDS:-129600}"
REBOOT_FILE="${PATCH_GREMLIN_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
REBOOT_PKGS_FILE="${PATCH_GREMLIN_REBOOT_REQUIRED_PKGS_FILE:-/var/run/reboot-required.pkgs}"
APT_STAMP_FILE="${PATCH_GREMLIN_APT_STAMP_FILE:-/var/lib/apt/periodic/update-success-stamp}"
APT_LISTS_DIR="${PATCH_GREMLIN_APT_LISTS_DIR:-/var/lib/apt/lists}"
APT_LISTS_MAX_AGE_SECONDS="${PATCH_GREMLIN_APT_LISTS_MAX_AGE_SECONDS:-259200}"

now="$(date +%s)"
if [[ ! "$now" =~ ^[0-9]+$ ]]; then
    echo "Unable to determine current Unix timestamp" >&2
    exit 1
fi

last_run_epoch=0
last_success_epoch=0
last_status=unknown
held_back_count=0

has_precheck=false
precheck_ok=0
has_quorum=false
proxmox_quorum=0

read_state() {
    local file="$1" line key value mode owner expected
    [[ -f "$file" && -r "$file" && ! -L "$file" ]] || return 1
    mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || return 1
    owner="$(stat -c '%u' -- "$file" 2>/dev/null)" || return 1
    expected=0
    if [[ $(id -u) -ne 0 ]]; then
        expected="$(id -u)"
    fi
    (((8#$mode & 022) == 0)) || return 1
    [[ "$owner" == "$expected" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            last_run_epoch | last_success_epoch | held_back_count)
                if [[ "$value" =~ ^[0-9]+$ ]]; then
                    printf -v "$key" %s "$value"
                fi
                ;;
            last_status)
                if [[ "$value" =~ ^(updated|no-updates|updates-available|error|failed|none)$ ]]; then
                    last_status="$value"
                fi
                ;;
        esac
    done <"$file"
}

read_precheck_one() {
    local file="$1" line key value mode owner expected
    local parsed_status="" parsed_quorum="" parsed_quorum_ok="" parsed_epoch=0
    PRECHECK_ONE_STATUS=""
    PRECHECK_ONE_QUORUM=""
    PRECHECK_ONE_QUORUM_OK=""
    PRECHECK_ONE_EPOCH=0
    [[ -f "$file" && -r "$file" && ! -L "$file" ]] || return 1
    mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || return 1
    owner="$(stat -c '%u' -- "$file" 2>/dev/null)" || return 1
    expected=0
    if [[ "$(id -u)" -ne 0 ]]; then
        expected="$(id -u)"
    fi
    (((8#$mode & 022) == 0)) || return 1
    [[ "$owner" == "$expected" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            precheck_status)
                if [[ "$value" =~ ^(ok|blocked)$ ]]; then
                    parsed_status="$value"
                fi
                ;;
            precheck_epoch)
                if [[ "$value" =~ ^[0-9]+$ ]]; then
                    parsed_epoch="$value"
                fi
                ;;
            quorum_status)
                if [[ "$value" =~ ^(ok|lost|na)$ ]]; then
                    parsed_quorum="$value"
                fi
                ;;
            quorum_ok)
                if [[ "$value" =~ ^(1|0|na)$ ]]; then
                    parsed_quorum_ok="$value"
                fi
                ;;
        esac
    done <"$file"
    [[ -n "$parsed_status" ]] || return 1
    PRECHECK_ONE_STATUS="$parsed_status"
    PRECHECK_ONE_QUORUM="$parsed_quorum"
    PRECHECK_ONE_QUORUM_OK="$parsed_quorum_ok"
    PRECHECK_ONE_EPOCH="$parsed_epoch"
    return 0
}

read_precheck() {
    local candidate best_status="" best_quorum="" best_quorum_ok="" best_epoch=-1
    for candidate in "$PRECHECK_FILE" "$FALLBACK_PRECHECK_FILE"; do
        if read_precheck_one "$candidate"; then
            if ((PRECHECK_ONE_EPOCH >= best_epoch)); then
                best_status="$PRECHECK_ONE_STATUS"
                best_quorum="$PRECHECK_ONE_QUORUM"
                best_quorum_ok="$PRECHECK_ONE_QUORUM_OK"
                best_epoch="$PRECHECK_ONE_EPOCH"
            fi
        fi
    done
    case "$best_status" in
        ok)
            has_precheck=true
            precheck_ok=1
            ;;
        blocked)
            has_precheck=true
            precheck_ok=0
            ;;
    esac
    case "$best_quorum" in
        ok)
            has_quorum=true
            proxmox_quorum=1
            ;;
        lost)
            has_quorum=true
            proxmox_quorum=0
            ;;
        "")
            case "$best_quorum_ok" in
                1)
                    has_quorum=true
                    proxmox_quorum=1
                    ;;
                0)
                    has_quorum=true
                    proxmox_quorum=0
                    ;;
            esac
            ;;
    esac
    return 0
}

state_ok=false
if read_state "$STATE_FILE" && ((last_run_epoch > 0)) && ((now - last_run_epoch <= STALE_SECONDS)); then
    state_ok=true
fi
if [[ "$state_ok" != true ]]; then
    last_status=unknown
elif [[ "$last_status" == no-updates || "$last_status" == updates-available ]]; then
    last_status=none
elif [[ "$last_status" == error ]]; then
    last_status=failed
fi
if [[ "$last_status" == updated && "$last_success_epoch" -eq 0 ]]; then
    last_success_epoch="$last_run_epoch"
fi

apt_lists_ok=false
effective_lists_mtime=0

check_apt_lists_freshness() {
    local f base mtime all_mtime=0 sec_mtime=0 lists_mtime=0 stamp_mtime=0 has_pkg_index=false
    local -a all_files=() pkg_files=()

    if [[ -z "$APT_LISTS_DIR" || "$APT_LISTS_DIR" == */ || ! -d "$APT_LISTS_DIR" || -L "$APT_LISTS_DIR" || ! -r "$APT_LISTS_DIR" || ! -x "$APT_LISTS_DIR" ]]; then
        return 1
    fi

    for f in "$APT_LISTS_DIR"/*_InRelease "$APT_LISTS_DIR"/*_Release; do
        [[ -e "$f" || -L "$f" ]] || continue
        all_files+=("$f")
    done

    if ((${#all_files[@]} == 0)); then
        return 1
    fi

    for f in "$APT_LISTS_DIR"/*_Packages "$APT_LISTS_DIR"/*_Packages.*; do
        [[ -e "$f" || -L "$f" ]] || continue
        pkg_files+=("$f")
    done

    if ((${#pkg_files[@]} == 0)); then
        return 1
    fi

    for f in "${pkg_files[@]}"; do
        if [[ -L "$f" || ! -f "$f" || ! -r "$f" ]]; then
            return 1
        fi
        if [[ -s "$f" ]]; then
            has_pkg_index=true
        fi
    done

    if [[ "$has_pkg_index" != true ]]; then
        return 1
    fi

    for f in "${all_files[@]}"; do
        if [[ -L "$f" || ! -f "$f" || ! -r "$f" ]]; then
            return 1
        fi
        mtime="$(stat -c '%Y' -- "$f" 2>/dev/null)" || return 1
        if [[ ! "$mtime" =~ ^[0-9]+$ ]] || ((mtime <= 0 || mtime > now + 60)); then
            return 1
        fi
        if ((all_mtime == 0 || mtime < all_mtime)); then
            all_mtime="$mtime"
        fi
        base="$(basename -- "$f")"
        if [[ "$base" == *-security* ]]; then
            if ((sec_mtime == 0 || mtime < sec_mtime)); then
                sec_mtime="$mtime"
            fi
        fi
    done

    if ((sec_mtime > 0)); then
        lists_mtime="$sec_mtime"
    else
        lists_mtime="$all_mtime"
    fi

    if [[ -n "$APT_STAMP_FILE" ]]; then
        if [[ "$APT_STAMP_FILE" == */ || -L "$APT_STAMP_FILE" ]]; then
            return 1
        fi
        if [[ -e "$APT_STAMP_FILE" ]]; then
            if [[ ! -f "$APT_STAMP_FILE" || ! -r "$APT_STAMP_FILE" ]]; then
                return 1
            fi
            stamp_mtime="$(stat -c '%Y' -- "$APT_STAMP_FILE" 2>/dev/null)" || return 1
            if [[ ! "$stamp_mtime" =~ ^[0-9]+$ ]] || ((stamp_mtime <= 0 || stamp_mtime > now + 60)); then
                return 1
            fi
        fi
    fi

    if ((stamp_mtime > 0 && stamp_mtime < lists_mtime)); then
        effective_lists_mtime="$stamp_mtime"
    else
        effective_lists_mtime="$lists_mtime"
    fi
    if [[ ! "$APT_LISTS_MAX_AGE_SECONDS" =~ ^[1-9][0-9]*$ ]] ||
        ((${#APT_LISTS_MAX_AGE_SECONDS} > 10 || APT_LISTS_MAX_AGE_SECONDS > 31536000)); then
        return 1
    fi
    if ((now - effective_lists_mtime > APT_LISTS_MAX_AGE_SECONDS)); then
        return 1
    fi
    apt_lists_ok=true
    return 0
}

check_apt_lists_freshness || true

apt_lists_age=0
if ((effective_lists_mtime > 0)); then
    apt_lists_age=$((now - effective_lists_mtime))
    if ((apt_lists_age < 0)); then
        apt_lists_age=0
    fi
fi

apt_ok=false
simulation=""
if [[ -n "${PATCH_GREMLIN_APT_SIMULATION_FILE:-}" ]]; then
    if [[ ! -L "$PATCH_GREMLIN_APT_SIMULATION_FILE" && -f "$PATCH_GREMLIN_APT_SIMULATION_FILE" && -r "$PATCH_GREMLIN_APT_SIMULATION_FILE" ]]; then
        simulation="$(<"$PATCH_GREMLIN_APT_SIMULATION_FILE")"
        apt_ok=true
    fi
elif command -v apt-get >/dev/null 2>&1; then
    if simulation="$(apt-get -s upgrade 2>/dev/null)"; then
        apt_ok=true
    fi
fi

declare -A pending_candidates=() candidate_kind=()
pending_all=0
if [[ "$apt_ok" == true ]]; then
    sim_packages=""
    if ! sim_packages="$(printf '%s\n' "$simulation" | awk '
        /^Inst / {
            if ($2 ~ /^[a-z0-9][a-z0-9+.-]*(:[a-z0-9]+)?$/) {
                print $2
            } else {
                bad = 1
            }
        }
        END { if (bad) exit 1 }
    ')"; then
        apt_ok=false
    else
        while IFS= read -r package; do
            if [[ -n "$package" ]]; then
                pending_candidates["$package"]=1
            fi
        done <<<"$sim_packages"
        pending_all="${#pending_candidates[@]}"
    fi
fi

policy_ok=false
policy=""
if [[ "$apt_ok" == true ]]; then
    if ((pending_all == 0)); then
        policy_ok=true
    elif [[ -n "${PATCH_GREMLIN_APT_POLICY_FILE:-}" ]]; then
        if [[ ! -L "$PATCH_GREMLIN_APT_POLICY_FILE" && -f "$PATCH_GREMLIN_APT_POLICY_FILE" && -r "$PATCH_GREMLIN_APT_POLICY_FILE" ]]; then
            policy="$(<"$PATCH_GREMLIN_APT_POLICY_FILE")"
            policy_ok=true
        fi
    elif command -v apt-cache >/dev/null 2>&1; then
        mapfile -t policy_packages < <(printf '%s\n' "${!pending_candidates[@]}" | LC_ALL=C sort)
        if policy="$(apt-cache policy -- "${policy_packages[@]}" 2>/dev/null)"; then
            policy_ok=true
        fi
    fi
fi

collector_success=0
pending_security=0
pending_proxmox=0
held=0

if [[ "$apt_lists_ok" == true && "$apt_ok" == true && "$policy_ok" == true ]]; then
    policy_parsed_ok=true
    if ((pending_all > 0)); then
        # Accept only the stock apt-cache policy shape. Classification uses the
        # candidate version's exact repository row and exact repository host;
        # package text is data throughout and is never evaluated as shell input.
        policy_rows=""
        if ! policy_rows="$(printf '%s\n' "$policy" | awk '
            function reset() { pkg=""; candidate=""; matched=0 }
            /^[a-z0-9][a-z0-9+.-]*(:[a-z0-9]+)?:$/ {
                reset(); pkg=substr($0, 1, length($0)-1); next
            }
            pkg != "" && $1 == "Candidate:" && NF == 2 { candidate=$2; next }
            pkg != "" && candidate != "" && NF == 2 && $2 ~ /^[0-9]+$/ {
                matched = ($1 == candidate) ? 1 : 0
                next
            }
            pkg != "" && candidate != "" && NF == 3 && $1 == "***" && $3 ~ /^[0-9]+$/ {
                matched = ($2 == candidate) ? 1 : 0
                next
            }
            matched && NF == 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^https?:\/\/[^[:space:]]+$/ &&
                $3 ~ /^[a-z0-9.+_-]+\/[a-z0-9.+_-]+$/ && $4 ~ /^[a-z0-9]+$/ && $5 == "Packages" {
                kind="other"
                if ($2 ~ /^https?:\/\/(download|enterprise)\.proxmox\.com\//) kind="proxmox"
                else if ($2 ~ /^https?:\/\/security\.debian\.org\// && $3 ~ /-security\//) kind="security"
                else if ($2 ~ /^https?:\/\/(security|ports|archive|esm)\.ubuntu\.com\// && $3 ~ /(-security|esm-infra|esm-apps)\//) kind="security"
                print pkg "\t" kind
            }
        ')"; then
            policy_parsed_ok=false
        else
            while IFS=$'\t' read -r package kind; do
                [[ -n "$package" && ${pending_candidates[$package]+present} ]] || continue
                case "$kind" in
                    proxmox | security)
                        candidate_kind["$package"]="$kind"
                        ;;
                    other)
                        if [[ -z "${candidate_kind[$package]:-}" ]]; then
                            candidate_kind["$package"]="other"
                        fi
                        ;;
                esac
            done <<<"$policy_rows"
            for package in "${!pending_candidates[@]}"; do
                if [[ -z "${candidate_kind[$package]:-}" ]]; then
                    policy_parsed_ok=false
                    break
                fi
            done
        fi
    fi

    if [[ "$policy_parsed_ok" == true ]]; then
        if ! held="$(printf '%s\n' "$simulation" | awk '
            /^The following packages have been kept back:/ {
                in_list=1
                sub(/^The following packages have been kept back:[[:space:]]*/, "")
                for (i=1; i<=NF; i++) if ($i ~ /^[a-z0-9][a-z0-9+.-]*(:[a-z0-9]+)?$/) count++
                next
            }
            in_list && /^  / {
                for (i=1; i<=NF; i++) if ($i ~ /^[a-z0-9][a-z0-9+.-]*(:[a-z0-9]+)?$/) count++
                next
            }
            in_list { in_list=0 }
            END { print count + 0 }
        ')"; then
            policy_parsed_ok=false
        fi
    fi

    if [[ "$policy_parsed_ok" == true ]]; then
        collector_success=1
        for package in "${!pending_candidates[@]}"; do
            if [[ "${candidate_kind[$package]:-}" == security ]]; then
                pending_security=$((pending_security + 1))
            elif [[ "${candidate_kind[$package]:-}" == proxmox ]]; then
                pending_proxmox=$((pending_proxmox + 1))
            fi
        done
        if [[ ! "$held" =~ ^[0-9]+$ || "$held" -le 0 ]]; then
            held="${held_back_count:-0}"
        fi
    fi
fi

read_precheck || true

reboot=0
reboot_since=0
if [[ -f "$REBOOT_FILE" && ! -L "$REBOOT_FILE" ]]; then
    reboot=1
    reboot_mtime="$(stat -c '%Y' -- "$REBOOT_FILE" 2>/dev/null || printf '0')"
    if [[ "$reboot_mtime" =~ ^[0-9]+$ ]] && ((reboot_mtime > 0 && reboot_mtime <= now)); then
        reboot_since="$reboot_mtime"
    fi
fi
reboot_packages=0
if [[ ! -L "$REBOOT_PKGS_FILE" && -f "$REBOOT_PKGS_FILE" && -r "$REBOOT_PKGS_FILE" ]]; then
    reboot_packages="$(awk 'NF { count++ } END { print count + 0 }' "$REBOOT_PKGS_FILE")"
fi

validate_textfile_dir() {
    local mode owner current_uid resolved
    if [[ "$TEXTFILE_DIR" != /* || ! -d "$TEXTFILE_DIR" || -L "$TEXTFILE_DIR" ]]; then
        echo "Refusing unsafe Prometheus textfile directory" >&2
        return 1
    fi
    resolved="$(realpath -e -- "$TEXTFILE_DIR" 2>/dev/null)" || {
        echo "Refusing unsafe Prometheus textfile directory" >&2
        return 1
    }
    if [[ "$resolved" != "$TEXTFILE_DIR" ]]; then
        echo "Refusing unsafe Prometheus textfile directory" >&2
        return 1
    fi
    mode="$(stat -c '%a' -- "$TEXTFILE_DIR" 2>/dev/null)" || return 1
    owner="$(stat -c '%u' -- "$TEXTFILE_DIR" 2>/dev/null)" || return 1
    current_uid="$(id -u)" || return 1
    if [[ "$owner" != 0 && "$owner" != "$current_uid" ]]; then
        echo "Refusing Prometheus textfile directory with an unexpected owner" >&2
        return 1
    fi
    if (((8#$mode & 8#1022) != 0)); then
        echo "Refusing writable or sticky Prometheus textfile directory" >&2
        return 1
    fi
}

validate_textfile_dir || exit 1
if [[ -L "$OUTPUT_FILE" ]]; then
    echo "Refusing symlinked Prometheus output file" >&2
    exit 1
fi
umask 022
tmp="$(mktemp "$TEXTFILE_DIR/.patch_gremlin.prom.tmp.XXXXXX")" || exit 1
trap 'rm -f "$tmp"' EXIT
exec 3>"$tmp" || exit 1
{
    echo '# HELP patch_gremlin_collector_success Whether APT list freshness and upgrade simulation collection succeeded (1 = success, 0 = failure).'
    echo '# TYPE patch_gremlin_collector_success gauge'
    echo "patch_gremlin_collector_success $collector_success"
    echo '# HELP patch_gremlin_apt_lists_timestamp_seconds Effective Unix timestamp of the oldest validated APT release list or update stamp (0 when unavailable or invalid).'
    echo '# TYPE patch_gremlin_apt_lists_timestamp_seconds gauge'
    echo "patch_gremlin_apt_lists_timestamp_seconds $effective_lists_mtime"
    if ((effective_lists_mtime > 0)); then
        echo '# HELP patch_gremlin_apt_lists_age_seconds Age in seconds since the effective APT release list or update stamp timestamp.'
        echo '# TYPE patch_gremlin_apt_lists_age_seconds gauge'
        echo "patch_gremlin_apt_lists_age_seconds $apt_lists_age"
    fi
    echo '# HELP patch_gremlin_last_success_timestamp_seconds Unix timestamp of the last successful Patch Gremlin run.'
    echo '# TYPE patch_gremlin_last_success_timestamp_seconds gauge'
    echo "patch_gremlin_last_success_timestamp_seconds $last_success_epoch"
    echo '# HELP patch_gremlin_last_run_timestamp_seconds Unix timestamp of the last Patch Gremlin run.'
    echo '# TYPE patch_gremlin_last_run_timestamp_seconds gauge'
    echo "patch_gremlin_last_run_timestamp_seconds $last_run_epoch"
    if ((collector_success == 1)); then
        echo '# HELP patch_gremlin_pending_packages Number of pending upgradable packages by origin kind.'
        echo '# TYPE patch_gremlin_pending_packages gauge'
        printf 'patch_gremlin_pending_packages{kind="all"} %s\n' "$pending_all"
        printf 'patch_gremlin_pending_packages{kind="security"} %s\n' "$pending_security"
        printf 'patch_gremlin_pending_packages{kind="proxmox"} %s\n' "$pending_proxmox"
        echo '# HELP patch_gremlin_held_back_packages Number of packages held back from upgrade.'
        echo '# TYPE patch_gremlin_held_back_packages gauge'
        echo "patch_gremlin_held_back_packages $held"
    fi
    echo '# HELP patch_gremlin_reboot_required Whether the host reports a reboot is required (1 = yes, 0 = no).'
    echo '# TYPE patch_gremlin_reboot_required gauge'
    echo "patch_gremlin_reboot_required $reboot"
    echo '# HELP node_reboot_required Compatibility alias indicating whether the host reports a reboot is required (1 = yes, 0 = no).'
    echo '# TYPE node_reboot_required gauge'
    echo "node_reboot_required $reboot"
    echo '# HELP patch_gremlin_reboot_required_since_timestamp_seconds Unix timestamp when reboot-required was created, or 0 if not required.'
    echo '# TYPE patch_gremlin_reboot_required_since_timestamp_seconds gauge'
    echo "patch_gremlin_reboot_required_since_timestamp_seconds $reboot_since"
    echo '# HELP patch_gremlin_reboot_required_packages Number of packages listed in reboot-required.pkgs.'
    echo '# TYPE patch_gremlin_reboot_required_packages gauge'
    echo "patch_gremlin_reboot_required_packages $reboot_packages"
    if [[ "$has_precheck" == true ]]; then
        echo '# HELP patch_gremlin_precheck_ok Result of the latest pre-patch safety check (1 = ok, 0 = blocked).'
        echo '# TYPE patch_gremlin_precheck_ok gauge'
        echo "patch_gremlin_precheck_ok $precheck_ok"
    fi
    if [[ "$has_quorum" == true ]]; then
        echo '# HELP patch_gremlin_proxmox_quorum Proxmox cluster quorum state from latest pre-patch check (1 = quorate, 0 = lost).'
        echo '# TYPE patch_gremlin_proxmox_quorum gauge'
        echo "patch_gremlin_proxmox_quorum $proxmox_quorum"
    fi
    echo '# HELP patch_gremlin_last_run_status One-hot indicator of the last Patch Gremlin run status.'
    echo '# TYPE patch_gremlin_last_run_status gauge'
    for status in updated none failed unknown; do
        value=0
        if [[ "$last_status" == "$status" ]]; then
            value=1
        fi
        printf 'patch_gremlin_last_run_status{status="%s"} %s\n' "$status" "$value"
    done
} >&3
exec 3>&-
chmod 0644 -- "$tmp" || exit 1
mv -f -- "$tmp" "$OUTPUT_FILE"
trap - EXIT
