# Prometheus textfile backend

Set `ENABLE_PROMETHEUS=true` during setup to install a five-minute systemd
timer. It runs `patch-gremlin-prometheus-textfile.sh`; it never runs the
notifier. `PROMETHEUS_TEXTFILE_DIR` selects the node_exporter textfile
directory and defaults to `/var/lib/node_exporter/textfile_collector`. Setup
pre-creates the directory with mode `0755` (`root:root`) when missing using
no-follow directory-descriptor traversal (`python3` is installed and validated
during setup when `ENABLE_PROMETHEUS=true`) and refuses symlinked paths so
systemd `ReadWritePaths=` never fails with `226/NAMESPACE`.

The collector strictly parses the state file and writes
`patch_gremlin.prom` with a temporary file plus atomic rename. Missing,
unsafe, or older-than-36-hours state produces an explicit `unknown` one-hot
status. `PATCH_GREMLIN_STATE_STALE_SECONDS` changes that threshold.

## APT list freshness and fail-closed collection

Before emitting pending package counts, the collector validates APT list
freshness and fails closed if APT state or commands are broken:

- `PATCH_GREMLIN_APT_LISTS_DIR` (default `/var/lib/apt/lists`) must be a real,
  non-symlink directory (without a trailing slash) containing regular,
  non-symlink `*_InRelease` or `*_Release` files with non-future modification
  times (`<= now + 60`) and regular, non-symlink `*_Packages` (or
  `*_Packages.*`) package index files with at least one non-empty index.
  Security release files (`*-security*`) are preferred when present; otherwise
  all release files are inspected, taking the oldest mtime.
- `PATCH_GREMLIN_APT_STAMP_FILE` (default
  `/var/lib/apt/periodic/update-success-stamp`), when present, must be a
  regular, non-symlink file with a non-future mtime. When both stamp and
  release timestamps are valid, the older timestamp is reported as the
  effective freshness timestamp.
- `PATCH_GREMLIN_APT_LISTS_MAX_AGE_SECONDS` (default `259200`, 72 hours;
  valid range `1` to `31536000`) bounds the maximum allowed age of the
  effective APT list timestamp. Lists older than this threshold still export
  their timestamp and age metrics, but fail closed with
  `patch_gremlin_collector_success 0` and omit pending package counts.
- `apt-get -s upgrade`, `apt-cache policy`, and their output parsers are
  checked for exit status and completeness (every simulated pending package
  must resolve to a classified candidate repository row).
- If list freshness, `apt-get -s upgrade`, or `apt-cache policy` fails, the
  collector emits `patch_gremlin_collector_success 0` alongside
  `patch_gremlin_apt_lists_timestamp_seconds`, reboot-required metrics,
  precheck/quorum metrics (when valid state exists), and last-run state
  metrics, and omits `patch_gremlin_pending_packages` and
  `patch_gremlin_held_back_packages` so broken APT state never looks like zero
  pending updates.

## Exported metrics

Every emitted metric includes `# HELP` and `# TYPE <metric> gauge` metadata:

- `patch_gremlin_collector_success`: `1` when list freshness, upgrade
  simulation, and policy classification all succeed; `0` otherwise.
- `patch_gremlin_apt_lists_timestamp_seconds`: effective Unix timestamp of the
  oldest validated APT release list or stamp (`0` when invalid or missing).
- `patch_gremlin_apt_lists_age_seconds`: seconds since the effective APT list
  timestamp (clamped `>= 0`; omitted when the timestamp is `0`).
- `patch_gremlin_last_success_timestamp_seconds` and
  `patch_gremlin_last_run_timestamp_seconds`: Unix timestamps from the state
  file.
- `patch_gremlin_pending_packages{kind="all|security|proxmox"}` and
  `patch_gremlin_held_back_packages`: emitted only when
  `patch_gremlin_collector_success` is `1`. Strict parsing of `apt-cache
  policy` candidate rows classifies Debian security (`security.debian.org`
  with `-security/`), Ubuntu security and ESM (`security.ubuntu.com`,
  `ports.ubuntu.com`, `archive.ubuntu.com`, `esm.ubuntu.com` with `-security/`,
  `esm-infra/`, or `esm-apps/`), and Proxmox (`download.proxmox.com`,
  `enterprise.proxmox.com`).
- `patch_gremlin_reboot_required`, compatibility alias `node_reboot_required`,
  `patch_gremlin_reboot_required_since_timestamp_seconds` (Unix mtime of
  `/var/run/reboot-required` when it is a regular non-symlink file with a valid
  non-future mtime, or `0` when absent), and
  `patch_gremlin_reboot_required_packages` (count of nonempty lines in
  `/var/run/reboot-required.pkgs`).
- `patch_gremlin_precheck_ok`: `1` ok, `0` blocked; emitted when
  `/var/lib/patch-gremlin/precheck` (or `/run/patch-gremlin/precheck` fallback)
  exists and passes strict ownership, mode, and non-symlink checks (omitted
  when absent).
- `patch_gremlin_proxmox_quorum`: `1` quorate, `0` lost; emitted from validated
  precheck state on clustered Proxmox nodes (omitted on non-clustered nodes or
  when `na`).
- `patch_gremlin_last_run_status{status="updated|none|failed|unknown"}`:
  one-hot indicator of the last run status.
