# Monitoring (optional profile)

```bash
docker compose -f deploy/compose.yaml --profile monitoring up -d
```

starts Prometheus (127.0.0.1:9090), Alertmanager (127.0.0.1:9093) and node-exporter (no
published port). Grafana is separate, because alerting does not need it:

```bash
docker compose -f deploy/compose.yaml --profile monitoring --profile dashboards up -d
```

adds Grafana (127.0.0.1:3000, user `admin`, password `GRAFANA_ADMIN_PASSWORD` from
`deploy/.env`). The UIs listen on loopback only. Reach them from another tailnet device
through an SSH tunnel (`ssh -L 3000:127.0.0.1:3000 -L 9090:127.0.0.1:9090 -L
9093:127.0.0.1:9093 <host>`), never through Funnel. Run compose as the deploy user (on the
production host: `sudo -u deploy -H` from the repo directory, as in `deploy.md`).

## Alert delivery

Prometheus evaluates the rules; Alertmanager (`deploy/monitoring/alertmanager.yml`) delivers
them:

- **ntfy.sh push** to the owner's phone for every alert. Severity sets the priority: `page`
  is urgent (5), `warn` default (3), `info` low (2). A "resolved" message follows when it
  clears. Alerts that fire together arrive as one message; one still firing is repeated
  every 12 h (`page`: 2 h).
- **Healthchecks.io heartbeat.** The `Watchdog` rule always fires and Alertmanager pings
  Healthchecks.io with it every minute or two. If the pings stop (host down, power, network,
  Docker, Prometheus or Alertmanager dead), Healthchecks notifies you. That is the failure
  this host cannot report itself.

Messages hold the alert name, its summary and the runbook path; never a host or tailnet name.
The two URLs are secrets (anyone with the ntfy topic can read and fake the alerts; anyone
with the ping URL can fake the heartbeat). They live in one file each in `data/ops/alerting/`,
never in the repo or in `deploy/.env`: the deploy user writes them, and only Alertmanager
(group 65532) can read them (`deploy/init-data.sh`). Alertmanager and recs-api are the only
containers allowed out of the host (`firewall.md`), on their own bridges, HTTPS and DNS only.

### Set it up (once)

1. **ntfy.** Install the ntfy app on your phone (no account). Make a topic name nobody can
   guess, and subscribe to it in the app (server `ntfy.sh`):
   ```bash
   echo "intermission-$(openssl rand -hex 16)"
   ```
2. **Healthchecks.io.** Sign up (free plan), then add a check: name `intermission watchdog`,
   **Period 5 minutes, Grace 5 minutes**. Copy its ping URL (`https://hc-ping.com/<uuid>`).
   Under Integrations, keep email, and add ntfy with the same topic so a dead host also reaches
   your phone.
3. **The firewall** (production host): it must let Alertmanager's bridge out. Add
   `RECS_ALERT_BRIDGE=br-intm-alerts` to `deploy/.env`, and install the updated script
   (`firewall.md`, "Updating it"; the installed copy is root's and does not change with a
   pull). Until both are done, alerts are dropped at the host (`apply` warns about the missing
   bridge until the profile is up).
4. **The data directory**, after pulling the commit that has this section (it adds
   `data/ops/alerting`):
   ```bash
   sudo RECS_DATA_DIR=/srv/intermission/data RECS_OPS_OWNER=deploy deploy/init-data.sh
   ```
5. **The two URLs**, as the deploy user. `read -s` keeps them out of shell history and the
   screen; umask 027 makes the files 0640, and the directory's group lets Alertmanager read
   them:
   ```bash
   sudo -u deploy -H bash -c 'umask 027; cd /srv/intermission/data/ops/alerting &&
     read -rsp "ntfy URL (https://ntfy.sh/<topic>): " u && printf "%s\n" "$u" > ntfy_url && echo &&
     read -rsp "Healthchecks ping URL: " u && printf "%s\n" "$u" > healthchecks_url && echo &&
     ls -l'
   ```
   Both files: `-rw-r----- deploy 65532`. Alertmanager reads them on every send, so a change
   needs no restart.
6. **Start (or update) the profile**, as the deploy user from the repo:
   ```bash
   docker compose -f deploy/compose.yaml --profile monitoring up -d
   docker compose -f deploy/compose.yaml ps
   ```
   Prometheus, Alertmanager and node-exporter should be `running`. A Grafana left over from
   before the `dashboards` profile keeps running until `docker compose ... rm -sf grafana`.
7. **Check it** (the acceptance test):
   - Within 2 minutes Healthchecks shows the check as **up**.
   - Send a test alert; your phone shows "Intermission firing: RunbookTest" within a minute,
     and "Resolved" about 5 minutes later:
     ```bash
     docker compose -f deploy/compose.yaml exec alertmanager amtool \
       --alertmanager.url=http://127.0.0.1:9093 alert add RunbookTest severity=warn \
       '--annotation=summary="Test alert from the monitoring runbook"'
     ```
   - Stop Alertmanager for 10 minutes (`docker compose -f deploy/compose.yaml stop
     alertmanager`): Healthchecks reports the check down (email and push). Start it again.

### Day to day

- **Silence** a known problem (maintenance, a retrain you are already running):
  ```bash
  docker compose -f deploy/compose.yaml exec alertmanager amtool \
    --alertmanager.url=http://127.0.0.1:9093 silence add alertname=RetrainRecommended \
    --duration=24h --comment="retrain queued"
  ```
  `amtool ... silence query` lists them; `silence expire <id>` ends one early. The
  Alertmanager UI (127.0.0.1:9093, through the SSH tunnel) does the same.
- **Rotate** a URL (shared by mistake, a new phone): make a new ntfy topic or a new
  Healthchecks check, then redo step 5. No restart.
- **Healthchecks says down but the site works**: the host is up but alerting is not. Check
  `docker compose ps` for the monitoring profile, `docker compose logs alertmanager`
  (`notify` errors name the receiver), the URL files, and `sudo intermission-firewall status`
  (drops in `container_egress`).

The deploy scripts refuse to run while any `deploy/.env` value still starts with `change-me`
(the `.env.example` placeholders), so Grafana never starts with the example password.

## Rotate the Grafana admin password

`GRAFANA_ADMIN_PASSWORD` only seeds the admin account on Grafana's **first** start (an empty
`grafana-data` volume). Changing it in `deploy/.env` later does nothing by itself. To rotate:

```bash
read -rs -p "new Grafana admin password: " pw; echo
printf '%s' "$pw" | docker compose -f deploy/compose.yaml --profile dashboards exec -T grafana \
  /usr/share/grafana/bin/grafana cli --homepath /usr/share/grafana \
  admin reset-admin-password --password-from-stdin
unset pw
```

The password goes over stdin, so it never appears in a process list or shell history. Then
put the same value in `deploy/.env` (`GRAFANA_ADMIN_PASSWORD=`), so a rebuilt volume gets it
too, and log in again to confirm. Rotate after anyone else has seen it, and whenever the
monitoring volume is restored from somewhere else.

## What is scraped

| Target | What | Alerts |
| --- | --- | --- |
| `api:8081/metrics` (internal network) | request rate/errors/latency per route, login failures, model-client errors | `SiteDown`, `High5xxRate`, `RecommendP99High` |
| `node-exporter:9100` (internal `metrics` network) | the data filesystem (only `data/` is mounted); `data/ops/textfile/*.prom` from the nightly jobs, the drill and `release.sh` | `DiskAbove85Percent`, `JobFailed`, `NightlyJobStale`, `RestoreDrillStale`, `RetrainRequired`, `RetrainRecommended`, `ImageVerifyRefused` |

Rules: `deploy/alerts/intermission.yml`, checked in CI with `promtool check rules` and
unit-tested with `promtool test rules deploy/tests/alerts.test.yml`. Firing alerts show at
http://127.0.0.1:9090/alerts.

node-exporter mounts only the data directory, read-only, with `rslave` propagation. Docker on
WSL2 refuses `rslave` for that bind ("path ... is not a shared or slave mount"); on WSL2 put
`NODE_EXPORTER_DATA_PROPAGATION=` (empty) in `deploy/.env`. The only effect is that mounts
created under `data/` after node-exporter starts are not seen until it restarts.

## Known gaps (to reconcile)

- **Alerts depend on two outside services.** ntfy.sh carries the alert messages and
  Healthchecks.io watches the heartbeat. If ntfy.sh is down, alerts are lost (Alertmanager
  retries for a while, then logs the failure). The external uptime monitor
  (`funnel-setup.md`) is a separate check of the public site.
- **recs-model metrics.** recs-model listens only on its Unix socket and has no network
  (`network_mode: none`), so Prometheus cannot scrape it. Options: a loopback/internal metrics
  listener in recs-model, or recs-api relaying the model's `/metrics`.
- **recs-api metric names.** The rules assume `recs_api_http_requests_total{route,code}` and
  the histogram `recs_api_http_request_duration_seconds{route}`; adjust the rules if recs-api
  uses different names.
