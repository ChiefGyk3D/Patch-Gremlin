# Changelog

All notable changes to Patch Gremlin are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [2.2.0] - 2026-12-31

### Added

- Auto-detect Proxmox VE hosts in `setup-unattended-upgrades.sh` and select
  `--profile proxmox` automatically unless `--profile default` is explicitly
  allowed with `PATCH_GREMLIN_ALLOW_DEFAULT_ON_PROXMOX=true`.
- Add defense-in-depth `Unattended-Upgrade::Package-Blacklist` patterns
  (`pve-*`, `proxmox-*`, `libpve-*`, `corosync*`, `ceph*`, `qemu-*`, `zfs*`) to
  `/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox`, verified by `apt-config dump`
  while preserving `/etc/apt/apt.conf.d/52pve-autodeploy-unattended`.
- Add `/usr/local/libexec/patch-gremlin-precheck` (`scripts/patch-gremlin-precheck.sh`)
  wired into `apt-daily-upgrade.service` via `ExecStartPre=` to verify `/` and
  `/boot` free space (including separate `/boot` fstab mount verification),
  `dpkg --audit`, and Proxmox cluster quorum (`pvecm status`), writing
  mode-0600 atomic state and triggering immediate error alerts on block.
- Add `patch_gremlin_reboot_required_since_timestamp_seconds`,
  `patch_gremlin_precheck_ok`, and `patch_gremlin_proxmox_quorum` to the
  canonical Prometheus textfile collector (`monitoring/prometheus-textfile.sh`).
- Add Pushover `PUSHOVER_MODE=summary` with automatic priority mapping (`-1`
  quiet, `0` normal, `1` high on errors, `2` emergency when configured),
  `PUSHOVER_QUIET_ON_NO_CHANGE`, optional `PUSHOVER_DEVICE`, and the
  `PUSHOVER_USER_KEY` alias.
- Add APT list freshness validation (`PATCH_GREMLIN_APT_STAMP_FILE`,
  `PATCH_GREMLIN_APT_LISTS_DIR`, `PATCH_GREMLIN_APT_LISTS_MAX_AGE_SECONDS`) to
  `monitoring/prometheus-textfile.sh`, emitting
  `patch_gremlin_apt_lists_timestamp_seconds`,
  `patch_gremlin_apt_lists_age_seconds`, and `patch_gremlin_collector_success`.
- Classify Ubuntu security and Ubuntu Pro ESM repositories
  (`security.ubuntu.com`, `ports.ubuntu.com`, `archive.ubuntu.com`,
  `esm.ubuntu.com` with `-security/`, `esm-infra/`, or `esm-apps/` suites)
  under `patch_gremlin_pending_packages{kind="security"}` alongside Debian
  security origins.
- Emit complete `# HELP` and `# TYPE` gauge metadata for every emitted metric
  in `patch_gremlin.prom`.

### Changed

- Re-pin GitHub Actions reusable workflow callers to GYST v1.45.0 and enforce
  `shellcheck --severity=style` and `shfmt` formatting in CI.

### Fixed

- Fail closed in `monitoring/prometheus-textfile.sh` when APT list freshness,
  `apt-get -s upgrade`, or `apt-cache policy` fails: emit
  `patch_gremlin_collector_success 0` and omit `patch_gremlin_pending_packages`
  and `patch_gremlin_held_back_packages` instead of reporting deceptive zeros.
- Fix the `NOTIFY_ON=changes` early exit in `update-notifier.sh` on
  `no-updates` runs so closing Healthchecks.io success pings and SIEM JSONL
  events still run while chat backends remain silent and `--dry-run` stays
  side-effect-free.
- Allowlist and validate `PATCH_GREMLIN_EVENTS_FILE` and
  `PATCH_GREMLIN_EVENTS_MAX_BYTES` in `update-notifier.sh` manual
  `load_secrets()` so hand runs match systemd `EnvironmentFile=` behavior.
- Pre-create `PROMETHEUS_TEXTFILE_DIR` (mode `0755`, `root:root`) and the
  `EVENTS_FILE` parent directory (mode `0750`, `root:root`) in
  `setup-unattended-upgrades.sh` while refusing symlinks, preventing systemd
  `ReadWritePaths=` `226/NAMESPACE` failures.

## [2.1.1] - 2026-12-06

### Fixed

- The Prometheus textfile output is now world-readable (mode 0644) so
  node_exporter can read it.

## [2.1.0] - 2026-12-06

### Proxmox profile and rolling update signals

- Add an opt-in Proxmox profile that preserves the packaged APT conffile,
  permits Debian security origins only, disables automatic reboot and package
  removal, and supports deterministic update slots at least 60 minutes apart.
- Split pending package metrics by all, Debian security, and Proxmox origin;
  add held-back and reboot-required signals with a reboot package count.
- Document the manual, one-node-at-a-time Proxmox rolling update policy.

### Notification backends and observability

- Add a small ordered notification backend registry, independent health-check
  run pings, error-only Pushover delivery, timer-driven Prometheus textfile
  metrics, and schema-1 SIEM JSONL events with capped rotation.

### Fixed

- Harden state file handling, parser correctness, reboot default and secret
  loading.

## [2.0.2] - 2026-11-28

### Fixed

- Secret-manager mode now works under the hardened systemd unit and on manual
  runs. The CLI uses a private, root-only home at `/var/lib/patch-gremlin/home`,
  and the unit sets `HOME` to it.
- Failures from the secret-manager CLI are reported as a safe one-line reason.
- The installer checks the effective `HOME` exactly when it verifies the setup.

### Security

- The secret-manager token no longer reaches child processes of the notifier
  under systemd (it is unexported) and is passed to the CLI only, per call.

### Upgrading

- Re-run the installer after upgrading. It removes the exact drop-in from the
  documented hand-made workaround. Any other `HOME` override is left in place
  and flagged with a warning for manual review.
- A leftover `.doppler` folder in `/var/lib/patch-gremlin` from the old
  workaround can be removed by hand.

## [2.0.1] - 2026-10-30

### Security hardening

- Harden secret handling: the notifier parses `config.sh` and `secrets.conf`
  instead of sourcing them, the installer quotes values safely and rejects
  control characters, files are created private from the first byte, and
  webhook URLs and tokens no longer appear on the `curl` command line (Gotify
  now uses the `X-Gotify-Key` header).
- Matrix homeservers must be `https://`.
- Log parsing tolerates non-UTF-8 bytes; the uninstaller removes only its own
  timer drop-ins.

## [2.0.0] - 2026-08-21

A correctness and security release. Several long-standing bugs meant the
notifier could misreport what it had done, and the Doppler service token was
stored in world-readable files. **Re-run the installer after upgrading** so
the new secret layout and trigger wiring are applied.

### Breaking

- **Notifications are now triggered by the upgrade run finishing**
  (`ExecStartPost` on `apt-daily-upgrade.service` / `dnf-automatic.service`)
  rather than by a separate timer. The `update-notifier.timer` is still
  installed but **disabled by default**; set `ENABLE_HEARTBEAT=true` to get a
  scheduled report even when no upgrade ran.
- The `Dpkg::Post-Invoke` APT hook is removed. It fired after *every* dpkg
  invocation, so any `apt install` sent a notification. Existing installs have
  it deleted on upgrade.
- Secrets moved from the systemd unit and the APT hook into
  `/etc/update-notifier/env` (mode 600), referenced via `EnvironmentFile=`.
- `config.sh` is now parsed against an allowlist instead of being sourced.
  Command substitution in that file no longer works — see `config.example.sh`.
- `Unattended-Upgrade::Automatic-Reboot-WithUsers` now defaults to `false`.

### Correctness fixes

- **Package detection never worked on real Debian logs.** unattended-upgrades
  writes the package list on the same line as the marker; the parser skipped
  that line and bailed on the next one, always returning an empty list. That
  emptiness then tripped a "correction" branch which flipped the status from
  `updated` to `no-updates` — so Patch Gremlin reported "No updates applied"
  on exactly the runs where it *had* applied updates.
- **The RHEL path aborted whenever updates existed.** `dnf check-update` exits
  100 when updates are available; with `set -e -o pipefail` that killed the
  notifier before it sent anything.
- **`health-check.sh` exited on the first problem it found.** `((ERRORS++))`
  returns status 1 when the counter goes 0→1, so `set -e` terminated the
  script before it printed a summary, and it exited 1 rather than the
  documented 2. Same defect in `test-deployment.sh`.
- **`monitoring/nagios-check.sh` could only ever report UNKNOWN.** It read
  `$?` inside `if ! cmd; then`, where `$?` is the status of the negation.
- **Both monitoring integrations referenced a script the installer never
  installed** (`/usr/local/bin/patch-gremlin-health-check.sh`).
- **The notifier and timer raced each other.** Both fired at `UPDATE_TIME`
  with independent `RandomizedDelaySec=30min`, so roughly half of all
  notifications described the previous run.
- `Requires=` in the timer's `[Unit]` section made systemd start the service
  the moment the timer started — a notification on every boot.
- Only one field was JSON-escaped; titles, summaries, hostnames, held-back
  package names and error strings were interpolated raw, so a single `"` in a
  log line produced a malformed payload and a failed delivery.
- Four `trap ... EXIT` handlers each replaced the previous one, leaking the
  log snapshot to `/tmp` on every run with Matrix enabled.
- `SECRET_MODE=local` crashed with `unbound variable` when the secrets file
  was missing or had unsafe permissions.
- `UPDATE_SCHEDULE=weekly` without `UPDATE_DAY` aborted mid-install with
  `UPDATE_DAY: unbound variable`, after the APT config had been rewritten.
- `SYSTEM_TIMEZONE` was documented but the preset path never applied it.
- `VERSION_ID` is unset on Debian testing/sid and aborted OS detection.
- **Notifications never fired on Fedora 41+.** The installer hardcoded
  `dnf-automatic.service` / `.timer`, but Fedora 41 ships
  `dnf5-plugin-automatic`, whose units are `dnf5-automatic.*`. The
  `ExecStartPost` hook and schedule override were written for units that do not
  exist there, and `systemctl enable --now dnf-automatic.timer` failed. The
  unit is now derived from the package actually installed and confirmed
  against `systemctl` on a live host; `PATCH_GREMLIN_AUTOMATIC_UNIT` overrides
  it. Package detection also looked for a package named `dnf5-automatic`,
  which does not exist in any Fedora release.
- **Custom Doppler secret names were silently discarded.** `config.example.sh`
  documents seven overrides for Matrix access tokens, ntfy, Gotify and the
  generic webhook. Setup's allowlist accepted them and reported them loaded,
  then never wrote them to `/etc/update-notifier/env`, so the notifier fell
  back to its default names and those platforms went quiet.
- A bare `$(hostname)` aborted the notifier under `set -e` on minimal
  Fedora/RHEL images, where `hostname` is a separate package and not installed.
  Resolution now falls back through `hostnamectl`, `$HOSTNAME`,
  `/proc/sys/kernel/hostname` and `/etc/hostname`, and
  `PATCH_GREMLIN_HOSTNAME` overrides it.
- `grep -c … || echo "0"` produced `"0\n0"` in `test-deployment.sh` and
  emitted an unparseable Prometheus metric in the exporter.
- `curl … || echo "\n000"` emitted a literal backslash-n, causing a bash
  arithmetic error in the HTTP status comparison.
- Backups were written into `/etc/apt/apt.conf.d/`, where APT logs an
  "invalid filename extension" warning on every invocation, once per file.
  They now go to `/var/backups/patch-gremlin/`; strays are relocated.
- `Automatic-Reboot-Time` was hardcoded to 03:00 regardless of `UPDATE_TIME`,
  so a 04:00 upgrade window waited ~23 hours to reboot.
- `uninstall.sh` had no root check and could install a blank root crontab.
- `diagnose-config.sh` could permanently leave `PATCH_GREMLIN_DRY_RUN=true`
  in a drop-in if interrupted, silently disabling all notifications.
- `test-deployment.sh` installed `vim-tiny` and ran `apt-get autoremove -y`
  on production hosts, printed "PASSED" unconditionally, and always exited 0.

### Security

- The Doppler service token was written to `/etc/systemd/system/update-notifier.service`
  and `/etc/apt/apt.conf.d/99patch-gremlin-notification`, both mode 0644, and
  was exposed by `systemctl show` to unprivileged users.
- `load_config_safely()` filtered `export` lines, warned if it saw a command
  substitution, then sourced the file anyway — so `export X="$(cmd)"` executed
  as root. `config.example.sh` actively recommended that pattern.
- The systemd unit is now hardened (`NoNewPrivileges`, `ProtectSystem=strict`,
  `ProtectHome`, `PrivateTmp`, `RestrictSUIDSGID`, …).
- CI actions are pinned instead of tracking `@master`.

### Added

- **ntfy, Gotify and generic JSON webhook** notification targets.
- Ubuntu Pro / ESM origins for security-only mode — LTS hosts were silently
  skipping those updates.
- Split **security vs total** pending-update counts. The previous wording
  called every pending package "non-security", which was simply wrong.
- `--help`, `--version` and non-interactive flags on every script.
- Full unattended install: local-mode secrets can come from `LOCAL_*`
  environment variables instead of five blocking `read` prompts.
- `--update-only` now refreshes units and hooks, not just the notifier.
- `flock` serialisation, a machine-readable state file at
  `/var/lib/patch-gremlin/state`, and `PATCH_GREMLIN_NOTIFY_ON=changes`.
- Amazon Linux 2 (`yum-cron`) and Fedora 41+ (`dnf5-automatic`) support.
- Matrix `/v3` API, long-lived access tokens, and logout after password login
  (the old code registered a new device on every single run).
- Teams Adaptive Card payloads, replacing the retired MessageCard connector
  format.
- **A 107-test bats suite** plus CI that runs it on Debian 12/13,
  Ubuntu 22.04/24.04, Rocky 9 and Fedora 41. ShellCheck now gates at
  `-S style`, which catches the `$?`-after-assignment and `echo "\n"` classes
  of bug that shipped in 1.x.
- `SECURITY.md`, `CONTRIBUTING.md`, this changelog, and Dependabot for
  GitHub Actions.
- `PATCH_GREMLIN_OS_TYPE` forces the package-family branch, so both the Debian
  and RHEL installer paths are tested on every CI image rather than only the
  one matching the host.
- `tests/run.sh` as the canonical suite entry point; it detects which flags the
  local bats supports instead of assuming a recent version.

### Changed

- `fix-verbose-now.sh` is now a deprecation shim over
  `configure-verbosity.sh --quiet`.
- `configure-verbosity.sh` gained `--quiet`/`--verbose`/`--show`, is
  idempotent, and no longer needs GNU `grep -P`.

## [1.x]

Initial releases. See the git history for details.

[Unreleased]: https://github.com/ChiefGyk3D/Patch-Gremlin/compare/v2.2.0...HEAD
[2.2.0]: https://github.com/ChiefGyk3D/Patch-Gremlin/compare/v2.1.1...v2.2.0
[2.1.1]: https://github.com/ChiefGyk3D/Patch-Gremlin/compare/v2.1.0...v2.1.1
[2.1.0]: https://github.com/ChiefGyk3D/Patch-Gremlin/compare/v2.0.2...v2.1.0
[2.0.2]: https://github.com/ChiefGyk3D/Patch-Gremlin/compare/v2.0.1...v2.0.2
[2.0.1]: https://github.com/ChiefGyk3D/Patch-Gremlin/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/ChiefGyk3D/Patch-Gremlin/releases/tag/v2.0.0
