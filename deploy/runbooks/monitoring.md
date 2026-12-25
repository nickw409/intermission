# Monitoring (optional profile)

```bash
docker compose -f deploy/compose.yaml --profile monitoring up -d
```

starts Prometheus (127.0.0.1:9090), Alertmanager (127.0.0.1:9093), node-exporter and firewall-exporter (no
published ports). Grafana is separate, because alerting does not need it:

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
  clears (at the same priority). Alerts that fire together arrive as one message; one still
  firing is repeated every 12 h (`page`: 2 h, `info`: 3 days).
- **Healthchecks.io heartbeat.** The `Watchdog` rule always fires and Alertmanager pings
  Healthchecks.io with it every minute or two. If the pings stop (host down, power, network,
  Docker, Prometheus or Alertmanager dead), Healthchecks notifies you. That is the failure
  this host cannot report itself.

What leaves the host: the alert name, labels, summary and runbook path, and links that name
compose services (`http://prometheus:9090/...`), never a host or tailnet name. The two URLs
are secrets (anyone with the ntfy topic can read and fake the alerts; anyone with the ping
URL can fake the heartbeat). They live in one file each in `data/ops/alerting/`, never in the
repo or in `deploy/.env`: the deploy user writes them, and only Alertmanager (its own group,
10005) can read them (`deploy/init-data.sh`). Alertmanager and recs-api are the only
containers allowed out of the host (`firewall.md`), each on its own bridge, HTTPS and DNS
only; recs-api shares no network with Alertmanager, so it cannot silence alerts.

Commands below are for the production host: run them from the repo (`cd
/srv/intermission/repo`), with `sudo -u deploy -H` in front of anything that talks to Docker
(your admin account is not in the docker group).

### Set it up (once)

**The quick way:** after `deploy/release.sh` (which checks out the commit it deploys, so the
checkout already has these files), run
`sudo RECS_DATA_DIR=/srv/intermission/data deploy/host-setup.sh` from the checkout
(`cd /srv/intermission/repo`; the data directory is the one deploy/.env uses). It does steps 3 to 6 below, the firewall install (`firewall.md`)
and the first checks of step 7, and asks for what only you have: the Healthchecks.io ping URL
(read hidden), the house's public IP, and a yes before each change. It offers a new ntfy topic
for step 1. Do step 2 first or while it waits. Re-running it is safe: a finished host is left
as it is, and the same command with `--check` reports what is done and changes nothing.
The steps below are what it does, for reference and for fixing a step by hand.

1. **ntfy.** Install the ntfy app on your phone (no account). Make a topic name nobody can
   guess, and subscribe to it in the app (server `ntfy.sh`):
   ```bash
   echo "intermission-$(openssl rand -hex 16)"
   ```
2. **Healthchecks.io.** Sign up (free plan), then add a check: name `intermission watchdog`,
   **Period 5 minutes, Grace 5 minutes**. Copy its ping URL (`https://hc-ping.com/<uuid>`).
   Under Integrations, keep email, and add ntfy with the same topic so a dead host also reaches
   your phone (Healthchecks then knows the topic too).
3. **The firewall**: it must let Alertmanager's bridge out. Add
   `RECS_ALERT_BRIDGE=br-intm-alerts` to `deploy/.env`, and install the deployed commit's
   script (`firewall.md`, "Updating it"; the installed copy is root's, and a deploy does not
   change it). Until both are done, alerts are dropped at the host.
4. **The data directory**, once a commit that has this section is deployed (it adds
   `data/ops/alerting`):
   ```bash
   cd /srv/intermission/repo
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
   Both files: `-rw-r----- deploy 10005`. Alertmanager reads them on every send, so a change
   needs no restart.
6. **Start (or update) the profile**:
   ```bash
   cd /srv/intermission/repo
   sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring up -d
   sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring ps
   ```
   Prometheus, Alertmanager, node-exporter and firewall-exporter should be `running`, and `ip -br link show
   br-intm-alerts` should list the bridge. A Grafana started before it moved to the
   `dashboards` profile keeps running; remove it if you don't use it:
   ```bash
   sudo -u deploy -H docker compose -f deploy/compose.yaml --profile dashboards rm -sf grafana
   ```
   Prometheus and Alertmanager read their config and rules only when they start, and a
   checkout replaces those files, so a running one keeps the old ones. `release.sh` brings a
   running monitoring profile up to the deployed commit by itself (`deploy.md`, step 10) and
   says so, or exits non-zero. By hand (after a release that reported a failure there, or one
   from before step 10 existed), run the `up -d` above again, then recreate Prometheus and
   Alertmanager and check that they have the commit's files. Like step 10, ask the recreated
   containers at their own addresses on their compose networks (Prometheus on
   `intermission_monitoring`, Alertmanager on `intermission_alerts`), not through the loopback
   ports, so the answers come from those containers:
   ```bash
   dc() { sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring "$@"; }
   dc up -d --force-recreate --no-deps prometheus alertmanager
   prom="$(sudo -u deploy -H docker inspect -f '{{(index .NetworkSettings.Networks "intermission_monitoring").IPAddress}}' "$(dc ps -q prometheus)")"
   am="$(sudo -u deploy -H docker inspect -f '{{(index .NetworkSettings.Networks "intermission_alerts").IPAddress}}' "$(dc ps -q alertmanager)")"
   curl -s --noproxy '*' -o /dev/null -w '%{http_code}\n' "http://$am:9093/-/ready"
   curl -s --noproxy '*' "http://$prom:9090/api/v1/targets" | grep -o '"scrapePool":"[a-z-]*"\|"health":"[a-z]*"' | paste - -
   curl -s --noproxy '*' "http://$prom:9090/api/v1/rules" | grep -o '"name":"Firewall[A-Za-z]*"' | sort -u
   ```
   If `docker inspect` says there is no such network entry, or `ps -q` prints two ids, the
   container is not where it should be: see the recovery below. The first line should print
   `200` (Alertmanager is ready), every job should show
   `"health":"up"`, `host-firewall` among them, and the last line should list the five
   `Firewall*` alerts. A running Grafana keeps its old `grafana-datasource.yml` the same way:
   recreate it too (`--profile dashboards up -d --force-recreate grafana`) after a commit that
   changes it.

   If `release.sh` (step 10) reports "more than one prometheus container" (or alertmanager), a
   leftover container of that service is still there, for example from an interrupted recreate.
   Remove that service's containers and start one again (its data is in a named volume, which
   `rm` keeps), then run the recreate and the check again:
   ```bash
   dc rm -sf prometheus   # or alertmanager, as the message says
   dc up -d
   ```
   Both checks reach the containers through the host's routes to Docker's bridge
   networks: keep Tailscale's `--accept-routes` off on the host (the default on Linux), since
   accepted subnet routes could cover the same address ranges.
7. **Check it** (the acceptance test):
   - Within 5 minutes Healthchecks shows the check as **up**.
   - Send a test alert. Your phone shows "Intermission firing: RunbookTest" within a minute,
     then "Intermission resolved: RunbookTest" 5 to 10 minutes later:
     ```bash
     sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring exec alertmanager amtool \
       --alertmanager.url=http://127.0.0.1:9093 alert add RunbookTest severity=warn \
       '--annotation=summary="Test alert from the monitoring runbook"'
     ```
   - recs-api's network cannot reach Alertmanager (expect a timeout or "bad address", not a
     response):
     ```bash
     sudo -u deploy -H docker run --rm --network intermission_egress \
       busybox:1.37 wget -T 5 -qO- http://alertmanager:9093/-/healthy
     ```
   - Stop Alertmanager for 15 minutes: Healthchecks reports the check down (email and
     push) about 10 minutes after the last ping. Then start it again:
     ```bash
     sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring stop alertmanager
     sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring start alertmanager
     ```

### Day to day

- **Silence** a known problem (maintenance, a retrain you are already running):
  ```bash
  sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring exec alertmanager amtool \
    --alertmanager.url=http://127.0.0.1:9093 silence add alertname=RetrainRecommended \
    --duration=24h --comment="retrain queued"
  ```
  `... amtool --alertmanager.url=http://127.0.0.1:9093 silence query` lists them;
  `silence expire <id>` ends one early. The Alertmanager UI (127.0.0.1:9093, through the SSH
  tunnel) does the same.
- **Rotate** a URL (shared by mistake, a new phone): make a new ntfy topic or a new
  Healthchecks check, then redo step 5. No restart.
- **Healthchecks says down but the site works**: the host is up but alerting is not. Check:
  ```bash
  sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring ps
  sudo -u deploy -H docker compose -f deploy/compose.yaml --profile monitoring logs --tail 50 alertmanager
  sudo intermission-firewall status | grep -A2 container_egress
  ```
  `Notify ... failed` lines name the receiver (the URL itself is logged as `<redacted>`); a
  missing file shows as `read url_file`. Drops in `container_egress` mean the alerts bridge is
  not let out (step 3).

## Rotate the Grafana admin password

`GRAFANA_ADMIN_PASSWORD` only seeds the admin account on Grafana's **first** start (an empty
`grafana-data` volume). Changing it in `deploy/.env` later does nothing by itself. To rotate:

```bash
read -rs -p "new Grafana admin password: " pw; echo
printf '%s' "$pw" | sudo -u deploy -H docker compose -f deploy/compose.yaml --profile dashboards exec -T grafana \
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
| `api:8081/metrics` (internal network) | requests by route and status, latency histogram per route, Go runtime and process memory | `SiteDown`, `High5xxRate`, `RecommendP99High` |
| `node-exporter:9100` (internal `metrics` network) | the data filesystem (only `data/` is mounted); `data/ops/textfile/*.prom` from the nightly jobs, the drill and `release.sh` (any `intermission_firewall_*` series there is dropped) | `DiskAbove85Percent`, `JobFailed`, `NightlyJobStale`, `RestoreDrillStale`, `RetrainRequired`, `RetrainRecommended`, `ImageVerifyRefused` |
| `firewall-exporter:9100`, job `host-firewall` (internal `metrics` network) | the host firewall's status, `/run/intermission-firewall-metrics/*.prom`, written by root's `intermission-firewall` (nothing else is mounted) | `FirewallNotLoaded`, `FirewallApplyFailed`, `FirewallRepaired`, `FirewallStatusStale`, `FirewallStatusMissing` (`firewall.md`, "Watching it") |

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
