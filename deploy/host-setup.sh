#!/usr/bin/env bash
# Set up, or check, the production host's firewall and alert delivery in one command, instead of
# the copy-paste steps in deploy/runbooks/firewall.md ("Install") and monitoring.md ("Alert
# delivery"). Run it as root, from the repo checkout on the host, after deploy/release.sh:
#
#   sudo RECS_DATA_DIR=/srv/intermission/data deploy/host-setup.sh          # do every step
#                                       # that is not done yet, asking first
#   sudo RECS_DATA_DIR=/srv/intermission/data deploy/host-setup.sh --check  # say what is done
#                                       # and what is not; change nothing on the host (it does
#                                       # git fetch); exit 1 while anything is missing
#
# RECS_DATA_DIR is the data directory, the same one deploy/.env gives compose. Root takes it from
# its own command line, never from deploy/.env alone (the deploy user's file): init-data.sh
# chowns and chmods inside it as root. Every directory from / down to it must be root's and
# writable by root only, so nobody else can swap what init-data.sh then changes.
#
# Safe to re-run: every step looks at the host first and leaves alone what is already right, so a
# second run asks nothing. The steps, in this order:
#   1. The checkout has no local changes and is at the deployed version (TAG in deploy/.env, which
#      deploy/release.sh set; release.sh also checks that commit out): if it is behind, it offers
#      to check out exactly that commit (detached), run as the checkout's owner, and then runs the updated copy of itself. So the firewall and
#      compose files it uses are the ones that were deployed. The data directory is checked
#      (above). TAG must have recs-api's /metrics,
#      or SiteDown would page on the first push.
#   2. deploy/.env names the two bridges allowed out of the host (RECS_EGRESS_BRIDGE,
#      RECS_ALERT_BRIDGE; the file's owner appends them, root never rewrites it; cosign's
#      br-intm-verify, the third, is fixed). recs-api's
#      network is recreated under its name (recs-api restarts) while there is no firewall yet:
#      started first, the firewall would cut recs-api off from TMDB.
#   3. The data directories: init-data.sh, every run, with RECS_OPS_OWNER = the deploy user.
#   4. The two alert URLs in data/ops/alerting/: it offers a new ntfy topic for you to subscribe
#      to, and reads the Healthchecks.io ping URL without echoing it. Both are written by the
#      deploy user (0640, group 10005: only Alertmanager reads them), never passed as arguments.
#   5. The monitoring profile is up (Prometheus, Alertmanager, node-exporter, firewall-exporter) and Alertmanager's
#      network is on its named bridge.
#   6. The host firewall: nftables installed (after apt-get update), the stock nftables.service
#      not enabled (its /etc/nftables.conf flushes Docker's rules);
#      /etc/default/intermission-firewall written once it previews cleanly (it asks for the
#      house's public IP, and for the real resolvers if it finds only Tailscale's); the LAN, DNS
#      and gateway sets it found are shown; the script and units installed from the deployed commit
#      (git show TAG:path, never the working tree), with a diff and a question before replacing an installed
#      file; applied and checked; only then the Docker drop-in that keeps Docker down while the
#      firewall is not loaded.
#   7. Checks: recs-api and Alertmanager share no network; a test alert to your phone (asked,
#      when this run changed anything).
#
# The deploy lock (deploy/ops.lock, shared with release, backup and nightly) is held only while
# containers are recreated, never while it waits for an answer.
#
# What "from the commit" protects against: an edited or half-pulled working tree. It does not
# protect against whoever can write the checkout and its .git (the checkout's owner, the deploy
# user): like `sudo deploy/init-data.sh`, this runs the checkout's own scripts as root. Root never
# follows a symlink that those users could plant in what it writes (deploy/.env, the lock, the
# alert URL files, the settings file).
#
# It cannot subscribe your phone, create the Healthchecks.io check or see the test alert arrive:
# it says when to do each. Settings: RECS_DEPLOY_USER (default deploy), the account that runs
# the deploy scripts; RECS_DATA_DIR (required, above); RECS_SETUP_LOCK_WAIT, seconds to wait for
# the deploy lock (default 120).
# shellcheck source=lib.sh
ROOT_DATA_DIR="${RECS_DATA_DIR:-}"   # before lib.sh: only root's own value counts
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DEPLOY_USER="${RECS_DEPLOY_USER:-deploy}"
FW_SETTINGS=/etc/default/intermission-firewall
FW_BIN=/usr/local/sbin/intermission-firewall
UNIT_DIR=/etc/systemd/system
DROPIN="$UNIT_DIR/docker.service.d/intermission-firewall.conf"
DEFAULT_EGRESS=br-intm-egress
DEFAULT_ALERT=br-intm-alerts
LOCK="${RECS_LOCK_FILE:-$DEPLOY_DIR/ops.lock}"
# What deploy/firewall.sh accepts as a bridge name; checked here too, because the names go into
# a file that root sources.
BRIDGE_RE='^[A-Za-z0-9_.-]{1,15}$'
# The committed files installed as root, and where.
FW_FILES=(
  "deploy/firewall.sh $FW_BIN 755"
  "deploy/systemd/intermission-firewall.service $UNIT_DIR/intermission-firewall.service 644"
  "deploy/systemd/intermission-firewall.timer $UNIT_DIR/intermission-firewall.timer 644"
  "deploy/systemd/docker.service.d/intermission-firewall.conf $DROPIN 644"
)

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

missing=0   # --check: steps not done
changed=0   # this run changed something: offer the test alert
step() { printf '\n== %s\n' "$*"; }
done_() { printf '  ok: %s\n' "$*"; }
# todo MSG: --check reports MSG and goes on.
todo() { printf '  TODO: %s\n' "$*"; missing=$((missing + 1)); }
# stop MSG: a problem only the owner can fix. --check reports it and goes on; a real run stops.
stop() { if [[ "$mode" == check ]]; then todo "$1"; else die "$1"; fi; }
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
# mode_ok PATH: PATH is root's and only root can write it.
root_only() { [[ ! -L "$1" && "$(stat -c %u "$1")" == 0 ]] && (( (8#$(stat -c %a "$1") & 8#022) == 0 )); }

# git as the checkout's owner, with their HOME and a 022 umask (lib.sh's 077 would leave every
# file a pull changes unreadable to the deploy user and to the containers that mount them). git
# refuses a repository another user owns, and a root git would leave root-owned files in .git.
REPO_OWNER="$(stat -c %U "$REPO_DIR")"
REPO_HOME="$(getent passwd "$REPO_OWNER" | cut -d: -f6)"
git_() {
  # shellcheck disable=SC2016 # expanded by the inner sh
  runuser -u "$REPO_OWNER" -- env HOME="${REPO_HOME:-/}" GIT_NO_REPLACE_OBJECTS=1 \
    sh -c 'umask 022; exec git -c core.hooksPath=/dev/null -C "$0" "$@"' "$REPO_DIR" "$@"
}
# A root-owned checkout runs git as root: then its hooks and config must be root's alone.
if [[ "$REPO_OWNER" == root ]]; then
  for p in "$REPO_DIR/.git" "$REPO_DIR/.git/config" "$REPO_DIR/.git/hooks"; do
    [[ ! -e "$p" ]] || root_only "$p" || die "$p can be written by users other than root, and git would run as root here: fix its owner and mode"
  done
  ! git config --file "$REPO_DIR/.git/config" --get-regexp '^include' >/dev/null \
    || die "$REPO_DIR/.git/config includes other files, and git would run as root here: remove the include"
fi

# The lock that release, backup and nightly take (lib.sh acquire_lock). Root opens it read-only
# (flock works on any open file) and only once it is the deploy user's regular file, so a symlink
# planted there cannot make root write anywhere.
lock_take() {
  if [[ ! -e "$LOCK" && ! -L "$LOCK" ]]; then
    # shellcheck disable=SC2016 # expanded by the inner sh
    runuser -u "$DEPLOY_USER" -- sh -c 'umask 077; : >> "$0"' "$LOCK" 2>/dev/null \
      || die "$DEPLOY_USER cannot create $LOCK (release.sh creates it on its first run): run deploy/release.sh first"
  fi
  [[ -f "$LOCK" && ! -L "$LOCK" && "$(stat -c %U "$LOCK")" == "$DEPLOY_USER" ]] \
    || die "$LOCK must be a regular file owned by $DEPLOY_USER"
  exec 9<"$LOCK"
  # What was opened, not what the path names now: swapped in between, it is refused.
  [[ "$(stat -L -c '%F %U' "/proc/$$/fd/9")" == regular*" $DEPLOY_USER" ]] \
    || { exec 9<&-; die "$LOCK changed while it was opened: re-run"; }
  local wait="${RECS_SETUP_LOCK_WAIT:-120}"
  flock -w "$wait" 9 || die "another deploy operation is running ($(head -c 200 <&9 | tr -cd '[:print:]')); waited $wait s"
}
lock_release() { flock -u 9; exec 9<&-; }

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
step "1. checkout and deployed version"
# deploy/.env is the deploy user's: root reads it but never chmods, rewrites or chowns it.
[[ -f "$ENV_FILE" && ! -L "$ENV_FILE" ]] || die "$ENV_FILE is missing or a symlink: copy deploy/.env.example to deploy/.env and fill it in"
env_mode="$(stat -c %a "$ENV_FILE")"
[[ "$env_mode" == 600 || "$env_mode" == 400 ]] || stop "$ENV_FILE is mode $env_mode: chmod 600 it (it holds secrets)"
ENV_OWNER="$(stat -c %U "$ENV_FILE")"
[[ "$ROOT_DATA_DIR" == /* ]] || die "give the data directory on the command line: sudo RECS_DATA_DIR=/path/to/data deploy/host-setup.sh (the one deploy/.env uses; root does not take it from that file)"
DATA_ROOT="$(realpath -m -- "$ROOT_DATA_DIR")"
env_data="$(RECS_DATA_DIR="" data_dir)"   # deploy/.env's value (data_dir prefers the environment)
[[ "$(realpath -m -- "$env_data")" == "$DATA_ROOT" ]] \
  || die "RECS_DATA_DIR=$ROOT_DATA_DIR, but deploy/.env has compose mount $env_data: give the same directory"
p="$DATA_ROOT"
while :; do
  if [[ -e "$p" || -L "$p" ]]; then
    root_only "$p" || die "$p must be root's and writable by root only (init-data.sh changes owners inside $DATA_ROOT as root): sudo chown root:root $p; sudo chmod go-w $p"
  fi
  [[ "$p" == / ]] && break
  p="$(dirname -- "$p")"
done
dirty="$(git_ status --porcelain --untracked-files=no)"
[[ -z "$dirty" ]] || die "the checkout has local changes to tracked files (git status); this script installs files from it as root, so it must match a commit:
$dirty"
git_ fetch --quiet origin || die "git fetch failed"
tag="$(running_tag)"
[[ -n "$tag" ]] || die "nothing is deployed yet: run deploy/release.sh first"
tag_commit="$(git_ rev-parse --verify --quiet "$tag^{commit}")" \
  || die "the deployed version $tag is not a commit in this checkout (git fetch?)"
if git_ cat-file -e "$tag_commit:api/internal/httpx/metrics.go" 2>/dev/null; then
  done_ "deployed version $tag has recs-api's /metrics"
else
  die "the deployed version $tag has no recs-api /metrics, so SiteDown would page as soon as alerts flow: deploy a newer one first (deploy/release.sh)"
fi
head="$(git_ rev-parse HEAD)"
if [[ "$head" == "$tag_commit" ]]; then
  done_ "checkout at the deployed version ($tag)"
elif git_ merge-base --is-ancestor HEAD "$tag_commit" && git_ merge-base --is-ancestor "$tag_commit" refs/remotes/origin/main; then
  # deploy/release.sh puts the checkout at the commit it deploys; a host deployed before it did
  # can be behind. Moved the same way (detached at TAG), as the checkout's owner.
  in_way="$(checkout_conflicts git_ "$REPO_DIR" HEAD "$tag_commit" | paste -sd' ')"
  in_way_msg="checking out $tag would replace or delete files the checkout does not track (untracked or ignored), or lose a hidden local change: $in_way; move them away first"
  if [[ "$mode" == check ]]; then
    todo "the checkout (${head:0:7}) is behind the deployed version $tag: git checkout --detach $tag"
    [[ -z "$in_way" ]] || todo "$in_way_msg"
  else
    [[ -z "$in_way" ]] || die "$in_way_msg"
    ask "The checkout (${head:0:7}) is behind the deployed version $tag. Check out $tag (as $REPO_OWNER)?" \
      || die "stopped: the checkout must be at the deployed version"
    # Again: the tree may have changed while the question waited.
    in_way="$(checkout_conflicts git_ "$REPO_DIR" HEAD "$tag_commit" | paste -sd' ')"
    [[ -z "$in_way" ]] || die "checking out $tag would replace or delete files the checkout does not track (untracked or ignored), or lose a hidden local change: $in_way; move them away first"
    git_ -c advice.detachedHead=false checkout --quiet --detach "$tag_commit"
    note "updated; running the updated host-setup.sh"
    exec "$DEPLOY_DIR/host-setup.sh" "$@"
  fi
elif git_ merge-base --is-ancestor "$tag_commit" HEAD; then
  die "the checkout (${head:0:7}) is ahead of the deployed version $tag: deploy it first (deploy/release.sh), then re-run"
else
  die "the checkout (${head:0:7}) and the deployed version $tag are on different lines of history: deploy/release.sh $tag puts the checkout at the deployed version"
fi

# ---------------------------------------------------------------------------------------------
step "2. bridge names in deploy/.env, and recs-api's network"
# env_value KEY: KEY's value in deploy/.env, without surrounding quotes.
env_value() {
  local v
  v="$(env_get "$1")"
  [[ "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]] && v="${BASH_REMATCH[1]}"
  printf '%s\n' "$v"
}
# env_append KEY VALUE: the file's owner appends KEY=VALUE (the last assignment wins).
env_append() {
  # shellcheck disable=SC2016 # expanded by the inner sh
  runuser -u "$ENV_OWNER" -- sh -c '[ -z "$(tail -c 1 "$0")" ] || echo >> "$0"; printf "%s=%s\n" "$1" "$2" >> "$0"' \
    "$ENV_FILE" "$1" "$2"
}
egress="$(env_value RECS_EGRESS_BRIDGE)" alert="$(env_value RECS_ALERT_BRIDGE)"
for kv in "RECS_EGRESS_BRIDGE $DEFAULT_EGRESS egress" "RECS_ALERT_BRIDGE $DEFAULT_ALERT alert"; do
  read -r key value var <<<"$kv"
  if [[ -n "${!var}" ]]; then
    [[ "${!var}" =~ $BRIDGE_RE ]] || die "$key='${!var}' in deploy/.env is not a bridge name (letters, digits, . _ -, at most 15)"
    [[ "${!var}" != br-intm-verify ]] || die "$key=br-intm-verify in deploy/.env is cosign's bridge (deploy/fetch-images.sh): give it its own"
    done_ "$key=${!var}"
  elif [[ "$mode" == check ]]; then
    todo "$key is not set in deploy/.env (want $key=$value)"
  else
    env_append "$key" "$value"
    [[ "$(env_value "$key")" == "$value" ]] || die "could not set $key in deploy/.env"
    printf -v "$var" '%s' "$value"
    changed=1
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
# recreate_net NET SERVICE [PROFILE ARGS]: SERVICE is the only one on network NET
# (deploy/tests/check_compose.py), so removing it frees the network; compose then creates both
# again, the network under the bridge name deploy/.env gives it. For Compose before 2.24, which
# keeps a network whose options changed.
# UP (up_site or up_mon) starts them again, also when removing the network fails, so a failure
# never leaves SVC removed.
up_site() { compose up -d caddy api model; }
up_mon() { compose --profile monitoring up -d; }
recreate_net() {
  local net="$1" svc="$2" up="$3"; shift 3
  note "Compose kept the old $net network: removing $svc and the network, then starting them again"
  compose "$@" rm -sf "$svc"
  if docker network inspect "intermission_$net" >/dev/null 2>&1; then
    if ! docker network rm "intermission_$net" >/dev/null; then
      "$up" || true
      die "could not remove network intermission_$net, so $svc was started again on it (docker network inspect intermission_$net shows who still uses it)"
    fi
  fi
  "$up" || die "$svc did not start again after its network was removed: deploy/release.sh $tag starts it"
}
if bridge_up "$egress"; then
  done_ "recs-api's network is on $egress"
elif [[ "$mode" == check ]]; then
  todo "no interface ${egress:-$DEFAULT_EGRESS}: recs-api's network is not recreated under its name yet"
else
  api_running || die "recs-api is not running: deploy first (deploy/release.sh)"
  ask "Recreate recs-api's network as $egress now? recs-api restarts: posters and sign-in are down for up to a minute." \
    || die "stopped: the firewall cannot be started before recs-api's network has its name"
  lock_take
  up_site
  bridge_up "$egress" || recreate_net egress api up_site
  lock_release
  bridge_up "$egress" || die "still no interface $egress after recreating the network"
  wait_site
  changed=1
  done_ "recs-api's network is on $egress; the site is healthy"
fi

# ---------------------------------------------------------------------------------------------
step "3. data directories"
alerting="$DATA_ROOT/ops/alerting"
if [[ "$mode" == apply ]]; then
  RECS_DATA_DIR="$DATA_ROOT" RECS_OPS_OWNER="$DEPLOY_USER" "$DEPLOY_DIR/init-data.sh" >/dev/null
fi
if [[ "$(stat -c '%U:%g %a' "$alerting" 2>/dev/null)" == "$DEPLOY_USER:10005 2750" ]]; then
  done_ "data directories (data/ops/alerting: $DEPLOY_USER:10005 2750)"
else
  stop "data/ops/alerting is missing or has the wrong owner: sudo RECS_DATA_DIR=$DATA_ROOT RECS_OPS_OWNER=$DEPLOY_USER deploy/init-data.sh"
fi

# ---------------------------------------------------------------------------------------------
step "4. alert URLs"
NTFY_RE='^https://ntfy\.sh/[A-Za-z0-9_-]{16,64}$'
HC_RE='^https://hc-ping\.com/[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)?$'
# write_url NAME VALUE: the deploy user writes the file through a fresh temp file (umask 027 and
# the directory's setgid make it 0640 in group 10005); the value goes over stdin, never into a
# process list. A file that does not end up with that mode is removed again.
write_url() {
  # shellcheck disable=SC2016 # expanded by the inner sh
  printf '%s\n' "$2" | runuser -u "$DEPLOY_USER" -- sh -c \
    'umask 027; rm -f "$0.tmp" && cat > "$0.tmp" && mv -f "$0.tmp" "$0"' "$alerting/$1"
  if [[ "$(stat -c '%U:%g %a' "$alerting/$1")" != "$DEPLOY_USER:10005 640" ]]; then
    runuser -u "$DEPLOY_USER" -- rm -f "$alerting/$1"
    die "$alerting/$1 did not get mode 0640 in group 10005 (removed again): re-run init-data.sh"
  fi
  changed=1
}
# url_ok NAME REGEX: the file holds one URL of the expected form, readable by Alertmanager only.
url_ok() {
  local f="$alerting/$1"
  [[ -f "$f" && ! -L "$f" && "$(stat -c '%U:%g %a' "$f")" == "$DEPLOY_USER:10005 640" ]] || return 1
  [[ "$(runuser -u "$DEPLOY_USER" -- head -n 1 "$f")" =~ $2 ]]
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
  url=""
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
  url=""
  read_secret url "Paste the check's ping URL (https://hc-ping.com/..., hidden):"
  [[ "$url" =~ $HC_RE ]] || die "not an https://hc-ping.com/... ping URL; nothing written"
  write_url healthchecks_url "$url"
  done_ "wrote healthchecks_url"
fi
unset url

# ---------------------------------------------------------------------------------------------
step "5. monitoring profile"
mon_running() {
  local running
  running=" $(compose --profile monitoring ps --status running --services 2>/dev/null | tr '\n' ' ') "
  [[ "$running" == *" prometheus "* && "$running" == *" alertmanager "* && "$running" == *" node-exporter "* \
     && "$running" == *" firewall-exporter "* ]]
}
if mon_running && bridge_up "$alert"; then
  done_ "Prometheus, Alertmanager, node-exporter and firewall-exporter run; Alertmanager's network is on $alert"
elif [[ "$mode" == check ]]; then
  todo "the monitoring profile is not running, or no interface ${alert:-$DEFAULT_ALERT}"
else
  lock_take
  up_mon
  bridge_up "$alert" || recreate_net alerts alertmanager up_mon --profile monitoring
  lock_release
  mon_running || die "the monitoring profile did not come up: compose --profile monitoring ps"
  bridge_up "$alert" || die "still no interface $alert after recreating Alertmanager's network"
  changed=1
  done_ "started the monitoring profile; Alertmanager's network is on $alert"
fi
if [[ -n "$(compose --profile dashboards ps -q grafana 2>/dev/null)" ]]; then
  note "Grafana still runs (it is now in the dashboards profile). To stop it:"
  note "  sudo -u $DEPLOY_USER -H docker compose -f deploy/compose.yaml --profile dashboards rm -sf grafana"
fi

# ---------------------------------------------------------------------------------------------
step "6. host firewall"
fw_changed=0
# head_to PATH DEST: PATH as the deployed commit has it, into DEST (not HEAD: the checkout could
# have moved while this waited for answers). Stops on any failure or an empty result: installing
# an empty firewall would pass every check and filter nothing.
head_to() {
  git_ show "$tag_commit:$1" > "$2" || die "git show $tag:$1 failed"
  [[ -s "$2" ]] || die "$tag:$1 is empty"
}
# same_install SRC DEST MODE: DEST is SRC's content, root:root, MODE.
same_install() { [[ -f "$2" && ! -L "$2" ]] && cmp -s "$1" "$2" && [[ "$(stat -c '%U:%G %a' "$2")" == "root:root $3" ]]; }
# Every committed file first, before anything is installed: one that is missing at TAG must not
# leave the host with half a firewall.
fw_new="$(mktemp -d)"
trap 'rm -rf "$fw_new"' EXIT
for f in "${FW_FILES[@]}"; do
  read -r src _ _ <<<"$f"
  head_to "$src" "$fw_new/${src//\//_}"
done
grep -q '^TABLE=intermission_fw$' "$fw_new/deploy_firewall.sh" || die "$tag:deploy/firewall.sh does not look like the firewall script"
# install_head PATH DEST MODE: install the committed PATH as DEST, asking before replacing a
# different file that is already there.
install_head() {
  local new="$fw_new/${1//\//_}"
  same_install "$new" "$2" "$3" && return 0
  if [[ "$mode" == check ]]; then todo "$2 is missing or differs from $1 at $tag"; return 0; fi
  if [[ -e "$2" || -L "$2" ]]; then
    note "$2 differs from $1 at $tag:"
    diff -u "$2" "$new" || true
    ask "Replace $2 with the committed version?" || die "stopped: $2 left as it was"
  fi
  install -D -o root -g root -m "$3" "$new" "$2"
  fw_changed=1
  done_ "installed $2"
}
# preview SETTINGS: run the committed firewall.sh print with SETTINGS. Sets fw_ruleset and
# fw_warnings. If the script refuses the settings: --check reports it and returns 1, a run stops.
preview() {
  local err
  err="$(mktemp)"
  # shellcheck source=/dev/null # the settings file, checked root-only above
  if ! fw_ruleset="$( (set -a; . "$1"; set +a; bash "$fw_new/deploy_firewall.sh" print) 2>"$err")"; then
    fw_warnings="$(cat "$err")"; rm -f "$err"
    stop "firewall.sh refuses the settings in $1: $fw_warnings"
    return 1
  fi
  fw_warnings="$(cat "$err")"; rm -f "$err"
}
TS_WARNING="only resolvers found are Tailscale's"
# ask_dns FILE: only Tailscale's resolvers were found (the host would lose DNS): add the real ones.
ask_dns() {
  local dns=""
  note "Only Tailscale's DNS resolver was found; the firewall would cut the host's DNS. Give the real"
  note "one(s): usually the router's LAN address (the 'nameserver' lines of /etc/resolv.pre-tailscale-backup.conf)."
  read_line dns "Resolver address(es):"
  if ! valid_addrs "$dns" || [[ "$dns" == */* ]]; then die "not a list of IP addresses: '$dns'; nothing written"; fi
  [[ -z "$(tail -c 1 "$1")" ]] || echo >> "$1"
  printf 'RECS_FW_DNS="%s"\n' "$dns" >> "$1"
}

if [[ "$(systemctl is-enabled nftables.service 2>/dev/null || true)" == enabled ]]; then
  stop "nftables.service is enabled: its /etc/nftables.conf begins with flush ruleset, which also wipes Docker's rules. Disable it (sudo systemctl disable nftables), then re-run"
fi
if command -v nft >/dev/null; then
  done_ "nftables installed"
elif [[ "$mode" == check ]]; then
  todo "nftables is not installed (apt install nftables)"
else
  ask "Install nftables (apt-get update, apt-get install nftables)?" || die "stopped: the firewall needs nftables"
  (umask 022; apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y nftables)
fi

settings_ok=0
if [[ -e "$FW_SETTINGS" || -L "$FW_SETTINGS" ]]; then
  if ! root_only "$FW_SETTINGS"; then
    stop "$FW_SETTINGS must be a root-owned file that only root can write (it is sourced as root): sudo chown root:root and chmod 0644 it"
  else
    settings_ok=1
    for kv in "RECS_FW_EGRESS_BRIDGE $DEFAULT_EGRESS ${egress:-$DEFAULT_EGRESS}" "RECS_FW_ALERT_BRIDGE $DEFAULT_ALERT ${alert:-$DEFAULT_ALERT}"; do
      read -r key def want <<<"$kv"
      # shellcheck source=/dev/null # the settings file, checked root-only above
      got="$(set -a; . "$FW_SETTINGS"; set +a; printf '%s\n' "${!key:-}")"
      [[ "${got:-$def}" == "$want" ]] || stop "$FW_SETTINGS sets $key=${got:-$def} but deploy/.env uses $want: make them match"
    done
    if ! preview "$FW_SETTINGS"; then
      settings_ok=0
    elif grep -qF "$TS_WARNING" <<<"$fw_warnings"; then
      if [[ "$mode" == check ]]; then
        todo "only Tailscale's resolvers found: set RECS_FW_DNS in $FW_SETTINGS"
      else
        ask_dns "$FW_SETTINGS"
        fw_changed=1
        preview "$FW_SETTINGS"
      fi
    fi
    if (( settings_ok )); then done_ "$FW_SETTINGS"; fi
  fi
elif [[ "$mode" == check ]]; then
  todo "$FW_SETTINGS does not exist (the house's public IP, RECS_FW_EXTRA_BLOCK)"
else
  note "The house's public IPv4 address (and a delegated IPv6 prefix, if the ISP gives one), so recs-api"
  note "cannot reach the router's admin page by hairpin NAT. The router's status page shows it, or run"
  note "'curl -4 https://ifconfig.me' on any device at home. Space-separated; empty to skip (not advised)."
  extra=""
  read_line extra "Public address(es):"
  if [[ -z "$extra" ]]; then
    ask "Continue without RECS_FW_EXTRA_BLOCK?" || die "stopped: nothing written"
  else
    valid_addrs "$extra" || die "not a list of IP addresses or CIDRs: '$extra'; nothing written"
  fi
  t="$fw_new/settings"
  {
    echo "# Settings for deploy/firewall.sh (deploy/runbooks/firewall.md, step 3). Written by deploy/host-setup.sh."
    echo "# The house's public address(es): hairpin NAT to the router stays blocked. Update it if the ISP changes it."
    echo "RECS_FW_EXTRA_BLOCK=\"$extra\""
    [[ "${egress:-$DEFAULT_EGRESS}" == "$DEFAULT_EGRESS" ]] || echo "RECS_FW_EGRESS_BRIDGE=$egress"
    [[ "${alert:-$DEFAULT_ALERT}" == "$DEFAULT_ALERT" ]] || echo "RECS_FW_ALERT_BRIDGE=$alert"
  } > "$t"
  # Previewed before it is installed: a value the firewall refuses never reaches /etc.
  preview "$t"
  grep -qF "$TS_WARNING" <<<"$fw_warnings" && { ask_dns "$t"; preview "$t"; }
  install -o root -g root -m 0644 "$t" "$FW_SETTINGS"
  settings_ok=1 fw_changed=1
  done_ "wrote $FW_SETTINGS"
fi
if (( settings_ok )); then
  # What the rules will treat as the LAN, the host's resolvers and its gateway (runbook step 2).
  sets="$(awk '$1 == "set" && $2 ~ /^(lan4|lan6|dns4|dns6|gw4)$/ { n = $2 }
               n && /elements = / { sub(/.*elements = \{ */, ""); sub(/ *\}.*/, ""); printf "    %-5s %s\n", n, $0; n = "" }' <<<"$fw_ruleset")"
  if [[ -n "$sets" ]]; then note "the firewall will use (check that your LAN and router are in them):"; printf '%s\n' "$sets"; fi
  if [[ -n "$fw_warnings" ]]; then
    note "firewall.sh says:"
    while IFS= read -r line; do note "  $line"; done <<<"$fw_warnings"
  fi
fi

need_fw=0
for f in "${FW_FILES[@]:0:3}"; do
  read -r src dest m <<<"$f"
  same_install "$fw_new/${src//\//_}" "$dest" "$m" || need_fw=1
done
if [[ "$mode" == apply && $need_fw -eq 1 && ! -e "$FW_BIN" ]]; then
  ask "Install and start the host firewall now (deploy/runbooks/firewall.md)?" || die "stopped: firewall not installed"
fi
for f in "${FW_FILES[@]:0:3}"; do
  read -r src dest m <<<"$f"
  install_head "$src" "$dest" "$m"
done

if [[ "$mode" == check ]]; then
  for u in intermission-firewall.service intermission-firewall.timer; do
    if [[ "$(systemctl is-enabled "$u" 2>/dev/null || true)" == enabled ]]; then done_ "$u enabled"; else todo "$u is not enabled"; fi
  done
  if systemctl is-active --quiet intermission-firewall.timer; then done_ "the timer runs"; else todo "intermission-firewall.timer is not running"; fi
  if [[ -x "$FW_BIN" ]] && "$FW_BIN" check; then done_ "firewall loaded"; else todo "the firewall table is not loaded (intermission-firewall check)"; fi
else
  if [[ -e "$DROPIN" ]]; then
    fail_hint="the previous ruleset stays loaded, but Docker will not start at the next boot until this is fixed"
  else
    fail_hint="the Docker drop-in is not installed, so Docker still starts"
  fi
  (( fw_changed == 0 )) || systemctl daemon-reload
  [[ "$(systemctl is-enabled intermission-firewall.service 2>/dev/null || true)" == enabled ]] \
    || { systemctl enable intermission-firewall.service; fw_changed=1; }
  systemctl is-active --quiet intermission-firewall.timer || { systemctl enable --now intermission-firewall.timer; fw_changed=1; }
  if (( fw_changed )) || ! "$FW_BIN" check; then
    systemctl start intermission-firewall.service \
      || die "the firewall did not apply ($fail_hint): journalctl -u intermission-firewall"
  fi
  "$FW_BIN" check || die "the firewall table is not loaded after apply ($fail_hint): journalctl -u intermission-firewall"
  done_ "firewall applied and loaded"
fi
# Last: from now on Docker will not start without the firewall.
read -r src dest m <<<"${FW_FILES[3]}"
install_head "$src" "$dest" "$m"
if [[ "$mode" == apply ]] && (( fw_changed )); then systemctl daemon-reload; changed=1; fi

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
if [[ "$mode" == apply ]] && (( changed && missing == 0 )); then
  printf '  %s [y/N] ' "Send a test alert to your phone now?" >&2
  if read -r a && [[ "$a" == [yY] || "$a" == [yY][eE][sS] ]]; then
    compose --profile monitoring exec -T alertmanager amtool --alertmanager.url=http://127.0.0.1:9093 \
      alert add RunbookTest severity=warn '--annotation=summary=Test alert from deploy/host-setup.sh'
    note "sent: 'Intermission firing: RunbookTest' should arrive within a minute, and"
    note "'Intermission resolved: RunbookTest' 5 to 10 minutes later."
  else
    echo >&2
  fi
fi

if [[ "$mode" == check ]]; then
  echo
  (( missing == 0 )) || { echo "$missing step(s) not done: run sudo RECS_DATA_DIR=$DATA_ROOT deploy/host-setup.sh"; exit 1; }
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
