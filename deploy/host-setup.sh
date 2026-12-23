#!/usr/bin/env bash
# Set up, or check, the production host's firewall and alert delivery in one command, instead of
# the copy-paste steps in deploy/runbooks/firewall.md ("Install") and monitoring.md ("Alert
# delivery"). Run it as root, from the repo checkout on the host, after deploy/release.sh:
#
#   sudo deploy/host-setup.sh           # do every step that is not done yet, asking first
#   sudo deploy/host-setup.sh --check   # say what is done and what is not; change nothing
#                                       # (it does git fetch); exit 1 while anything is missing
#
# Safe to re-run: every step looks at the host first and leaves alone what is already right, so a
# second run asks nothing. The steps, in this order:
#   1. The checkout has no local changes and is at origin/main (it offers git pull --ff-only, run
#      as the checkout's owner, and then runs the pulled copy of itself). The running version
#      (TAG in deploy/.env) has recs-api's /metrics, so SiteDown does not page on the first push.
#   2. deploy/.env names the two bridges allowed out of the host (RECS_EGRESS_BRIDGE,
#      RECS_ALERT_BRIDGE). recs-api's network is recreated under its name (the site is down for a
#      few seconds) while there is no firewall yet: started first, the firewall would cut recs-api
#      off from TMDB.
#   3. The data directories (init-data.sh, RECS_OPS_OWNER = the deploy user).
#   4. The two alert URLs in data/ops/alerting/: it offers a new ntfy topic for you to subscribe
#      to, and reads the Healthchecks.io ping URL without echoing it. Both are written by the
#      deploy user (0640, group 10005: only Alertmanager reads them), never passed as arguments.
#   5. The monitoring profile is up (Prometheus, Alertmanager, node-exporter, the alerts bridge).
#   6. The host firewall: nftables installed, the stock nftables.service not enabled (its
#      /etc/nftables.conf flushes Docker's rules); /etc/default/intermission-firewall written
#      (it asks for the house's public IP, and for the real resolvers if it finds only
#      Tailscale's); the script and units installed from the commit (git HEAD, never the working
#      tree), with a diff and a question before replacing an installed file; applied and checked;
#      only then the Docker drop-in that keeps Docker down while the firewall is not loaded.
#   7. Checks: recs-api and Alertmanager share no network; a test alert to your phone (asked,
#      when this run wrote an alert URL).
#
# It cannot subscribe your phone, create the Healthchecks.io check or see the test alert arrive:
# it says when to do each. Settings: RECS_DEPLOY_USER (default deploy), the account that runs
# the deploy scripts; RECS_DATA_DIR as in deploy/.env.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DEPLOY_USER="${RECS_DEPLOY_USER:-deploy}"
FW_SETTINGS=/etc/default/intermission-firewall
FW_BIN=/usr/local/sbin/intermission-firewall
UNIT_DIR=/etc/systemd/system
DROPIN="$UNIT_DIR/docker.service.d/intermission-firewall.conf"
DEFAULT_EGRESS=br-intm-egress
DEFAULT_ALERT=br-intm-alerts

mode=apply
case "${1:-}" in
  "") ;;
  --check) mode=check ;;
  *) die "usage: sudo deploy/host-setup.sh [--check]" ;;
esac
[[ $# -le 1 ]] || die "usage: sudo deploy/host-setup.sh [--check]"
[[ $EUID -eq 0 ]] || die "run as root: sudo deploy/host-setup.sh${1:+ $1}"
id -u -- "$DEPLOY_USER" >/dev/null 2>&1 || die "no user $DEPLOY_USER (RECS_DEPLOY_USER)"
[[ "$(id -u -- "$DEPLOY_USER")" != 0 ]] || die "RECS_DEPLOY_USER must not be root"

missing=0      # --check: steps not done
wrote_url=0    # this run wrote an alert URL: offer the test alert
step() { printf '\n== %s\n' "$*"; }
done_() { printf '  ok: %s\n' "$*"; }
# todo MSG: --check reports MSG and goes on; a real run only gets here when it cannot fix it.
todo() { printf '  TODO: %s\n' "$*"; missing=$((missing + 1)); }
note() { printf '  %s\n' "$*"; }
# ask QUESTION: yes or no on stdin (default no). No answer at all (stdin closed) stops the run.
ask() {
  local a
  printf '  %s [y/N] ' "$1" >&2
  read -r a || { echo >&2; die "no answer to: $1"; }
  [[ "$a" == [yY] || "$a" == [yY][eE][sS] ]]
}
# read_line VAR PROMPT / read_secret VAR PROMPT: one line from stdin (the secret not echoed).
read_line() { printf '  %s ' "$2" >&2; IFS= read -r "$1" || { echo >&2; die "no answer to: $2"; }; }
read_secret() {
  printf '  %s ' "$2" >&2
  IFS= read -rs "$1" || { echo >&2; die "no answer to: $2"; }
  echo >&2
}

# git as the checkout's owner: git refuses a repository that another user owns, and a root git
# would leave root-owned files in .git.
REPO_OWNER="$(stat -c %U "$REPO_DIR")"
git_() { runuser -u "$REPO_OWNER" -- git -C "$REPO_DIR" "$@"; }

valid_addr() { [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ || ( "$1" == *:* && "$1" =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ) ]]; }
# valid_addrs LIST: a space-separated list of addresses or CIDRs, nothing else (it is written
# into a file that root sources).
valid_addrs() {
  local a list
  read -r -a list <<<"$1"
  [[ ${#list[@]} -gt 0 ]] || return 1
  for a in "${list[@]}"; do valid_addr "$a" || return 1; done
}

# ---------------------------------------------------------------------------------------------
step "1. checkout and running version"
require_env_file
dirty="$(git_ status --porcelain --untracked-files=no)"
[[ -z "$dirty" ]] || die "the checkout has local changes to tracked files (git status); this script installs files from it as root, so it must match a commit:
$dirty"
git_ fetch --quiet origin || die "git fetch failed"
head="$(git_ rev-parse HEAD)" main="$(git_ rev-parse origin/main)"
if [[ "$head" == "$main" ]]; then
  done_ "checkout at origin/main (${head:0:7})"
elif [[ "$(git_ symbolic-ref --short -q HEAD || true)" == main ]] && git_ merge-base --is-ancestor HEAD origin/main; then
  if [[ "$mode" == check ]]; then
    todo "the checkout (${head:0:7}) is behind origin/main (${main:0:7}): git pull --ff-only"
  else
    ask "The checkout (${head:0:7}) is behind origin/main (${main:0:7}). Pull it (git pull --ff-only, as $REPO_OWNER)?" \
      || die "stopped: the checkout must be at origin/main"
    git_ pull --quiet --ff-only origin main
    note "pulled; running the pulled host-setup.sh"
    exec "$DEPLOY_DIR/host-setup.sh" "$@"
  fi
else
  die "the checkout is at ${head:0:7}, not on main behind origin/main (${main:0:7}); put it back on main first"
fi
tag="$(running_tag)"
[[ -n "$tag" ]] || die "nothing is deployed yet: run deploy/release.sh first"
if git_ cat-file -e "$tag:api/internal/httpx/metrics.go" 2>/dev/null; then
  done_ "running version $tag has recs-api's /metrics"
else
  die "the running version $tag has no recs-api /metrics (or is not a commit here), so SiteDown would page as soon as alerts flow: deploy first (deploy/release.sh)"
fi

# The lock that release, backup and nightly share: none of them may run while this restarts things.
[[ "$mode" == check ]] || acquire_lock host-setup 120

# ---------------------------------------------------------------------------------------------
step "2. bridge names in deploy/.env, and recs-api's network"
# env_set as the file's owner would need a shell as them; root's mv would hand the file to root.
env_set_keep_owner() {
  local owner
  owner="$(stat -c %u:%g "$ENV_FILE")"
  env_set "$1" "$2"
  chown "$owner" "$ENV_FILE"
}
egress="$(env_get RECS_EGRESS_BRIDGE)" alert="$(env_get RECS_ALERT_BRIDGE)"
for kv in "RECS_EGRESS_BRIDGE $DEFAULT_EGRESS egress" "RECS_ALERT_BRIDGE $DEFAULT_ALERT alert"; do
  read -r key value var <<<"$kv"
  if [[ -n "${!var}" ]]; then
    done_ "$key=${!var}"
  elif [[ "$mode" == check ]]; then
    todo "$key is not set in deploy/.env (want $key=$value)"
  else
    env_set_keep_owner "$key" "$value"
    printf -v "$var" '%s' "$value"
    done_ "set $key=$value in deploy/.env"
  fi
done

bridge_up() { [[ -n "$1" ]] && ip link show dev "$1" >/dev/null 2>&1; }
api_running() { [[ -n "$(compose ps -q api 2>/dev/null)" ]]; }
wait_site() {
  local origin port
  origin="$(env_get RECS_SITE_ORIGIN)" port="$(env_get RECS_HTTP_PORT)"
  wait_healthy "http://127.0.0.1:${port:-8080}/healthz" "$(origin_host "$origin")" 120 \
    || die "the site did not come back healthy within 120 s: compose logs api caddy"
}
if bridge_up "$egress"; then
  done_ "recs-api's network is on $egress"
elif [[ "$mode" == check ]]; then
  todo "no interface ${egress:-$DEFAULT_EGRESS}: recs-api's network is not recreated under its name yet"
else
  api_running || die "recs-api is not running: deploy first (deploy/release.sh)"
  ask "Recreate recs-api's network as $egress now? The site is down for a few seconds." \
    || die "stopped: the firewall cannot be started before recs-api's network has its name"
  compose up -d caddy api model
  if ! bridge_up "$egress"; then
    # Compose before 2.24 does not recreate a network whose options changed.
    ask "Compose kept the old network. Stop the whole stack (compose down, volumes kept) and start it again?" \
      || die "stopped: no interface $egress"
    compose down
    compose up -d caddy api model
  fi
  bridge_up "$egress" || die "still no interface $egress after recreating the network"
  wait_site
  done_ "recs-api's network is on $egress; the site is healthy"
fi

# ---------------------------------------------------------------------------------------------
step "3. data directories"
alerting="$(data_dir)/ops/alerting"
if [[ "$(stat -c '%U:%g %a' "$alerting" 2>/dev/null)" == "$DEPLOY_USER:10005 2750" ]]; then
  done_ "data/ops/alerting exists ($DEPLOY_USER:10005 2750)"
elif [[ "$mode" == check ]]; then
  todo "data/ops/alerting is missing or has the wrong owner: init-data.sh"
else
  RECS_DATA_DIR="$(data_dir)" RECS_OPS_OWNER="$DEPLOY_USER" "$DEPLOY_DIR/init-data.sh" >/dev/null
  done_ "init-data.sh ran (RECS_OPS_OWNER=$DEPLOY_USER)"
fi

# ---------------------------------------------------------------------------------------------
step "4. alert URLs"
NTFY_RE='^https://ntfy\.sh/[A-Za-z0-9_-]{16,64}$'
HC_RE='^https://hc-ping\.com/[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)?$'
# write_url NAME VALUE: the deploy user writes the file (umask 027 and the directory's setgid
# make it 0640 in group 10005); the value goes over stdin, never into a process list.
write_url() {
  printf '%s\n' "$2" | runuser -u "$DEPLOY_USER" -- sh -c 'umask 027; cat > "$1.tmp" && mv -f "$1.tmp" "$1"' sh "$alerting/$1"
  [[ "$(stat -c '%U:%g %a' "$alerting/$1")" == "$DEPLOY_USER:10005 640" ]] \
    || die "$alerting/$1 is $(stat -c '%U:%g %a' "$alerting/$1"), want $DEPLOY_USER:10005 640"
  wrote_url=1
}
# url_ok NAME REGEX: the file holds one URL of the expected form, readable by Alertmanager only.
url_ok() {
  local f="$alerting/$1"
  [[ -f "$f" && ! -L "$f" && "$(stat -c '%U:%g %a' "$f")" == "$DEPLOY_USER:10005 640" ]] || return 1
  [[ "$(head -n 1 "$f")" =~ $2 ]]
}

if url_ok ntfy_url "$NTFY_RE"; then
  done_ "ntfy_url"
elif [[ "$mode" == check ]]; then
  todo "ntfy_url is missing or not https://ntfy.sh/<topic> (0640, $DEPLOY_USER:10005)"
else
  topic="intermission-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  note "ntfy: install the ntfy app on your phone (no account needed) and subscribe to this topic"
  note "(server ntfy.sh). Anyone who knows it can read and fake your alerts: keep it to yourself."
  note ""
  note "    $topic"
  note ""
  read_secret url "Press Enter once subscribed, or paste another https://ntfy.sh/<topic> URL (hidden):"
  url="${url:-https://ntfy.sh/$topic}"
  [[ "$url" =~ $NTFY_RE ]] || die "not an https://ntfy.sh/<topic> URL with a topic of 16 to 64 letters, digits, - or _; nothing written"
  write_url ntfy_url "$url"
  done_ "wrote ntfy_url"
fi

if url_ok healthchecks_url "$HC_RE"; then
  done_ "healthchecks_url"
elif [[ "$mode" == check ]]; then
  todo "healthchecks_url is missing or not https://hc-ping.com/... (0640, $DEPLOY_USER:10005)"
else
  note "Healthchecks.io: sign up (free), add a check named 'intermission watchdog' with Period"
  note "5 minutes and Grace 5 minutes, and under Integrations add ntfy with the same topic."
  read_secret url "Paste the check's ping URL (https://hc-ping.com/..., hidden):"
  [[ "$url" =~ $HC_RE ]] || die "not an https://hc-ping.com/... ping URL; nothing written"
  write_url healthchecks_url "$url"
  done_ "wrote healthchecks_url"
fi
unset url

# ---------------------------------------------------------------------------------------------
step "5. monitoring profile"
mon_up() {
  local running
  running=" $(compose --profile monitoring ps --status running --services 2>/dev/null | tr '\n' ' ') "
  [[ "$running" == *" prometheus "* && "$running" == *" alertmanager "* && "$running" == *" node-exporter "* ]] \
    && bridge_up "$alert"
}
if mon_up; then
  done_ "Prometheus, Alertmanager and node-exporter run; $alert is up"
elif [[ "$mode" == check ]]; then
  todo "the monitoring profile is not running (or no interface ${alert:-$DEFAULT_ALERT})"
else
  compose --profile monitoring up -d
  mon_up || die "the monitoring profile did not come up: compose --profile monitoring ps"
  done_ "started the monitoring profile; $alert is up"
fi
if [[ -n "$(compose --profile dashboards ps -q grafana 2>/dev/null)" ]]; then
  note "Grafana still runs (it is now in the dashboards profile). To stop it:"
  note "  sudo -u $DEPLOY_USER -H docker compose -f deploy/compose.yaml --profile dashboards rm -sf grafana"
fi

# ---------------------------------------------------------------------------------------------
step "6. host firewall"
fw_changed=0
# head_file PATH: the committed content of PATH, in a new temp file (printed).
head_file() { local t; t="$(mktemp)"; git_ show "HEAD:$1" > "$t"; printf '%s\n' "$t"; }
# same_install SRC DEST MODE: DEST is SRC's content, root:root, MODE.
same_install() { [[ -f "$2" && ! -L "$2" ]] && cmp -s "$1" "$2" && [[ "$(stat -c '%U:%G %a' "$2")" == "root:root $3" ]]; }
# install_head PATH DEST MODE: install the committed PATH as DEST, asking before replacing a
# different file that is already there.
install_head() {
  local new
  new="$(head_file "$1")"
  if same_install "$new" "$2" "$3"; then rm -f "$new"; return 0; fi
  if [[ "$mode" == check ]]; then
    todo "$2 is missing or differs from deploy/${1#deploy/} at HEAD"; rm -f "$new"; return 0
  fi
  if [[ -e "$2" ]]; then
    note "$2 differs from $1 at HEAD:"
    diff -u "$2" "$new" || true
    ask "Replace $2 with the committed version?" || { rm -f "$new"; die "stopped: $2 left as it was"; }
  fi
  install -D -o root -g root -m "$3" "$new" "$2"
  rm -f "$new"
  fw_changed=1
  done_ "installed $2"
}
# The settings file is sourced by root (here) and read by systemd: only root may write it.
settings_safe() {
  [[ ! -L "$FW_SETTINGS" && "$(stat -c %u "$FW_SETTINGS")" == 0 ]] && (( ( 8#$(stat -c %a "$FW_SETTINGS") & 8#022 ) == 0 ))
}
settings_get() { (set -a; . "$FW_SETTINGS"; set +a; printf '%s\n' "${!1:-}"); }

[[ "$(systemctl is-enabled nftables.service 2>/dev/null || true)" != enabled ]] \
  || die "nftables.service is enabled: its /etc/nftables.conf begins with flush ruleset, which also wipes Docker's rules. Disable it (sudo systemctl disable nftables), then re-run"
if command -v nft >/dev/null; then
  done_ "nftables installed"
elif [[ "$mode" == check ]]; then
  todo "nftables is not installed (apt install nftables)"
else
  ask "Install nftables (apt-get install nftables)?" || die "stopped: the firewall needs nftables"
  DEBIAN_FRONTEND=noninteractive apt-get install -y nftables
fi

if [[ -e "$FW_SETTINGS" ]]; then
  settings_safe || die "$FW_SETTINGS must be a root-owned file that only root can write (it is sourced as root): fix it with sudo chown root:root and chmod 0644"
  for kv in "RECS_FW_EGRESS_BRIDGE $DEFAULT_EGRESS ${egress:-$DEFAULT_EGRESS}" "RECS_FW_ALERT_BRIDGE $DEFAULT_ALERT ${alert:-$DEFAULT_ALERT}"; do
    read -r key def want <<<"$kv"
    got="$(settings_get "$key")"
    [[ "${got:-$def}" == "$want" ]] || die "$FW_SETTINGS sets $key=${got:-$def (default)} but deploy/.env uses $want: make them match"
  done
  done_ "$FW_SETTINGS"
elif [[ "$mode" == check ]]; then
  todo "$FW_SETTINGS does not exist (the house's public IP, RECS_FW_EXTRA_BLOCK)"
else
  note "The house's public IPv4 address (and a delegated IPv6 prefix, if the ISP gives one), so recs-api"
  note "cannot reach the router's admin page by hairpin NAT. The router's status page shows it, or run"
  note "'curl -4 https://ifconfig.me' on any device at home. Space-separated; empty to skip (not advised)."
  extra=""; read_line extra "Public address(es):"
  if [[ -z "$extra" ]]; then
    ask "Continue without RECS_FW_EXTRA_BLOCK?" || die "stopped: nothing written"
  else
    valid_addrs "$extra" || die "not a list of IP addresses or CIDRs: '$extra'; nothing written"
  fi
  t="$(mktemp)"
  {
    echo "# Settings for deploy/firewall.sh (deploy/runbooks/firewall.md, step 3). Written by deploy/host-setup.sh."
    echo "# The house's public address(es): hairpin NAT to the router stays blocked. Update it if the ISP changes it."
    echo "RECS_FW_EXTRA_BLOCK=\"$extra\""
    [[ "${egress:-$DEFAULT_EGRESS}" == "$DEFAULT_EGRESS" ]] || echo "RECS_FW_EGRESS_BRIDGE=$egress"
    [[ "${alert:-$DEFAULT_ALERT}" == "$DEFAULT_ALERT" ]] || echo "RECS_FW_ALERT_BRIDGE=$alert"
  } > "$t"
  install -o root -g root -m 0644 "$t" "$FW_SETTINGS"
  rm -f "$t"
  fw_changed=1
  done_ "wrote $FW_SETTINGS"
fi

if [[ -e "$FW_SETTINGS" ]]; then
  # What the committed script says about these settings, before anything is loaded.
  fw_head="$(head_file deploy/firewall.sh)"
  # Only the warnings (stderr) are kept; the ruleset itself (stdout) is dropped.
  # shellcheck disable=SC2069
  preview() { (set -a; . "$FW_SETTINGS"; set +a; bash "$fw_head" print 2>&1 >/dev/null); }
  warnings="$(preview)" || die "firewall.sh print failed: $warnings"
  if grep -q "only resolvers found are Tailscale's" <<<"$warnings"; then
    if [[ "$mode" == check ]]; then
      todo "only Tailscale's resolvers found: set RECS_FW_DNS in $FW_SETTINGS"
    else
      note "Only Tailscale's DNS resolver was found; the host would lose DNS. Give the real one(s):"
      note "usually the router's LAN address (the 'nameserver' lines of /etc/resolv.pre-tailscale-backup.conf)."
      dns=""; read_line dns "Resolver address(es):"
      valid_addrs "$dns" && [[ "$dns" != */* ]] || die "not a list of IP addresses: '$dns'; nothing written"
      printf 'RECS_FW_DNS="%s"\n' "$dns" >> "$FW_SETTINGS"
      fw_changed=1
      warnings="$(preview)" || die "firewall.sh print failed: $warnings"
    fi
  fi
  if [[ -n "$warnings" ]]; then
    note "firewall.sh says:"
    while IFS= read -r line; do note "  $line"; done <<<"$warnings"
  fi
  rm -f "$fw_head"
fi

need_fw=0
for f in "deploy/firewall.sh $FW_BIN 755" "deploy/systemd/intermission-firewall.service $UNIT_DIR/intermission-firewall.service 644" \
         "deploy/systemd/intermission-firewall.timer $UNIT_DIR/intermission-firewall.timer 644"; do
  read -r src dest m <<<"$f"
  t="$(head_file "$src")"; same_install "$t" "$dest" "$m" || need_fw=1; rm -f "$t"
done
if [[ "$mode" == apply && $need_fw -eq 1 && ! -e "$FW_BIN" ]]; then
  ask "Install and start the host firewall now (deploy/runbooks/firewall.md)?" || die "stopped: firewall not installed"
fi
install_head deploy/firewall.sh "$FW_BIN" 755
install_head deploy/systemd/intermission-firewall.service "$UNIT_DIR/intermission-firewall.service" 644
install_head deploy/systemd/intermission-firewall.timer "$UNIT_DIR/intermission-firewall.timer" 644

if [[ "$mode" == check ]]; then
  for u in intermission-firewall.service intermission-firewall.timer; do
    if [[ "$(systemctl is-enabled "$u" 2>/dev/null || true)" == enabled ]]; then done_ "$u enabled"; else todo "$u is not enabled"; fi
  done
  if systemctl is-active --quiet intermission-firewall.timer; then done_ "the timer runs"; else todo "intermission-firewall.timer is not running"; fi
  if [[ -x "$FW_BIN" ]] && "$FW_BIN" check; then done_ "firewall loaded"; else todo "the firewall table is not loaded (intermission-firewall check)"; fi
else
  (( fw_changed == 0 )) || systemctl daemon-reload
  [[ "$(systemctl is-enabled intermission-firewall.service 2>/dev/null || true)" == enabled ]] \
    || { systemctl enable intermission-firewall.service; fw_changed=1; }
  systemctl is-active --quiet intermission-firewall.timer || { systemctl enable --now intermission-firewall.timer; fw_changed=1; }
  if (( fw_changed )) || ! "$FW_BIN" check; then
    systemctl start intermission-firewall.service \
      || die "the firewall did not apply: journalctl -u intermission-firewall (the Docker drop-in is not installed, so Docker still starts)"
  fi
  "$FW_BIN" check || die "the firewall table is not loaded after apply: journalctl -u intermission-firewall"
  done_ "firewall applied and loaded"
fi
# Last: from now on Docker will not start without the firewall.
install_head deploy/systemd/docker.service.d/intermission-firewall.conf "$DROPIN" 644
if [[ "$mode" == apply ]] && (( fw_changed )); then systemctl daemon-reload; fi

# ---------------------------------------------------------------------------------------------
step "7. checks"
networks() { docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$1" | tr ' ' '\n' | sed '/^$/d' | sort; }
api_id="$(compose ps -q api 2>/dev/null || true)" am_id="$(compose --profile monitoring ps -q alertmanager 2>/dev/null || true)"
if [[ -n "$api_id" && -n "$am_id" ]]; then
  shared="$(comm -12 <(networks "$api_id") <(networks "$am_id") | paste -sd' ')"
  if [[ -z "$shared" ]]; then
    done_ "recs-api and Alertmanager share no network (recs-api cannot silence alerts)"
  else
    todo "recs-api and Alertmanager share network(s): $shared"
  fi
else
  todo "recs-api or Alertmanager is not running"
fi
if [[ "$mode" == apply ]] && (( wrote_url )) && ask "Send a test alert to your phone now?"; then
  compose --profile monitoring exec -T alertmanager amtool --alertmanager.url=http://127.0.0.1:9093 \
    alert add RunbookTest severity=warn '--annotation=summary=Test alert from deploy/host-setup.sh'
  note "sent: 'Intermission firing: RunbookTest' should arrive within a minute, and"
  note "'Intermission resolved: RunbookTest' 5 to 10 minutes later."
fi

if [[ "$mode" == check ]]; then
  echo
  (( missing == 0 )) || { echo "$missing step(s) not done: run sudo deploy/host-setup.sh"; exit 1; }
  echo "all done"
  exit 0
fi
(( missing == 0 )) || die "$missing check(s) failed (above)"
cat <<EOF

Done. Left for you (deploy/runbooks/monitoring.md, "Alert delivery", step 7):
  - Within 5 minutes Healthchecks.io shows the check as up.
  - Once, to prove the dead man's switch: stop Alertmanager for 15 minutes and wait for
    Healthchecks to report the check down, then start it again:
      sudo -u $DEPLOY_USER -H docker compose -f deploy/compose.yaml --profile monitoring stop alertmanager
      sudo -u $DEPLOY_USER -H docker compose -f deploy/compose.yaml --profile monitoring start alertmanager
  - The firewall checks from inside the containers: deploy/runbooks/firewall.md, "Check it on the host".
EOF
