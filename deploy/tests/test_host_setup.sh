#!/usr/bin/env bash
# Tests for deploy/host-setup.sh, run as root in a throwaway Debian container (it installs root
# files, chowns and switches users). systemctl, apt-get, docker, ip and curl are stubs that log
# their calls; deploy/firewall.sh in the fixture checkout is a stub too, so nothing touches a real
# firewall or Docker. The fixture is a real git clone of a local "origin", owned by an admin user;
# the deployed version (TAG) is origin/main's newest commit, and the checkout starts one behind.
#   - a fresh host, in one run with answers on stdin: the checkout is moved to TAG (and
#     the updated script re-run), with the changed file left 0644 and readable by the deploy user;
#     deploy/.env gets the two bridge names (keeping its owner and mode), recs-api's network is
#     recreated before the firewall starts, data/ops/alerting is created, the ntfy topic offered
#     is used and both URLs land in 0640 files the deploy user owns and group 10005 reads, the
#     Healthchecks URL is never printed, the monitoring profile is started, the firewall settings
#     file gets the public IP, the firewall script and units are installed from the commit, applied
#     and checked, and only then the Docker drop-in; the lock file stays the deploy user's
#   - a second run asks nothing and changes nothing; --check then reports everything done
#   - --check on a fresh host changes nothing and exits non-zero, naming what is missing; with
#     nftables.service enabled it reports that and still checks every other step
#   - nftables.service enabled: refused before any firewall change
#   - only Tailscale's resolvers found: asks for the real ones and writes RECS_FW_DNS
#   - a firewall that does not load: the Docker drop-in is not installed, exit non-zero
#   - a committed firewall file missing at HEAD (git show fails): nothing is installed
#   - an installed firewall that differs from the commit: the diff is shown; "n" keeps it
#   - a checkout with local changes: refused before anything is installed
#   - Compose that keeps a network whose options changed: only that network's service and the
#     network are removed and recreated (never compose down)
#   - bad URLs (not https, another host, a short ntfy topic) are refused, nothing written; a stale
#     .tmp file does not lend its mode to the secret
#   - nothing deployed, a deployed version without recs-api's /metrics, or a checkout ahead of
#     the deployed version: stops before any change
#   - a bridge name that is not one is refused; a quoted one is accepted
#   - symlinks at deploy/.env and deploy/ops.lock are refused, their targets untouched
#   - recs-api and Alertmanager on a shared network: the check fails
#   - a settings file that others can write: refused, not sourced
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
case "$1" in
  is-enabled)
    [[ "$2" == nftables.service && -n "${STUB_NFT_ENABLED:-}" ]] && { echo enabled; exit 0; }
    [[ -e "$STUB/enabled-$2" ]] && { echo enabled; exit 0; }
    echo disabled; exit 1 ;;
  is-active) [[ "$2" == --quiet ]] && shift; [[ -e "$STUB/active-$2" ]] ;;
  enable)
    shift; now=0
    for u in "$@"; do
      if [[ "$u" == --now ]]; then now=1; continue; fi
      touch "$STUB/enabled-$u"
      if ((now)); then touch "$STUB/active-$u"; fi
    done ;;
  start)
    [[ "$2" == intermission-firewall.service ]] || exit 0
    # what the unit does: EnvironmentFile, then the root-owned copy
    ( set -a; [[ -f /etc/default/intermission-firewall ]] && . /etc/default/intermission-firewall
      set +a; /usr/local/sbin/intermission-firewall apply ) ;;
  daemon-reload)
    echo "reload dropin=$([[ -f /etc/systemd/system/docker.service.d/intermission-firewall.conf ]] && echo yes || echo no)" >> "$STUB/log" ;;
  *) exit 0 ;;
esac
EOF
cat > "$B/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$STUB/log"
[[ "$1" == install ]] || exit 0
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
# healthy only while recs-api runs (and STUB_UNHEALTHY is unset)
echo "curl $*" >> "$STUB/log"
[[ -e "$STUB/api_running" && -z "${STUB_UNHEALTHY:-}" ]]
EOF
# runuser: logs its arguments (a secret must never be one), then runs the real one.
cat > "$B/runuser" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB/argv"
exec /usr/sbin/runuser "$@"
EOF
# docker: compose up names the bridges from deploy/.env (unquoted, as compose reads them), unless
# STUB_OLD_COMPOSE says this Compose keeps an existing network, in which case only removing the
# network (network rm) lets the next up rename it.
cat > "$B/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$STUB/log"
envval() { sed -n "s/^$1=//p" /srv/repo/deploy/.env | tail -n 1 | tr -d "\"'"; }
name() { [[ -z "${STUB_OLD_COMPOSE:-}" || -e "$STUB/netrm-$1" ]] && [[ -n "$2" ]] && touch "$STUB/link-$2"; }
case "$1 ${2:-}" in
  "network inspect") exit 0 ;;
  "network rm") [[ -z "${STUB_NETRM_FAIL:-}" ]] || exit 1; touch "$STUB/netrm-${3#intermission_}"; exit 0 ;;
  inspect*)
    case "${!#}" in
      cid-api) echo "intermission_backend intermission_egress intermission_frontend " ;;
      cid-am) if [[ -n "${STUB_SHARED:-}" ]]; then echo "intermission_alerts intermission_backend intermission_metrics "
              else echo "intermission_alerts intermission_metrics "; fi ;;
    esac
    exit 0 ;;
esac
[[ "$1" == compose ]] || exit 0
a=" $* "
case "$a" in
  *" up -d"*)
    name egress "$(envval RECS_EGRESS_BRIDGE)"
    touch "$STUB/api_running"
    if [[ "$a" == *" --profile monitoring "* ]]; then
      touch "$STUB/mon_running"; name alerts "$(envval RECS_ALERT_BRIDGE)"
    fi ;;
  *" rm -sf api "*) rm -f "$STUB/api_running" ;;
  *" rm -sf alertmanager "*) rm -f "$STUB/mon_running" ;;
  *" ps -q api "*) [[ -e "$STUB/api_running" ]] && echo cid-api ;;
  *" ps -q alertmanager "*) [[ -e "$STUB/mon_running" ]] && echo cid-am ;;
  *" ps --status running --services "*)
    [[ -e "$STUB/api_running" ]] && printf '%s\n' caddy api model
    [[ -e "$STUB/mon_running" && "$a" == *" --profile monitoring "* ]] && { printf '%s\n' prometheus alertmanager node-exporter; [[ -n ${STUB_NO_FWEXP:-} ]] || echo firewall-exporter; } ;;
esac
exit 0
EOF
chmod 755 "$B"/*

# The firewall stub, committed in the fixture as deploy/firewall.sh, so host-setup installs it
# as /usr/local/sbin/intermission-firewall. It records what it ran with, and whether the Docker
# drop-in existed at that moment.
fwstub='#!/usr/bin/env bash
# FWSTUB
TABLE=intermission_fw
echo "fw $1 extra=${RECS_FW_EXTRA_BLOCK:-} dns=${RECS_FW_DNS:-} dropin=$([[ -f /etc/systemd/system/docker.service.d/intermission-firewall.conf ]] && echo yes || echo no)" >> "$STUB/log"
case "$1" in
  print) [[ -z "${STUB_FW_REFUSE:-}" ]] || { echo "firewall: RECS_FW_EXTRA_BLOCK is not an address" >&2; exit 1; }
         [[ -n "${STUB_TS_DNS:-}" && -z "${RECS_FW_DNS:-}" ]] &&
           echo "firewall: WARNING: the only resolvers found are Tailscale'"'"'s (100.100.100.100). set RECS_FW_DNS" >&2
         printf "table inet intermission_fw {\n\tset lan4 {\n\t\telements = { 192.168.1.0/24 }\n\t}\n}\n" ;;
  apply) [[ -z "${STUB_FW_FAIL:-}" ]] || exit 1; [[ -n "${STUB_FW_NOLOAD:-}" ]] || touch "$STUB/fw_loaded" ;;
  check) [[ -e "$STUB/fw_loaded" ]] ;;
esac'

# ---- fixture -------------------------------------------------------------------------------
# c1 (OLD) and c2 (NEW, the deployed version) on main; c2 changes a file the containers mount.
# Side branches: nometrics (no recs-api /metrics), nofw (a firewall unit missing).
g init -q --bare /srv/origin.git
g init -q /srv/seed
mkdir -p /srv/seed/deploy/systemd/docker.service.d /srv/seed/deploy/alerts /srv/seed/api/internal/httpx
cp /deploy/host-setup.sh /deploy/lib.sh /deploy/init-data.sh /srv/seed/deploy/
cp /deploy/systemd/intermission-firewall.service /deploy/systemd/intermission-firewall.timer \
  /srv/seed/deploy/systemd/
cp /deploy/systemd/docker.service.d/intermission-firewall.conf /srv/seed/deploy/systemd/docker.service.d/
printf '%s\n' "$fwstub" > /srv/seed/deploy/firewall.sh
chmod 755 /srv/seed/deploy/*.sh
echo "package httpx" > /srv/seed/api/internal/httpx/metrics.go
echo "groups: []" > /srv/seed/deploy/alerts/rules.yml
printf 'deploy/.env\ndeploy/history\ndeploy/ops.lock\n' > /srv/seed/.gitignore
g -C /srv/seed add -A && g -C /srv/seed commit -qm c1
OLD="$(git -C /srv/seed rev-parse HEAD)"
echo "groups: [{name: x, rules: []}]" > /srv/seed/deploy/alerts/rules.yml
# c2 also changes host-setup.sh, so the re-exec after the fast-forward is observable, and
# firewall.sh, so installing HEAD's instead of the deployed commit's is too.
echo "# c2" >> /srv/seed/deploy/firewall.sh
echo "from c2" > /srv/seed/deploy/history   # c2 tracks an ignored file (see "in the way")
g -C /srv/seed add -f deploy/history
sed -i '/^source .*lib.sh"$/a echo REEXEC-MARKER >\&2' /srv/seed/deploy/host-setup.sh
grep -q REEXEC-MARKER /srv/seed/deploy/host-setup.sh || { echo "fixture: marker not added" >&2; exit 1; }
g -C /srv/seed commit -qam c2
NEW="$(git -C /srv/seed rev-parse HEAD)"
g -C /srv/seed push -q /srv/origin.git HEAD:main
g -C /srv/seed checkout -q -b nometrics && g -C /srv/seed rm -q api/internal/httpx/metrics.go \
  && g -C /srv/seed commit -qm nometrics && g -C /srv/seed push -q /srv/origin.git nometrics
NOMETRICS="$(git -C /srv/seed rev-parse HEAD)"
g -C /srv/seed checkout -q -b nofw main && g -C /srv/seed rm -q deploy/systemd/intermission-firewall.timer \
  && g -C /srv/seed commit -qm nofw && g -C /srv/seed push -q /srv/origin.git nofw
NOFW="$(git -C /srv/seed rev-parse HEAD)"
# root owns origin and the seed; the admin who owns the checkout only reads origin.
git config --system --add safe.directory /srv/origin.git

# setup ARGS: as root, with the data directory on the command line (DATA_ARG overrides it).
setup() { RECS_DATA_DIR="${DATA_ARG-$DATA}" "$REPO/deploy/host-setup.sh" "$@"; }
rgit() { runuser -u admin -- git -C "$REPO" "$@"; }   # git in the checkout, as its owner
# fresh_host [TAG]: a host that runs TAG (default NEW) and has none of the firewall or alerting
# set up. The checkout is at OLD, one commit behind.
fresh_host() {
  rm -rf "$REPO" "$DATA" "$S/log" "$S/argv" /tmp/pwned* "$S"/link-* "$S"/enabled-* "$S"/active-* "$S"/netrm-* "$S"/*_running \
    "$S/fw_loaded" "$B/nft" /etc/default/intermission-firewall /usr/local/sbin/intermission-firewall \
    /etc/systemd/system/intermission-firewall.* /etc/systemd/system/docker.service.d
  install -d -o admin -g admin "$REPO"
  (cd / && runuser -u admin -- git clone -q /srv/origin.git "$REPO")
  rgit reset -q --hard "$OLD"
  install -o deploy -g deploy -m 0600 /dev/null "$REPO/deploy/.env"
  install -o deploy -g deploy -m 0600 /dev/null "$REPO/deploy/ops.lock"   # as release.sh leaves it
  printf 'TAG=%s\nRECS_DATA_DIR=%s\nRECS_SITE_ORIGIN=https://example.test\n' "${1-${NEW:0:7}}" "$DATA" \
    > "$REPO/deploy/.env"
  install -d -m 0755 "$DATA"
  touch "$S/api_running"
  : > "$S/log"
}
# synced_host [TAG]: the same, with the checkout already at NEW.
synced_host() { fresh_host "$@"; rgit merge -q --ff-only "$NEW"; }
# snap: every file host-setup may write, with mode, owner, mtime and content hash (not the lock).
snap() {
  find "$REPO/deploy" "$DATA" /etc/default /etc/systemd/system /usr/local/sbin ! -name ops.lock \
    -printf '%p %m %u %T@\n' 2>/dev/null | sort
  find "$REPO/deploy" "$DATA" /etc/default /etc/systemd/system /usr/local/sbin -type f ! -name ops.lock \
    -exec sha256sum {} + 2>/dev/null | sort
}
# Answers for a synced host, in the order asked: recreate recs-api's network? ntfy topic (Enter:
# the one offered), Healthchecks URL, install nftables? public IP, install the firewall? and
# the test alert ($1, default n).
answers() { printf 'y\n\n%s\ny\n203.0.113.7\ny\n%s\n' "$HC_URL" "${1:-n}"; }

echo "== --check on a fresh host: changes nothing, exits non-zero, names what is missing"
fresh_host
before="$(snap)"
out="$(setup --check </dev/null 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ "$before" == "$(snap)" ]] && ok "nothing changed" || bad "changed: $(diff <(echo "$before") <(snap))"
[[ "$(rgit rev-parse HEAD)" == "$OLD" ]] && ok "checkout not moved" || bad "checkout moved"
for want in "behind the deployed version" RECS_EGRESS_BRIDGE RECS_ALERT_BRIDGE ntfy_url healthchecks_url intermission-firewall; do
  grep -q "$want" <<<"$out" && ok "names $want" || bad "does not name $want: $out"
done
changing='^(systemctl (enable|disable|start|stop|restart)|reload|apt-get|docker (network rm|compose.* (up|rm|down|stop|start|restart|exec)))'
grep -Eq "$changing" "$S/log" && bad "ran a changing command: $(grep -E "$changing" "$S/log")" || ok "no changing command run"
chmod 0640 "$REPO/deploy/.env"
out="$(setup --check </dev/null 2>&1)" && bad ".env 0640: exit 0" || ok ".env 0640: exit non-zero"
[[ "$(stat -c %a "$REPO/deploy/.env")" == 640 ]] && ok "--check leaves .env's mode alone" || bad "--check changed .env's mode"
grep -q 'chmod 600' <<<"$out" && grep -q '== 7. checks' <<<"$out" && ok "reports it and goes on" || bad "output: $out"
chmod 0600 "$REPO/deploy/.env"

echo "== --check with nftables.service enabled: reported, every other step still checked"
out="$(STUB_NFT_ENABLED=1 setup --check </dev/null 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'flush ruleset' <<<"$out" && ok "reports nftables.service" || bad "not reported: $out"
grep -q '== 7. checks' <<<"$out" && ok "went on to the last step" || bad "stopped early: $out"

echo "== a fresh host, one run"
fresh_host
# fast-forward? then the synced answers, with the test alert
out="$( { printf 'y\n'; answers y; } | setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
[[ "$(rgit rev-parse HEAD)" == "$NEW" ]] && ok "checkout fast-forwarded to the deployed version" || bad "checkout at $(rgit rev-parse HEAD)"
[[ "$(grep -c REEXEC-MARKER <<<"$out")" == 1 ]] && ok "the updated script ran (once)" || bad "re-exec: marker seen $(grep -c REEXEC-MARKER <<<"$out") times"
[[ "$(stat -c %U "$REPO/.git/FETCH_HEAD")" == admin ]] && ok "git ran as the checkout's owner" || bad "FETCH_HEAD owned by $(stat -c %U "$REPO/.git/FETCH_HEAD")"
got="$(stat -c %a "$REPO/deploy/alerts/rules.yml")"
[[ "$got" == 644 ]] && ok "a file the update changed is 0644" || bad "rules.yml is $got after the update (umask leaked)"
runuser -u deploy -- cat "$REPO/deploy/alerts/rules.yml" >/dev/null 2>&1 && ok "the deploy user can read it" || bad "the deploy user cannot read it"
grep -q '^RECS_EGRESS_BRIDGE=br-intm-egress$' "$REPO/deploy/.env" && ok ".env RECS_EGRESS_BRIDGE" || bad ".env: $(cat "$REPO/deploy/.env")"
grep -q '^RECS_ALERT_BRIDGE=br-intm-alerts$' "$REPO/deploy/.env" && ok ".env RECS_ALERT_BRIDGE" || bad ".env: $(cat "$REPO/deploy/.env")"
got="$(stat -c '%U:%G %a' "$REPO/deploy/.env")"
[[ "$got" == "deploy:deploy 600" ]] && ok ".env keeps $got" || bad ".env is $got (want deploy:deploy 600)"
grep -q "^TAG=${NEW:0:7}$" "$REPO/deploy/.env" && ok ".env TAG kept" || bad ".env TAG changed"
recreate="$(grep -n 'docker compose.* up -d' "$S/log" | head -n 1 | cut -d: -f1)"
fwstart="$(grep -n 'systemctl start intermission-firewall.service' "$S/log" | head -n 1 | cut -d: -f1)"
[[ -n "$recreate" && -n "$fwstart" && "$recreate" -lt "$fwstart" ]] && ok "network recreated before the firewall starts" \
  || bad "order: up -d at line ${recreate:-none}, firewall start at ${fwstart:-none}"
grep -q 'docker compose.* --profile monitoring up -d' "$S/log" && ok "monitoring profile started" || bad "monitoring not started"
health="$(grep -n 'curl .*127.0.0.1:8080/healthz' "$S/log" | head -n 1 | cut -d: -f1)"
[[ -n "$health" && "$health" -gt "$recreate" && "$health" -lt "$fwstart" ]] && ok "waited for the site before the firewall" || bad "health wait at line ${health:-none}"
reload="$(grep -n '^reload' "$S/log" | head -n 1 | cut -d: -f1)"
[[ -n "$reload" && "$reload" -lt "$fwstart" ]] && ok "daemon-reload before the firewall starts" || bad "first reload at ${reload:-none}"
[[ "$(grep '^reload' "$S/log" | tail -n 1)" == "reload dropin=yes" ]] && ok "daemon-reload after the drop-in" || bad "no reload after the drop-in"
got="$(stat -c '%U:%G %a' "$REPO/deploy/ops.lock" 2>/dev/null)"
[[ "$got" == "deploy:deploy 600" ]] && ok "lock file still $got" || bad "lock file ${got:-missing} (want deploy:deploy 600)"
got="$(stat -c '%U:%g %a' "$DATA/ops/alerting")"
[[ "$got" == "deploy:10005 2750" ]] && ok "ops/alerting $got" || bad "ops/alerting $got"
for f in ntfy_url healthchecks_url; do
  got="$(stat -c '%U:%g %a' "$DATA/ops/alerting/$f" 2>/dev/null)"
  [[ "$got" == "deploy:10005 640" ]] && ok "$f $got" || bad "$f ${got:-missing} (want deploy:10005 640)"
done
topic="$(cat "$DATA/ops/alerting/ntfy_url")" topic1="$topic"
[[ "$topic" =~ ^https://ntfy\.sh/intermission-[0-9a-f]{32}$ ]] && ok "ntfy_url is a fresh topic" || bad "ntfy_url '$topic'"
grep -qF "${topic#https://ntfy.sh/}" <<<"$out" && ok "the topic was shown (to subscribe to)" || bad "topic not shown"
[[ "$(cat "$DATA/ops/alerting/healthchecks_url")" == "$HC_URL" ]] && ok "healthchecks_url content" || bad "healthchecks_url content"
grep -qF "${HC_URL#https://hc-ping.com/}" <<<"$out$(cat "$S/log" "$S/argv")" && bad "the Healthchecks URL was printed or passed to a stub" || ok "Healthchecks URL never printed"
got="$(stat -c '%U:%G %a' /etc/default/intermission-firewall)"
[[ "$got" == "root:root 644" ]] && ok "settings $got" || bad "settings $got"
grep -q '^RECS_FW_EXTRA_BLOCK="203.0.113.7"$' /etc/default/intermission-firewall && ok "settings has the public IP" || bad "settings: $(cat /etc/default/intermission-firewall)"
grep -q 'RECS_FW_.*_BRIDGE' /etc/default/intermission-firewall && bad "settings names default bridges" || ok "default bridge names left to the defaults"
grep -q '^apt-get update' "$S/log" && grep -q '^apt-get install -y nftables' "$S/log" && ok "apt-get update, then install nftables" || bad "apt: $(grep apt-get "$S/log")"
grep -q 'lan4  192.168.1.0/24' <<<"$out" && ok "shows the LAN set" || bad "LAN set not shown: $out"
got="$(stat -c '%U:%G %a' /usr/local/sbin/intermission-firewall)"
[[ "$got" == "root:root 755" ]] && ok "firewall copy $got" || bad "firewall copy $got"
cmp -s /usr/local/sbin/intermission-firewall <(rgit show HEAD:deploy/firewall.sh) && ok "firewall copy is the commit's" || bad "firewall copy differs from HEAD"
for f in intermission-firewall.service intermission-firewall.timer docker.service.d/intermission-firewall.conf; do
  got="$(stat -c '%U:%G %a' "/etc/systemd/system/$f")"
  [[ "$got" == "root:root 644" ]] && ok "$f $got" || bad "$f $got (want root:root 644)"
done
for u in intermission-firewall.service intermission-firewall.timer; do
  cmp -s "/etc/systemd/system/$u" "$REPO/deploy/systemd/$u" && ok "$u installed" || bad "$u not installed"
  [[ -e "$S/enabled-$u" ]] && ok "$u enabled" || bad "$u not enabled"
done
[[ -e "$S/active-intermission-firewall.timer" ]] && ok "timer started" || bad "timer not started"
# The Pi has no clock battery: a run before NTP syncs stamps an old time, and the status looks
# hours old once the clock jumps (FirewallStatusStale). Only a run after the jump puts it right.
grep -qx 'OnClockChange=yes' <(sed -n '/^\[Timer\]$/,/^\[/p' /etc/systemd/system/intermission-firewall.timer) \
  && ok "the timer also runs when the clock jumps" || bad "the timer does not run when the clock jumps (OnClockChange=yes)"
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
grep -Eq "$changing" "$S/log" && bad "ran: $(grep -E "$changing" "$S/log")" || ok "no changing command run"
out="$(setup --check </dev/null 2>&1)" && ok "--check: exit 0 when everything is done" || bad "--check exit non-zero: $out"
# A monitoring profile started from an older commit has no firewall-exporter: not done.
out="$(STUB_NO_FWEXP=1 setup --check </dev/null 2>&1)" && bad "no firewall-exporter: exit 0" || ok "no firewall-exporter: exit non-zero"
grep -q 'monitoring profile is not running' <<<"$out" && ok "no firewall-exporter: reported" || bad "no firewall-exporter: $out"

echo "== a firewall that differs from the commit: diff shown, 'n' keeps it"
echo "# local edit" >> /usr/local/sbin/intermission-firewall
sum="$(sha256sum /usr/local/sbin/intermission-firewall)"
out="$(printf 'n\n' | setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q '^-# local edit' <<<"$out" && ok "diff shown" || bad "no diff: $out"
[[ "$(sha256sum /usr/local/sbin/intermission-firewall)" == "$sum" ]] && ok "installed copy kept" || bad "replaced anyway"
: > "$S/log"
out="$(printf 'y\n' | setup 2>&1)" && ok "'y' replaces it (no answer to the test alert is a no)" || bad "exit non-zero: $out"
cmp -s /usr/local/sbin/intermission-firewall <(rgit show HEAD:deploy/firewall.sh) && ok "now the commit's" || bad "still differs"
grep -q '^reload' "$S/log" && grep -q '^fw apply' "$S/log" && ok "reloaded and re-applied" || bad "not re-applied: $(cat "$S/log")"
chmod 0777 /usr/local/sbin/intermission-firewall
out="$(printf 'y\n' | setup 2>&1)" && ok "a mode drift: exit 0" || bad "mode drift: exit non-zero: $out"
got="$(stat -c '%U:%G %a' /usr/local/sbin/intermission-firewall)"
[[ "$got" == "root:root 755" ]] && ok "mode drift repaired ($got)" || bad "still $got"

echo "== the lock held by another deploy operation: waits, then stops"
rm -f "$S/link-br-intm-egress"; : > "$S/log"
runuser -u deploy -- flock "$REPO/deploy/ops.lock" sleep 20 & holder=$!
sleep 1
out="$(printf 'y\n' | RECS_SETUP_LOCK_WAIT=2 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'another deploy operation' <<<"$out" && ok "says why" || bad "no reason: $out"
grep -q 'compose.* up -d' "$S/log" && bad "recreated without the lock" || ok "nothing recreated"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
touch "$S/link-br-intm-egress"

echo "== a symlink at deploy/ops.lock: refused, its target untouched"
rm -f "$REPO/deploy/ops.lock"; install -m 0644 /dev/null /tmp/victim-lock; echo keep > /tmp/victim-lock
ln -s /tmp/victim-lock "$REPO/deploy/ops.lock" && chown -h deploy:deploy "$REPO/deploy/ops.lock"
rm -f "$S/link-br-intm-egress"   # so the run needs the lock (it recreates recs-api's network)
out="$(printf 'y\n' | setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ "$(cat /tmp/victim-lock) $(stat -c '%U %a' /tmp/victim-lock)" == "keep root 644" ]] && ok "target untouched" || bad "target now $(cat /tmp/victim-lock) $(stat -c '%U %a' /tmp/victim-lock)"
grep -q ops.lock <<<"$out" && ok "names the lock" || bad "no lock named: $out"
rm -f "$REPO/deploy/ops.lock"

echo "== a symlink at deploy/.env: refused, its target untouched"
synced_host
install -o deploy -g deploy -m 0600 "$REPO/deploy/.env" /tmp/victim-env   # a mode the script accepts
rm -f "$REPO/deploy/.env"; ln -s /tmp/victim-env "$REPO/deploy/.env"
out="$(answers | setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ "$(stat -c '%U %a' /tmp/victim-env)" == "deploy 600" ]] && ok "target's mode untouched" || bad "target now $(stat -c '%U %a' /tmp/victim-env)"
grep -q RECS_EGRESS_BRIDGE /tmp/victim-env && bad "target written" || ok "target not written"
grep -q "symlink" <<<"$out" && ok "says it is a symlink" || bad "does not say why: $out"

echo "== bridge names: one that is not a name is refused, a quoted one is accepted"
synced_host
echo 'RECS_EGRESS_BRIDGE=$(touch /tmp/pwned-bridge)' >> "$REPO/deploy/.env"
out="$(answers | setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'not a bridge name' <<<"$out" && ok "says why" || bad "no reason: $out"
synced_host
echo 'RECS_ALERT_BRIDGE=br-intm-verify' >> "$REPO/deploy/.env"
out="$(answers | setup 2>&1)" && bad "cosign's bridge: exit 0" || ok "cosign's bridge: exit non-zero"
grep -q "cosign's bridge" <<<"$out" && ok "cosign's bridge: says why" || bad "cosign's bridge: no reason: $out"
synced_host
printf 'RECS_EGRESS_BRIDGE="br-intm-egress"\nRECS_ALERT_BRIDGE='"'"'br-intm-alerts'"'"'\n' >> "$REPO/deploy/.env"
out="$(answers | setup 2>&1)" && ok "quoted names: exit 0" || bad "quoted names: exit non-zero: $out"
[[ "$(grep -c BRIDGE "$REPO/deploy/.env")" == 2 ]] && ok ".env not appended to" || bad ".env: $(cat "$REPO/deploy/.env")"

echo "== a checkout with local changes: refused, nothing installed"
synced_host
echo "# uncommitted" >> "$REPO/deploy/firewall.sh"
out="$(answers | setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'local changes' <<<"$out" && ok "says why" || bad "no reason: $out"
[[ ! -e /usr/local/sbin/intermission-firewall ]] && ok "nothing installed" || bad "installed from a modified checkout"

echo "== a committed firewall file missing at HEAD: nothing installed"
fresh_host "${NOFW:0:7}"; rgit checkout -q -b nofw "origin/nofw"
out="$(answers | setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'intermission-firewall.timer' <<<"$out" && ok "names the file" || bad "no file named: $out"
[[ -z "$(find /usr/local/sbin /etc/systemd/system -name 'intermission-firewall*')" ]] \
  && ok "nothing installed" || bad "installed part of the firewall"

echo "== nftables.service enabled: refused before any firewall change"
synced_host
out="$(answers | STUB_NFT_ENABLED=1 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'flush ruleset' <<<"$out" && ok "says why" || bad "no reason: $out"
[[ ! -e /etc/default/intermission-firewall && ! -e /usr/local/sbin/intermission-firewall ]] && ok "no firewall file written" || bad "firewall files written"

echo "== only Tailscale's resolvers: asks for the real ones"
synced_host
out="$(printf 'y\n\n%s\ny\n203.0.113.7\n192.168.1.1\ny\nn\n' "$HC_URL" | STUB_TS_DNS=1 setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
grep -q '^RECS_FW_DNS="192.168.1.1"$' /etc/default/intermission-firewall && ok "RECS_FW_DNS written" || bad "settings: $(cat /etc/default/intermission-firewall)"
grep -q '^fw apply extra=203.0.113.7 dns=192.168.1.1 ' "$S/log" && ok "applied with it" || bad "apply: $(grep '^fw apply' "$S/log")"
grep -q 'alert add' "$S/log" && bad "test alert sent after 'n'" || ok "'n' skips the test alert"

echo "== a firewall that does not load: no Docker drop-in"
synced_host
out="$(answers | STUB_FW_FAIL=1 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ ! -e /etc/systemd/system/docker.service.d/intermission-firewall.conf ]] && ok "drop-in not installed" || bad "drop-in installed"
grep -q 'journalctl' <<<"$out" && grep -q 'Docker still starts' <<<"$out" && ok "points to the journal" || bad "no hint: $out"

echo "== Compose that keeps a changed network: only its service and the network are recreated"
synced_host
out="$(answers | STUB_OLD_COMPOSE=1 setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
for want in 'compose.* rm -sf api$' 'network rm intermission_egress$' 'compose.* rm -sf alertmanager$' 'network rm intermission_alerts$'; do
  grep -q "$want" "$S/log" && ok "ran $want" || bad "did not run $want: $(grep docker "$S/log")"
done
grep -q 'docker compose.* down' "$S/log" && bad "ran compose down" || ok "no compose down"

echo "== bad URLs are refused"
for u in "http://ntfy.sh/intermission-0123456789abcdef" "https://ntfy.example/intermission-0123456789abcdef" \
         "https://ntfy.sh/short" "https://ntfy.sh/x/../../etc"; do
  synced_host
  out="$(printf 'y\n%s\n' "$u" | setup 2>&1)" && bad "accepted ntfy '$u'" || ok "refused ntfy '$u'"
  [[ ! -e "$DATA/ops/alerting/ntfy_url" ]] && ok "nothing written" || bad "ntfy_url written"
done
for u in "http://hc-ping.com/0f9ad3a8-5c1e-4b7a-9d2f-3e6b1c0a7d45" "https://hc-ping.example/0f9ad3a8" "https://hc-ping.com/a/b/c"; do
  synced_host
  out="$(printf 'y\n\n%s\n' "$u" | setup 2>&1)" && bad "accepted healthchecks '$u'" || ok "refused healthchecks '$u'"
  [[ ! -e "$DATA/ops/alerting/healthchecks_url" ]] && ok "nothing written" || bad "healthchecks_url written"
  grep -qF "$u" <<<"$out" && bad "printed the refused URL" || ok "refused URL not echoed"
done

echo "== a stale .tmp file does not lend its mode to the secret"
synced_host
RECS_DATA_DIR=$DATA RECS_OPS_OWNER=deploy "$REPO/deploy/init-data.sh" >/dev/null
runuser -u deploy -- sh -c "umask 0; : > $DATA/ops/alerting/healthchecks_url.tmp"
out="$(answers | setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
got="$(stat -c '%U:%g %a' "$DATA/ops/alerting/healthchecks_url" 2>/dev/null)"
[[ "$got" == "deploy:10005 640" ]] && ok "healthchecks_url $got" || bad "healthchecks_url ${got:-missing}"

echo "== a planted .tmp symlink is not written through"
synced_host
RECS_DATA_DIR=$DATA RECS_OPS_OWNER=deploy "$REPO/deploy/init-data.sh" >/dev/null
runuser -u deploy -- sh -c ": > /tmp/leak-hc; chmod 0644 /tmp/leak-hc; ln -s /tmp/leak-hc $DATA/ops/alerting/healthchecks_url.tmp"
out="$(answers | setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
[[ -s /tmp/leak-hc ]] && bad "secret written through the link" || ok "link target untouched"
[[ -f "$DATA/ops/alerting/healthchecks_url" && ! -L "$DATA/ops/alerting/healthchecks_url" ]] && ok "healthchecks_url a regular file" || bad "healthchecks_url not a regular file"
rm -f /tmp/leak-hc

echo "== nothing deployed, no /metrics, or the checkout ahead of the deployed version: stops first"
for case in "" 0000000 "${NOMETRICS:0:7}" ahead; do
  if [[ "$case" == ahead ]]; then synced_host "${OLD:0:7}"; else fresh_host "$case"; fi
  before="$(snap)"
  out="$( { printf 'y\n'; answers; } | setup 2>&1)" && bad "TAG='$case': exit 0" || ok "TAG='$case': exit non-zero"
  grep -q 'release.sh' <<<"$out" && ok "says to deploy first" || bad "no hint: $out"
  [[ "$before" == "$(snap)" ]] && ok "nothing changed" || bad "changed: $(diff <(echo "$before") <(snap))"
done

echo "== recs-api and Alertmanager on a shared network: the check fails"
synced_host
answers | setup >/dev/null 2>&1
out="$(STUB_SHARED=1 setup --check </dev/null 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q intermission_backend <<<"$out" && ok "names the shared network" || bad "no network named: $out"
out="$(STUB_SHARED=1 setup </dev/null 2>&1)" && bad "apply: exit 0" || ok "apply: exit non-zero"

echo "== a settings file others can write: refused, not sourced"
chmod 0666 /etc/default/intermission-firewall
echo 'touch /tmp/pwned' >> /etc/default/intermission-firewall
out="$(setup </dev/null 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ ! -e /tmp/pwned ]] && ok "not sourced" || bad "sourced as root"
grep -q 'intermission-firewall' <<<"$out" && ok "names the file" || bad "no file named: $out"
out="$(setup --check </dev/null 2>&1)" && bad "--check: exit 0" || ok "--check: exit non-zero"
[[ ! -e /tmp/pwned ]] && ok "--check: not sourced" || bad "--check: sourced as root"
for how in group-writable deploy-owned symlink; do
  rm -f /etc/default/intermission-firewall /tmp/pwned
  printf 'RECS_FW_EXTRA_BLOCK="203.0.113.7"\ntouch /tmp/pwned\n' > /tmp/fw-settings
  case "$how" in
    group-writable) install -o root -g deploy -m 0664 /tmp/fw-settings /etc/default/intermission-firewall ;;
    deploy-owned) install -o deploy -g root -m 0644 /tmp/fw-settings /etc/default/intermission-firewall ;;
    symlink) install -o root -g root -m 0644 /tmp/fw-settings /etc/fw-real; ln -s /etc/fw-real /etc/default/intermission-firewall ;;
  esac
  out="$(setup </dev/null 2>&1)" && bad "$how: exit 0" || ok "$how: refused"
  [[ ! -e /tmp/pwned ]] && ok "$how: not sourced" || bad "$how: sourced as root"
done

echo "== the public IP and DNS answers are validated (they go into a file root sources)"
for v in '$(touch /tmp/pwned-ip)' '1.2.3.4"; touch /tmp/pwned-ip; "' example.com '1.2.3.4;' '1.2.3.4 `id`'; do
  synced_host
  out="$(printf 'y\n\n%s\ny\n%s\ny\nn\n' "$HC_URL" "$v" | setup 2>&1)" && bad "IP '$v' accepted" || ok "IP '$v' refused"
  [[ ! -e /etc/default/intermission-firewall && ! -e /tmp/pwned-ip ]] && ok "nothing written or run" || bad "settings written or code ran"
done
for v in '$(touch /tmp/pwned-dns)' 192.168.1.0/24 '192.168.1.1;id'; do
  synced_host
  out="$(printf 'y\n\n%s\ny\n203.0.113.7\n%s\ny\nn\n' "$HC_URL" "$v" | STUB_TS_DNS=1 setup 2>&1)" && bad "DNS '$v' accepted" || ok "DNS '$v' refused"
  [[ ! -e /etc/default/intermission-firewall && ! -e /tmp/pwned-dns ]] && ok "nothing written or run" || bad "settings written or code ran"
done
synced_host
out="$(printf 'y\n\n%s\ny\n\ny\ny\nn\n' "$HC_URL" | setup 2>&1)" && ok "empty IP, then yes: exit 0" || bad "empty IP: exit non-zero: $out"
grep -q '^RECS_FW_EXTRA_BLOCK=""$' /etc/default/intermission-firewall && ok "written empty" || bad "settings: $(cat /etc/default/intermission-firewall)"

echo "== more ntfy URLs: refused with a path, a query or a topic over 64; a pasted one is used"
for u in "https://ntfy.sh/intermission-0123456789abcdef/../x" "https://ntfy.sh/intermission-0123456789abcdef?x=1" \
         "https://ntfy.sh/$(printf 'a%.0s' {1..65})"; do
  synced_host
  out="$(printf 'y\n%s\n' "$u" | setup 2>&1)" && bad "accepted '$u'" || ok "refused '$u'"
  [[ ! -e "$DATA/ops/alerting/ntfy_url" ]] && ok "nothing written" || bad "ntfy_url written"
done
synced_host
own="https://ntfy.sh/my-own-topic-0123456789"
out="$(printf 'y\n%s\n%s\ny\n203.0.113.7\ny\nn\n' "$own" "$HC_URL" | setup 2>&1)" && ok "pasted topic: exit 0" || bad "exit non-zero: $out"
[[ "$(cat "$DATA/ops/alerting/ntfy_url")" == "$own" ]] && ok "the pasted URL is used" || bad "ntfy_url: $(cat "$DATA/ops/alerting/ntfy_url")"
synced_host
answers | setup >/dev/null 2>&1
topic2="$(cat "$DATA/ops/alerting/ntfy_url")"
[[ -n "$topic2" && "$topic2" != "$topic1" ]] && ok "each host gets its own topic" || bad "same topic twice: $topic2"

echo "== health: a site that does not come back stops the run before the firewall"
synced_host
out="$(answers | STUB_UNHEALTHY=1 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'healthy' <<<"$out" && ok "says why" || bad "no reason: $out"
[[ ! -e /usr/local/sbin/intermission-firewall ]] && ok "no firewall installed" || bad "firewall installed"

echo "== a firewall that applies but loads nothing: no Docker drop-in"
synced_host
out="$(answers | STUB_FW_NOLOAD=1 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ ! -e /etc/systemd/system/docker.service.d/intermission-firewall.conf ]] && ok "drop-in not installed" || bad "drop-in installed"

echo "== custom bridge names reach the firewall settings; a mismatch is refused"
synced_host
printf 'RECS_EGRESS_BRIDGE=br-x\nRECS_ALERT_BRIDGE=br-y\n' >> "$REPO/deploy/.env"
out="$(answers | setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
grep -q '^RECS_FW_EGRESS_BRIDGE=br-x$' /etc/default/intermission-firewall && grep -q '^RECS_FW_ALERT_BRIDGE=br-y$' /etc/default/intermission-firewall \
  && ok "settings name both bridges" || bad "settings: $(cat /etc/default/intermission-firewall)"
echo 'RECS_FW_EGRESS_BRIDGE=br-other' >> /etc/default/intermission-firewall
out="$(setup </dev/null 2>&1)" && bad "mismatch: exit 0" || ok "mismatch: exit non-zero"
grep -q 'RECS_FW_EGRESS_BRIDGE' <<<"$out" && ok "names the key" || bad "no key named: $out"

echo "== the working tree is never installed, only the commit (a change git status hides)"
synced_host
rgit update-index --skip-worktree deploy/firewall.sh
echo "# hidden local change" >> "$REPO/deploy/firewall.sh"
out="$(answers | setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
cmp -s /usr/local/sbin/intermission-firewall <(rgit show HEAD:deploy/firewall.sh) && ok "installed the commit's" || bad "installed the working tree's"

echo "== a file the deployed version adds is already there, ignored: stops, nothing moved"
fresh_host
runuser -u admin -- sh -c "echo keep > $REPO/deploy/history"
out="$( { printf 'y\n'; answers; } | setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ "$(rgit rev-parse HEAD)" == "$OLD" ]] && ok "checkout not moved" || bad "checkout at $(rgit rev-parse HEAD)"
[[ "$(cat "$REPO/deploy/history")" == keep ]] && ok "file kept" || bad "file replaced"
grep -q 'deploy/history' <<<"$out" && ok "names it" || bad "out: $out"

echo "== a detached checkout behind the deployed version: checked out at it"
fresh_host; rgit checkout -q --detach
out="$( { printf 'y\n'; answers; } | setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
[[ "$(rgit rev-parse HEAD)" == "$NEW" ]] && ok "checkout at the deployed version" || bad "checkout at $(rgit rev-parse HEAD)"

echo "== a checkout off the deployed line: ahead with a local commit, diverged"
for how in local-commit diverged; do
  case "$how" in
    local-commit) synced_host; rgit -c user.name=a -c user.email=a@a commit -q --allow-empty -m local ;;
    diverged) fresh_host; rgit -c user.name=a -c user.email=a@a commit -q --allow-empty -m local ;;
  esac
  before="$(snap)"
  out="$( { printf 'y\n'; answers; } | setup 2>&1)" && bad "$how: exit 0" || ok "$how: exit non-zero"
  [[ "$before" == "$(snap)" ]] && ok "$how: nothing changed" || bad "$how: changed"
done

echo "== the data directory: root's own, the one deploy/.env mounts, and only root can write its path"
for how in missing relative other group-writable parent-writable; do
  synced_host
  arg="$DATA"
  case "$how" in
    missing) arg="" ;;
    relative) arg="data" ;;
    other) arg=/srv/other; install -d -m 0755 /srv/other ;;
    group-writable) chmod 0775 "$DATA" ;;
    parent-writable) rm -rf "$DATA"; install -d -o deploy -m 0755 /srv/dd; install -d -m 0755 /srv/dd/data
                     arg=/srv/dd/data; sed -i "s|^RECS_DATA_DIR=.*|RECS_DATA_DIR=$arg|" "$REPO/deploy/.env" ;;
  esac
  before="$(snap)"
  out="$(answers | DATA_ARG="$arg" setup 2>&1)" && bad "$how: exit 0" || ok "$how: exit non-zero"
  [[ "$before" == "$(snap)" ]] && ok "$how: nothing changed" || bad "$how: changed: $(diff <(echo "$before") <(snap))"
  grep -q 'RECS_DATA_DIR\|writable by root only' <<<"$out" && ok "$how: says why" || bad "$how: no reason: $out"
  [[ ! -e "$DATA/ops" && ! -e /srv/dd/data/ops ]] && ok "$how: init-data not run" || bad "$how: init-data ran"
  rm -rf /srv/other /srv/dd
done

echo "== removing a network fails: the service is started again, the run stops"
synced_host
out="$(answers | STUB_OLD_COMPOSE=1 STUB_NETRM_FAIL=1 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
[[ -e "$S/api_running" ]] && ok "recs-api started again" || bad "recs-api left removed"
last_rm="$(grep -n 'rm -sf api$' "$S/log" | tail -n 1 | cut -d: -f1)"
last_up="$(grep -n 'compose.* up -d caddy api model$' "$S/log" | tail -n 1 | cut -d: -f1)"
[[ -n "$last_rm" && -n "$last_up" && "$last_up" -gt "$last_rm" ]] && ok "up after the rm" || bad "no up after rm: $(grep docker "$S/log")"
grep -q 'intermission_egress' <<<"$out" && ok "names the network" || bad "no network named: $out"

echo "== --check with settings the firewall refuses: reported, and the other checks still run"
synced_host
answers | setup >/dev/null 2>&1 || bad "setup of a finished host failed"
out="$(STUB_FW_REFUSE=1 setup --check </dev/null 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'refuses the settings' <<<"$out" && ok "says the settings are refused" || bad "no refusal: $out"
grep -q '== 7. checks' <<<"$out" && ok "went on to step 7" || bad "stopped early: $out"

echo "== files come from the deployed commit, not from a HEAD that differs from it"
synced_host
answers | setup >/dev/null 2>&1 || bad "setup of a finished host failed"
rgit reset -q --hard "$OLD"   # the checkout moves back, as it could while host-setup waits
out="$(setup --check </dev/null 2>&1)" || true
grep -q 'differs from deploy/firewall.sh' <<<"$out" && bad "compared against HEAD: $out" || ok "compared against the deployed commit"

echo "== a lock someone else holds: its holder text is shown, read through the open lock"
synced_host
echo "release by tester" > "$REPO/deploy/ops.lock"
rm -f "$S/link-br-intm-egress"
( flock 8; sleep 30 ) 8<"$REPO/deploy/ops.lock" & holder=$!
sleep 0.5
out="$(printf 'y\n' | RECS_SETUP_LOCK_WAIT=1 setup 2>&1)" && bad "exit 0" || ok "exit non-zero"
grep -q 'release by tester' <<<"$out" && ok "shows the holder" || bad "no holder shown: $out"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true

echo "== git hooks in the checkout do not run during the fast-forward"
fresh_host
for h in post-merge post-checkout; do
  runuser -u admin -- sh -c "printf '#!/bin/sh\ntouch /tmp/hook-ran\n' > $REPO/.git/hooks/$h; chmod 755 $REPO/.git/hooks/$h"
done
rm -f /tmp/hook-ran
out="$( { printf 'y\n'; answers; } | setup 2>&1)" && ok "exit 0" || bad "exit non-zero: $out"
[[ "$(rgit rev-parse HEAD)" == "$NEW" ]] && ok "fast-forwarded" || bad "not fast-forwarded"
[[ ! -e /tmp/hook-ran ]] && ok "no hook run" || bad "a hook ran"

[[ $fails -eq 0 ]] || { echo "$fails check(s) failed" >&2; exit 1; }
echo "PASS: host-setup.sh"
