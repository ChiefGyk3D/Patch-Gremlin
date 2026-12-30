# Prometheus textfile backend

Set `ENABLE_PROMETHEUS=true` during setup to install a five-minute systemd
timer. It runs `patch-gremlin-prometheus-textfile.sh`; it never runs the
notifier. `PROMETHEUS_TEXTFILE_DIR` selects the node_exporter textfile
directory and defaults to `/var/lib/node_exporter/textfile_collector`.

The collector strictly parses the state file and writes
`patch_gremlin.prom` with a temporary file plus atomic rename. Missing,
unsafe, or older-than-36-hours state produces an explicit `unknown` one-hot
status. `PATCH_GREMLIN_STATE_STALE_SECONDS` changes that threshold.

It exports the issue #56 metric names, including both
`patch_gremlin_reboot_required` and the compatibility alias
`node_reboot_required`, plus `patch_gremlin_reboot_required_since_timestamp_seconds`
(Unix mtime of `/var/run/reboot-required` when it is a regular non-symlink file
with a valid non-future mtime, or `0` when absent). Pending packages are labeled
`all`, `security`, and `proxmox`; strict parsing of `apt-cache policy` candidate
rows supplies the origin classification. `patch_gremlin_reboot_required_packages`
counts nonempty lines in `/var/run/reboot-required.pkgs` when that file exists.

When `/var/lib/patch-gremlin/precheck` exists and passes strict ownership, mode,
and non-symlink checks, the collector also exports:

- `patch_gremlin_precheck_ok` (`1` ok, `0` blocked; omitted when absent)
- `patch_gremlin_proxmox_quorum` (`1` quorate, `0` lost; omitted on non-clustered
  nodes or when `na`)
