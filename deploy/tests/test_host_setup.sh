#!/usr/bin/env bash
# Tests for deploy/host-setup.sh, run as root in a throwaway Debian container (it installs root
# files, chowns and switches users). systemctl, apt-get, docker, ip and curl are stubs that log
# their calls; deploy/firewall.sh in the fixture checkout is a stub too, so nothing touches a real
# firewall or Docker. The fixture is a real git clone of a local "origin", owned by an admin user.
#   - a fresh host, in one run with answers on stdin: the checkout is pulled to origin/main (and the
#     pulled script re-run), deploy/.env gets the two bridge names (keeping its owner and mode),
#     recs-api's network is recreated before the firewall starts, data/ops/alerting is created,
#     the ntfy topic offered is used and both URLs land in 0640 files the deploy user owns and group
#     10005 reads, the Healthchecks URL is never printed, the monitoring profile is started, the
#     firewall settings file gets the public IP, the firewall script and units are installed from
#     the commit (not the working tree), applied and checked, and only then the Docker drop-in
#   - a second run asks nothing and changes nothing; --check then reports everything done
#   - --check on a fresh host changes nothing and exits non-zero, naming what is missing
#   - nftables.service enabled: refused before any firewall change
#   - only Tailscale's resolvers found: asks for the real ones and writes RECS_FW_DNS
#   - a firewall that does not load: the Docker drop-in is not installed, exit non-zero
#   - an installed firewall that differs from the commit: the diff is shown; "n" keeps it
#   - bad URLs (not https, another host, a short ntfy topic) are refused, nothing written
#   - a running version without recs-api's /metrics, or nothing deployed: stops before any change
#   - recs-api and Alertmanager on a shared network: the check fails
#   - a settings file that others can write: refused, not sourced as root
#
#   deploy/tests/test_host_setup.sh
# ok/bad always succeed, so `cond && ok || bad` is a safe if-then-else.
# shellcheck disable=SC2015,SC2016  # SC2016: the stubs expand their variables when they run
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The Debian bookworm image the firewall test already pins (the production host's release).
image="debian@sha256:b67460dbc208490b4a9bc304fbf64bdbba683ac535343686e2fe5639eeffd9e6"

if [[ "${1:-}" != --inside ]]; then
  exec docker run --rm -v "$here:/deploy:ro" "$image" bash -c '
    apt-get update -qq >/dev/null &&
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends git >/dev/null &&
    /deploy/tests/test_host_setup.sh --inside'
fi

fails=0
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }
g() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@"; }

useradd -m admin && useradd -m deploy
groupadd -g 10005 am && useradd -u 10005 -g 10005 -M -s /usr/sbin/nologin am

S=/stub            # stub state: call log, fake links, flags
B=/stub/bin        # stub commands, first on PATH
export STUB="$S" PATH="$B:$PATH"
REPO=/srv/repo DATA=/srv/data
HC_URL="https://hc-ping.com/0f9ad3a8-5c1e-4b7a-9d2f-3e6b1c0a7d45"

# ---- stubs ---------------------------------------------------------------------------------
mkdir -p "$B"
cat > "$B/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$STUB/log"
q=0; [[ "$1" == --quiet ]] && { q=1; shift; }
case "$1" in
  is-enabled)
    [[ "$2" == nftables.service && -n "${STUB_NFT_ENABLED:-}" ]] && { ((q)) || echo enabled; exit 0; }
    [[ -e "$STUB/enabled-$2" ]] && { ((q)) || echo enabled; exit 0; }
    ((q)) || echo disabled; exit 1 ;;
  is-active)
    shift; [[ "${1:-}" == --quiet ]] && shift
    [[ -e "$STUB/enabled-$1" ]] ;;
  enable) shift; for u in "$@"; do [[ "$u" == --now ]] || touch "$STUB/enabled-$u"; done ;;
  start)
    [[ "$2" == intermission-firewall.service ]] || exit 0
    # what the unit does: EnvironmentFile, then the root-owned copy
    ( set -a; [[ -f /etc/default/intermission-firewall ]] && . /etc/default/intermission-firewall
      set +a; /usr/local/sbin/intermission-firewall apply ) ;;
  daemon-reload) ;;
  *) exit 0 ;;
esac
EOF
cat > "$B/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$STUB/log"
printf '#!/bin/sh\nexit 0\n' > "$STUB/bin/nft"; chmod 755 "$STUB/bin/nft"
EOF
cat > "$B/ip" <<'EOF'
#!/usr/bin/env bash
# ip [-br] link show [dev] NAME: succeeds while the fake link exists
echo "ip $*" >> "$STUB/log"
[[ -e "$STUB/link-${!#}" ]]
EOF
cat > "$B/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$STUB/log"
EOF
cat > "$B/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$STUB/log"
envval() { sed -n "s/^$1=//p" /srv/repo/deploy/.env | tail -n 1; }
if [[ "$1" == inspect ]]; then
  case "${!#}" in
    cid-api) echo "intermission_backend intermission_egress intermission_frontend " ;;
    cid-am) if [[ -n "${STUB_SHARED:-}" ]]; then echo "intermission_alerts intermission_backend intermission_metrics "
            else echo "intermission_alerts intermission_metrics "; fi ;;
  esac
  exit 0
fi
[[ "$1" == compose ]] || exit 0
a=" $* "
case "$a" in
  *" up -d"*)
    b="$(envval RECS_EGRESS_BRIDGE)"
    [[ -n "$b" && -z "${STUB_OLD_COMPOSE:-}" ]] && touch "$STUB/link-$b"
    touch "$STUB/api_running"
    if [[ "$a" == *" --profile monitoring "* ]]; then
      touch "$STUB/mon_running"
      b="$(envval RECS_ALERT_BRIDGE)"; [[ -n "$b" ]] && touch "$STUB/link-$b"
    fi ;;
  *" down"*) b="$(envval RECS_EGRESS_BRIDGE)"; rm -f "$STUB/api_running"
             unset STUB_OLD_COMPOSE; [[ -n "$b" ]] && touch "$STUB/link-$b" ;;
  *" ps -q api "*) [[ -e "$STUB/api_running" ]] && echo cid-api ;;
  *" ps -q alertmanager "*) [[ -e "$STUB/mon_running" ]] && echo cid-am ;;
  *" ps "*"--services"*)
    [[ -e "$STUB/api_running" ]] && printf '%s\n' caddy api model
    [[ -e "$STUB/mon_running" ]] && printf '%s\n' prometheus alertmanager node-exporter ;;
  *" exec "*) ;;
esac
exit 0
EOF
chmod 755 "$B"/*

# The firewall stub, committed in the fixture as deploy/firewall.sh, so host-setup installs it
# as /usr/local/sbin/intermission-firewall. It records what it ran with, and whether the Docker
# drop-in existed at that moment.
fwstub='#!/usr/bin/env bash
# FWSTUB
echo "fw $1 extra=${RECS_FW_EXTRA_BLOCK:-} dns=${RECS_FW_DNS:-} dropin=$([[ -f /etc/systemd/system/docker.service.d/intermission-firewall.conf ]] && echo yes || echo no)" >> "$STUB/log"
case "$1" in
  print) [[ -n "${STUB_TS_DNS:-}" && -z "${RECS_FW_DNS:-}" ]] &&
           echo "firewall: WARNING: the only resolvers found are Tailscale'"'"'s (100.100.100.100). set RECS_FW_DNS" >&2
         echo "table inet intermission_fw {}" ;;
  apply) [[ -z "${STUB_FW_FAIL:-}" ]] && touch "$STUB/fw_loaded" ;;
  check) [[ -e "$STUB/fw_loaded" ]] ;;
esac'

# ---- fixture -------------------------------------------------------------------------------
g init -q --bare /srv/origin.git
g init -q /srv/seed
mkdir -p /srv/seed/deploy/systemd/docker.service.d /srv/seed/api/internal/httpx
cp /deploy/host-setup.sh /deploy/lib.sh /deploy/init-data.sh /srv/seed/deploy/
cp /deploy/systemd/intermission-firewall.service /deploy/systemd/intermission-firewall.timer \
  /srv/seed/deploy/systemd/
cp /deploy/systemd/docker.service.d/intermission-firewall.conf /srv/seed/deploy/systemd/docker.service.d/
printf '%s\n' "$fwstub" > /srv/seed/deploy/firewall.sh
chmod 755 /srv/seed/deploy/*.sh
echo "package httpx" > /srv/seed/api/internal/httpx/metrics.go
printf 'deploy/.env\ndeploy/history\ndeploy/ops.lock\n' > /srv/seed/.gitignore
g -C /srv/seed add -A && g -C /srv/seed commit -qm c1
OLD="$(git -C /srv/seed rev-parse --short=7 HEAD)"
g -C /srv/seed push -q /srv/origin.git HEAD:main
# root owns origin and the seed; the admin who owns the checkout only reads origin.
git config --system --add safe.directory /srv/origin.git

# fresh_host [TAG]: a host that runs TAG (default: the fixture's first commit) and has none of
# the firewall or alerting set up. The checkout is one commit behind origin/main.
fresh_host() {
  rm -rf "$REPO" "$DATA" "$S/log" "$S"/link-* "$S"/enabled-* "$S"/*_running "$S/fw_loaded" "$B/nft" \
    /etc/default/intermission-firewall /usr/local/sbin/intermission-firewall \
    /etc/systemd/system/intermission-firewall.* /etc/systemd/system/docker.service.d
  install -d -o admin -g admin "$REPO"
  runuser -u admin -- git clone -q /srv/origin.git "$REPO"
  rgit reset -q --hard "$OLD"
  install -o deploy -g deploy -m 0600 /dev/null "$REPO/deploy/.env"
  printf 'TAG=%s\nRECS_DATA_DIR=%s\nRECS_SITE_ORIGIN=https://example.test\n' "${1:-$OLD}" "$DATA" \
    > "$REPO/deploy/.env"
  install -d -m 0755 "$DATA"
  touch "$S/api_running" "$S/link-br-unnamed"
  : > "$S/log"
}
setup() { "$REPO/deploy/host-setup.sh" "$@"; }
rgit() { runuser -u admin -- git -C "$REPO" "$@"; }   # git in the checkout, as its owner
# snap: every file host-setup may write, with mode, owner, mtime and content hash (not the lock).
snap() {
  find "$REPO/deploy" "$DATA" /etc/default /etc/systemd/system /usr/local/sbin ! -name ops.lock \
    -printf '%p %m %u %T@\n' 2>/dev/null | sort
  find "$REPO/deploy" "$DATA" /etc/default /etc/systemd/system /usr/local/sbin -type f ! -name ops.lock \
    -exec sha256sum {} + 2>/dev/null | sort
}

# origin/main moves one commit ahead (what a host sees after a promotion).
g -C /srv/seed commit -q --allow-empty -m c2 && g -C /srv/seed push -q /srv/origin.git HEAD:main
NEW="$(git -C /srv/seed rev-parse HEAD)"

echo "== --check on a fresh host: changes nothing, exits non-zero, names what is missing"
fresh_host
before="$(snap)"
out="$(setup --check </dev/null 2>&1)" && bad "exit 0" || ok "exit non-zero"
after="$(snap)"
[[ "$before" == "$after" ]] && ok "nothing changed" || bad "changed: $(diff <(echo "$before") <(echo "$after"))"
[[ "$(rgit rev-parse --short=7 HEAD)" == "$OLD" ]] && ok "checkout not pulled" || bad "checkout moved"
for want in origin/main RECS_EGRESS_BRIDGE RECS_ALERT_BRIDGE ntfy_url healthchecks_url intermission-firewall; do
  grep -q "$want" <<<"$out" && ok "names $want" || bad "does not name $want: $out"
done
grep -Eq '^(systemctl (enable|start|daemon-reload)|apt-get|docker compose.* (up|down|exec))' "$S/log" \
  && bad "ran a changing command: $(grep -E 'enable|start|apt-get| up | down| exec ' "$S/log")" || ok "no changing command run"

echo "== a fresh host, one run"
fresh_host
# answers, in the order asked: pull? recreate recs-api's network? ntfy topic (Enter: the one
# offered), Healthchecks URL, install nftables? public IP, install the firewall? test alert?
out="$(printf 'y\ny\n\n%s\ny\n203.0.113.7\ny\ny\n' "$HC_URL" | setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
[[ "$(rgit rev-parse HEAD)" == "$NEW" ]] && ok "checkout pulled to origin/main" || bad "checkout at $(rgit rev-parse HEAD)"
[[ "$(stat -c %U "$REPO/.git/FETCH_HEAD")" == admin ]] && ok "git ran as the checkout's owner" || bad "FETCH_HEAD owned by $(stat -c %U "$REPO/.git/FETCH_HEAD")"
grep -q '^RECS_EGRESS_BRIDGE=br-intm-egress$' "$REPO/deploy/.env" && ok ".env RECS_EGRESS_BRIDGE" || bad ".env: $(cat "$REPO/deploy/.env")"
grep -q '^RECS_ALERT_BRIDGE=br-intm-alerts$' "$REPO/deploy/.env" && ok ".env RECS_ALERT_BRIDGE" || bad ".env: $(cat "$REPO/deploy/.env")"
got="$(stat -c '%U:%G %a' "$REPO/deploy/.env")"
[[ "$got" == "deploy:deploy 600" ]] && ok ".env keeps $got" || bad ".env is $got (want deploy:deploy 600)"
grep -q "^TAG=$OLD$" "$REPO/deploy/.env" && ok ".env TAG kept" || bad ".env TAG changed"
recreate="$(grep -n 'docker compose.* up -d' "$S/log" | head -n 1 | cut -d: -f1)"
fwstart="$(grep -n 'systemctl start intermission-firewall.service' "$S/log" | head -n 1 | cut -d: -f1)"
[[ -n "$recreate" && -n "$fwstart" && "$recreate" -lt "$fwstart" ]] && ok "network recreated before the firewall starts" \
  || bad "order: up -d at line ${recreate:-none}, firewall start at ${fwstart:-none}"
grep -q 'docker compose.* --profile monitoring up -d' "$S/log" && ok "monitoring profile started" || bad "monitoring not started"
got="$(stat -c '%U:%g %a' "$DATA/ops/alerting")"
[[ "$got" == "deploy:10005 2750" ]] && ok "ops/alerting $got" || bad "ops/alerting $got"
for f in ntfy_url healthchecks_url; do
  got="$(stat -c '%U:%g %a' "$DATA/ops/alerting/$f" 2>/dev/null)"
  [[ "$got" == "deploy:10005 640" ]] && ok "$f $got" || bad "$f ${got:-missing} (want deploy:10005 640)"
done
topic="$(cat "$DATA/ops/alerting/ntfy_url")"
[[ "$topic" =~ ^https://ntfy\.sh/intermission-[0-9a-f]{32}$ ]] && ok "ntfy_url is a fresh topic" || bad "ntfy_url '$topic'"
grep -qF "${topic#https://ntfy.sh/}" <<<"$out" && ok "the topic was shown (to subscribe to)" || bad "topic not shown"
[[ "$(cat "$DATA/ops/alerting/healthchecks_url")" == "$HC_URL" ]] && ok "healthchecks_url content" || bad "healthchecks_url content"
grep -qF "${HC_URL#https://hc-ping.com/}" <<<"$out$(cat "$S/log")" && bad "the Healthchecks URL was printed or passed as an argument" || ok "Healthchecks URL never printed"
got="$(stat -c '%U:%G %a' /etc/default/intermission-firewall)"
[[ "$got" == "root:root 644" ]] && ok "settings $got" || bad "settings $got"
grep -q '^RECS_FW_EXTRA_BLOCK="203.0.113.7"$' /etc/default/intermission-firewall && ok "settings has the public IP" || bad "settings: $(cat /etc/default/intermission-firewall)"
grep -q 'apt-get install -y nftables' "$S/log" && ok "nftables installed" || bad "no apt-get install"
got="$(stat -c '%U:%G %a' /usr/local/sbin/intermission-firewall)"
[[ "$got" == "root:root 755" ]] && ok "firewall copy $got" || bad "firewall copy $got"
cmp -s /usr/local/sbin/intermission-firewall <(rgit show HEAD:deploy/firewall.sh) && ok "firewall copy is the commit's" || bad "firewall copy differs from HEAD"
for u in intermission-firewall.service intermission-firewall.timer; do
  cmp -s "/etc/systemd/system/$u" "$REPO/deploy/systemd/$u" && ok "$u installed" || bad "$u not installed"
  [[ -e "$S/enabled-$u" ]] && ok "$u enabled" || bad "$u not enabled"
done
cmp -s /etc/systemd/system/docker.service.d/intermission-firewall.conf "$REPO/deploy/systemd/docker.service.d/intermission-firewall.conf" \
  && ok "Docker drop-in installed" || bad "Docker drop-in not installed"
grep -q '^fw apply extra=203.0.113.7 dns= dropin=no$' "$S/log" && ok "applied with the settings, before the drop-in" || bad "apply: $(grep '^fw apply' "$S/log")"
grep -q '^fw check .* dropin=no$' "$S/log" && ok "checked before the drop-in" || bad "check: $(grep '^fw check' "$S/log")"
grep -q 'exec -T alertmanager amtool .*alert add RunbookTest' "$S/log" && ok "test alert sent" || bad "no test alert"
grep -q 'Healthchecks' <<<"$out" && ok "says what to check by hand" || bad "no closing instructions"

echo "== the second run asks nothing and changes nothing"
before="$(snap)"; : > "$S/log"
out="$(setup </dev/null 2>&1)" && ok "exit 0 with no answers" || bad "exit non-zero: $out"
[[ "$before" == "$(snap)" ]] && ok "no file changed" || bad "changed: $(diff <(echo "$before") <(snap))"
grep -Eq '^(apt-get|systemctl (start|enable)|docker compose.* (up|down|exec))' "$S/log" && bad "ran: $(grep -E 'apt-get|start|enable| up | down| exec ' "$S/log")" || ok "no changing command run"
out="$(setup --check </dev/null 2>&1)" && ok "--check: exit 0 when everything is done" || bad "--check exit non-zero: $out"

echo "== a firewall that differs from the commit: diff shown, 'n' keeps it"
echo "# local edit" >> /usr/local/sbin/intermission-firewall
sum="$(sha256sum /usr/local/sbin/intermission-firewall)"
out="$(printf 'n\n' | setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q '^-# local edit' <<<"$out" && ok "diff shown" || bad "no diff: $out"
[[ "$(sha256sum /usr/local/sbin/intermission-firewall)" == "$sum" ]] && ok "installed copy kept" || bad "replaced anyway"
out="$(printf 'y\n' | setup 2>&1)" && ok "'y' replaces it" || bad "exit non-zero: $out"
cmp -s /usr/local/sbin/intermission-firewall <(rgit show HEAD:deploy/firewall.sh) && ok "now the commit's" || bad "still differs"

echo "== the working tree is never installed, only the commit"
fresh_host; rgit pull -q --ff-only
echo "# uncommitted" >> "$REPO/deploy/firewall.sh"
out="$(printf 'y\n\n%s\ny\n203.0.113.7\ny\nn\n' "$HC_URL" | setup 2>&1)" && bad "exit 0 with a modified checkout" || ok "refused: the checkout has local changes"
[[ ! -e /usr/local/sbin/intermission-firewall ]] && ok "nothing installed" || bad "installed from a modified checkout"
rgit checkout -q -- deploy/firewall.sh

echo "== nftables.service enabled: refused before any firewall change"
fresh_host; rgit pull -q --ff-only
out="$(printf 'y\n\n%s\ny\n203.0.113.7\ny\ny\n' "$HC_URL" | STUB_NFT_ENABLED=1 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'flush ruleset' <<<"$out" && ok "says why" || bad "no reason: $out"
[[ ! -e /etc/default/intermission-firewall && ! -e /usr/local/sbin/intermission-firewall ]] && ok "no firewall file written" || bad "firewall files written"

echo "== only Tailscale's resolvers: asks for the real ones"
fresh_host; rgit pull -q --ff-only
out="$(printf 'y\n\n%s\ny\n203.0.113.7\n192.168.1.1\ny\nn\n' "$HC_URL" | STUB_TS_DNS=1 setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
grep -q '^RECS_FW_DNS="192.168.1.1"$' /etc/default/intermission-firewall && ok "RECS_FW_DNS written" || bad "settings: $(cat /etc/default/intermission-firewall)"
grep -q '^fw apply extra=203.0.113.7 dns=192.168.1.1 ' "$S/log" && ok "applied with it" || bad "apply: $(grep '^fw apply' "$S/log")"
grep -q 'alert add' "$S/log" && bad "test alert sent after 'n'" || ok "'n' skips the test alert"

echo "== a firewall that does not load: no Docker drop-in"
fresh_host; rgit pull -q --ff-only
out="$(printf 'y\n\n%s\ny\n203.0.113.7\ny\ny\n' "$HC_URL" | STUB_FW_FAIL=1 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ ! -e /etc/systemd/system/docker.service.d/intermission-firewall.conf ]] && ok "drop-in not installed" || bad "drop-in installed"
grep -q journalctl <<<"$out" && ok "points to the journal" || bad "no hint: $out"

echo "== compose that does not recreate a changed network: offers down + up"
fresh_host; rgit pull -q --ff-only
out="$(printf 'y\ny\n\n%s\ny\n203.0.113.7\ny\nn\n' "$HC_URL" | STUB_OLD_COMPOSE=1 setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
grep -q 'docker compose.* down$' "$S/log" && ok "ran compose down" || bad "no down: $(grep compose "$S/log")"
grep -q 'docker compose.* down -v' "$S/log" && bad "removed volumes" || ok "volumes kept"

echo "== bad URLs are refused"
for u in "http://ntfy.sh/intermission-0123456789abcdef" "https://ntfy.example/intermission-0123456789abcdef" \
         "https://ntfy.sh/short" "https://ntfy.sh/x/../../etc"; do
  fresh_host; rgit pull -q --ff-only
  out="$(printf 'y\n%s\n' "$u" | setup 2>&1)" && bad "accepted ntfy '$u'" || ok "refused ntfy '$u'"
  [[ ! -e "$DATA/ops/alerting/ntfy_url" ]] && ok "nothing written" || bad "ntfy_url written"
done
for u in "http://hc-ping.com/0f9ad3a8-5c1e-4b7a-9d2f-3e6b1c0a7d45" "https://hc-ping.example/0f9ad3a8" "https://hc-ping.com/a/b/c"; do
  fresh_host; rgit pull -q --ff-only
  out="$(printf 'y\n\n%s\n' "$u" | setup 2>&1)" && bad "accepted healthchecks '$u'" || ok "refused healthchecks '$u'"
  [[ ! -e "$DATA/ops/alerting/healthchecks_url" ]] && ok "nothing written" || bad "healthchecks_url written"
  grep -qF "$u" <<<"$out" && bad "printed the refused URL" || ok "refused URL not echoed"
done

echo "== nothing deployed, or a version without recs-api's /metrics: stops before any change"
for tag in "" 0000000 "$NEW-without-metrics"; do
  fresh_host
  if [[ "$tag" == *-without-metrics ]]; then
    rgit pull -q --ff-only
    g -C /srv/seed rm -q api/internal/httpx/metrics.go && g -C /srv/seed commit -qm nometrics
    g -C /srv/seed push -q /srv/origin.git HEAD:refs/heads/nometrics
    rgit fetch -q origin nometrics
    tag="$(git -C /srv/seed rev-parse --short=7 HEAD)"; g -C /srv/seed reset -q --hard HEAD~
  fi
  sed -i "s/^TAG=.*/TAG=$tag/" "$REPO/deploy/.env"
  out="$(printf 'y\ny\n' | setup 2>&1)" && bad "TAG='$tag': exit 0" || ok "TAG='$tag': exit non-zero"
  grep -q 'release.sh' <<<"$out" && ok "says to deploy first" || bad "no hint: $out"
  grep -q RECS_EGRESS_BRIDGE "$REPO/deploy/.env" && bad ".env changed" || ok ".env unchanged"
done

echo "== recs-api and Alertmanager on a shared network: the check fails"
fresh_host; rgit pull -q --ff-only
printf 'y\n\n%s\ny\n203.0.113.7\ny\nn\n' "$HC_URL" | setup >/dev/null 2>&1
out="$(STUB_SHARED=1 setup --check </dev/null 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q intermission_backend <<<"$out" && ok "names the shared network" || bad "no network named: $out"

echo "== a settings file others can write: refused, not sourced"
chmod 0666 /etc/default/intermission-firewall
echo 'touch /tmp/pwned' >> /etc/default/intermission-firewall
out="$(setup </dev/null 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ ! -e /tmp/pwned ]] && ok "not sourced" || bad "sourced as root"
grep -q 'intermission-firewall' <<<"$out" && ok "names the file" || bad "no file named: $out"

[[ $fails -eq 0 ]] || { echo "$fails check(s) failed" >&2; exit 1; }
echo "PASS: host-setup.sh"
