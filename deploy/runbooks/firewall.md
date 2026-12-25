# Host firewall

`deploy/firewall.sh` keeps the production host's containers, and the host itself, from opening
connections into the network the host is plugged into, and into the tailnet. It is the fallback
for a host whose router we cannot configure: the router cannot put the host on its own network
segment, so the host limits itself. Security audit item SA5-5.

## What it does

| From → to | Allowed | Dropped |
|---|---|---|
| recs-api (the `egress` bridge) → internet | TCP 443 (TMDB) and DNS (port 53), public addresses only | everything else |
| Alertmanager (the `alerts` bridge) → internet | TCP 443 (ntfy.sh, Healthchecks.io) and DNS (port 53), public addresses only | everything else |
| cosign (the `br-intm-verify` bridge, which `deploy/fetch-images.sh` creates and runs cosign on) → internet | TCP 443 (ghcr.io, Sigstore) and DNS (port 53), public addresses only | everything else |
| any other container (Caddy, Grafana, Prometheus, ...) → outside Docker | nothing | everything |
| any container → LAN, tailnet | nothing, DNS included | everything |
| any container → the host itself | replies only | every new connection (sshd, tailscaled, ...) |
| LAN, tailnet → a container | nothing (the only published ports are on 127.0.0.1) | every new connection |
| host → LAN, tailnet | DNS to its resolvers; as root only: DHCP from the client ports, NAT-PMP/PCP (UDP 5351) to the default gateway, Tailscale's UDP port 41641; NTP as root or the time daemon; IGMP; IPv6 neighbour discovery and MLD | everything else, multicast and broadcast included |
| host → internet, host → containers | everything | nothing |
| anything → the host (SSH, Funnel) | everything (inbound is not touched, so it cannot lock you out) | nothing |

"LAN" is every private and special-purpose range (RFC 1918, `100.64/10` which includes the
tailnet, `169.254/16`, `fc00::/7`, `fe80::/10`, and the NAT64, 6to4 and IPv4-mapped forms of
those), plus every subnet in any of the host's routing tables that is not Docker's (this catches
a LAN with public IPv6 addresses, and Tailscale subnet routes), plus `RECS_FW_EXTRA_BLOCK`.

recs-api and Alertmanager resolve names through public resolvers (Quad9; `dns:` in
`deploy/compose.yaml`), so no container ever needs the LAN's DNS server or Tailscale MagicDNS.
cosign gets the same resolvers with `--dns` in `deploy/fetch-images.sh`.

Every drop is counted. All of them except multicast are logged to the kernel log (at most 6 lines
a minute per kind; addresses and ports only). The rules sit in their own nftables table,
`inet intermission_fw`, so Docker restarts do not remove them and Docker's own rules cannot
override them. With the Docker drop-in installed (step 5), Docker does not start unless the table
is loaded.

### Side effects on the host

- `raspberrypi.local` and other mDNS names stop working from the LAN (the host's mDNS answers are
  multicast). Reach the host by its Tailscale name.
- Tailscale's UPnP port mapping is blocked (NAT-PMP and PCP are not). Remote peers that cannot
  reach the host directly use a Tailscale relay; Funnel is not affected.
- The host cannot start connections to tailnet peers. Nothing needs to: the desktop pushes
  artifacts and pulls exports (`docs/plans/2026-11-12-pi-migration.md` §4).

### What it does not do

- **Root wins.** Anyone with root on the host can delete the table. So can anyone in the `docker`
  group, which is root-equivalent: `docker run --network host --cap-add NET_ADMIN ...` gets
  around it, and a `--network host` container is "host" traffic anyway. That includes the deploy
  user. A compromised container needs a second, separate bug to escape (the containers run as
  non-root users with no capabilities and read-only filesystems). Only isolating the host at the
  router (a VLAN or the guest network) survives a root compromise.
- **Interface names are the contract.** Containers are recognised by their bridge (`docker0`,
  `br-*`). A network on another driver (macvlan, ipvlan), a bridge renamed to something else, or
  `network_mode: host` is not filtered. `deploy/tests/check_compose.py` refuses host networking.
- **Hairpin NAT.** Without `RECS_FW_EXTRA_BLOCK`, recs-api can reach the house's public IP on 443,
  which the router may turn into its own admin page or another device's port forward.
  `apply` warns while it is empty.
- **Up to 15 minutes late.** A new LAN prefix or resolver is picked up by the next timer run.
- It does nothing about other devices on the LAN, or about the host reaching recs-api directly
  (`deploy.md`, "Accepted risk").

## Install (once, on the host)

**The quick way:** after deploying a commit that has the firewall (`deploy/release.sh`), run
`sudo RECS_DATA_DIR=/srv/intermission/data deploy/host-setup.sh` from the checkout (the data
directory deploy/.env uses; root takes it only from the command line). It does steps 1 to 5 below, and the alert delivery
setup (`monitoring.md`), in the right order, asks before each change, and is safe to re-run.
It installs the files of the deployed commit (it checks out the deployed commit in a checkout that is behind it, and
stops on one that is ahead). The same command with `--check` reports what is done and changes
nothing. The steps below
are what it does, for reference and for fixing a step by hand.

1. Install nftables, and check the Docker Compose version (2.24 or later recreates a network whose
   options changed; older ones need `docker compose -f deploy/compose.yaml down` once in step 4).
   **Do not enable the stock `nftables.service`:** its `/etc/nftables.conf` begins with
   `flush ruleset`, which would also wipe Docker's rules. Debian leaves it disabled.
   ```bash
   sudo apt install nftables
   systemctl is-enabled nftables   # want: disabled
   docker compose version
   ```
2. Look at what it would apply:
   ```bash
   deploy/firewall.sh print | less
   ```
   - `lan4`/`lan6` contain your LAN's subnets.
   - `dns4`/`dns6` contain a real resolver (the router or your ISP's), not only Tailscale's
     `100.100.100.100`. With MagicDNS, `/etc/resolv.conf` lists only that address and the script
     reads the real one from `/etc/resolv.pre-tailscale-backup.conf`. If it warns that it found
     only Tailscale's, set `RECS_FW_DNS` (step 3), or the host loses DNS.
   - `gw4` contains the router.
3. Settings, in `/etc/default/intermission-firewall` (root-owned; read by the unit):
   ```bash
   sudo install -o root -g root -m 0644 /dev/null /etc/default/intermission-firewall
   sudoedit /etc/default/intermission-firewall
   ```
   ```bash
   # The house's public IPv4 (and, if the ISP delegates one, its IPv6 prefix such as a /56), so
   # recs-api cannot reach the router's admin page or another device's port forward by hairpin
   # NAT. Update it if the ISP changes the address.
   RECS_FW_EXTRA_BLOCK="203.0.113.7"
   # Only if step 2 warned about Tailscale's resolvers: the real ones.
   # RECS_FW_DNS="192.168.1.1"
   # Only if tailscaled was started with --port:
   # RECS_FW_TAILSCALE_PORT=41641
   ```
4. Name the two bridges that may leave the host, recs-api's and Alertmanager's (the third,
   cosign's `br-intm-verify`, is fixed and needs no setting). Add to
   `deploy/.env`:
   ```bash
   RECS_EGRESS_BRIDGE=br-intm-egress
   RECS_ALERT_BRIDGE=br-intm-alerts
   ```
   (`RECS_FW_EGRESS_BRIDGE` and `RECS_FW_ALERT_BRIDGE` in the firewall's settings default to
   these names.)
   and deploy a commit that has the firewall change: it reaches `main` with a `dev` → `main`
   promotion. Run `deploy/release.sh` (it checks the commit out, so compose uses its files)
   as the deploy user, not with `sudo` (`deploy.md`). Compose recreates the
   `egress` network under the new name. Check: `ip -br link show br-intm-egress`.
   A rollback to a commit from before the firewall (whose compose file does not name the bridge)
   puts recs-api back on a `br-<id>` bridge, which has no way out: posters and movie details stop
   until you roll forward again. `apply` warns while `br-intm-egress` is missing, and while
   `br-intm-alerts` is (it exists only while the `monitoring` profile runs).
5. Install a root-owned copy of the script, the units and the Docker drop-in, and turn it on:
   ```bash
   sudo install -o root -g root -m 0755 deploy/firewall.sh /usr/local/sbin/intermission-firewall
   sudo install -m 0644 deploy/systemd/intermission-firewall.{service,timer} /etc/systemd/system/
   sudo install -D -m 0644 deploy/systemd/docker.service.d/intermission-firewall.conf \
     /etc/systemd/system/docker.service.d/intermission-firewall.conf
   sudo systemctl daemon-reload
   sudo systemctl enable --now intermission-firewall.service intermission-firewall.timer
   sudo intermission-firewall check && echo loaded
   ```
   The unit runs at every boot before Docker, and the timer re-applies every 15 minutes (a new
   IPv6 prefix, a new resolver, or a table someone changed by hand is put right; an unchanged
   ruleset is left alone and keeps its counters). The drop-in makes Docker refuse to start
   without the table. **That fails closed:** if `apply` breaks at boot, the site stays down
   until it is fixed (`journalctl -u intermission-firewall`, then `sudo systemctl start docker`).

## Check it on the host

From inside the api container's network namespace, with the host's own tools (`nsenter -n`
enters only the network namespace, so look the address up on the host first):

```bash
api_pid="$(docker inspect -f '{{.State.Pid}}' intermission-api-1)"
in_api() { sudo nsenter -t "$api_pid" -n "$@"; }
tmdb="$(getent ahostsv4 api.themoviedb.org | awk 'NR==1 { print $1 }')"

in_api curl -sS -m5 -o /dev/null -w '%{http_code}\n' \
  --resolve "api.themoviedb.org:443:$tmdb" https://api.themoviedb.org/3/configuration
#   want: 401 (or 200). TMDB is reachable.
in_api curl -sS -m5 http://<router LAN IP>/                   # want: timeout
in_api curl -sS -m5 telnet://<another LAN device IP>:22       # want: timeout
in_api curl -sS -m5 telnet://<the host's own LAN IP>:22       # want: timeout
in_api curl -sS -m5 -o /dev/null "http://$tmdb/"              # want: timeout (only 443 leaves)
```

From the Caddy container, nothing leaves at all:

```bash
caddy_pid="$(docker inspect -f '{{.State.Pid}}' intermission-caddy-1)"
sudo nsenter -t "$caddy_pid" -n curl -sS -m5 -o /dev/null --resolve "api.themoviedb.org:443:$tmdb" \
  https://api.themoviedb.org/                                 # want: timeout
```

From the host itself:

```bash
getent hosts example.com                  # want: an address (the host's DNS still works)
curl -sS -m5 http://<router LAN IP>/      # want: "Operation not permitted"
curl -sSI -m5 https://example.com | head -1   # want: HTTP/2 200
tailscale status                          # want: connected
sudo journalctl -k --since -10min | grep intermission-fw   # the drops just caused
```

Then check that the site still works from outside (mobile data): load it, log in, and open a
movie page (posters come from TMDB through recs-api). Check that SSH over Tailscale from the
desktop still works.

## Watching it

```bash
sudo intermission-firewall status | grep -B1 'counter packets'   # drop counters
sudo journalctl -k | grep intermission-fw                         # what was dropped
```

- `container_to_lan`, `container_egress`, `container_to_host`: a container tried something the
  stack never does. Treat it as a possible compromise (`take-offline.md`). One harmless cause
  first: `container_egress` drops to public addresses on port 443, from the alerts bridge's
  subnet (`docker network inspect intermission_alerts`), while the bridge is not named
  `br-intm-alerts` (`RECS_ALERT_BRIDGE` missing from `deploy/.env`, or the network not yet
  recreated): that is Alertmanager failing to deliver alerts (`monitoring.md`). Likewise,
  drops from `172.17.0.0/16` (Docker's default bridge) to port 53 or 443 during a release are a
  `fetch-images.sh` from before cosign had its own network, or a build started some other way
  than `build.sh` (which refuses to run while this firewall is loaded, `deploy.md`).
- `lan_to_container`: something on the LAN or tailnet tried to reach a container directly.
- `host_to_lan`: usually a new service on the host that wants the LAN; find out what before
  allowing it.
- `host_multicast` (not logged): mDNS, SSDP and the like; expected to grow.

These drops do not raise an alert yet. Whether the firewall is on does: every `apply` (the
timer's, every 15 minutes) and every `remove` write a status file,
`/run/intermission-firewall-metrics/intermission_firewall.prom`. Only root can write that
directory. A container of its own, `firewall-exporter`, serves nothing else (mounted read-only),
and Prometheus scrapes it as job `host-firewall`; the alerts read that job only, and the `node`
job drops any `intermission_firewall_*` series, so a status file dropped anywhere else (the
deploy user's `data/ops/textfile`, say) has no effect on them. `check_compose.py` keeps it so: no
other service may answer to the exporter's name, no scrape job may set `honor_labels`, and
Prometheus takes no pushed series. With the `monitoring` profile running:

| Alert | Severity | Means | Do |
| --- | --- | --- | --- |
| `FirewallNotLoaded` | page | the table is gone: containers, recs-api included, can reach the LAN and the tailnet | `sudo systemctl start intermission-firewall.service`, then `sudo intermission-firewall check`; if apply fails, `journalctl -u intermission-firewall` |
| `FirewallApplyFailed` | warn | the last apply was refused (usually a bad setting in `/etc/default/intermission-firewall`); the rules loaded before stay | `journalctl -u intermission-firewall`, fix the setting, start the service again |
| `FirewallRepaired` | page (for an hour; a reboot clears it early) | an apply found the table deleted, flushed or edited since it loaded it, and put it back. Nothing in the stack does that | find out who or what did, before anything else: `journalctl -u intermission-firewall` shows when, and `sudo journalctl --since -2h` around it. Root and the docker group can do it; so can `systemctl restart nftables` (it flushes the whole ruleset). Harmless causes, each paging once: an nftables upgrade (`/var/log/apt/history.log`) that changes how `nft list` prints the table, and a time daemon's user removed (`nft list` then shows its uid instead of its name). If it is unexplained, treat it as a possible compromise (`take-offline.md`) |
| `FirewallStatusStale` | page | no apply or remove for 45 minutes, for 10 more (the Pi has no clock battery, so a boot can stamp a stale time; the timer runs again when the clock jumps to the right time): the timer is stopped. If it is running, was the clock wrong? `timedatectl`, `journalctl -b -u systemd-timesyncd` | `sudo systemctl start intermission-firewall.service intermission-firewall.timer` |
| `FirewallStatusMissing` | page | no status at all for 15 minutes: the installed script predates the status file, or `firewall-exporter` is down or cannot read the directory | install the current script ("Updating it"); `docker compose ps firewall-exporter`; `ls -ld /run/intermission-firewall-metrics` must show `root root` and `drwxr-xr-x` |

`FirewallNotLoaded` is expected while the firewall is lifted for a local build (`deploy.md`,
"Local builds under the host firewall") and clears once it is applied again. A table deleted some
other way than `remove` (a bare `nft delete table`, say) with the timer still running comes back
at the next apply, within 15 minutes, and `FirewallRepaired` pages; with the timer stopped too,
`FirewallStatusStale` reports it within the hour. The status is read only when apply or remove
runs, so a table that is gone between two runs goes unseen until the next one, and one that root
puts back exactly as it was before the next run goes unseen altogether: these alerts catch
accidents and a table left off, not a careful root. `apply` and `remove` take a lock
(`/run/intermission-firewall.nft.lock`), so one run by hand waits for the timer's (up to 2
minutes; one that gives up counts as a failed apply, `FirewallApplyFailed`).

The exporter's bind mount holds on to the directory it saw when it started: if the directory is
ever deleted and made again, restart `firewall-exporter` (otherwise `FirewallStatusStale` pages).
On a dev stack (`compose.dev.yaml`) it reads an empty directory under `data/dev`, so
`FirewallStatusMissing` fires there: the desktop has no host firewall.

## Updating it

The unit runs the installed copy, not the checkout, and a deploy does not change it. A copy
older than the status file writes none, so after deploying the commit that added it,
`FirewallStatusMissing` pages within 15 minutes until the copy is updated (once Prometheus runs
the new rules: `monitoring.md`, step 6). The easy
way: re-run `sudo RECS_DATA_DIR=/srv/intermission/data deploy/host-setup.sh`, which shows the
diff against the deployed commit's files and asks before replacing each one. By hand, install
the deployed commit's copy (`HEAD`: `release.sh` checks it out), never the working tree, and
look at the change first (git as the checkout's owner, the deploy user):

```bash
sudo -u deploy -H git -C /srv/intermission/repo show HEAD:deploy/firewall.sh > /tmp/intermission-firewall.new
diff -u /usr/local/sbin/intermission-firewall /tmp/intermission-firewall.new
sudo install -o root -g root -m 0755 /tmp/intermission-firewall.new /usr/local/sbin/intermission-firewall
sudo systemctl start intermission-firewall.service
```

Those steps update the script only. A change to the units (`deploy/systemd/intermission-firewall.*`
or the Docker drop-in) needs `host-setup.sh`, which installs them and reloads systemd. The timer
has run on clock jumps since `OnClockChange` was added to it; check that the host has it with
`systemctl cat intermission-firewall.timer`.

## Turning it off

```bash
sudo rm /etc/systemd/system/docker.service.d/intermission-firewall.conf
sudo systemctl daemon-reload
sudo systemctl disable --now intermission-firewall.timer intermission-firewall.service
sudo intermission-firewall remove
```

The firewall alerts then fire (`FirewallNotLoaded`, later `FirewallStatusStale`) for as long as
it stays off: silence them in Alertmanager if that is meant.

## Tests

`deploy/tests/test_firewall.sh` builds a fake host, four containers (one on each of the egress,
alerts and verify bridges, one on `docker0`), a LAN, a tailnet peer and an internet from network namespaces. It checks that every path
works without the rules, applies the real script, and checks each allowed and dropped path above
over IPv4 and IPv6. It also checks re-applying, repair after tampering, bad settings, a failing route lookup (apply
must refuse, not load a ruleset without the routed LAN) and removal, and the status file each of
them leaves (a repair recorded only for a real repair; never written through a symlink).
`check_compose.py` checks that the status has its own exporter and scrape job. The alerts on that file are unit-tested in
`deploy/tests/alerts.test.yml`.
It never touches the machine's own firewall. The `deploy-config` job of `release.yml` runs it as
root in Debian bookworm, the production host's nftables version.
`deploy/tests/check_compose.py` checks that only recs-api joins `egress` and that it uses public
resolvers.
