# Host firewall

`deploy/firewall.sh` keeps the production host's containers, and the host itself, from opening
connections into the network the host is plugged into, and into the tailnet. It is the fallback
for a host whose router we cannot configure: the router cannot put the host on its own network
segment, so the host limits itself. Security audit item SA5-5.

## What it does

| From → to | Allowed | Dropped |
|---|---|---|
| container → internet | TCP 443 (recs-api's TMDB fetches) | everything else |
| container → LAN, tailnet | DNS (port 53) to the host's own resolvers | everything else |
| container → the host itself | replies only | every new connection (sshd, tailscaled, ...) |
| host → LAN, tailnet | DNS to its resolvers, DHCP, NTP, IPv6 neighbour discovery, Tailscale's direct path (root, UDP 41641) | everything else |
| host → internet, host → containers | everything | nothing |
| anything → host (SSH, Funnel) | everything (inbound is not touched, so it cannot lock you out) | nothing |

"LAN" is every private and link-local range (RFC 1918, `169.254/16`, `100.64/10` which includes
the tailnet, `fc00::/7`, `fe80::/10`), plus every subnet in the host's routing table that is not
Docker's or Tailscale's (this catches a LAN that uses public IPv6 addresses), plus anything in
`RECS_FW_EXTRA_BLOCK`.

Every drop is counted and logged to the kernel log (at most 6 lines a minute per kind; addresses
and ports only). The rules sit in their own nftables table, `inet intermission_fw`, so Docker
restarts do not remove them and Docker's own rules cannot override them.

**What it does not do.** Anyone who gets root on the host can delete the table. A container
escape that gets root therefore gets past it. That takes a second, separate bug: the containers
run as non-root users, with no capabilities and read-only filesystems. Only isolating the host at
the router (a VLAN or the guest network) survives a root compromise. Ask whoever runs the
network if that ever becomes possible. The firewall also does nothing about other devices on the
LAN, or about the host reaching recs-api directly (`deploy.md`, "Accepted risk").

## Install (once, on the host)

1. Install nftables. **Do not enable the stock `nftables.service`:** its `/etc/nftables.conf`
   begins with `flush ruleset`, which would also wipe Docker's rules. Debian leaves it disabled.
   ```bash
   sudo apt install nftables
   systemctl is-enabled nftables   # want: disabled
   ```
2. Look at what it would apply. Check that the LAN sets contain your LAN's subnet and that the
   resolvers are the ones in `/etc/resolv.conf`:
   ```bash
   deploy/firewall.sh print | less
   ```
3. Optional settings, in `/etc/default/intermission-firewall` (root-owned; read by the unit):
   ```bash
   # The house's public IPv4, so a container cannot reach the router's admin page or another
   # device's port forward by hairpin NAT. Update it if the ISP changes the address.
   RECS_FW_EXTRA_BLOCK="203.0.113.7"
   # Only if tailscaled was started with --port:
   # RECS_FW_TAILSCALE_PORT=41641
   ```
4. Install a root-owned copy of the script and the units, and turn it on:
   ```bash
   sudo install -o root -g root -m 0755 deploy/firewall.sh /usr/local/sbin/intermission-firewall
   sudo install -m 0644 deploy/systemd/intermission-firewall.{service,timer} /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo systemctl enable --now intermission-firewall.service intermission-firewall.timer
   sudo intermission-firewall status | head -30
   ```
   The unit runs at every boot before Docker starts, and the timer re-applies the rules every 15
   minutes, so a new IPv6 prefix from the ISP is blocked without a reboot.

## Check it on the host

Run these from inside the api container's network namespace, with the host's own tools
(`nsenter -n` enters only the network namespace):

```bash
api_pid="$(docker inspect -f '{{.State.Pid}}' intermission-api-1)"
in_api() { sudo nsenter -t "$api_pid" -n "$@"; }

in_api curl -sS -m5 -o /dev/null -w '%{http_code}\n' https://api.themoviedb.org/3/configuration
#   want: 401 (or 200). TMDB is reachable.
in_api curl -sS -m5 http://<router LAN IP>/            # want: timeout
in_api nc -zvw5 <another LAN device IP> 22             # want: timeout
in_api nc -zvw5 <the host's own LAN IP> 22             # want: timeout
in_api curl -sS -m5 http://example.com/                # want: timeout (only 443 leaves)
```

From the host itself:

```bash
nc -zvw5 <router LAN IP> 80              # want: "Operation not permitted"
curl -sSI -m5 https://example.com | head -1   # want: HTTP/2 200
tailscale status                          # want: connected
sudo journalctl -k --since -10min | grep intermission-fw   # the drops just caused
```

Then check that the site still works from outside (mobile data): load it and log in. Check that
SSH over Tailscale from the desktop still works.

## Watching it

```bash
sudo intermission-firewall status | grep -A2 'chain .*_to_'      # drop counters
sudo journalctl -k | grep intermission-fw                        # what was dropped
```

The counters reset when the ruleset changes. Drops in `container_to_lan`, `container_to_host` or
`container_to_internet` mean a container tried something the stack never does: treat that as a
possible compromise (`take-offline.md`). Drops in `host_to_lan` usually mean a new service on the
host wants the LAN; find out what before allowing it. These drops do not raise an alert yet.

## Updating it

The unit runs the installed copy, not the checkout. After a change to `deploy/firewall.sh` lands on
`main` and is pulled:

```bash
sudo install -o root -g root -m 0755 deploy/firewall.sh /usr/local/sbin/intermission-firewall
sudo systemctl start intermission-firewall.service
```

## Turning it off

```bash
sudo systemctl disable --now intermission-firewall.timer intermission-firewall.service
sudo intermission-firewall remove
```

## Tests

`deploy/tests/test_firewall.sh` builds a fake host, container, LAN, tailnet peer and internet
from network namespaces, checks that every path works without the rules, applies the real
script, and checks each allowed and dropped path above over IPv4 and IPv6. It never touches the
machine's own firewall. The `deploy` job of `release.yml` runs it.
