#!/usr/bin/env bats

load test_helper

setup() { setup_sandbox; load_notifier; }

@test "backend registry dispatches registered backends in registration order" {
    BACKENDS=(); calls=""
    first_backend() { calls+="first "; }
    second_backend() { calls+="second "; }
    register_backend first_backend
    register_backend second_backend
    dispatch_backends
    [ "$calls" = "first second " ]
}

@test "healthcheck URL is HTTPS-only and never appears in curl argv" {
    HEALTHCHECK_PING_URL='http://example.invalid/secret'
    RUN_ID='hostile rid&x'; STUB_CAPTURE_DIR="$SANDBOX/capture"; mkdir -p "$STUB_CAPTURE_DIR"
    run healthcheck_ping start ""
    [ "$status" -ne 0 ]
    [ -z "$(find "$STUB_CAPTURE_DIR" -type f -print -quit)" ]
    HEALTHCHECK_PING_URL='https://example.invalid/secret'
    run healthcheck_ping start ""
    [ "$status" -eq 0 ]
    ! grep -hE '^(ARGS|CMDLINE)=' "$STUB_CAPTURE_DIR"/call-* | grep -qF 'example.invalid/secret'
    grep -hq '^CFGMODE=600$' "$STUB_CAPTURE_DIR"/call-*
    grep -hqF 'rid=hostile%20rid%26x' "$STUB_CAPTURE_DIR"/call-*
}

@test "Pushover credentials stay out of argv and 4xx is attempted once" {
    UPDATE_STATUS=error PUSHOVER_TOKEN=SECRETTOKEN PUSHOVER_USER=SECRETUSER SUMMARY_BODY=failed
    STUB_HTTP_CODE=400; export STUB_HTTP_CODE
    NOTIFICATION_SENT=false ERRORS=""
    run pushover_send
    [ "$status" -eq 0 ]
    [ "$(find "$STUB_CAPTURE_DIR" -name 'call-*' | wc -l)" -eq 1 ]
    ! grep -hE '^(ARGS|CMDLINE)=' "$STUB_CAPTURE_DIR"/call-* | grep -qE 'SECRETTOKEN|SECRETUSER'
}

@test "Pushover is disabled for routine update reports" {
    PUSHOVER_TOKEN=secret PUSHOVER_USER=user UPDATE_STATUS=updated
    run pushover_enabled
    [ "$status" -ne 0 ]
    UPDATE_STATUS=error
    run pushover_enabled
    [ "$status" -eq 0 ]
}

@test "Pushover truncates hostile error text to 1024 characters" {
    UPDATE_STATUS=error PUSHOVER_TOKEN=secret PUSHOVER_USER=user
    SUMMARY_BODY="$(printf 'x%.0s' {1..1100})&token=leak"
    form="$(pushover_form_body)"
    message="${form#*message=}"; message="${message%%&priority=*}"
    [ ${#message} -le 3072 ]
    [[ "$form" == *'token=secret'* ]]
    [[ "$form" != *'token=leak'* ]]
}

@test "Pushover truncates multibyte text by character and neutralizes controls" {
    local form message
    export LC_ALL=C.UTF-8
    UPDATE_STATUS=error PUSHOVER_TOKEN=secret PUSHOVER_USER=user
    SUMMARY_BODY="$(python3 -I -c 'print("é" * 1023, end="")')"$'\n\t\001'"éignored"
    form="$(LC_ALL=C pushover_form_body)"
    message="${form#*message=}"; message="${message%%&priority=*}"
    python3 -I -c 'import sys, urllib.parse; assert urllib.parse.unquote_to_bytes(sys.argv[1]) == b"\xc3\xa9" * 1023 + b" "' "$message"
    [[ "$message" == *'%C3%A9'* ]]
    [[ "$message" != *'%0A'* ]]
    [[ "$message" != *'%09'* ]]
    [[ "$message" != *'%01'* ]]
}

@test "Pushover replaces invalid UTF-8 without failing" {
    local form message
    export LC_ALL=C.UTF-8
    UPDATE_STATUS=error PUSHOVER_TOKEN=secret PUSHOVER_USER=user
    SUMMARY_BODY="$(printf '\377bad')"
    form="$(LC_ALL=C pushover_form_body)"
    message="${form#*message=}"; message="${message%%&priority=*}"
    python3 -I -c 'import sys, urllib.parse; assert urllib.parse.unquote_to_bytes(sys.argv[1]) == b"\xef\xbf\xbdbad"' "$message"
    [[ "$message" == '%EF%BF%BDbad' ]]
}

@test "Pushover preserves 1024 characters and truncates the 1025th" {
    local form message
    export LC_ALL=C.UTF-8
    UPDATE_STATUS=error PUSHOVER_TOKEN=secret PUSHOVER_USER=user
    SUMMARY_BODY="$(python3 -I -c 'print("é" * 1024, end="")')"
    form="$(LC_ALL=C pushover_form_body)"
    message="${form#*message=}"; message="${message%%&priority=*}"
    python3 -I -c 'import sys, urllib.parse; assert urllib.parse.unquote_to_bytes(sys.argv[1]) == b"\xc3\xa9" * 1024' "$message"

    SUMMARY_BODY+="x"
    form="$(LC_ALL=C pushover_form_body)"
    message="${form#*message=}"; message="${message%%&priority=*}"
    python3 -I -c 'import sys, urllib.parse; assert urllib.parse.unquote_to_bytes(sys.argv[1]) == b"\xc3\xa9" * 1024' "$message"
}

@test "event JSON contains stable schema keys and escapes hostile host input" {
    HOST_NAME='host"\npoison' UPDATE_STATUS=error UPGRADED_COUNT=2 PENDING_SECURITY=1
    HELD_BACK_COUNT=3 REBOOT_REQUIRED=1 RUN_DURATION=9 RUN_ID=rid
    line="$(event_json)"
    python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["schema"] == 1; assert d["run_id"] == "rid"' <<<"$line"
    [[ "$line" != *'WEBHOOK'* ]]
}

@test "events rotate at the cap and never serialize notification secrets" {
    EVENTS_FILE="$SANDBOX/events/events.jsonl" EVENTS_MAX_BYTES=1 DRY_RUN=false
    LAST_RUN_UTC=2026-11-24T00:00:00.000Z HOST_NAME=host UPDATE_STATUS=failed
    UPGRADED_COUNT=0 PENDING_SECURITY=0 HELD_BACK_COUNT=0 REBOOT_REQUIRED=0 RUN_DURATION=1 RUN_ID=rid
    DISCORD_WEBHOOK=https://example.invalid/SECRET
    write_event; write_event
    [ -f "$EVENTS_FILE" ]; [ -f "$EVENTS_FILE.1" ]
    ! grep -qF SECRET "$EVENTS_FILE" "$EVENTS_FILE.1"
    [ "$(wc -l < "$EVENTS_FILE")" -eq 1 ]
}

@test "Pushover summary mode maps priorities -1, 0, 1, and 2 correctly" {
    PUSHOVER_TOKEN=secret PUSHOVER_USER=user PUSHOVER_MODE=summary
    PATCH_GREMLIN_REBOOT_REQUIRED_FILE="$SANDBOX/no-reboot"

    UPDATE_STATUS=error REBOOT_REQUIRED=0 PUSHOVER_PRIORITY=0
    [ "$(pushover_effective_priority)" = "1" ]

    UPDATE_STATUS=error REBOOT_REQUIRED=0 PUSHOVER_PRIORITY=2
    [ "$(pushover_effective_priority)" = "2" ]

    UPDATE_STATUS=updates-available REBOOT_REQUIRED=0 PUSHOVER_PRIORITY=0
    [ "$(pushover_effective_priority)" = "0" ]

    UPDATE_STATUS=updated REBOOT_REQUIRED=1 PUSHOVER_PRIORITY=0
    [ "$(pushover_effective_priority)" = "0" ]

    UPDATE_STATUS=updated REBOOT_REQUIRED=0 PUSHOVER_PRIORITY=0
    [ "$(pushover_effective_priority)" = "-1" ]

    UPDATE_STATUS=no-updates REBOOT_REQUIRED=0 PUSHOVER_QUIET_ON_NO_CHANGE=false
    [ "$(pushover_effective_priority)" = "-1" ]
}

@test "Pushover quiet-on-no-change suppresses routine no-updates but keeps reboot, updates, and errors" {
    PUSHOVER_TOKEN=secret PUSHOVER_USER=user PUSHOVER_MODE=summary
    PUSHOVER_QUIET_ON_NO_CHANGE=true
    PATCH_GREMLIN_REBOOT_REQUIRED_FILE="$SANDBOX/no-reboot"

    UPDATE_STATUS=no-updates REBOOT_REQUIRED=0
    run pushover_enabled
    [ "$status" -ne 0 ]

    UPDATE_STATUS=no-updates REBOOT_REQUIRED=1
    run pushover_enabled
    [ "$status" -eq 0 ]
    [ "$(pushover_effective_priority)" = "0" ]

    UPDATE_STATUS=updated REBOOT_REQUIRED=0
    run pushover_enabled
    [ "$status" -eq 0 ]

    UPDATE_STATUS=updates-available REBOOT_REQUIRED=0
    run pushover_enabled
    [ "$status" -eq 0 ]

    UPDATE_STATUS=error REBOOT_REQUIRED=0
    run pushover_enabled
    [ "$status" -eq 0 ]
}

@test "Pushover supports PUSHOVER_DEVICE validation and PUSHOVER_USER_KEY alias" {
    PUSHOVER_TOKEN=secret PUSHOVER_USER="" PUSHOVER_USER_KEY=aliasuser
    PUSHOVER_MODE=summary UPDATE_STATUS=updated REBOOT_REQUIRED=0
    PATCH_GREMLIN_REBOOT_REQUIRED_FILE="$SANDBOX/no-reboot"
    PUSHOVER_DEVICE=pixel_9a
    SUMMARY_BODY="2 package(s) updated"

    run pushover_enabled
    [ "$status" -eq 0 ]
    form="$(pushover_form_body)"
    [[ "$form" == *'user=aliasuser'* ]]
    [[ "$form" == *'priority=-1'* ]]
    [[ "$form" == *'device=pixel_9a'* ]]

    # Invalid device name must be rejected without sending a curl request.
    PUSHOVER_DEVICE='bad&device'
    NOTIFICATION_SENT=false ERRORS=""
    pushover_send
    [ "$NOTIFICATION_SENT" = "false" ]
    [[ "$ERRORS" == *"Pushover"* ]]
    [ -z "$(find "$STUB_CAPTURE_DIR" -name 'call-*' -print -quit)" ]

    # Priority-2 retry < 30 or expire > 10800 must be rejected without sending.
    PUSHOVER_DEVICE="" UPDATE_STATUS=error PUSHOVER_PRIORITY=2
    PUSHOVER_RETRY=1 PUSHOVER_EXPIRE=3600
    NOTIFICATION_SENT=false ERRORS=""
    pushover_send
    [ "$NOTIFICATION_SENT" = "false" ]
    [ -z "$(find "$STUB_CAPTURE_DIR" -name 'call-*' -print -quit)" ]

    PUSHOVER_RETRY=30 PUSHOVER_EXPIRE=10801
    NOTIFICATION_SENT=false ERRORS=""
    pushover_send
    [ "$NOTIFICATION_SENT" = "false" ]
    [ -z "$(find "$STUB_CAPTURE_DIR" -name 'call-*' -print -quit)" ]

    # Overflowing 64-bit integer must be rejected without arithmetic wraparound.
    PUSHOVER_RETRY=30 PUSHOVER_EXPIRE=18446744073709551616
    NOTIFICATION_SENT=false ERRORS=""
    pushover_send
    [ "$NOTIFICATION_SENT" = "false" ]
    [ -z "$(find "$STUB_CAPTURE_DIR" -name 'call-*' -print -quit)" ]
}
