# Pushover backend

Pushover supports two modes controlled by `PUSHOVER_MODE`:

- `error-only` (default): break-glass delivery that sends only when
  `UPDATE_STATUS` is `error` (upgrade failure, blocked pre-patch safety check,
  or lost quorum). Uses `PUSHOVER_PRIORITY` (`0` default, or `1` / `2`).
- `summary`: sends summaries for update runs with automatic priority mapping:
  - `UPDATE_STATUS=error`: `priority=1` (high), or `priority=2` (emergency) when
    `PUSHOVER_PRIORITY=2` is explicitly configured with valid `PUSHOVER_RETRY`
    and `PUSHOVER_EXPIRE`.
  - `reboot_required=1` or `UPDATE_STATUS=updates-available`: `priority=0`
    (normal).
  - Routine `UPDATE_STATUS=updated` (no reboot required) or `no-updates` (when
    `PUSHOVER_QUIET_ON_NO_CHANGE=false`): `priority=-1` (quiet).

Requests go to the fixed HTTPS Pushover messages endpoint and are not retried
after an HTTP 4xx response.

Exact secrets-file or environment keys:

- `PUSHOVER_TOKEN` and `PUSHOVER_USER` (or backwards-compatible alias
  `PUSHOVER_USER_KEY`): required together.
- `PUSHOVER_MODE`: `error-only` (default) or `summary`.
- `PUSHOVER_QUIET_ON_NO_CHANGE`: `false` (default) or `true`. In `summary` mode,
  suppresses routine `no-updates` notifications while still sending updates,
  reboot-required alerts, pending updates, and immediate errors.
- `PUSHOVER_DEVICE`: optional target device name (`[A-Za-z0-9_-]`, max 25
  characters).
- `PUSHOVER_PRIORITY`: `0` by default, `1` for high, or `2` for emergency
  delivery.
- `PUSHOVER_RETRY`: required integer retry interval (`>= 30` seconds) for
  priority 2, default `60`.
- `PUSHOVER_EXPIRE`: required integer expiry (`<= 10800` seconds) for priority
  2, default `3600`.

Setup inputs use the `LOCAL_` prefix (for example `LOCAL_PUSHOVER_TOKEN`,
`LOCAL_PUSHOVER_USER`, `LOCAL_PUSHOVER_USER_KEY`, `LOCAL_PUSHOVER_DEVICE`) or
direct `PUSHOVER_MODE`, `PUSHOVER_QUIET_ON_NO_CHANGE`, and `PUSHOVER_DEVICE`
environment variables. Doppler name overrides are
`DOPPLER_PUSHOVER_TOKEN_SECRET`, `DOPPLER_PUSHOVER_USER_SECRET`, and
`DOPPLER_PUSHOVER_DEVICE_SECRET`. Messages are limited to 1024 characters.
Credentials are form encoded in a mode-600 payload file removed on EXIT and never
appear in curl arguments or logs.
