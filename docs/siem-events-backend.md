# SIEM events backend

Set `ENABLE_EVENTS=true` to append one schema-1 JSON object per notifier run.
`EVENTS_FILE` defaults to `/var/log/patch-gremlin/events.jsonl`, and
`EVENTS_MAX_BYTES` defaults to `1048576` (valid range: `1` to `1073741824`,
1 GiB). Safe no-follow event writes and rotation require `python3`:
`setup-unattended-upgrades.sh` installs `python3` when `ENABLE_EVENTS=true`
(unless package installation is skipped) and validates that `python3` is
available before completing setup. Setup pre-creates the `EVENTS_FILE` parent
directory with mode `0750` (`root:root`) when missing, rejects `/` as the
parent, rejects `.` or `..` path segments, rejects untrusted ownership or
non-sticky group/world-writable ancestors (while permitting root-owned `gid 0`
and Ubuntu's stock `root:syslog`/`adm` `/var/log`), rejects group/world-writable
or sticky target directories, and refuses symlinked paths so systemd
`ReadWritePaths=` never fails with `226/NAMESPACE`. Directory creation uses
no-follow directory-descriptor traversal, and event writes plus `.1` rotation
are serialized with an exclusive `flock` on the events directory descriptor so
concurrent runs cannot race rotation. On Ubuntu hosts where stock `/var/log` is
group-writable by `syslog`, operators who want strictly root-only ancestors can
set `EVENTS_FILE=/var/lib/patch-gremlin/events.jsonl`.

Each object has stable keys: `schema`, `timestamp`, `host`, `status`,
`upgraded_count`, `security_count`, `held_back_count`, `reboot_required`,
`duration`, and `run_id`. The same fields are sent once through
`logger -t patch-gremlin`. Events never include notification credentials or
URLs.

Direct notifier configuration uses `PATCH_GREMLIN_EVENTS_FILE` and
`PATCH_GREMLIN_EVENTS_MAX_BYTES`; an empty file setting disables events. Manual
notifier runs also load and validate both keys from `/etc/update-notifier/env`
so hand runs match systemd runs. Quiet `no-updates` runs under
`PATCH_GREMLIN_NOTIFY_ON=changes` still record a SIEM event (except during
`--dry-run`).
