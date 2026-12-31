# Proxmox profile

The Proxmox profile configures Patch Gremlin as the Debian security update,
pre-patch safety check, and host telemetry layer on a Proxmox VE node.

```bash
sudo ./setup-unattended-upgrades.sh --profile proxmox
```

Setup auto-detects Proxmox VE hosts whenever `/usr/bin/pveversion` is
executable or `pve-manager` is installed (checked via `dpkg-query`). When
`--profile` is omitted on a detected Proxmox host, setup automatically selects
`--profile proxmox`. Passing `--profile default` on a detected Proxmox host
fails closed unless `PATCH_GREMLIN_ALLOW_DEFAULT_ON_PROXMOX=true` is explicitly
set in the environment.

The profile writes `/etc/apt/apt.conf.d/99zz-patch-gremlin-proxmox`. It does not
replace the packaged `/etc/apt/apt.conf.d/50unattended-upgrades` conffile and
never deletes or modifies `/etc/apt/apt.conf.d/52pve-autodeploy-unattended`. The
final drop-in clears earlier origin lists, permits only the two explicit Debian
security origin patterns, adds a defense-in-depth `Unattended-Upgrade::Package-Blacklist`
(`pve-*`, `proxmox-*`, `libpve-*`, `corosync*`, `ceph*`, `qemu-*`, and `zfs*`),
and explicitly disables unauthenticated packages. It also disables automatic
reboot, automatic dependency removal, and unused kernel package removal. Setup
uses `apt-config dump` as the source of the effective policy and fails if
`Allowed-Origins` contains any entry, if `Origins-Pattern` differs from those
two patterns, or if any required `Package-Blacklist` pattern is missing. This
includes fragments whose names end in `.conf`.

## Scope and update policy

Patch Gremlin automatically applies Debian security updates. It reports
pending Proxmox packages, but never installs them. Apply Proxmox updates
manually with the rolling updater, one node at a time, using the update method
recommended for the installed Proxmox release.

The profile does not migrate workloads, choose a maintenance order, run a
cluster rolling update, or reboot a node. A running node keeps its installed
Proxmox kernels because unattended-upgrades is not allowed to remove unused
kernel packages or dependencies.

## Staggered schedules

Use a deterministic slot for each node:

```bash
sudo ./setup-unattended-upgrades.sh --profile proxmox \
  --stagger-minutes 60 --stagger-index 2
```

`--stagger-minutes` must be at least 60, and `--stagger-index` is zero-based.
Both options are required together. The calculated time must remain within the
same day. A configured stagger sets `RandomizedDelaySec=0`, so adjacent slots
remain at least the requested number of minutes apart. The profile also sets
`Persistent=false`, so a missed slot is not replayed when a node boots.

## Cluster lock and service restarts

On a clustered node, `apt-daily-upgrade.service` acquires
`/etc/pve/priv/patch-gremlin-upgrade.lock` before it starts. A lock held by
another node skips that automatic upgrade run. The shared lock records the
node name and a random invocation ID, and the acquiring node stores the same
value in a local runtime marker. The owning node can release its lock by the
shared owner record's hostname prefix even if a reboot removed that marker. A
different node cannot release a live lock. Any lock older than 24 hours is
stale regardless of whether it has an owner record. This threshold is well
above the expected duration of an automatic upgrade, while allowing recovery
after a node crashes or reboots. A stale takeover logs the previous owner and
the new owner for audit purposes. When `/etc/pve/corosync.conf` is absent, or
the shared `/etc/pve/priv` path is unavailable, the check logs the condition
and allows the upgrade to continue. This fail-open behavior keeps standalone
nodes and a node with an unavailable cluster filesystem from being permanently
blocked.

INFERRED: `/etc/pve/priv` is root-only cluster configuration storage, and an
atomic directory creation there acts as cluster-wide exclusion. The behavior
has not been exercised on a live cluster in this repository's sandbox.

The profile sets `NEEDRESTART_MODE=l` for the upgrade service and installs a
needrestart drop-in that keeps needrestart in list-only mode. It explicitly
excludes `corosync`, `pve-cluster`, `pveproxy`, `pvedaemon`, and `pvestatd` from
automatic restart selection. Package maintainer scripts remain outside
needrestart's control, so operators must still review package behavior.

## Pre-patch safety checks

`apt-daily-upgrade.service` runs `/usr/local/libexec/patch-gremlin-precheck`
through `ExecStartPre=` before `unattended-upgrades` applies packages:

- Verifies free space on `/` (default `PATCH_GREMLIN_MIN_ROOT_MIB=2048`, 2 GiB)
  and `/boot` when present (default `PATCH_GREMLIN_MIN_BOOT_MIB=200`, 200 MiB).
- Runs `dpkg --audit` and fails closed on any non-zero exit or non-empty output.
- On clustered Proxmox nodes (when `/etc/pve/corosync.conf` exists, or when
  `/etc/corosync/corosync.conf` exists on a confirmed Proxmox VE host), runs
  `pvecm status` and requires `Quorate: Yes`.

The check atomically writes `/var/lib/patch-gremlin/precheck` (mode `0600`,
symlink-safe) with `precheck_status=ok|blocked`, `precheck_reason=...`,
`precheck_epoch=...`, `quorum_status=ok|lost|na`, and `quorum_ok=1|0|na`. If
`/var/lib/patch-gremlin` cannot be written (for example when `/` is completely
full), the blocked record falls back to `/run/patch-gremlin/precheck` on tmpfs
so the notifier still receives the exact failure reason. If any check fails,
the precheck triggers `update-notifier.service` so the notifier reports
`UPDATE_STATUS=error` with the exact block reason (for immediate Pushover
high-priority and Healthchecks `/fail` alerting) and exits non-zero so
`apt-daily-upgrade.service` aborts cleanly without risking a broken initramfs or
an unbootable hypervisor.

## Reboot policy, metrics, and multi-node clusters

Reboots remain manual. On multi-node Proxmox VE clusters, do not install
Pushover or Doppler credentials on hypervisors. Instead, enable the canonical
Prometheus textfile collector (`monitoring/prometheus-textfile.sh` via
`ENABLE_PROMETHEUS=true`) on each node and let central Alertmanager scrape those
metrics and send one batched cluster digest.

The Prometheus textfile collector reads `/var/run/reboot-required`,
`/var/run/reboot-required.pkgs`, and `/var/lib/patch-gremlin/precheck`; it never
creates or removes any of those files. It exports:

- `patch_gremlin_pending_packages{kind="all"}`
- `patch_gremlin_pending_packages{kind="security"}`
- `patch_gremlin_pending_packages{kind="proxmox"}`
- `patch_gremlin_held_back_packages`
- `patch_gremlin_reboot_required`
- `node_reboot_required`
- `patch_gremlin_reboot_required_since_timestamp_seconds`
- `patch_gremlin_reboot_required_packages`
- `patch_gremlin_precheck_ok` (emitted once a precheck state file exists)
- `patch_gremlin_proxmox_quorum` (emitted on clustered nodes; omitted when `na`)

Repository classification comes from strict parsing of `apt-cache policy`
candidate rows. Package names and policy text are never evaluated as shell
input.

## Verification

Review the effective unattended-upgrades policy and timer:

```bash
sudo apt-config dump | grep -E 'Unattended-Upgrade::(Allowed-Origins|Origins-Pattern|Package-Blacklist|Automatic-Reboot|Remove-Unused)|APT::Get::AllowUnauthenticated'
systemctl cat apt-daily-upgrade.timer
systemctl cat apt-daily-upgrade.service
systemctl list-timers apt-daily-upgrade.timer
```

Verify the collector output after enabling the Prometheus backend:

```bash
sudo systemctl start patch-gremlin-prometheus.service
sudo grep -E 'pending_packages|held_back|reboot_required|precheck_ok|proxmox_quorum' \
  /var/lib/node_exporter/textfile_collector/patch_gremlin.prom
```

Before a manual rolling update, inspect pending packages and their origins:

```bash
apt list --upgradable
apt-cache policy PACKAGE_NAME
```
