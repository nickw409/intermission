# Nightly jobs and timers

`deploy/nightly.sh` runs at 03:30 from a systemd timer:

1. `recs-api export-ratings`: website ratings → `data/exports/` (internal user ids only).
2. `recs-train retrain` (only if the export succeeded): merge with MovieLens, train, evaluate,
   publish a new artifact and flip `CURRENT`; recs-model hot-swaps it. **Not implemented yet:**
   the command is still a stub that exits with an error, so once the timers are installed this
   step fails every night (and `JobFailed` fires for it) while the backup still runs. Until it lands, new artifacts are
   trained by hand (`deploy.md`, "Model artifacts that need a retrain first").
3. `deploy/backup.sh`: `VACUUM INTO` + integrity check; 7 daily + 4 weekly copies.

**Serving-only host (the Raspberry Pi).** Set `RECS_NIGHTLY_RETRAIN=off` in `deploy/.env`: step 2
is skipped (logged as "retrain: off on this host"), any `intermission_job_retrain.prom` left from
earlier runs is removed so `JobFailed` and `NightlyJobStale` do not fire for retrain, and export
and backup run as before. Training then happens on another machine
(`docs/plans/2026-11-12-pi-migration.md` §4). The default is `local`; any other value stops the
nightly run before it starts. With `off`, nothing on the serving host alerts if training on the
other machine stops: watch the artifact age there (`RetrainRecommended`, `deploy/release.sh` output)
until the training machine reports its own job status.

Each step writes `data/ops/textfile/intermission_job_<step>.prom`, which node-exporter exposes
for the `JobFailed` and `NightlyJobStale` alerts. A monthly timer runs
`deploy/restore-drill.sh` (status file `intermission_job_restore_drill.prom`; alerts `JobFailed` and
`RestoreDrillStale` after 35 days without a pass). `JobFailed` for task `monitoring_reload` is not
a nightly job: `release.sh` could not bring the monitoring profile up to the deployed commit
(`deploy.md`, step 10); recreate Prometheus and Alertmanager by hand (`monitoring.md`, step 6),
and the next release whose refresh succeeds clears the alert.

## Install the timers (once)

```bash
repo="$(pwd)"; user="$(id -un)"
for u in intermission-nightly.service intermission-nightly.timer \
         intermission-restore-drill.service intermission-restore-drill.timer; do
  sed -e "s|@REPO@|$repo|g" -e "s|@USER@|$user|g" "deploy/systemd/$u" | sudo tee "/etc/systemd/system/$u" >/dev/null
done
sudo systemctl daemon-reload
sudo systemctl enable --now intermission-nightly.timer intermission-restore-drill.timer
systemctl list-timers 'intermission-*'
```

## When an alert fires

```bash
journalctl -u intermission-nightly.service --since yesterday     # which step failed and why
```

- **export failed**: recs-api could not write `data/exports/` (check ownership:
  `sudo RECS_OPS_OWNER=<deploy user> deploy/init-data.sh`) or the database is locked/corrupt (`restore.md`). Retrain was
  skipped; the site keeps serving the current model.
- **retrain failed**: recs-model keeps serving the previous artifact (a half-written artifact
  is never published). Check the train output in the journal; out-of-memory shows as exit 137
  (raise `TRAIN_MEM_LIMIT` in `deploy/.env` if the host has room).
- **backup failed**: the integrity check failed or the disk is full. Run `deploy/backup.sh` by
  hand; if the integrity check fails on a fresh copy, the live database may be damaged: stop
  and investigate before the good backups age out (7 days).
- **stale (36 h without success)**: the timer did not run (machine asleep, timer disabled):
  `systemctl list-timers 'intermission-*'`.

Re-run everything by hand: `sudo systemctl start intermission-nightly.service`, or the steps
individually (`deploy/backup.sh`; `docker compose -f deploy/compose.yaml run --rm train retrain`).
All steps are safe to re-run.
