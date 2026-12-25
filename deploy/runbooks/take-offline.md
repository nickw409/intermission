# Take the site offline

Fastest and complete: stop Funnel. The machine stops accepting public traffic at once;
the containers keep running for debugging over the tailnet or locally.

```bash
sudo tailscale funnel reset         # owner only
tailscale funnel status             # must show no Funnel entries
```

Then confirm from a phone off the home network that the public URL no longer answers.

`reset` clears all Serve and Funnel config on this machine, not just the site entry. That is
fine here (the site is the only entry; drilled on 2026-11-10), but if you ever add tailnet-only
`tailscale serve` entries, they go too and must be re-added after.

If Tailscale itself is the problem, stop the edge container instead (nothing listens on
127.0.0.1:8080 afterwards, so Funnel returns errors):

```bash
# First pause the automatic deploys: the next one would start caddy again.
echo "taken offline" | sudo -u deploy tee -a deploy/auto-release.paused
systemctl is-active intermission-auto-release.service      # wait until it is not "activating"
docker compose -f deploy/compose.yaml stop caddy
```

To bring the site back: fix the problem, `deploy/release.sh <sha>` (smoke test passes), then
`sudo tailscale funnel --bg 8080` (owner). If you paused the automatic deploys, delete
`deploy/auto-release.paused` last (`deploy.md`, "Paused").
