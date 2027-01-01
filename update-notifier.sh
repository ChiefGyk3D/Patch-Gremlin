#!/bin/bash
#
# Patch Gremlin - Multi-Platform Update Notifier
# Sends system update notifications to Discord, Slack, Teams, Matrix, ntfy and Gotify.
# Supports both Doppler and local file storage for secrets.
# https://github.com/ChiefGyk3D/Patch-Gremlin

set -euo pipefail

PATCH_GREMLIN_VERSION="2.2.0"

# ---------------------------------------------------------------------------
# Tunables (environment overridable)
# ---------------------------------------------------------------------------
MAX_LOG_LINES="${PATCH_GREMLIN_MAX_LOG_LINES:-50}"
RETRY_COUNT="${PATCH_GREMLIN_RETRY_COUNT:-3}"
RETRY_DELAY="${PATCH_GREMLIN_RETRY_DELAY:-2}"
CURL_TIMEOUT="${PATCH_GREMLIN_CURL_TIMEOUT:-30}"
DRY_RUN="${PATCH_GREMLIN_DRY_RUN:-false}"
ALLOW_INSECURE_HTTP="${PATCH_GREMLIN_ALLOW_INSECURE_HTTP:-false}"
ALLOW_INSECURE_SECRET_FILE="${PATCH_GREMLIN_ALLOW_INSECURE_SECRET_FILE:-false}"
MAX_PACKAGE_NAMES="${PATCH_GREMLIN_MAX_PACKAGE_NAMES:-20}"
# Send even when there is nothing to report? changes|always
NOTIFY_ON="${PATCH_GREMLIN_NOTIFY_ON:-always}"
BOT_NAME="${PATCH_GREMLIN_BOT_NAME:-Patch Gremlin}"

# Paths (overridable so the suite can run without touching the host)
SECRETS_FILE="${PATCH_GREMLIN_SECRETS_FILE:-/etc/update-notifier/secrets.conf}"
CONFIG_FILE="${PATCH_GREMLIN_CONFIG_FILE:-/etc/update-notifier/config.sh}"
ENV_FILE="${PATCH_GREMLIN_ENV_FILE:-/etc/update-notifier/env}"
STATE_DIR="${PATCH_GREMLIN_STATE_DIR:-/var/lib/patch-gremlin}"
RUN_DIR="${PATCH_GREMLIN_RUN_DIR:-/run/patch-gremlin}"
LOCK_FILE="${PATCH_GREMLIN_LOCK_FILE:-/run/patch-gremlin.lock}"
EVENTS_FILE="${PATCH_GREMLIN_EVENTS_FILE:-}"

# Token confinement. Under systemd, EnvironmentFile= exports DOPPLER_TOKEN into
# this process, and from here into every child (curl, logger, date, ...). Keep
# the value but drop the export flag right away; doppler_cli below puts it into
# the environment of the Doppler CLI process only.
if [[ -n "${DOPPLER_TOKEN+x}" ]]; then export -n DOPPLER_TOKEN; fi
EVENTS_MAX_BYTES="${PATCH_GREMLIN_EVENTS_MAX_BYTES:-1048576}"
readonly EVENTS_MAX_BYTES_LIMIT=1073741824

valid_events_max_bytes() {
    local val="$1"
    [[ "$val" =~ ^[1-9][0-9]*$ ]] || return 1
    ((${#val} <= 10)) || return 1
    ((val <= EVENTS_MAX_BYTES_LIMIT)) || return 1
}

# Discord embed colours
readonly COLOR_GREEN=5814783
readonly COLOR_ORANGE=16744272
readonly COLOR_BLUE=3447003
readonly COLOR_RED=15158332

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
log() {
    # ALWAYS write to stderr. A previous version suppressed this whenever
    # INVOCATION_ID was set, intending "we are under systemd, the journal has
    # it already". That variable is inherited by anything systemd started,
    # including CI runners and any shell spawned from a service, so
    # diagnostics silently vanished exactly where they were most needed.
    #
    # Always send through logger so every trigger path has the patch-gremlin
    # tag. JOURNAL_STREAM only controls whether stderr needs a timestamp.
    logger -t "patch-gremlin" "$*" 2>/dev/null || true
    if [[ -z "${JOURNAL_STREAM:-}" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2
    else
        echo "$*" >&2
    fi
}

usage() {
    cat <<EOF
Patch Gremlin notifier v${PATCH_GREMLIN_VERSION}

Usage: update-notifier.sh [OPTIONS]

Sends a system-update report to every configured notification platform.
Normally invoked by systemd after unattended-upgrades / dnf-automatic.

Options:
  -n, --dry-run    Build the notification but do not send it
  -h, --help       Show this help and exit
  -V, --version    Show the version and exit

Environment:
  PATCH_GREMLIN_DRY_RUN=true          Same as --dry-run
  PATCH_GREMLIN_NOTIFY_ON=changes     Only notify when something changed
  PATCH_GREMLIN_MAX_LOG_LINES=50      Log lines to inspect
  PATCH_GREMLIN_RETRY_COUNT=3         HTTP retries per platform
  PATCH_GREMLIN_RETRY_DELAY=2         Seconds between retries
  PATCH_GREMLIN_CURL_TIMEOUT=30       HTTP timeout in seconds
  PATCH_GREMLIN_BOT_NAME="Patch Gremlin"
  PATCH_GREMLIN_HOSTNAME=web01         Override the reported host name

Secrets are read from Doppler or ${SECRETS_FILE}.
EOF
}

# ---------------------------------------------------------------------------
# Cleanup: ONE trap, one list of files. Registering a second trap would
# silently discard the first, which used to leak the log snapshot every run.
# ---------------------------------------------------------------------------
CLEANUP_FILES=()
cleanup() {
    local f
    for f in "${CLEANUP_FILES[@]:-}"; do
        [[ -n "$f" ]] && rm -f "$f"
    done
    matrix_logout
}
register_temp() { CLEANUP_FILES+=("$1"); }
# Sets MAKE_TEMP_RESULT. Deliberately NOT usable as "$(make_temp)" - a command
# substitution runs in a subshell, so the cleanup registration would be lost
# and the file leaked.
MAKE_TEMP_RESULT=""
make_temp() {
    MAKE_TEMP_RESULT="$(mktemp)"
    register_temp "$MAKE_TEMP_RESULT"
}

# ---------------------------------------------------------------------------
# JSON escaping - one implementation, used for every interpolated value.
# Emits the *contents* of a JSON string (no surrounding quotes).
# ---------------------------------------------------------------------------
json_escape() {
    local raw="$1"
    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$raw" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read())[1:-1], end="")'
    else
        # Pure-bash fallback: backslash, quote, then control characters.
        local s="$raw"
        s="${s//\\/\\\\}"
        s="${s//\"/\\\"}"
        s="${s//$'\t'/\\t}"
        s="${s//$'\r'/}"
        s="${s//$'\n'/\\n}"
        printf '%s' "$s" | tr -d '[:cntrl:]'
    fi
}

# ---------------------------------------------------------------------------
# OS / log-file detection
# ---------------------------------------------------------------------------
detect_os_type() {
    if [[ -n "${PATCH_GREMLIN_OS_TYPE:-}" ]]; then
        printf '%s' "$PATCH_GREMLIN_OS_TYPE"
        return 0
    fi
    if [[ -r /etc/os-release ]]; then
        local ID="" ID_LIKE=""
        # shellcheck source=/dev/null
        . /etc/os-release
        if [[ "${ID:-}" =~ ^(debian|ubuntu|raspbian)$ ]] || [[ "${ID_LIKE:-}" =~ debian ]]; then
            printf 'debian'
            return 0
        fi
        if [[ "${ID:-}" =~ ^(rhel|centos|rocky|almalinux|fedora|amzn)$ ]] || [[ "${ID_LIKE:-}" =~ (rhel|fedora) ]]; then
            printf 'rhel'
            return 0
        fi
    fi
    # Last resort: infer from which log exists.
    if [[ -f /var/log/unattended-upgrades/unattended-upgrades.log ]]; then
        printf 'debian'
    elif [[ -f /var/log/dnf.log ]] || [[ -f /var/log/yum.log ]]; then
        printf 'rhel'
    else
        printf 'debian'
    fi
}

# `hostname` is NOT part of coreutils - it lives in a separate package and is
# absent from minimal Fedora/RHEL images and many slim containers. The bare
# `$(hostname)` call this replaces aborted the whole notifier under `set -e`
# on exactly those hosts. The bats suite could not catch it because the tests
# stub hostname on PATH; the container smoke test did.
resolve_hostname() {
    if [[ -n "${PATCH_GREMLIN_HOSTNAME:-}" ]]; then
        printf '%s' "$PATCH_GREMLIN_HOSTNAME"
        return 0
    fi
    local h=""
    if command -v hostname >/dev/null 2>&1; then
        h="$(hostname 2>/dev/null || true)"
    fi
    if [[ -z "$h" ]] && command -v hostnamectl >/dev/null 2>&1; then
        h="$(hostnamectl --static 2>/dev/null || true)"
    fi
    # Bash sets HOSTNAME itself; /proc and /etc are the last resorts.
    [[ -n "$h" ]] || h="${HOSTNAME:-}"
    if [[ -z "$h" && -r /proc/sys/kernel/hostname ]]; then
        read -r h </proc/sys/kernel/hostname || h=""
    fi
    if [[ -z "$h" && -r /etc/hostname ]]; then
        read -r h </etc/hostname || h=""
    fi
    printf '%s' "${h:-unknown-host}"
}

detect_log_file() {
    local os_type="$1"
    if [[ -n "${PATCH_GREMLIN_LOG_FILE:-}" ]]; then
        printf '%s' "$PATCH_GREMLIN_LOG_FILE"
        return 0
    fi
    if [[ "$os_type" == "debian" ]]; then
        printf '/var/log/unattended-upgrades/unattended-upgrades.log'
    elif [[ -f /var/log/dnf.log ]]; then
        printf '/var/log/dnf.log'
    else
        printf '/var/log/yum.log'
    fi
}

# ---------------------------------------------------------------------------
# Log parsing
#
# Debian: unattended-upgrades writes the package list on the SAME line as the
# marker, e.g.
#     2025-08-20 06:17:18,123 INFO Packages that will be upgraded: libssl3 curl
# The previous implementation skipped that line and then bailed on the next
# line (which also contains "INFO"), so it always returned nothing - which in
# turn made the notifier report "No updates applied" on the very runs where
# updates HAD been applied.
# ---------------------------------------------------------------------------
parse_upgraded_packages() {
    local log_file="$1" os_type="$2"
    [[ -r "$log_file" ]] || return 0

    if [[ "$os_type" == "debian" ]]; then
        local block line
        block="$(awk '/Starting unattended upgrades script/{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$log_file" 2>/dev/null || true)"
        line="$(printf '%s' "$block" | grep -a 'Packages that will be upgraded:' | tail -n 1 || true)"
        [[ -n "$line" ]] || return 0
        local names="${line#*Packages that will be upgraded:}"
        # Deliberate word splitting: normalises runs of whitespace into a
        # single-space list.
        # shellcheck disable=SC2206,SC2086
        local -a pkgs=($names)
        [[ ${#pkgs[@]} -gt 0 ]] || return 0
        printf '%s\n' "${pkgs[*]}"
        return 0
    fi

    # RHEL: keep only the newest transaction block, then turn each NVRA into
    # a bare package name (openssl-1:3.0.7-27.el9.x86_64 -> openssl).
    local block
    block="$(awk '/--- logging initialized ---/{buf=""; next} {buf=buf $0 "\n"} END{printf "%s", buf}' "$log_file" 2>/dev/null || true)"
    [[ -n "$block" ]] || block="$(cat "$log_file")"

    local out=() nvra name
    while read -r nvra; do
        [[ -n "$nvra" ]] || continue
        name="${nvra%.*}" # strip .arch
        name="${name%-*}" # strip -release
        name="${name%-*}" # strip -version
        [[ -n "$name" ]] && out+=("$name")
    done < <(printf '%s\n' "$block" | grep -aoE 'Upgraded: *[^ ]+' | sed 's/Upgraded: *//' || true)

    [[ ${#out[@]} -gt 0 ]] || return 0
    printf '%s\n' "${out[*]}"
}

# Packages held back by unattended-upgrades, if any.
parse_kept_back() {
    local log_file="$1" os_type="${2:-debian}" block
    [[ -r "$log_file" ]] || return 0
    block="$(latest_log_block "$log_file" "$os_type")"
    printf '%s' "$block" | grep -a 'kept back' | tail -n 1 | sed 's/.*kept back:[[:space:]]*//' || true
}

parse_last_error() {
    local log_file="$1" os_type="${2:-debian}" block
    [[ -r "$log_file" ]] || return 0
    block="$(latest_log_block "$log_file" "$os_type")"
    printf '%s' "$block" | grep -aE '(ERROR|CRITICAL)' | tail -n 1 | sed 's/^[0-9:,. -]*\(ERROR\|CRITICAL\)[[:space:]]*//' || true
}

latest_log_block() {
    local log_file="$1" os_type="$2"
    if [[ "$os_type" == "debian" ]]; then
        awk '/Starting unattended upgrades script/{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$log_file" 2>/dev/null || true
    else
        awk '/--- logging initialized ---/{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$log_file" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# Pending update counts
#
# dnf check-update exits 100 when updates ARE available. Combined with
# `set -e -o pipefail` that used to abort the whole notifier on RHEL - i.e. it
# only worked when there was nothing to report.
# ---------------------------------------------------------------------------
count_pending_updates() {
    local os_type="$1"
    PENDING_TOTAL=0
    PENDING_SECURITY=0
    PENDING_NAMES=""

    if [[ "$os_type" == "debian" ]]; then
        command -v apt >/dev/null 2>&1 || return 0
        local listing
        listing="$(apt list --upgradable 2>/dev/null | grep 'upgradable from' || true)"
        [[ -n "$listing" ]] || return 0
        PENDING_TOTAL="$(printf '%s\n' "$listing" | wc -l | tr -d '[:space:]')"
        PENDING_SECURITY="$(printf '%s\n' "$listing" | grep -c -- '-security' || true)"
        PENDING_SECURITY="${PENDING_SECURITY//[^0-9]/}"
        PENDING_NAMES="$(printf '%s\n' "$listing" | awk -F/ '{print $1}' |
            head -n "$MAX_PACKAGE_NAMES" | paste -sd', ' - || true)"
        return 0
    fi

    command -v dnf >/dev/null 2>&1 || return 0
    local out rc
    set +e
    out="$(dnf check-update -q 2>/dev/null)"
    rc=$?
    set -e
    # 0 = nothing to do, 100 = updates available, anything else = real failure
    if [[ $rc -ne 0 && $rc -ne 100 ]]; then
        log "WARNING: dnf check-update failed with status $rc"
        return 0
    fi
    out="$(printf '%s\n' "$out" | grep -vE '^(Last metadata|Obsoleting|Security:|$)' || true)"
    [[ -n "$out" ]] || return 0
    PENDING_TOTAL="$(printf '%s\n' "$out" | wc -l | tr -d '[:space:]')"
    PENDING_NAMES="$(printf '%s\n' "$out" | awk '{print $1}' | sed 's/\.[^.]*$//' |
        head -n "$MAX_PACKAGE_NAMES" | paste -sd', ' - || true)"

    set +e
    local sec
    sec="$(dnf check-update --security -q 2>/dev/null | grep -cvE '^(Last metadata|Obsoleting|Security:|$)')"
    set -e
    PENDING_SECURITY="${sec//[^0-9]/}"
    PENDING_SECURITY="${PENDING_SECURITY:-0}"
    return 0
}

# ---------------------------------------------------------------------------
# Pre-patch safety check state reader
# ---------------------------------------------------------------------------
PRECHECK_MAX_AGE="${PATCH_GREMLIN_PRECHECK_MAX_AGE:-3600}"
PRECHECK_BLOCKED=false
PRECHECK_REASON=""

read_precheck_file() {
    local file="$1" line key value mode owner expected
    local status="" reason="" epoch=0
    PARSED_PRECHECK_STATUS=""
    PARSED_PRECHECK_REASON=""
    PARSED_PRECHECK_EPOCH=0

    [[ -f "$file" && -r "$file" && ! -L "$file" ]] || return 1
    mode="$(stat -c '%a' -- "$file" 2>/dev/null)" || return 1
    owner="$(stat -c '%u' -- "$file" 2>/dev/null)" || return 1
    expected=0
    if [[ "$(id -u)" -ne 0 ]]; then
        expected="$(id -u)"
    fi
    if (((8#$mode & 8#022) != 0)) || [[ "$owner" != "$expected" ]]; then
        log "WARNING: ignoring unsafe precheck state file $file"
        return 1
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            precheck_status)
                if [[ "$value" =~ ^(ok|blocked)$ ]]; then
                    status="$value"
                fi
                ;;
            precheck_reason)
                reason="$(printf '%s' "$value" | tr '\r\n\t' '   ' | tr -cd '[:print:]' | cut -c1-256)"
                ;;
            precheck_epoch)
                if [[ "$value" =~ ^[0-9]+$ ]]; then
                    epoch="$value"
                fi
                ;;
        esac
    done <"$file"

    [[ -n "$status" && "$epoch" -gt 0 ]] || return 1
    PARSED_PRECHECK_STATUS="$status"
    PARSED_PRECHECK_REASON="$reason"
    PARSED_PRECHECK_EPOCH="$epoch"
    return 0
}

read_precheck_state() {
    local best_status="" best_reason="" best_epoch=0 now max_age candidate
    PRECHECK_BLOCKED=false
    PRECHECK_REASON=""

    for candidate in "$STATE_DIR/precheck" "$RUN_DIR/precheck"; do
        if read_precheck_file "$candidate"; then
            if ((PARSED_PRECHECK_EPOCH >= best_epoch)); then
                best_status="$PARSED_PRECHECK_STATUS"
                best_reason="$PARSED_PRECHECK_REASON"
                best_epoch="$PARSED_PRECHECK_EPOCH"
            fi
        fi
    done

    max_age="$PRECHECK_MAX_AGE"
    [[ "$max_age" =~ ^[0-9]+$ ]] || max_age=3600
    now="$(date +%s)"
    if [[ "$best_status" == "blocked" ]] && ((best_epoch > 0 && best_epoch <= now + 60 && now - best_epoch <= max_age)); then
        PRECHECK_BLOCKED=true
        PRECHECK_REASON="${best_reason:-Pre-patch safety check failed}"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Summary construction - built once, reused by every platform.
# ---------------------------------------------------------------------------
build_summary() {
    local log_file="$1" os_type="$2"

    UPGRADED_NAMES="$(parse_upgraded_packages "$log_file" "$os_type")"
    UPGRADED_NAMES="${UPGRADED_NAMES%$'\n'}"
    UPGRADED_COUNT=0
    if [[ -n "$UPGRADED_NAMES" ]]; then
        # shellcheck disable=SC2086
        set -- $UPGRADED_NAMES
        UPGRADED_COUNT=$#
    fi

    count_pending_updates "$os_type"

    local kept_back error_msg
    kept_back="$(parse_kept_back "$log_file" "$os_type")"
    HELD_BACK_COUNT="$(printf '%s' "$kept_back" | wc -w | tr -d ' ')"
    error_msg="$(parse_last_error "$log_file" "$os_type")"
    read_precheck_state

    # ---- status ----
    if [[ "$PRECHECK_BLOCKED" == "true" ]]; then
        UPDATE_STATUS="error"
    elif [[ -n "$error_msg" ]]; then
        UPDATE_STATUS="error"
    elif [[ $UPGRADED_COUNT -gt 0 ]]; then
        UPDATE_STATUS="updated"
    elif [[ ${PENDING_TOTAL:-0} -gt 0 ]]; then
        UPDATE_STATUS="updates-available"
    else
        UPDATE_STATUS="no-updates"
    fi

    # ---- one-line summary ----
    case "$UPDATE_STATUS" in
        updated) UPDATE_SUMMARY="${UPGRADED_COUNT} package(s) updated" ;;
        updates-available) UPDATE_SUMMARY="${PENDING_TOTAL} package(s) available" ;;
        no-updates) UPDATE_SUMMARY="System is up to date" ;;
        error)
            if [[ "$PRECHECK_BLOCKED" == "true" ]]; then
                UPDATE_SUMMARY="Pre-patch safety check blocked updates"
            else
                UPDATE_SUMMARY="Update run reported an error"
            fi
            ;;
    esac

    # ---- multi-line body ----
    local body=""
    if [[ "$PRECHECK_BLOCKED" == "true" ]]; then
        body="❌ Pre-check blocked: ${PRECHECK_REASON}"
    fi
    if [[ $UPGRADED_COUNT -gt 0 ]]; then
        [[ -n "$body" ]] && body+=$'\n'
        local shown
        shown="$(printf '%s' "$UPGRADED_NAMES" | tr ' ' '\n' | head -n "$MAX_PACKAGE_NAMES" | paste -sd', ' -)"
        body+="✅ Updates Applied: ${UPGRADED_COUNT} package(s)"$'\n'"   ${shown}"
        if [[ $UPGRADED_COUNT -gt $MAX_PACKAGE_NAMES ]]; then
            body+=" ... and $((UPGRADED_COUNT - MAX_PACKAGE_NAMES)) more"
        fi
    fi

    if [[ ${PENDING_TOTAL:-0} -gt 0 ]]; then
        [[ -n "$body" ]] && body+=$'\n'
        if [[ ${PENDING_SECURITY:-0} -gt 0 ]]; then
            body+="📦 Still Pending: ${PENDING_TOTAL} package(s) (${PENDING_SECURITY} security)"
        else
            body+="📦 Still Pending: ${PENDING_TOTAL} package(s)"
        fi
        [[ -n "${PENDING_NAMES:-}" ]] && body+=$'\n'"   ${PENDING_NAMES}"
        if [[ ${PENDING_TOTAL} -gt $MAX_PACKAGE_NAMES ]]; then
            body+=" ... and $((PENDING_TOTAL - MAX_PACKAGE_NAMES)) more"
        fi
    fi

    if [[ -n "$kept_back" ]]; then
        [[ -n "$body" ]] && body+=$'\n'
        body+="⚠️  Held Back: ${kept_back}"
    fi

    if [[ -n "$error_msg" ]]; then
        [[ -n "$body" ]] && body+=$'\n'
        body+="❌ Error: ${error_msg}"
    fi

    if [[ -z "$body" ]]; then
        body="✅ System is up to date"
        if [[ ! -r "$log_file" ]]; then
            body+=$'\n'"ℹ️  No upgrade history yet (first run)"
        fi
    fi

    SUMMARY_BODY="$body"
}

# ---------------------------------------------------------------------------
# Webhook transport
# ---------------------------------------------------------------------------
validate_webhook() {
    local url="$1" platform="$2"
    if [[ "$url" =~ ^http:// ]] && [[ "$ALLOW_INSECURE_HTTP" != "true" ]]; then
        log "WARNING: $platform URL uses insecure HTTP; set PATCH_GREMLIN_ALLOW_INSECURE_HTTP=true to override"
        return 1
    fi
    if [[ ! "$url" =~ ^https:// ]] && [[ ! "$url" =~ ^http:// ]]; then
        log "WARNING: $platform URL is not an HTTP(S) URL, refusing to send"
        return 1
    fi
    case "$platform" in
        Discord)
            [[ "$url" =~ discord(app)?\.com/api/webhooks/ ]] ||
                log "NOTE: $platform URL does not look like a Discord webhook"
            ;;
        Slack)
            [[ "$url" =~ hooks\.slack\.com/services/ ]] ||
                log "NOTE: $platform URL does not look like a Slack webhook"
            ;;
        Teams)
            # Modern Teams webhooks are *.webhook.office.com (Power Automate);
            # the retired connector form was outlook.office.com/webhook/.
            [[ "$url" =~ (webhook\.office\.com|outlook\.office\.com/webhook/|logic\.azure\.com) ]] ||
                log "NOTE: $platform URL does not look like a Teams webhook"
            ;;
    esac
    return 0
}

# Quote a value for a curl config file (-K): backslash, double quote and the
# control characters curl's parser treats specially.
curl_config_quote() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '"%s"' "$s"
}

# make_curl_config <url> [header...]
# Sets MAKE_TEMP_RESULT to a mode-600 curl config file (removed by cleanup).
make_curl_config() {
    local url="$1" h
    shift
    make_temp
    chmod 600 "$MAKE_TEMP_RESULT"
    {
        printf 'url = %s\n' "$(curl_config_quote "$url")"
        for h in "$@"; do
            [[ -n "$h" ]] && printf 'header = %s\n' "$(curl_config_quote "$h")"
        done
    } >"$MAKE_TEMP_RESULT"
}

# http_post <url> <payload-file> <platform> [method] [-H <header>]...
http_post() {
    local url="$1" payload_file="$2" platform="$3" method="${4:-POST}"
    shift 4 2>/dev/null || shift 3

    if [[ "$DRY_RUN" == "true" ]]; then
        log "DRY_RUN: would send notification to $platform"
        return 0
    fi

    # The URL (often itself a credential) and any extra "-H <header>" pairs go
    # in a private curl config file, never on the command line where any local
    # user can read them from the process table.
    local -a headers=()
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == "-H" && $# -ge 2 ]]; then
            headers+=("$2")
            shift 2
        else shift; fi
    done
    make_curl_config "$url" "${headers[@]:-}"
    local cfg="$MAKE_TEMP_RESULT"

    local i response http_code
    for ((i = 1; i <= RETRY_COUNT; i++)); do
        local -a tls_args=(--proto '=https' --tlsv1.2)
        [[ "$url" =~ ^http:// ]] && tls_args=()
        response="$(curl -sS -w '\n%{http_code}' --max-time "$CURL_TIMEOUT" "${tls_args[@]}" \
            -H 'Content-Type: application/json' \
            -X "$method" -d @"$payload_file" -K "$cfg" 2>/dev/null || printf '\n000')"
        http_code="$(printf '%s' "$response" | tail -n1 | tr -cd '0-9')"
        http_code="${http_code:-0}"

        if [[ "$http_code" -ge 200 && "$http_code" -lt 300 ]]; then
            log "SUCCESS: sent notification to $platform (HTTP $http_code)"
            return 0
        fi
        log "WARNING: failed to send to $platform (HTTP $http_code, attempt $i/$RETRY_COUNT)"
        # 4xx other than 429 will not succeed on retry.
        if [[ "$http_code" -ge 400 && "$http_code" -lt 500 && "$http_code" -ne 429 ]]; then
            log "ERROR: $platform rejected the request, not retrying"
            return 1
        fi
        [[ $i -lt $RETRY_COUNT ]] && sleep "$RETRY_DELAY"
    done

    log "ERROR: all retry attempts failed for $platform"
    return 1
}

record_result() {
    local platform="$1" ok="$2"
    if [[ "$ok" == "true" ]]; then
        NOTIFICATION_SENT=true
    else
        ERRORS+="${platform}; "
    fi
}

# A backend is one self-contained function and one registration line.
# Registration order is delivery order. Healthcheck is registered first.
BACKENDS=()
register_backend() { BACKENDS+=("$1"); }
dispatch_backends() {
    local backend
    for backend in "${BACKENDS[@]}"; do
        "$backend"
    done
    return 0
}

healthcheck_enabled() { [[ "${HEALTHCHECK_PING_URL:-}" =~ ^https:// ]]; }
healthcheck_ping() {
    local phase="$1" detail="${2:-}" url base query cfg response code
    [[ "${HEALTHCHECK_PING_URL:-}" =~ ^https:// ]] || {
        log "WARNING: Health-check ping URL must use HTTPS"
        return 1
    }
    case "$phase" in start | fail | success) ;; *) return 1 ;; esac
    base="${HEALTHCHECK_PING_URL%%\?*}"
    query=""
    [[ "$HEALTHCHECK_PING_URL" == *\?* ]] && query="${HEALTHCHECK_PING_URL#*\?}"
    url="${base%/}"
    [[ "$phase" == start ]] && url+="/start"
    [[ "$phase" == fail ]] && url+="/fail"
    [[ -n "$query" ]] && url+="?$query"
    url+="$([[ "$url" == *\?* ]] && printf '&' || printf '?')rid=$(urlencode "${RUN_ID:-unknown}")"
    make_curl_config "$url"
    cfg="$MAKE_TEMP_RESULT"
    [[ "$DRY_RUN" == true ]] && {
        log "DRY_RUN: would send Health-check $phase ping"
        return 0
    }
    detail="${detail//$'\n'/ }"
    detail="${detail:0:1024}"
    response="$(printf '%s' "$detail" | curl -sS -w '\n%{http_code}' --proto '=https' --tlsv1.2 \
        --max-time 8 --retry 2 --retry-delay 1 --retry-max-time 24 --data-binary @- -K "$cfg" 2>/dev/null || printf '\n000')"
    code="$(printf '%s' "$response" | tail -n1 | tr -cd 0-9)"
    [[ "${code:-0}" -ge 200 && "${code:-0}" -lt 300 ]] || {
        log "WARNING: Health-check $phase ping failed (HTTP ${code:-0})"
        return 1
    }
}
healthcheck_send() {
    if [[ "${HEALTHCHECK_STARTED:-false}" != true ]]; then healthcheck_ping start "" || true; fi
    NOTIFICATION_SENT=true
}

pushover_effective_user() {
    if [[ -n "${PUSHOVER_USER:-}" ]]; then
        printf '%s' "$PUSHOVER_USER"
    elif [[ -n "${PUSHOVER_USER_KEY:-}" ]]; then
        printf '%s' "$PUSHOVER_USER_KEY"
    fi
}

pushover_is_reboot_required() {
    if [[ "${REBOOT_REQUIRED:-}" == "1" ]]; then
        return 0
    fi
    local rf="${PATCH_GREMLIN_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
    [[ -f "$rf" && ! -L "$rf" ]]
}

pushover_should_suppress() {
    local user mode quiet
    user="$(pushover_effective_user)"
    [[ -n "${PUSHOVER_TOKEN:-}" && -n "$user" ]] || return 1
    mode="${PUSHOVER_MODE:-error-only}"
    quiet="${PUSHOVER_QUIET_ON_NO_CHANGE:-false}"
    if [[ "$mode" == "summary" && "${UPDATE_STATUS:-}" == "no-updates" && "$quiet" == "true" ]]; then
        if ! pushover_is_reboot_required; then
            return 0
        fi
    fi
    return 1
}

pushover_enabled() {
    local user mode
    user="$(pushover_effective_user)"
    [[ -n "${PUSHOVER_TOKEN:-}" && -n "$user" ]] || return 1
    mode="${PUSHOVER_MODE:-error-only}"
    case "$mode" in
        error-only)
            [[ "${UPDATE_STATUS:-}" == "error" ]]
            return
            ;;
        summary)
            if pushover_should_suppress; then
                return 1
            fi
            return 0
            ;;
        *)
            # Invalid mode reaches pushover_send so validation logs and records failure.
            return 0
            ;;
    esac
}

pushover_effective_priority() {
    local mode="${PUSHOVER_MODE:-error-only}"
    if [[ "$mode" == "summary" ]]; then
        if [[ "${UPDATE_STATUS:-}" == "error" ]]; then
            if [[ "${PUSHOVER_PRIORITY:-0}" == "2" ]]; then
                printf '2'
            else
                printf '1'
            fi
        elif pushover_is_reboot_required || [[ "${UPDATE_STATUS:-}" == "updates-available" ]]; then
            printf '0'
        else
            printf '%s' '-1'
        fi
    else
        printf '%s' "${PUSHOVER_PRIORITY:-0}"
    fi
}

pushover_encode_text() {
    local raw="$1" limit="${2:-1024}" encoded
    encoded="$(printf '%s' "$raw" | python3 -I -c '
import sys
import urllib.parse

limit = int(sys.argv[1])
text = sys.stdin.buffer.read().decode("utf-8", errors="replace")
text = "".join(" " if ord(char) < 32 or 127 <= ord(char) <= 159 else char for char in text)
sys.stdout.write(urllib.parse.quote(text[:limit], safe="-._~"))
' "$limit")" || encoded=""
    printf '%s' "$encoded"
    return 0
}

pushover_message_encode() {
    pushover_encode_text "$1" 1024
}

pushover_form_body() {
    local user message priority
    user="$(pushover_effective_user)"
    message="${SUMMARY_BODY:-Update run failed}"
    priority="$(pushover_effective_priority)"
    printf 'token=%s&user=%s&message=%s&priority=%s' "$(urlencode "$PUSHOVER_TOKEN")" \
        "$(urlencode "$user")" "$(pushover_message_encode "$message")" "$priority"
    if [[ "$priority" == "2" ]]; then
        printf '&retry=%s&expire=%s' "${PUSHOVER_RETRY:-60}" "${PUSHOVER_EXPIRE:-3600}"
    fi
    if [[ -n "${NOTIFICATION_TITLE:-}" ]]; then
        printf '&title=%s' "$(pushover_encode_text "$NOTIFICATION_TITLE" 250)"
    fi
    if [[ -n "${PUSHOVER_DEVICE:-}" ]]; then
        printf '&device=%s' "$(urlencode "$PUSHOVER_DEVICE")"
    fi
    return 0
}

pushover_send() {
    local tmp cfg response code mode quiet configured_priority effective_priority
    mode="${PUSHOVER_MODE:-error-only}"
    quiet="${PUSHOVER_QUIET_ON_NO_CHANGE:-false}"
    configured_priority="${PUSHOVER_PRIORITY:-0}"
    if [[ ! "$mode" =~ ^(error-only|summary)$ ]]; then
        log "WARNING: invalid Pushover mode '$mode' (must be error-only or summary)"
        record_result Pushover false
        return
    fi
    if [[ ! "$quiet" =~ ^(true|false)$ ]]; then
        log "WARNING: invalid PUSHOVER_QUIET_ON_NO_CHANGE value '$quiet'"
        record_result Pushover false
        return
    fi
    if [[ -n "${PUSHOVER_DEVICE:-}" && ! "${PUSHOVER_DEVICE}" =~ ^[A-Za-z0-9_-]{1,25}$ ]]; then
        log "WARNING: invalid PUSHOVER_DEVICE value"
        record_result Pushover false
        return
    fi
    if [[ ! "$configured_priority" =~ ^(0|1|2)$ ]]; then
        log "WARNING: invalid Pushover priority/retry/expire settings"
        record_result Pushover false
        return
    fi
    effective_priority="$(pushover_effective_priority)"
    if [[ "$configured_priority" == "2" || "$effective_priority" == "2" ]]; then
        if [[ ! "${PUSHOVER_RETRY:-}" =~ ^[1-9][0-9]{1,4}$ || ! "${PUSHOVER_EXPIRE:-}" =~ ^[1-9][0-9]{0,4}$ ]] ||
            ((PUSHOVER_RETRY < 30 || PUSHOVER_RETRY > 10800 || PUSHOVER_EXPIRE > 10800)); then
            log "WARNING: invalid Pushover priority/retry/expire settings (retry >= 30, expire <= 10800)"
            record_result Pushover false
            return
        fi
    fi
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    chmod 600 "$tmp"
    pushover_form_body >"$tmp"
    make_curl_config 'https://api.pushover.net/1/messages.json'
    cfg="$MAKE_TEMP_RESULT"
    if [[ "$DRY_RUN" == true ]]; then
        log "DRY_RUN: would send notification to Pushover"
        return
    fi
    response="$(curl -sS -w '\n%{http_code}' --proto '=https' --tlsv1.2 --max-time 15 \
        -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @"$tmp" -K "$cfg" 2>/dev/null || printf '\n000')"
    code="$(printf '%s' "$response" | tail -n1 | tr -cd 0-9)"
    if [[ "${code:-0}" -ge 200 && "${code:-0}" -lt 300 ]]; then
        record_result Pushover true
    else
        log "WARNING: Pushover delivery failed (HTTP ${code:-0}); not retrying"
        record_result Pushover false
    fi
}

backend_healthcheck() {
    if healthcheck_enabled; then
        healthcheck_send || true
    fi
}
backend_discord() {
    if [[ -n "${DISCORD_WEBHOOK:-}" ]]; then
        notify_discord "$DISCORD_WEBHOOK" || true
    fi
}
backend_slack() {
    if [[ -n "${SLACK_WEBHOOK:-}" ]]; then
        notify_slack "$SLACK_WEBHOOK" || true
    fi
}
backend_teams() {
    if [[ -n "${TEAMS_WEBHOOK:-}" ]]; then
        notify_teams "$TEAMS_WEBHOOK" || true
    fi
}
backend_ntfy() {
    if [[ -n "${NTFY_URL:-}" ]]; then
        notify_ntfy "$NTFY_URL" || true
    fi
}
backend_gotify() {
    if [[ -n "${GOTIFY_URL:-}" ]]; then
        notify_gotify "$GOTIFY_URL" || true
    fi
}
backend_webhook() {
    if [[ -n "${GENERIC_WEBHOOK_URL:-}" ]]; then
        notify_webhook_generic "$GENERIC_WEBHOOK_URL" || true
    fi
}
backend_matrix_webhook() {
    if [[ "${MATRIX_MODE:-none}" == webhook ]]; then
        notify_matrix_webhook "$MATRIX_WEBHOOK" || true
    fi
}
backend_matrix_api() {
    if [[ "${MATRIX_MODE:-none}" == api ]]; then
        notify_matrix_api || true
    fi
}
backend_pushover() {
    if pushover_should_suppress; then
        log "INFO: Pushover quiet-on-no-change suppressed routine no-updates summary"
        NOTIFICATION_SUPPRESSED=true
    elif pushover_enabled; then
        pushover_send || true
    fi
}

register_backend backend_healthcheck
register_backend backend_discord
register_backend backend_slack
register_backend backend_teams
register_backend backend_ntfy
register_backend backend_gotify
register_backend backend_webhook
register_backend backend_matrix_webhook
register_backend backend_matrix_api
register_backend backend_pushover

# ---------------------------------------------------------------------------
# Platform senders
# ---------------------------------------------------------------------------
notify_discord() {
    local url="$1" tmp
    validate_webhook "$url" "Discord" || {
        record_result Discord false
        return
    }
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    cat >"$tmp" <<EOF
{
  "username": "$(json_escape "$BOT_NAME")",
  "embeds": [
    {
      "title": "$(json_escape "$NOTIFICATION_TITLE")",
      "description": "$(json_escape "$NOTIFICATION_DESC")\n\n\`\`\`\n$(json_escape "$SUMMARY_BODY")\n\`\`\`",
      "color": $NOTIFICATION_COLOR,
      "timestamp": "$LAST_RUN_UTC",
      "footer": { "text": "$(json_escape "$BOT_NAME")" }
    }
  ]
}
EOF
    if http_post "$url" "$tmp" "Discord"; then record_result Discord true; else record_result Discord false; fi
}

notify_slack() {
    local url="$1" tmp
    validate_webhook "$url" "Slack" || {
        record_result Slack false
        return
    }
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    cat >"$tmp" <<EOF
{
  "text": "$(json_escape "$NOTIFICATION_TITLE")",
  "blocks": [
    {
      "type": "header",
      "text": { "type": "plain_text", "text": "$(json_escape "$NOTIFICATION_HEADLINE")" }
    },
    {
      "type": "section",
      "fields": [
        { "type": "mrkdwn", "text": "*Host:*\n$(json_escape "$HOST_NAME")" },
        { "type": "mrkdwn", "text": "*Status:*\n$(json_escape "$UPDATE_SUMMARY")" }
      ]
    },
    {
      "type": "section",
      "text": { "type": "mrkdwn", "text": "\`\`\`\n$(json_escape "$SUMMARY_BODY")\n\`\`\`" }
    }
  ]
}
EOF
    if http_post "$url" "$tmp" "Slack"; then record_result Slack true; else record_result Slack false; fi
}

notify_teams() {
    local url="$1" tmp
    validate_webhook "$url" "Teams" || {
        record_result Teams false
        return
    }
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    # Adaptive Card wrapped for a Power Automate "Post to Teams" flow, which is
    # what replaced the retired Office 365 MessageCard connectors.
    cat >"$tmp" <<EOF
{
  "type": "message",
  "attachments": [
    {
      "contentType": "application/vnd.microsoft.card.adaptive",
      "contentUrl": null,
      "content": {
        "\$schema": "http://adaptivecards.io/schemas/adaptive-card.json",
        "type": "AdaptiveCard",
        "version": "1.4",
        "body": [
          { "type": "TextBlock", "size": "Medium", "weight": "Bolder",
            "text": "$(json_escape "$NOTIFICATION_TITLE")" },
          { "type": "FactSet", "facts": [
              { "title": "Host", "value": "$(json_escape "$HOST_NAME")" },
              { "title": "Status", "value": "$(json_escape "$UPDATE_SUMMARY")" },
              { "title": "When", "value": "$(json_escape "$LAST_RUN")" }
            ] },
          { "type": "TextBlock", "wrap": true, "fontType": "Monospace",
            "text": "$(json_escape "$SUMMARY_BODY")" }
        ]
      }
    }
  ]
}
EOF
    if http_post "$url" "$tmp" "Teams"; then record_result Teams true; else record_result Teams false; fi
}

notify_ntfy() {
    local url="$1" tmp
    validate_webhook "$url" "ntfy" || {
        record_result ntfy false
        return
    }
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    cat >"$tmp" <<EOF
{
  "topic": "$(json_escape "${NTFY_TOPIC:-}")",
  "title": "$(json_escape "$NOTIFICATION_TITLE")",
  "message": "$(json_escape "$SUMMARY_BODY")",
  "priority": $NTFY_PRIORITY,
  "tags": ["package"]
}
EOF
    local -a auth=()
    [[ -n "${NTFY_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer ${NTFY_TOKEN}")
    if http_post "$url" "$tmp" "ntfy" POST "${auth[@]}"; then
        record_result ntfy true
    else
        record_result ntfy false
    fi
}

notify_gotify() {
    local url="$1" tmp
    validate_webhook "$url" "Gotify" || {
        record_result Gotify false
        return
    }
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    cat >"$tmp" <<EOF
{
  "title": "$(json_escape "$NOTIFICATION_TITLE")",
  "message": "$(json_escape "$SUMMARY_BODY")",
  "priority": ${GOTIFY_PRIORITY:-5}
}
EOF
    # The token goes in a header (via the curl config file), not the URL.
    local -a auth=()
    [[ -n "${GOTIFY_TOKEN:-}" ]] && auth=(-H "X-Gotify-Key: ${GOTIFY_TOKEN}")
    if http_post "$url" "$tmp" "Gotify" POST "${auth[@]:-}"; then record_result Gotify true; else record_result Gotify false; fi
}

notify_webhook_generic() {
    local url="$1" tmp
    validate_webhook "$url" "Webhook" || {
        record_result Webhook false
        return
    }
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    cat >"$tmp" <<EOF
{
  "host": "$(json_escape "$HOST_NAME")",
  "status": "$(json_escape "$UPDATE_STATUS")",
  "summary": "$(json_escape "$UPDATE_SUMMARY")",
  "detail": "$(json_escape "$SUMMARY_BODY")",
  "upgraded_count": ${UPGRADED_COUNT:-0},
  "pending_total": ${PENDING_TOTAL:-0},
  "pending_security": ${PENDING_SECURITY:-0},
  "timestamp": "$LAST_RUN_UTC",
  "version": "$PATCH_GREMLIN_VERSION"
}
EOF
    if http_post "$url" "$tmp" "Webhook"; then record_result Webhook true; else record_result Webhook false; fi
}

# ---------------------------------------------------------------------------
# Matrix
#
# Prefers a long-lived access token. Password login is still supported but we
# now log out afterwards - the old code created a brand new device on every
# single run, so a daily notifier accumulated ~365 devices a year.
# ---------------------------------------------------------------------------
MATRIX_SESSION_TOKEN=""
MATRIX_SESSION_OWNED=false

matrix_login() {
    local tmp response
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    local localpart="$MATRIX_USERNAME"
    [[ "$MATRIX_USERNAME" =~ ^@([^:]+): ]] && localpart="${BASH_REMATCH[1]}"
    cat >"$tmp" <<EOF
{
  "type": "m.login.password",
  "identifier": { "type": "m.id.user", "user": "$(json_escape "$localpart")" },
  "password": "$(json_escape "$MATRIX_PASSWORD")",
  "initial_device_display_name": "$(json_escape "$BOT_NAME")"
}
EOF
    response="$(curl -sS --max-time "$CURL_TIMEOUT" -H 'Content-Type: application/json' \
        -X POST -d @"$tmp" "${MATRIX_HOMESERVER%/}/_matrix/client/v3/login" 2>/dev/null || true)"
    MATRIX_SESSION_TOKEN="$(printf '%s' "$response" | grep -o '"access_token":"[^"]*"' | cut -d'"' -f4 || true)"
    if [[ -z "$MATRIX_SESSION_TOKEN" ]]; then
        local errcode
        errcode="$(printf '%s' "$response" | grep -o '"errcode":"[^"]*"' | cut -d'"' -f4 || true)"
        log "ERROR: Matrix login failed (${errcode:-unknown})"
        return 1
    fi
    MATRIX_SESSION_OWNED=true
    return 0
}

matrix_logout() {
    [[ "$MATRIX_SESSION_OWNED" == "true" ]] || return 0
    [[ -n "$MATRIX_SESSION_TOKEN" ]] || return 0
    # Runs from the EXIT trap after the temp-file sweep, so this config file is
    # removed here rather than through the cleanup list.
    make_curl_config "${MATRIX_HOMESERVER%/}/_matrix/client/v3/logout" \
        "Authorization: Bearer $MATRIX_SESSION_TOKEN"
    local cfg="$MAKE_TEMP_RESULT"
    curl -sS --max-time "$CURL_TIMEOUT" -X POST -K "$cfg" >/dev/null 2>&1 || true
    rm -f "$cfg"
    MATRIX_SESSION_OWNED=false
    MATRIX_SESSION_TOKEN=""
}

urlencode() {
    local LC_ALL=C s="$1" out="" c i
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *) out+="$(printf '%%%02X' "'$c")" ;;
        esac
    done
    printf '%s' "$out"
}

notify_matrix_api() {
    local tmp txn url
    # Credentials (password or access token) go to the homeserver: https only.
    if [[ ! "${MATRIX_HOMESERVER:-}" =~ ^https:// ]]; then
        log "WARNING: Matrix homeserver must be an https:// URL, refusing to send"
        record_result Matrix false
        return
    fi
    if [[ -n "${MATRIX_ACCESS_TOKEN:-}" ]]; then
        MATRIX_SESSION_TOKEN="$MATRIX_ACCESS_TOKEN"
    elif ! matrix_login; then
        record_result Matrix false
        return
    fi

    make_temp
    tmp="$MAKE_TEMP_RESULT"
    local body="${NOTIFICATION_TITLE}"$'\n\n'"${UPDATE_SUMMARY} at ${LAST_RUN}"$'\n\n'"${SUMMARY_BODY}"
    cat >"$tmp" <<EOF
{ "msgtype": "m.text", "body": "$(json_escape "$body")" }
EOF
    txn="pg-$(date +%s)-$$"
    url="${MATRIX_HOMESERVER%/}/_matrix/client/v3/rooms/$(urlencode "$MATRIX_ROOM_ID")/send/m.room.message/${txn}"
    if http_post "$url" "$tmp" "Matrix" PUT -H "Authorization: Bearer $MATRIX_SESSION_TOKEN"; then
        record_result Matrix true
    else
        record_result Matrix false
    fi
}

notify_matrix_webhook() {
    local url="$1" tmp
    validate_webhook "$url" "Matrix" || {
        record_result Matrix false
        return
    }
    make_temp
    tmp="$MAKE_TEMP_RESULT"
    local body="${NOTIFICATION_TITLE}"$'\n\n'"${UPDATE_SUMMARY} at ${LAST_RUN}"$'\n\n'"${SUMMARY_BODY}"
    cat >"$tmp" <<EOF
{
  "text": "$(json_escape "$body")",
  "format": "plain",
  "displayName": "$(json_escape "$BOT_NAME")"
}
EOF
    if http_post "$url" "$tmp" "Matrix"; then record_result Matrix true; else record_result Matrix false; fi
}

# ---------------------------------------------------------------------------
# Secret loading
# ---------------------------------------------------------------------------
file_is_safe() {
    local f="$1" mode owner
    [[ -r "$f" ]] || return 1
    if [[ -L "$f" ]]; then
        log "WARNING: refusing symlinked settings file $f"
        return 1
    fi
    mode="$(stat -c '%a' "$f" 2>/dev/null || echo 777)"
    owner="$(stat -c '%u' "$f" 2>/dev/null || echo 65534)"
    # Secrets and configuration must not be accessible to group or other.
    if (((8#$mode & 077) != 0)) && [[ "$ALLOW_INSECURE_SECRET_FILE" != "true" ]]; then
        log "WARNING: refusing $f - permissions $mode expose secrets; set PATCH_GREMLIN_ALLOW_INSECURE_SECRET_FILE=true to override"
        return 1
    fi
    if [[ "$owner" != "0" && "$(id -u)" == "0" ]]; then
        log "WARNING: skipping $f - not owned by root"
        return 1
    fi
    return 0
}

# Undo one layer of quoting on a KEY=VALUE value, without evaluating anything.
#   "..."  double quotes; \\ \" \$ \` are unescaped (the installer escapes
#          \ and "; the $ and ` forms are what older installs wrote by hand)
#   '...'  single quotes, taken literally
#   other  taken literally
unquote_value() {
    local v="$1" out="" c next i
    if [[ "$v" == \"*\" && ${#v} -ge 2 ]]; then
        v="${v:1:${#v}-2}"
        for ((i = 0; i < ${#v}; i++)); do
            c="${v:i:1}"
            if [[ "$c" == "\\" && $((i + 1)) -lt ${#v} ]]; then
                next="${v:i+1:1}"
                # shellcheck disable=SC1003 # '\' below is a literal-backslash case pattern, not an escaped quote
                case "$next" in
                    '\' | '"' | '$' | '`')
                        out+="$next"
                        i=$((i + 1))
                        continue
                        ;;
                esac
            fi
            out+="$c"
        done
        printf '%s' "$out"
    elif [[ "$v" == \'*\' && ${#v} -ge 2 ]]; then
        printf '%s' "${v:1:${#v}-2}"
    else
        printf '%s' "$v"
    fi
}

# parse_kv_file <file> <key-allowlist-regex>
# Reads KEY=VALUE lines (optional leading "export "), keeps only allowlisted
# keys, and assigns the value literally. Unknown keys are reported by name
# only and ignored.
parse_kv_file() {
    local file="$1" allow="$2" line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        line="${line#export }"
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        key="${key//[[:space:]]/}"
        if [[ ! "$key" =~ $allow ]]; then
            [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && log "NOTE: ignoring unrecognised key $key in $file"
            continue
        fi
        value="$(
            unquote_value "$value"
            printf x
        )"
        value="${value%x}"
        case "$key" in
            NTFY_PRIORITY | GOTIFY_PRIORITY)
                [[ "$value" =~ ^[0-9]+$ ]] || {
                    log "NOTE: ignoring non-numeric $key"
                    continue
                }
                ;;
        esac
        printf -v "$key" '%s' "$value"
    done <"$file"
}

# Run the Doppler CLI with the service token in ITS environment only.
# load_secrets reads DOPPLER_TOKEN from the env file into a plain shell
# variable (not exported), so a hand run would otherwise reach the CLI with no
# token. A per-command assignment exports it to this one process: it never
# lands in argv, never in the shell's own environment, and never reaches
# curl or any other child. Under systemd the unit exports the variable, but the
# top of this script un-exports it again, so this per-call assignment is the
# only way the token reaches a child. With no token set, the CLI falls back to
# its own stored login.
#
# The CLI writes config and cache under $HOME, so refuse a HOME that a lower
# privilege user could have pre-seeded: it must be a real directory (not a
# symlink), owned by the running user (root in production) and closed to
# other users (no access at all for group or others, i.e. mode 700 or stricter).
# The unit points HOME at a root-owned 0700 directory. A hand run whose own HOME
# fails the check (for example /root at 0550 on RHEL, or a HOME kept by sudo)
# falls back to the dedicated directory under the state directory, never to
# the state directory itself.
doppler_dir_ok() {
    local h="$1" mode owner
    [[ -n "$h" && ! -L "$h" && -d "$h" ]] || return 1
    mode="$(stat -c '%a' "$h" 2>/dev/null || echo 777)"
    owner="$(stat -c '%u' "$h" 2>/dev/null || echo 65534)"
    [[ "$owner" == "$(id -u)" ]] && (((8#$mode & 8#077) == 0))
}

# Sets CLI_HOME_DIR to the directory the CLI may use, or fails with one line.
doppler_pick_home() {
    if doppler_dir_ok "${HOME:-}"; then
        CLI_HOME_DIR="$HOME"
    elif doppler_dir_ok "$STATE_DIR/home"; then
        CLI_HOME_DIR="$STATE_DIR/home"
    else
        log "ERROR: refusing to run the Doppler CLI: HOME is not a safe directory"
        return 1
    fi
}

# Fixed messages only: raw CLI output can carry tokens, webhook URLs and
# terminal control sequences, so it is classified and never echoed.
doppler_error_text() {
    case "$1" in
        *"refusing to run the Doppler CLI"*) printf '%s' "refusing to run the Doppler CLI: HOME is not a safe directory (real directory, owned by the service user, mode 700)" ;;
        *"Unable to create config directory"*) printf '%s' "Unable to create config directory (CLI home not writable)" ;;
        *[Tt]oken*) printf '%s' "the service token is missing, invalid or was rejected" ;;
        *) printf '%s' "the CLI reported an error (run 'doppler me' as root to see it)" ;;
    esac
}

doppler_cli() {
    doppler_pick_home || return 1
    # Tracing (bash -x) would print the per-call token assignment into the
    # journal, so switch it off around the call and restore it after.
    local xtrace=false rc=0
    [[ $- == *x* ]] && xtrace=true
    set +x
    if [[ -n "${DOPPLER_TOKEN:-}" ]]; then
        HOME="$CLI_HOME_DIR" DOPPLER_TOKEN="$DOPPLER_TOKEN" doppler "$@" || rc=$?
    else
        HOME="$CLI_HOME_DIR" doppler "$@" || rc=$?
    fi
    if [[ "$xtrace" == true ]]; then set -x; fi
    return "$rc"
}

load_secrets() {
    local -A env_values=()
    local key
    for key in SECRET_MODE DISCORD_WEBHOOK TEAMS_WEBHOOK SLACK_WEBHOOK \
        MATRIX_WEBHOOK MATRIX_HOMESERVER MATRIX_USERNAME MATRIX_PASSWORD MATRIX_ROOM_ID MATRIX_ACCESS_TOKEN \
        NTFY_URL NTFY_TOPIC NTFY_TOKEN NTFY_PRIORITY GOTIFY_URL GOTIFY_TOKEN GOTIFY_PRIORITY GENERIC_WEBHOOK_URL \
        HEALTHCHECK_PING_URL PUSHOVER_TOKEN PUSHOVER_USER PUSHOVER_USER_KEY PUSHOVER_MODE \
        PUSHOVER_QUIET_ON_NO_CHANGE PUSHOVER_DEVICE PUSHOVER_PRIORITY PUSHOVER_RETRY PUSHOVER_EXPIRE; do
        [[ -v "$key" ]] && env_values["$key"]="${!key}"
    done
    # All notification variables start empty so `set -u` can never fire on them.
    DISCORD_WEBHOOK=""
    TEAMS_WEBHOOK=""
    SLACK_WEBHOOK=""
    MATRIX_WEBHOOK=""
    MATRIX_HOMESERVER=""
    MATRIX_USERNAME=""
    MATRIX_PASSWORD=""
    MATRIX_ROOM_ID=""
    MATRIX_ACCESS_TOKEN=""
    NTFY_URL=""
    NTFY_TOPIC=""
    NTFY_TOKEN=""
    NTFY_PRIORITY=3
    GOTIFY_URL=""
    GOTIFY_TOKEN=""
    GOTIFY_PRIORITY=5
    GENERIC_WEBHOOK_URL=""
    HEALTHCHECK_PING_URL=""
    PUSHOVER_TOKEN=""
    PUSHOVER_USER=""
    PUSHOVER_USER_KEY=""
    PUSHOVER_MODE="error-only"
    PUSHOVER_QUIET_ON_NO_CHANGE="false"
    PUSHOVER_DEVICE=""
    PUSHOVER_PRIORITY=0
    PUSHOVER_RETRY=60
    PUSHOVER_EXPIRE=3600

    # Read the root-only environment file directly so that running the script
    # by hand behaves the same as the systemd unit. Parsed as KEY=VALUE rather
    # than sourced - it is generated by the installer, but it holds the
    # Doppler token and should never be executable input.
    if [[ -f "$ENV_FILE" ]] && file_is_safe "$ENV_FILE"; then
        local line key value xtrace=false
        local env_has_events_file=false env_has_events_max=false
        if [[ -v PATCH_GREMLIN_EVENTS_FILE ]]; then
            env_has_events_file=true
        fi
        if [[ -v PATCH_GREMLIN_EVENTS_MAX_BYTES ]]; then
            env_has_events_max=true
        fi
        # No tracing while the token is handled (it would land in the journal).
        [[ $- == *x* ]] && xtrace=true
        set +x
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
            # Match systemd's EnvironmentFile reading: tolerate CRLF, trim
            # surrounding whitespace and drop one pair of matching quotes.
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
            key="${line%%=*}"
            value="${line#*=}"
            if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
                value="${BASH_REMATCH[1]}"
            fi
            [[ "$key" =~ ^(SECRET_MODE|DOPPLER_TOKEN|DOPPLER_[A-Z_]+_SECRET|PATCH_GREMLIN_EVENTS_FILE|PATCH_GREMLIN_EVENTS_MAX_BYTES|PUSHOVER_MODE|PUSHOVER_QUIET_ON_NO_CHANGE|PUSHOVER_DEVICE|PUSHOVER_PRIORITY|PUSHOVER_RETRY|PUSHOVER_EXPIRE)$ ]] || continue
            case "$key" in
                PATCH_GREMLIN_EVENTS_FILE)
                    if [[ "$value" =~ [[:cntrl:]] ]] || { [[ -n "$value" ]] && [[ "$value" != /* ]]; }; then
                        log "WARNING: ignoring invalid PATCH_GREMLIN_EVENTS_FILE in $ENV_FILE"
                        continue
                    fi
                    if [[ "$env_has_events_file" != true ]]; then
                        PATCH_GREMLIN_EVENTS_FILE="$value"
                        EVENTS_FILE="$value"
                    fi
                    ;;
                PATCH_GREMLIN_EVENTS_MAX_BYTES)
                    if ! valid_events_max_bytes "$value"; then
                        log "WARNING: ignoring invalid PATCH_GREMLIN_EVENTS_MAX_BYTES in $ENV_FILE"
                        continue
                    fi
                    if [[ "$env_has_events_max" != true ]]; then
                        PATCH_GREMLIN_EVENTS_MAX_BYTES="$value"
                        EVENTS_MAX_BYTES="$value"
                    fi
                    ;;
                DOPPLER_TOKEN | DOPPLER_*_SECRET)
                    # Only fill in what the environment has not already provided.
                    [[ -n "${!key:-}" ]] || printf -v "$key" '%s' "$value"
                    ;;
                *)
                    if [[ ! -v "env_values[$key]" ]]; then
                        printf -v "$key" '%s' "$value"
                    fi
                    ;;
            esac
        done <"$ENV_FILE"
        # An inherited allexport would have re-exported the assignment above.
        if [[ -n "${DOPPLER_TOKEN+x}" ]]; then export -n DOPPLER_TOKEN; fi
        if [[ "$xtrace" == true ]]; then set -x; fi
    fi

    # Both files are parsed as allowlisted KEY=VALUE and never sourced: values
    # are taken literally, so nothing in them can execute as root.
    if [[ -f "$CONFIG_FILE" ]] && file_is_safe "$CONFIG_FILE"; then
        parse_kv_file "$CONFIG_FILE" '^(SECRET_MODE|DOPPLER_[A-Z0-9_]+_SECRET)$'
    fi

    if [[ -f "$SECRETS_FILE" ]] && file_is_safe "$SECRETS_FILE"; then
        parse_kv_file "$SECRETS_FILE" \
            '^(SECRET_MODE|DISCORD_WEBHOOK|SLACK_WEBHOOK|TEAMS_WEBHOOK|MATRIX_WEBHOOK|MATRIX_HOMESERVER|MATRIX_USERNAME|MATRIX_PASSWORD|MATRIX_ACCESS_TOKEN|MATRIX_ROOM_ID|NTFY_URL|NTFY_TOPIC|NTFY_TOKEN|NTFY_PRIORITY|GOTIFY_URL|GOTIFY_TOKEN|GOTIFY_PRIORITY|GENERIC_WEBHOOK_URL|HEALTHCHECK_PING_URL|PUSHOVER_TOKEN|PUSHOVER_USER|PUSHOVER_USER_KEY|PUSHOVER_MODE|PUSHOVER_QUIET_ON_NO_CHANGE|PUSHOVER_DEVICE|PUSHOVER_PRIORITY|PUSHOVER_RETRY|PUSHOVER_EXPIRE)$'
        SECRET_MODE="local"
    fi

    # Environment values have explicit precedence over parsed files.
    for key in "${!env_values[@]}"; do
        printf -v "$key" '%s' "${env_values[$key]}"
    done
    if [[ -z "$PUSHOVER_USER" && -n "$PUSHOVER_USER_KEY" ]]; then
        PUSHOVER_USER="$PUSHOVER_USER_KEY"
    fi
    if [[ -z "${SECRET_MODE:-}" ]] && [[ -n "$DISCORD_WEBHOOK$TEAMS_WEBHOOK$SLACK_WEBHOOK$MATRIX_WEBHOOK$MATRIX_HOMESERVER$NTFY_URL$GOTIFY_URL$GENERIC_WEBHOOK_URL$HEALTHCHECK_PING_URL$PUSHOVER_TOKEN" ]]; then
        SECRET_MODE="local"
    fi

    [[ "${SECRET_MODE:-doppler}" == "doppler" ]] || return 0

    DOPPLER_DISCORD_SECRET="${DOPPLER_DISCORD_SECRET:-UPDATE_NOTIFIER_DISCORD_WEBHOOK}"
    DOPPLER_TEAMS_SECRET="${DOPPLER_TEAMS_SECRET:-UPDATE_NOTIFIER_TEAMS_WEBHOOK}"
    DOPPLER_SLACK_SECRET="${DOPPLER_SLACK_SECRET:-UPDATE_NOTIFIER_SLACK_WEBHOOK}"
    DOPPLER_MATRIX_SECRET="${DOPPLER_MATRIX_SECRET:-UPDATE_NOTIFIER_MATRIX_WEBHOOK}"
    DOPPLER_MATRIX_HOMESERVER_SECRET="${DOPPLER_MATRIX_HOMESERVER_SECRET:-UPDATE_NOTIFIER_MATRIX_HOMESERVER}"
    DOPPLER_MATRIX_USERNAME_SECRET="${DOPPLER_MATRIX_USERNAME_SECRET:-UPDATE_NOTIFIER_MATRIX_USERNAME}"
    DOPPLER_MATRIX_PASSWORD_SECRET="${DOPPLER_MATRIX_PASSWORD_SECRET:-UPDATE_NOTIFIER_MATRIX_PASSWORD}"
    DOPPLER_MATRIX_ROOM_ID_SECRET="${DOPPLER_MATRIX_ROOM_ID_SECRET:-UPDATE_NOTIFIER_MATRIX_ROOM_ID}"

    if ! command -v doppler >/dev/null 2>&1; then
        log "ERROR: Doppler CLI is not installed (https://docs.doppler.com/docs/install-cli)"
        return 1
    fi
    local doppler_error
    if ! doppler_error="$(doppler_cli me 2>&1)"; then
        log "ERROR: Doppler authentication failed - run 'doppler login'"
        log "Doppler said: $(doppler_error_text "$doppler_error")"
        return 1
    fi

    doppler_get() { doppler_cli secrets get "$1" --plain 2>/dev/null || true; }
    DISCORD_WEBHOOK="$(doppler_get "$DOPPLER_DISCORD_SECRET")"
    TEAMS_WEBHOOK="$(doppler_get "$DOPPLER_TEAMS_SECRET")"
    SLACK_WEBHOOK="$(doppler_get "$DOPPLER_SLACK_SECRET")"
    MATRIX_WEBHOOK="$(doppler_get "$DOPPLER_MATRIX_SECRET")"
    MATRIX_HOMESERVER="$(doppler_get "$DOPPLER_MATRIX_HOMESERVER_SECRET")"
    MATRIX_USERNAME="$(doppler_get "$DOPPLER_MATRIX_USERNAME_SECRET")"
    MATRIX_PASSWORD="$(doppler_get "$DOPPLER_MATRIX_PASSWORD_SECRET")"
    MATRIX_ROOM_ID="$(doppler_get "$DOPPLER_MATRIX_ROOM_ID_SECRET")"
    MATRIX_ACCESS_TOKEN="$(doppler_get "${DOPPLER_MATRIX_TOKEN_SECRET:-UPDATE_NOTIFIER_MATRIX_ACCESS_TOKEN}")"
    NTFY_URL="$(doppler_get "${DOPPLER_NTFY_URL_SECRET:-UPDATE_NOTIFIER_NTFY_URL}")"
    NTFY_TOPIC="$(doppler_get "${DOPPLER_NTFY_TOPIC_SECRET:-UPDATE_NOTIFIER_NTFY_TOPIC}")"
    NTFY_TOKEN="$(doppler_get "${DOPPLER_NTFY_TOKEN_SECRET:-UPDATE_NOTIFIER_NTFY_TOKEN}")"
    GOTIFY_URL="$(doppler_get "${DOPPLER_GOTIFY_URL_SECRET:-UPDATE_NOTIFIER_GOTIFY_URL}")"
    GOTIFY_TOKEN="$(doppler_get "${DOPPLER_GOTIFY_TOKEN_SECRET:-UPDATE_NOTIFIER_GOTIFY_TOKEN}")"
    GENERIC_WEBHOOK_URL="$(doppler_get "${DOPPLER_WEBHOOK_SECRET:-UPDATE_NOTIFIER_WEBHOOK_URL}")"
    HEALTHCHECK_PING_URL="$(doppler_get "${DOPPLER_HEALTHCHECK_SECRET:-UPDATE_NOTIFIER_HEALTHCHECK_PING_URL}")"
    PUSHOVER_TOKEN="$(doppler_get "${DOPPLER_PUSHOVER_TOKEN_SECRET:-UPDATE_NOTIFIER_PUSHOVER_TOKEN}")"
    PUSHOVER_USER="$(doppler_get "${DOPPLER_PUSHOVER_USER_SECRET:-UPDATE_NOTIFIER_PUSHOVER_USER}")"
    if [[ -z "$PUSHOVER_DEVICE" ]]; then
        PUSHOVER_DEVICE="$(doppler_get "${DOPPLER_PUSHOVER_DEVICE_SECRET:-UPDATE_NOTIFIER_PUSHOVER_DEVICE}")"
    fi
    return 0
}

validate_environment() {
    local errors=0 cmd
    for cmd in curl grep awk sed tail; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log "ERROR: required command not found: $cmd"
            errors=$((errors + 1))
        fi
    done
    return "$errors"
}

write_state() {
    local now previous_success=0 reboot=0
    now="$(date +%s)"
    if [[ -r "$STATE_DIR/state" ]]; then
        previous_success="$(sed -n 's/^last_success_epoch=\([0-9][0-9]*\)$/\1/p' "$STATE_DIR/state" | tail -n1)"
        previous_success="${previous_success:-0}"
    fi
    [[ "$UPDATE_STATUS" == updated || "$UPDATE_STATUS" == no-updates ]] && previous_success="$now"
    local rf="${PATCH_GREMLIN_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
    [[ -f "$rf" && ! -L "$rf" ]] && reboot=1
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    cat >"$STATE_DIR/state" 2>/dev/null <<EOF || true
last_run_epoch=$now
last_success_epoch=$previous_success
last_status=$UPDATE_STATUS
upgraded_count=${UPGRADED_COUNT:-0}
pending_total=${PENDING_TOTAL:-0}
pending_security=${PENDING_SECURITY:-0}
held_back_count=${HELD_BACK_COUNT:-0}
reboot_required=$reboot
notification_sent=${NOTIFICATION_SENT}
version=$PATCH_GREMLIN_VERSION
EOF
    chmod 600 "$STATE_DIR/state" 2>/dev/null || true
}

event_json() {
    printf '{"schema":1,"timestamp":"%s","host":"%s","status":"%s","upgraded_count":%s,"security_count":%s,"held_back_count":%s,"reboot_required":%s,"duration":%s,"run_id":"%s"}' \
        "$(json_escape "${LAST_RUN_UTC:-}")" "$(json_escape "${HOST_NAME:-unknown}")" "$(json_escape "${UPDATE_STATUS:-unknown}")" \
        "${UPGRADED_COUNT:-0}" "${PENDING_SECURITY:-0}" "${HELD_BACK_COUNT:-0}" "${REBOOT_REQUIRED:-0}" \
        "${RUN_DURATION:-0}" "$(json_escape "${RUN_ID:-unknown}")"
}

write_event() {
    [[ -n "$EVENTS_FILE" && "$DRY_RUN" != true ]] || return 0
    local dir base line max_bytes expected_uid
    if [[ "$EVENTS_FILE" != /* || "$EVENTS_FILE" =~ [[:cntrl:]] || "$EVENTS_FILE" == */ ]]; then
        log "WARNING: refusing invalid SIEM events file path"
        return 0
    fi
    dir="$(dirname "$EVENTS_FILE")"
    base="$(basename "$EVENTS_FILE")"
    if [[ "$dir" == "/" ]]; then
        log "WARNING: refusing SIEM events file directly under /"
        return 0
    fi
    max_bytes="$EVENTS_MAX_BYTES"
    if ! valid_events_max_bytes "$max_bytes"; then
        log "WARNING: ignoring invalid EVENTS_MAX_BYTES; using default 1048576"
        max_bytes=1048576
    fi
    expected_uid=0
    if [[ $(id -u) -ne 0 ]]; then
        expected_uid="$(id -u)"
    fi
    line="$(event_json)"
    if ! command -v python3 >/dev/null 2>&1; then
        log "WARNING: python3 required for safe no-follow SIEM event writes"
        return 0
    fi
    if ! printf '%s\n' "$line" | python3 -I -c '
import fcntl
import grp
import os
import stat
import sys

dir_path, base, max_bytes_s, expected_uid_s = sys.argv[1:5]
max_bytes = int(max_bytes_s)
expected_uid = int(expected_uid_s)
payload = sys.stdin.buffer.read()

if not dir_path.startswith("/") or not base or "/" in base or base in (".", ".."):
    sys.stderr.write("invalid events path\n")
    sys.exit(1)

parts = [p for p in dir_path.split("/") if p]
if not parts or ".." in parts or "." in parts:
    sys.stderr.write("invalid or root events directory refused\n")
    sys.exit(1)

def ancestor_group_allowed(cur_path, st):
    if st.st_uid == 0 and st.st_gid == 0:
        return True
    if st.st_uid == 0 and cur_path == "/var/log":
        try:
            return grp.getgrgid(st.st_gid).gr_name in ("syslog", "adm")
        except KeyError:
            return False
    return False

dir_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
dir_fd = -1
fd = -1
try:
    dir_fd = os.open("/", dir_flags)
    root_st = os.fstat(dir_fd)
    if not stat.S_ISDIR(root_st.st_mode) or root_st.st_uid != 0:
        sys.stderr.write("root directory check failed\n")
        sys.exit(1)

    cur_path = ""
    for idx, comp in enumerate(parts):
        cur_path += "/" + comp
        is_leaf = idx == len(parts) - 1
        try:
            next_fd = os.open(comp, dir_flags, dir_fd=dir_fd)
        except FileNotFoundError:
            new_mode = 0o750 if is_leaf else 0o755
            created = False
            try:
                os.mkdir(comp, new_mode, dir_fd=dir_fd)
                created = True
            except FileExistsError:
                pass
            next_fd = os.open(comp, dir_flags, dir_fd=dir_fd)
            if created:
                if expected_uid == 0:
                    os.fchown(next_fd, 0, 0)
                os.fchmod(next_fd, new_mode)
        os.close(dir_fd)
        dir_fd = next_fd
        st = os.fstat(dir_fd)
        if not stat.S_ISDIR(st.st_mode):
            sys.exit(1)
        if is_leaf:
            if st.st_uid != expected_uid:
                sys.stderr.write("events directory owner mismatch\n")
                sys.exit(1)
            if (st.st_mode & 0o1022) != 0:
                sys.stderr.write("events directory permissions are writable or sticky\n")
                sys.exit(1)
        else:
            allowed_uids = (0,) if expected_uid == 0 else (0, expected_uid)
            if st.st_uid not in allowed_uids:
                sys.stderr.write("events ancestor directory owner mismatch\n")
                sys.exit(1)
            if (st.st_mode & 0o002) != 0 and (st.st_mode & 0o1000) == 0:
                sys.stderr.write("events ancestor directory is world-writable without sticky bit\n")
                sys.exit(1)
            if (st.st_mode & 0o020) != 0 and (st.st_mode & 0o1000) == 0:
                if not ancestor_group_allowed(cur_path, st):
                    sys.stderr.write("events ancestor directory is group-writable without sticky bit\n")
                    sys.exit(1)

    fcntl.flock(dir_fd, fcntl.LOCK_EX)
    open_flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW
    fd = os.open(base, open_flags, 0o600, dir_fd=dir_fd)
    fst = os.fstat(fd)
    if not stat.S_ISREG(fst.st_mode) or fst.st_uid != expected_uid or (fst.st_mode & 0o022) != 0:
        sys.stderr.write("events file failed safety checks\n")
        sys.exit(1)

    if fst.st_size >= max_bytes:
        backup = base + ".1"
        try:
            bst = os.lstat(backup, dir_fd=dir_fd)
        except FileNotFoundError:
            bst = None
        if bst is not None:
            if not stat.S_ISREG(bst.st_mode) or stat.S_ISLNK(bst.st_mode):
                sys.stderr.write("events backup path is unsafe\n")
                sys.exit(1)
        os.replace(base, backup, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
        os.close(fd)
        fd = -1
        fd = os.open(base, open_flags, 0o600, dir_fd=dir_fd)
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode) or fst.st_uid != expected_uid or (fst.st_mode & 0o022) != 0:
            sys.stderr.write("rotated events file failed safety checks\n")
            sys.exit(1)

    os.fchmod(fd, 0o600)
    view = memoryview(payload)
    written = 0
    while written < len(view):
        written += os.write(fd, view[written:])
except OSError as exc:
    sys.stderr.write(f"events write failed: {exc}\n")
    sys.exit(1)
finally:
    if fd >= 0:
        os.close(fd)
    if dir_fd >= 0:
        os.close(dir_fd)
' "$dir" "$base" "$max_bytes" "$expected_uid"; then
        log "WARNING: refusing to append SIEM event to unsafe path"
        return 0
    fi
    local log_host log_rid
    log_host="${HOST_NAME:-unknown}"
    log_host="${log_host//[^A-Za-z0-9._-]/_}"
    log_rid="${RUN_ID:-unknown}"
    log_rid="${log_rid//[^A-Za-z0-9._-]/_}"
    logger -t patch-gremlin "schema=1 timestamp=${LAST_RUN_UTC:-} host=$log_host status=${UPDATE_STATUS:-unknown} upgraded_count=${UPGRADED_COUNT:-0} security_count=${PENDING_SECURITY:-0} held_back_count=${HELD_BACK_COUNT:-0} reboot_required=${REBOOT_REQUIRED:-0} duration=${RUN_DURATION:-0} run_id=$log_rid" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Doppler secret-name defaults
# ---------------------------------------------------------------------------
DOPPLER_DISCORD_SECRET="${DOPPLER_DISCORD_SECRET:-UPDATE_NOTIFIER_DISCORD_WEBHOOK}"
DOPPLER_MATRIX_SECRET="${DOPPLER_MATRIX_SECRET:-UPDATE_NOTIFIER_MATRIX_WEBHOOK}"
DOPPLER_MATRIX_HOMESERVER_SECRET="${DOPPLER_MATRIX_HOMESERVER_SECRET:-UPDATE_NOTIFIER_MATRIX_HOMESERVER}"
DOPPLER_MATRIX_USERNAME_SECRET="${DOPPLER_MATRIX_USERNAME_SECRET:-UPDATE_NOTIFIER_MATRIX_USERNAME}"
DOPPLER_MATRIX_PASSWORD_SECRET="${DOPPLER_MATRIX_PASSWORD_SECRET:-UPDATE_NOTIFIER_MATRIX_PASSWORD}"
DOPPLER_MATRIX_ROOM_ID_SECRET="${DOPPLER_MATRIX_ROOM_ID_SECRET:-UPDATE_NOTIFIER_MATRIX_ROOM_ID}"
DOPPLER_TEAMS_SECRET="${DOPPLER_TEAMS_SECRET:-UPDATE_NOTIFIER_TEAMS_WEBHOOK}"
DOPPLER_SLACK_SECRET="${DOPPLER_SLACK_SECRET:-UPDATE_NOTIFIER_SLACK_WEBHOOK}"

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
    local RUN_STARTED
    RUN_STARTED="$(date +%s)"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h | --help)
                usage
                exit 0
                ;;
            -V | --version)
                echo "patch-gremlin $PATCH_GREMLIN_VERSION"
                exit 0
                ;;
            -n | --dry-run) DRY_RUN=true ;;
            *)
                log "ERROR: unknown option: $1"
                usage >&2
                exit 2
                ;;
        esac
        shift
    done

    trap cleanup EXIT

    validate_environment || {
        log "ERROR: environment validation failed"
        exit 1
    }

    # Serialise: the systemd timer and the post-upgrade hook can otherwise
    # fire concurrently and send duplicate notifications.
    # NB: `exec 9>f 2>/dev/null` would redirect the shell's stderr permanently,
    # swallowing every subsequent log line. Open the fd only once we know the
    # path is writable.
    if command -v flock >/dev/null 2>&1 && [[ "${PATCH_GREMLIN_NO_LOCK:-}" != "true" ]] &&
        : 2>/dev/null >>"$LOCK_FILE"; then
        exec 9>>"$LOCK_FILE"
        if ! flock -n 9; then
            log "INFO: another Patch Gremlin run is in progress, exiting"
            exit 0
        fi
    fi

    OS_TYPE="$(detect_os_type)"
    LOG_FILE="$(detect_log_file "$OS_TYPE")"
    HOST_NAME="$(resolve_hostname)"
    LAST_RUN="$(date '+%Y-%m-%d %H:%M:%S %Z')"
    LAST_RUN_UTC="$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')"
    RUN_ID="${PATCH_GREMLIN_RUN_ID:-$(date +%s)-$$}"

    if ! load_secrets; then
        exit 1
    fi

    local matrix_mode="none"
    if [[ -n "$MATRIX_WEBHOOK" ]]; then
        matrix_mode="webhook"
    elif [[ -n "$MATRIX_HOMESERVER" && -n "$MATRIX_ROOM_ID" ]] &&
        { [[ -n "$MATRIX_ACCESS_TOKEN" ]] || [[ -n "$MATRIX_USERNAME" && -n "$MATRIX_PASSWORD" ]]; }; then
        matrix_mode="api"
    fi
    MATRIX_MODE="$matrix_mode"
    HEALTHCHECK_STARTED=false
    if healthcheck_enabled; then
        healthcheck_ping start "" || true
        HEALTHCHECK_STARTED=true
    fi

    if [[ -z "$DISCORD_WEBHOOK$TEAMS_WEBHOOK$SLACK_WEBHOOK$NTFY_URL$GOTIFY_URL$GENERIC_WEBHOOK_URL$HEALTHCHECK_PING_URL$PUSHOVER_TOKEN" ]] &&
        [[ "$matrix_mode" == "none" ]]; then
        log "ERROR: No notification methods configured."
        if [[ "${SECRET_MODE:-doppler}" == "local" ]]; then
            log "Configure at least one webhook in $SECRETS_FILE, or re-run the setup script."
        else
            log "Add at least one secret in Doppler (e.g. $DOPPLER_DISCORD_SECRET), then retry."
        fi
        exit 1
    fi

    # Snapshot the log so an in-flight writer cannot change it mid-parse.
    local snapshot=""
    if [[ -r "$LOG_FILE" ]]; then
        make_temp
        snapshot="$MAKE_TEMP_RESULT"
        tail -n "$MAX_LOG_LINES" "$LOG_FILE" >"$snapshot" 2>/dev/null || cp "$LOG_FILE" "$snapshot"
    else
        log "WARNING: log file $LOG_FILE not readable; reporting on pending updates only"
    fi

    build_summary "$snapshot" "$OS_TYPE"

    REBOOT_REQUIRED=0
    local reboot_file="${PATCH_GREMLIN_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
    if [[ -f "$reboot_file" && ! -L "$reboot_file" ]]; then
        REBOOT_REQUIRED=1
    fi

    if [[ "$NOTIFY_ON" == "changes" && "$UPDATE_STATUS" == "no-updates" && "$REBOOT_REQUIRED" -ne 1 ]]; then
        log "INFO: nothing changed and NOTIFY_ON=changes, skipping notification"
        NOTIFICATION_SENT=true
        if [[ "$DRY_RUN" != "true" ]]; then
            write_state
        fi
        RUN_DURATION=$(($(date +%s) - RUN_STARTED))
        HELD_BACK_COUNT="${HELD_BACK_COUNT:-0}"
        write_event
        if healthcheck_enabled; then
            healthcheck_ping success "" || true
        fi
        if [[ "$DRY_RUN" == "true" ]]; then
            log "DRY_RUN: notification simulation complete"
        fi
        exit 0
    fi

    case "$UPDATE_STATUS" in
        updated)
            NOTIFICATION_TITLE="System Updates Applied on $HOST_NAME"
            NOTIFICATION_HEADLINE="✅ System Updates Applied"
            NOTIFICATION_COLOR=$COLOR_GREEN
            ;;
        updates-available)
            NOTIFICATION_TITLE="System Updates Available on $HOST_NAME"
            NOTIFICATION_HEADLINE="📦 System Updates Available"
            NOTIFICATION_COLOR=$COLOR_ORANGE
            ;;
        no-updates)
            NOTIFICATION_TITLE="System Update Check Complete on $HOST_NAME"
            NOTIFICATION_HEADLINE="✅ Update Check Complete"
            NOTIFICATION_COLOR=$COLOR_BLUE
            ;;
        error)
            NOTIFICATION_TITLE="System Update Error on $HOST_NAME"
            NOTIFICATION_HEADLINE="❌ System Update Error"
            NOTIFICATION_COLOR=$COLOR_RED
            ;;
    esac
    NOTIFICATION_DESC="$UPDATE_SUMMARY at $LAST_RUN"

    log "INFO: os=$OS_TYPE status=$UPDATE_STATUS summary=$UPDATE_SUMMARY"

    NOTIFICATION_SENT=false
    NOTIFICATION_SUPPRESSED=false
    ERRORS=""

    dispatch_backends

    [[ "$DRY_RUN" == "true" ]] || write_state
    RUN_DURATION=$(($(date +%s) - RUN_STARTED))
    HELD_BACK_COUNT="${HELD_BACK_COUNT:-0}"
    write_event
    if healthcheck_enabled; then
        if [[ "$UPDATE_STATUS" == error ]]; then
            healthcheck_ping fail "${SUMMARY_BODY:-update run failed}" || true
        else
            healthcheck_ping success "" || true
        fi
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        log "DRY_RUN: notification simulation complete"
        exit 0
    fi
    if [[ "$NOTIFICATION_SENT" == "true" ]]; then
        [[ -n "$ERRORS" ]] && log "WARNING: some platforms failed: ${ERRORS%; }"
        log "SUCCESS: Notification delivery complete"
        exit 0
    fi
    if [[ "$NOTIFICATION_SUPPRESSED" == "true" && -z "$ERRORS" ]]; then
        log "SUCCESS: Routine notification suppressed by configuration"
        exit 0
    fi
    log "ERROR: All notification attempts failed"
    log "Failed platforms: ${ERRORS%; }"
    exit 1
}

# When sourced by the test-suite, PATCH_GREMLIN_SOURCE_ONLY is set and we stop
# here, exposing the functions above without running anything.
if [[ -z "${PATCH_GREMLIN_SOURCE_ONLY:-}" ]]; then
    main "$@"
fi
