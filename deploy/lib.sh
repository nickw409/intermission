# Shared helpers for the deploy scripts. Source it; don't run it.
# shellcheck shell=bash

set -Eeuo pipefail
umask 077
# Fail loudly: name the script and line of any command that fails.
trap 'printf "%s ERROR: %s:%s: command failed (exit %s): %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${BASH_SOURCE[0]:-$0}" "$LINENO" "$?" "$BASH_COMMAND" >&2' ERR

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(cd "$DEPLOY_DIR/.." && pwd)"
ENV_FILE="${RECS_ENV_FILE:-$DEPLOY_DIR/.env}"
# Deploy history (last 5 SHAs, release.sh). Overridable so test drills never touch the real one.
# shellcheck disable=SC2034  # read by release.sh, which sources this file
HISTORY_FILE="${RECS_HISTORY_FILE:-$DEPLOY_DIR/history}"
# While this file exists, auto-release.sh deploys nothing. It holds the reasons. Scripts only add to
# it: the owner deletes it. Next to the history: the deploy user can write there (data/ops is root's).
AUTO_PAUSE_FILE="$(dirname "$HISTORY_FILE")/auto-release.paused"
# release.sh writes this just before the switch and removes it when a version has passed the smoke
# test (the new one, or the one it rolled back to). Left behind, it means that a release died half-way
# or left the site broken, although TAG may name the new version: auto-release.sh then pauses.
# shellcheck disable=SC2034  # read by release.sh and auto-release.sh
UNFINISHED_FILE="$(dirname "$HISTORY_FILE")/release.unfinished"
COMPOSE_FILE="$DEPLOY_DIR/compose.yaml"
IMAGES=(api model train web backup)
# TAG in a fresh deploy/.env (copied from .env.example): no image set has been deployed yet.
# release.sh treats it like an empty TAG and rewrites it on the first deploy.
TAG_PLACEHOLDER=0000000

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
# die_temporary: like die, for a failure that changed nothing and will probably pass by itself (GitHub
# or the registry unreachable, another operation holding the lock): exit 75, sysexits.h's
# EX_TEMPFAIL. An unattended caller may try again later, but must alert if that goes on for hours: not
# every lasting cause can be told apart. Exit 1 needs a person.
die_temporary() { log "ERROR (temporary): $*"; exit 75; }

# limit SECONDS CMD [ARG...]: run an external command (not a shell function) for at most SECONDS,
# then stop it and what it started (TERM, KILL 10 s later). Exit status: CMD's, or 124 (137 if it
# took the KILL) past the limit. From a terminal, --foreground keeps Ctrl-C working; then only CMD
# itself is signalled. CMD does not inherit the lock's descriptor (acquire_lock): whatever outlives
# the limit must not keep the lock.
limit() {
  local seconds="$1" opts=(--kill-after=10)
  shift
  [[ ! -t 0 ]] || opts+=(--foreground)
  timeout "${opts[@]}" "$seconds" "$@" 9>&-
}
# timed_out STATUS: whether limit's exit status means the time ran out.
timed_out() { [[ "$1" == 124 || "$1" == 137 ]]; }
# The limit for calls that normally answer at once (docker ps, inspect, logs, rm; git fetch): long
# enough for a busy Pi, short enough that a stuck Docker daemon cannot hold up a rollback for long.
QUICK_LIMIT="${RECS_QUICK_TIMEOUT:-120}"
# require_limits: every time limit set in the environment is a whole number of seconds above 0.
# release.sh asks first: `timeout` would refuse a bad one only after the switch, rollback included.
require_limits() {
  local v
  for v in RECS_QUICK_TIMEOUT RECS_FETCH_TIMEOUT RECS_VERIFY_TIMEOUT RECS_CHECK_TIMEOUT RECS_UP_TIMEOUT RECS_SMOKE_TIMEOUT; do
    [[ -z "${!v:-}" || "${!v}" =~ ^[1-9][0-9]*$ ]] || die "$v must be a whole number of seconds above 0, not '${!v}'"
  done
}

# docker_denied OUTPUT: OUTPUT is Docker's "permission denied" error for the daemon socket (this
# user is neither root nor in the docker group), as opposed to any other Docker or registry error.
docker_denied() { [[ "$1" == *"permission denied"*[Dd]ocker* ]]; }

# run_as_deploy_user CMD [ARG...]: the deploy scripts run as the deploy user, whose jobs (nightly,
# backup) must keep reading deploy/.env, deploy/history and data/ops/. Run them as that user
# (`sudo -u deploy -H deploy/release.sh`, or from its own shell). As a safety net, CMD re-runs as
# that user through sudo in two cases:
#   - started as root (`sudo deploy/release.sh`, #156): root reaches Docker directly, and a root
#     run leaves root-owned, mode 0600 files the deploy user's jobs cannot read. Root needs no
#     password. With no deploy user on the host (a dev machine, the integration drill) it runs as
#     root, unless the checkout belongs to another user (a deploy user under another name: set
#     RECS_DEPLOY_USER) and RECS_RELEASE_CHECKOUT is not off (release.sh moves the checkout;
#     build.sh adds worktrees to it).
#   - started by a user Docker refuses with "permission denied" (an admin account outside the
#     docker group, #155); sudo still asks for the password and applies its own policy. Any other
#     Docker error is left for the real command to report.
# Root still sources this file from the checkout before the switch: starting as the deploy user
# avoids even that.
#
# The deploy user is RECS_DEPLOY_USER (default deploy). It must exist, not be root (so the re-run
# cannot loop) and be in the docker group. sudo resets the environment, so overrides would not
# reach the re-run: it stops instead when one is set that the scripts or compose read
# (dropped_overrides), naming them. They name daemons, projects, files, directories and limits,
# and the re-run would quietly use deploy/.env's or the defaults.
run_as_deploy_user() {
  local out owner user="${RECS_DEPLOY_USER:-deploy}"
  [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "RECS_DEPLOY_USER '$user' is not a user name"
  if [[ "$(id -u)" == 0 ]]; then
    if ! id -u -- "$user" >/dev/null 2>&1; then
      # No deploy user: a dev machine or the drill. A named one that is missing is a mistake.
      [[ -z "${RECS_DEPLOY_USER:-}" ]] || die "running as root, and there is no user $user on this host to re-run as (RECS_DEPLOY_USER)"
      if checkout_managed && [[ "$(stat -c %u "$REPO_DIR")" != 0 ]]; then
        owner="$(stat -c %U "$REPO_DIR")"
        die "running as root, there is no user $user, and the checkout $REPO_DIR belongs to $owner: run this as $owner (or set RECS_DEPLOY_USER=$owner); as root it would leave files $owner's jobs cannot read"
      fi
      return 0
    fi
    reexec_as "$user" "running as root" "running as root; re-running as $user (sudo -u $user), so its files stay $user's" "$@"
  fi
  out="$(limit "$QUICK_LIMIT" docker version --format '{{.Server.Version}}' 2>&1)" && return 0
  docker_denied "$out" || return 0
  if [[ "$(id -un)" == "$user" ]]; then
    die "$user cannot reach the Docker daemon (permission denied): add $user to the docker group, then log in again"
  fi
  id -u -- "$user" >/dev/null 2>&1 || die "cannot reach the Docker daemon (permission denied), and there is no user $user on this host to re-run as (RECS_DEPLOY_USER)"
  reexec_as "$user" "cannot reach the Docker daemon (permission denied)" "no Docker access as $(id -un); re-running as $user (sudo -u $user)" "$@"
}

# reexec_as USER WHY LOGLINE CMD [ARG...]: run_as_deploy_user's switch. USER exists; refuse (WHY
# starts each message) unless it is not root, is in the docker group and no override that sudo
# would drop is set; then exec CMD as USER.
reexec_as() {
  local user="$1" why="$2" line="$3" dropped=() either=""
  shift 3
  [[ "$(id -u)" == 0 ]] || either=" either" # this caller cannot reach Docker either
  [[ "$(id -u -- "$user")" != 0 ]] || die "RECS_DEPLOY_USER must not be root: run this as the deploy user"
  [[ " $(id -nG -- "$user" 2>/dev/null) " == *" docker "* ]] \
    || die "$why, and $user is not in the docker group${either}: add it (usermod -aG docker $user) and run this as $user"
  read -ra dropped <<<"$(dropped_overrides | tr '\n' ' ')"
  if ((${#dropped[@]})); then
    die "$why with ${dropped[*]} set: sudo -u $user would drop them; run this as $user yourself (sudo -u $user -H env NAME=value ...)"
  fi
  log "$line"
  exec sudo -u "$user" -H -- "$@"
}

# dropped_overrides: the exported names, one per line, that a sudo re-run would drop although the
# scripts or compose read them: DOCKER_HOST, DOCKER_CONTEXT, COMPOSE_*, TAG, RECS_* (except
# RECS_DEPLOY_USER, which picks the user), what compose.yaml interpolates (MODEL_*, TRAIN_*,
# TMDB_API_KEY, GRAFANA_*, NODE_EXPORTER_*) and smoke.sh's SMOKE_*. deploy/tests/test_lib.sh
# checks that every ${NAME} in compose*.yaml and smoke.sh is covered.
dropped_overrides() {
  local v
  for v in $(compgen -e); do
    case "$v" in
      RECS_DEPLOY_USER) ;;
      DOCKER_HOST | DOCKER_CONTEXT | TAG | TMDB_API_KEY | COMPOSE_* | RECS_* | MODEL_* | TRAIN_* \
        | GRAFANA_* | NODE_EXPORTER_* | SMOKE_*) echo "$v" ;;
    esac
  done
}

# require_env_file: the env file exists, is private (forced to 0600) and holds no placeholder
# secrets from .env.example. Every script calls it before starting or running any container.
require_env_file() {
  [[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found: copy deploy/.env.example to deploy/.env and fill it in"
  local mode
  mode="$(stat -c %a "$ENV_FILE")"
  if [[ "$mode" != 600 && "$mode" != 400 ]]; then
    chmod 600 "$ENV_FILE" || die "$ENV_FILE is mode $mode and could not be made 0600"
    log "WARNING: $ENV_FILE was mode $mode; set to 0600 (it holds secrets)"
  fi
  # Placeholders: any value starting with change-me (the .env.example convention). Only the
  # key names are printed, never values.
  local placeholders
  placeholders="$(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=["'\'']\{0,1\}change-me.*/\1/p' "$ENV_FILE" | sort -u | tr '\n' ' ')"
  [[ -z "$placeholders" ]] || die "placeholder values in $ENV_FILE for: ${placeholders% }; set real secrets first"
}

# acquire_lock NAME [WAIT_SECONDS]: take the one lock shared by release, backup, nightly and
# restore-drill, so they never run over each other. Waits up to WAIT_SECONDS (default 3600),
# then fails (temporary, exit 75) naming the holder. Scripts started by a holder (nightly ->
# backup.sh) inherit it.
acquire_lock() {
  local name="$1" wait="${2:-3600}" lock="${RECS_LOCK_FILE:-$DEPLOY_DIR/ops.lock}" rc=0
  [[ -n "${INTERMISSION_LOCK_HELD:-}" ]] && return 0
  exec 9<>"$lock"
  flock -w "$wait" 9 || rc=$?
  ((rc <= 1)) || die "$name: flock failed (exit $rc)"  # 1: the wait ran out; others: a real error
  if ((rc)); then
    die_temporary "$name: another deploy operation is running ($(cat "$lock" 2>/dev/null || echo unknown)); waited ${wait}s"
  fi
  printf '%s pid %s since %s\n' "$name" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$lock"
  export INTERMISSION_LOCK_HELD="$name"
}

# env_get KEY: value of KEY in the env file (last assignment wins), empty if unset.
env_get() {
  local key="$1"
  [[ -f "$ENV_FILE" ]] || return 0
  sed -n "s/^${key}=//p" "$ENV_FILE" | tail -n 1
}

# running_tag: the image set deployed now, from TAG in the env file; empty when nothing is
# deployed yet (no TAG, or exactly TAG_PLACEHOLDER). A placeholder while deploy/history lists a
# deploy means the env file was re-created on a host that already runs a version: stop rather than
# call it a first deploy, which would skip the "older than running" check and the rollback target.
running_tag() {
  local tag last
  tag="$(env_get TAG)"
  if [[ "$tag" == "$TAG_PLACEHOLDER" ]]; then
    if [[ -s "$HISTORY_FILE" ]]; then
      last="$(tail -n 1 "$HISTORY_FILE" | cut -d' ' -f1)"
      die "TAG in $ENV_FILE is the .env.example placeholder, but $HISTORY_FILE shows $last was deployed: set TAG=$last (the version running now) and run again"
    fi
    log "TAG is the .env.example placeholder: nothing deployed yet (first deploy)"
    tag=""
  fi
  printf '%s\n' "$tag"
}

# env_set KEY VALUE: replace (or append) KEY=VALUE in the env file atomically, keeping mode 0600.
env_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "$ENV_FILE.XXXXXX")"
  if grep -q "^${key}=" "$ENV_FILE"; then
    awk -v k="$key" -v v="$value" 'BEGIN{FS=OFS="="} $1==k {print k "=" v; next} {print}' "$ENV_FILE" > "$tmp"
  else
    cat "$ENV_FILE" > "$tmp"
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$ENV_FILE"
}

# compose ARGS...: docker compose for the production project. `RECS_COMPOSE_LIMIT=<seconds>
# compose ...` stops it after that long (limit).
compose() {
  local run=()
  [[ -z "${RECS_COMPOSE_LIMIT:-}" ]] || run=(limit "$RECS_COMPOSE_LIMIT")
  "${run[@]}" docker compose --project-directory "$DEPLOY_DIR" --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"
}

# short_sha REF: 7-character SHA of a commit that exists in this repository. Images loaded
# from a CI artifact still need their commit fetched first (git fetch), so a tag always maps
# to source that can be inspected and rebuilt.
short_sha() {
  local ref="$1" sha
  sha="$(git -C "$REPO_DIR" rev-parse --verify --quiet --end-of-options "${ref}^{commit}")" \
    || die "unknown commit '$ref' (git fetch first?)"
  printf '%s\n' "${sha:0:7}"
}

# The checkout's files are part of a release: compose.yaml, the Caddyfile, the alert rules and the
# monitoring config are read from the working tree, so release.sh puts the deployed commit's
# files in place with every deploy and rollback (detached HEAD at that commit). So a commit on
# main configures the host as well as choosing its images: release.sh checks out commits on
# origin/main only. Only the deploy drill turns this off (RECS_RELEASE_CHECKOUT=off): it runs
# from a developer's checkout.
checkout_managed() { [[ "${RECS_RELEASE_CHECKOUT:-on}" != off ]]; }

# git_repo ARGS...: git in the checkout, without hooks (a commit that adds one must not get it
# run by the checkout that brings it in) and without replace refs (a full id means that commit).
git_repo() { GIT_NO_REPLACE_OBJECTS=1 git -c core.hooksPath=/dev/null -C "$REPO_DIR" "$@"; }

# git_fetch: update origin's refs, within QUICK_LIMIT (a stalled connection has no limit of its own,
# and release.sh holds ops.lock meanwhile). Exit 1: failed, probably the network. 2: a local
# problem that will not pass by itself (disk full, permissions, a leftover lock file).
git_fetch() {
  local out
  out="$(LC_ALL=C limit "$QUICK_LIMIT" git -c core.hooksPath=/dev/null -C "$REPO_DIR" fetch --quiet origin 2>&1)" && return 0
  printf '%s\n' "$out" >&2
  if grep -Eqi 'no space left|permission denied|insufficient permission|unable to create|cannot lock ref' <<<"$out"; then
    return 2
  fi
  return 1
}

# checkout_conflicts GIT DIR FROM TO: print what of work tree DIR checking out commit TO over
# commit FROM would replace or delete although FROM does not track it, or that git status does
# not show. git refuses to overwrite an untracked file, but silently replaces or deletes an
# ignored one, and deploy/.env, deploy/history and the data are ignored. GIT is the git command
# to use (a function such as git_repo); FROM is HEAD. It covers:
#   - a file TO adds where one is already there (TO may add it under a path FROM tracks as a
#     file or symlink: git replaces that path, so nothing there is untracked);
#   - a file TO adds under a path that is an untracked file or symlink (git deletes it to make
#     the directory, or would follow the link);
#   - a tracked directory TO turns into a file while it holds untracked files;
#   - local edits hidden from git status (skip-worktree, assume-unchanged), which a checkout loses.
# A git command that fails is reported too, never read as "nothing in the way".
checkout_conflicts() {
  local gitf="$1" dir="$2" from="$3" to="$4" p q t list flags out replaced
  list="$(mktemp)" flags="$(mktemp)"
  if ! "$gitf" diff -z --name-only --no-renames --diff-filter=A "$from" "$to" > "$list" \
     || ! "$gitf" ls-files -v -z > "$flags"; then
    rm -f "$list" "$flags"; printf '%s\n' "(git failed: cannot tell what is in the way)"; return 0
  fi
  while IFS= read -r -d '' p; do
    [[ "$p" == S\ * || "$p" == [a-z]\ * ]] && printf '%s\n' "${p#? } (local change hidden from git status)"
  done < "$flags"
  while IFS= read -r -d '' p; do
    if [[ "$("$gitf" cat-file -t "$from:$p" 2>/dev/null)" == tree ]]; then
      out="$("$gitf" ls-files --others -- ":(literal)$p")" || out="(git ls-files failed)"
      [[ -z "$out" ]] || printf '%s\n' "$p/"
      continue
    fi
    # Parents, from the nearest up to the first one FROM tracks.
    q="$p" replaced=0
    while [[ "$q" == */* ]]; do
      q="${q%/*}"
      t="$("$gitf" cat-file -t "$from:$q" 2>/dev/null || true)"
      [[ "$t" == tree ]] && break
      if [[ -n "$t" ]]; then replaced=1; break; fi   # a tracked file or symlink: git replaces it
      if [[ -L "$dir/$q" || ( -e "$dir/$q" && ! -d "$dir/$q" ) ]]; then printf '%s\n' "$q"; replaced=1; break; fi
    done
    (( replaced )) && continue
    if [[ -e "$dir/$p" || -L "$dir/$p" ]]; then printf '%s\n' "$p"; fi
  done < "$list"
  rm -f "$list" "$flags"
}

# require_clean_checkout: release.sh may move the checkout: this user owns it (git refuses
# another user's repository) and no tracked file has local changes, staged or not (a checkout
# would lose them, or refuse halfway through a deploy).
require_clean_checkout() {
  checkout_managed || { log "WARNING: RECS_RELEASE_CHECKOUT=off: the checkout is not moved, compose uses its files as they are"; return 0; }
  local owner me dirty
  owner="$(stat -c %U "$REPO_DIR")" me="$(id -un)"
  [[ "$owner" == "$me" ]] \
    || die "the checkout $REPO_DIR belongs to $owner, but release.sh runs as $me and moves it to the commit it deploys: sudo chown -R $me: $REPO_DIR"
  dirty="$(git_repo status --porcelain --untracked-files=no)" || die "git status failed in $REPO_DIR"
  [[ -z "$dirty" ]] \
    || die "the checkout has local changes to tracked files, and release.sh replaces them with the deployed commit's; commit or discard them (git status), nothing deployed:
$dirty"
}

# require_checkout_ok SHA [HINT]: release.sh may check out commit SHA (a full id): it is on
# origin/main, and nothing untracked is in its way (checkout_conflicts). HINT ends the message.
require_checkout_ok() {
  checkout_managed || return 0
  local sha="$1" hint="${2:-nothing deployed}" in_way
  git_repo merge-base --is-ancestor "$sha" refs/remotes/origin/main 2>/dev/null \
    || die "${sha:0:7} is not on origin/main (git fetch?): release.sh checks out its compose and config files, so it deploys commits on main only; $hint"
  in_way="$(checkout_conflicts git_repo "$REPO_DIR" HEAD "$sha" | paste -sd' ')"
  [[ -z "$in_way" ]] \
    || die "checking out ${sha:0:7} would replace or delete files the checkout does not track (untracked or ignored): $in_way; move them away first; $hint"
}

# checkout_commit SHA [--force]: put commit SHA's files (a full id) in the working tree, detached,
# with a 022 umask: lib.sh's 077 would leave the config the containers mount unreadable to them.
# Nothing to do when HEAD is already there, except with --force (a rollback: whatever a failed
# checkout or deploy left in the tree is put back to SHA's). Returns non-zero on failure (it runs
# inside deploy's `if`).
checkout_commit() {
  checkout_managed || return 0
  local sha="$1" force_opt=() head
  [[ "${2:-}" == --force ]] && force_opt=(--force)
  local in_way
  head="$(git_repo rev-parse HEAD)" || return 1
  [[ "$head" != "$sha" || ${#force_opt[@]} -gt 0 ]] || return 0
  # Again here, against the tree as it is now (a rollback leaves another commit's tree): --force
  # overwrites untracked files too.
  in_way="$(checkout_conflicts git_repo "$REPO_DIR" HEAD "$sha" | paste -sd' ')"
  [[ -z "$in_way" ]] || { log "not checking out ${sha:0:7}: it would replace or delete untracked files: $in_way"; return 1; }
  (umask 022; git_repo -c advice.detachedHead=false checkout --quiet "${force_opt[@]}" --detach "$sha") \
    || { log "git checkout ${sha:0:7} failed (HEAD still at ${head:0:7})"; return 1; }
  log "checkout: ${head:0:7} -> ${sha:0:7} (the compose and config files of the deployed commit)"
}

# images_present TAG: whether the whole image set is loaded. Exit 1: an image is missing. 2: Docker did
# not answer in time, so nobody knows.
images_present() {
  local tag="$1" name rc
  for name in "${IMAGES[@]}"; do
    rc=0
    limit "$QUICK_LIMIT" docker image inspect "intermission-$name:$tag" >/dev/null 2>&1 || rc=$?
    ! timed_out "$rc" || return 2
    ((rc == 0)) || return 1
  done
}

# The GitHub repository whose CI and published images release.sh trusts.
GITHUB_REPO="nickw409/intermission"
# The workflows that gate a release: every push to main must pass both. release.yml's push run
# also publishes and signs the image set (its publish jobs run on every push to main once the
# gates pass), so a successful one means a signed set exists; fetch-images.sh still verifies it.
# Other workflows (the scheduled security scan, which attaches to whatever main's head is) and
# check runs posted by other apps do not count.
GATE_WORKFLOWS=".github/workflows/ci.yml .github/workflows/release.yml"

# commit_green SHA: whether the latest push-triggered run on main of every GATE_WORKFLOWS
# workflow for SHA completed successfully. GitHub's public Actions API, no credentials (60
# requests an hour per IP; one per call). Exit 0: green. 1: not (reason logged). 2: the API could
# not be asked or answered something unreadable. 3: too many runs to decide (will not pass by itself).
commit_green() {
  local sha="$1" json reason rc=0
  json="$(curl -fsS --max-time 15 -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$GITHUB_REPO/actions/runs?head_sha=$sha&event=push&branch=main&per_page=100" 2>&1)" \
    || { log "GitHub API request for ${sha:0:7} failed: $(printf '%s' "${json:0:200}" | tr -cd '[:print:]')"; return 2; }
  reason="$(python3 -c '
import json, sys
sha, gates = sys.argv[1], sys.argv[2].split()
def clean(x):  # API text goes into logs: printable characters only
    return "".join(c for c in str(x) if c.isprintable())[:80]
try:
    d = json.loads(sys.stdin.read())
    runs = d["workflow_runs"]
except Exception as e:
    print("unreadable API response: %s" % clean(e)); sys.exit(2)
if d.get("total_count", len(runs)) > len(runs):
    print("more workflow runs than one page"); sys.exit(3)  # cannot decide: stop, never skip back
problems = []
for path in gates:
    mine = [r for r in runs if r.get("path") == path and r.get("head_sha") == sha
            and r.get("event") == "push" and r.get("head_branch") == "main"]
    name = path.rsplit("/", 1)[-1]
    if not mine:
        problems.append("%s has not run" % name); continue
    r = max(mine, key=lambda r: r["id"])  # the newest run; re-runs update it in place
    if r.get("status") != "completed":
        problems.append("%s still running" % name)
    elif r.get("conclusion") != "success":
        problems.append("%s %s" % (name, clean(r.get("conclusion"))))
if problems:
    print("; ".join(problems)); sys.exit(1)
' "$sha" "$GATE_WORKFLOWS" <<<"$json")" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1 | 3) log "${sha:0:7}: $reason"; return "$rc" ;;
    *) log "${sha:0:7}: $reason"; return 2 ;;
  esac
}

# latest_green_main: print the newest commit on origin/main (first parent, after a git fetch)
# that commit_green accepts, looking back at most 20 commits. Dies if none qualifies, or if the
# API cannot be asked: it never falls back to an older commit because of an API failure.
latest_green_main() {
  local sha rc=0 shas
  git_fetch || rc=$?
  ((rc != 2)) || die "git fetch failed, and not because of the network (above)"
  ((rc == 0)) || die_temporary "git fetch failed"
  shas="$(git_repo rev-list --first-parent --max-count=20 refs/remotes/origin/main)" \
    || die "cannot list commits on origin/main"
  for sha in $shas; do
    rc=0
    commit_green "$sha" || rc=$?
    case "$rc" in
      0) printf '%s\n' "$sha"; return 0 ;;
      1) ;;
      3) die "cannot tell from GitHub's answer whether ${sha:0:7} passed CI; deploy a SHA explicitly" ;;
      *) die_temporary "cannot check CI status on GitHub; deploy a SHA explicitly or retry later" ;;
    esac
  done
  die "none of the last 20 commits on origin/main passed ci.yml and release.yml"
}

# moves_forward NEW PREVIOUS: whether deploying commit NEW keeps or advances PREVIOUS (the running
# TAG): PREVIOUS is NEW or an ancestor of it. Exit 0: yes, or nothing runs yet (empty PREVIOUS).
# 1: NEW is older than PREVIOUS or on another line of history. 2: PREVIOUS is not exactly one
# commit in this repository, so it cannot be decided (fail closed).
moves_forward() {
  local new="$1" prev
  [[ -n "${2:-}" ]] || return 0
  prev="$(commit_id "$2")" || return 2
  local rc=0
  git -C "$REPO_DIR" merge-base --is-ancestor "$prev" "$new" || rc=$?
  ((rc <= 1)) || return 2  # git itself failed: 1 is its answer "no"
  return "$rc"
}

# require_build_network TAG: die when the host firewall (deploy/firewall.sh) is loaded, or its
# timer is active and would load it again within 15 minutes. It lets no build step out (apt, npm,
# Go modules, CMake fetches all run on Docker's default bridge), so a local build would only fail
# part-way (#183). `firewall.sh apply` leaves its state file in /run (the default path: the
# deploy user cannot read root's settings), and `remove` deletes it.
require_build_network() {
  local state="${RECS_FW_STATE:-/run/intermission-firewall.nft}" why
  if [[ -e "$state" ]]; then
    why="the host firewall is loaded ($state) and gives build steps no way out"
  # Without systemd (WSL, CI containers) systemctl fails: the build may go on. The state file
  # above is the main check; this one catches a firewall removed by hand with its timer running.
  elif command -v systemctl >/dev/null && systemctl is-active --quiet intermission-firewall.timer 2>/dev/null; then
    why="the host firewall's timer is active and would load the firewall again part-way through the build"
  else
    return 0
  fi
  die "images for $1 cannot be built on this host: $why." \
    "If they are published and the registry was only unreachable, run deploy/release.sh <sha> again;" \
    "otherwise publish them by re-running the release workflow for this commit on GitHub, then run" \
    "deploy/release.sh <sha> (deploy/runbooks/deploy.md, \"Local builds under the host firewall\")"
}

# obtain_images COMMIT [--verified-only]: make intermission-*:<sha7> present. Order: already
# loaded (trusted as is: only the docker group, which is root-equivalent, can load images; not
# with --verified-only, which fetches and verifies every time: what is already here costs a manifest
# request each, and the tags then name the verified images, not a local build's); else
# the CI-published set from GHCR, verified (fetch-images.sh); else, only when nothing is
# published, a local build (build.sh). With --verified-only there is no local build: the images
# must come from the registry and pass verification. An image that is published but fails
# verification stops the release: that is a security event, not a missing build. Logs which path
# it took. Dies if images are still missing. The fetch may take RECS_FETCH_TIMEOUT seconds (default
# 1800: the whole set over a home connection); past that it stops, with no local build. A refusal
# counts even if the time runs out while fetch-images.sh cleans up after it: it leaves a mark first.
obtain_images() {
  local tag rc=0 verified_only=0 refused
  [[ "${2:-}" == --verified-only ]] && verified_only=1
  tag="$(short_sha "$1")"
  if [[ $verified_only -eq 0 ]] && images_present "$tag"; then
    log "images for $tag: already present locally"
    return 0
  fi
  refused="$(mktemp)"
  INTERMISSION_REFUSED_FILE="$refused" limit "${RECS_FETCH_TIMEOUT:-1800}" "$DEPLOY_DIR/fetch-images.sh" "$1" || rc=$?
  [[ ! -s "$refused" ]] || rc=3
  rm -f "$refused"
  ! timed_out "$rc" || die_temporary "images for $tag: fetching them took more than ${RECS_FETCH_TIMEOUT:-1800} s; nothing deployed"
  case "$rc" in
    0) job_status image_verify 0
       job_status image_check 0
       log "images for $tag: pulled from the registry and verified" ;;
    2) if [[ $verified_only -eq 1 ]]; then
         die_temporary "images for $tag: not available from the registry, and this release only deploys verified registry images (name the SHA to allow a local build)"
       fi
       require_build_network "$tag"
       log "images for $tag: not available from the registry; building locally (deploy/build.sh)"
       "$DEPLOY_DIR/build.sh" "$1" ;;
    3) job_status image_verify 1
       job_status image_check 0
       die "images for $tag: REFUSED, the published images failed signature verification. Nothing was deployed and nothing will be built. See deploy/runbooks/deploy.md, \"Images from the registry\"" ;;
    4) job_status image_check 1
       die_temporary "images for $tag: their signatures could not be checked, Sigstore or the registry did not answer; nothing deployed" ;;
    *) die "images for $tag: fetch-images.sh failed (exit $rc)" ;;
  esac
  images_present "$tag" || die "images for $tag are still missing"
}

# wait_healthy URL HOST SECONDS: poll URL until it returns 200.
wait_healthy() {
  local url="$1" host="$2" deadline=$((SECONDS + $3))
  until curl -fs -o /dev/null --max-time 3 -H "Host: $host" "$url"; do
    (( SECONDS < deadline )) || return 1
    sleep 2
  done
}

# alert_names ORIGIN: the alert names the rules API of the Prometheus at ORIGIN
# (http://host:port) reports, one per line, sorted (an alerting rule's object has "name" right
# before "query"; a group's has "file" instead).
alert_names() {
  local json
  json="$(curl -q -fs --noproxy '*' --max-time 3 "$1/api/v1/rules?type=alert")" || return 1
  { grep -o '"name":"[^"]*","query"' <<<"$json" || true; } | sed 's/^"name":"\(.*\)","query"$/\1/' | sort -u
}

# rule_file_alerts DIR: the alert names in DIR/*.yml, one per line, sorted. Each rule is written
# `- alert: Name` on a line of its own; deploy/tests/check_compose.py holds the files to that.
rule_file_alerts() {
  { cat "$1"/*.yml 2>/dev/null || true; } \
    | sed -nE 's/^[[:space:]]*-[[:space:]]+alert:[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*$/\1/p' | sort -u
}

# monitoring_id SERVICE: the id of SERVICE's container in the monitoring profile, in any state;
# nothing if there is none. Fails, saying why, if compose fails, lists more than one (a leftover,
# say from an interrupted recreate or a scale-up: `rm -sf SERVICE`, then `up -d`, leaves one; the
# data is in a named volume, which rm keeps), or prints something that is not an id.
monitoring_id() {
  local ids
  ids="$(RECS_COMPOSE_LIMIT="$QUICK_LIMIT" compose --profile monitoring ps -a -q "$1")" || { log "docker compose ps -q $1 failed"; return 1; }
  if [[ "$ids" == *$'\n'* ]]; then
    log "more than one $1 container: $(tr '\n' ' ' <<<"$ids" | tr -cd '0-9a-f '); remove them with \`docker compose --profile monitoring rm -sf $1\`, then run \`docker compose --profile monitoring up -d\`"
    return 1
  fi
  [[ -z "$ids" || "$ids" =~ ^[0-9a-f]{12,64}$ ]] || { log "docker compose ps -q $1 printed no container id"; return 1; }
  printf '%s\n' "$ids"
}

# container_addr ID NETWORK: the IPv4 address container ID has on its compose project's network
# NETWORK (the network named exactly <project>_NETWORK, the project read from the container's
# com.docker.compose.project label, which is how compose found it), if the container is running.
# Otherwise prints why and exits 1. The check talks to that address, not to a published loopback
# port: a container's address on a Docker bridge belongs to that container alone, so the answers
# come from it.
container_addr() {
  local line status project rest kv want addr="" found=0
  # shellcheck disable=SC2016  # a Go template, not shell variables
  line="$(limit "$QUICK_LIMIT" docker inspect --type container \
    -f '{{.State.Status}} {{index .Config.Labels "com.docker.compose.project"}}{{range $k, $v := .NetworkSettings.Networks}} {{$k}}={{$v.IPAddress}}{{end}}' "$1" 2>/dev/null)" \
    || { echo "cannot be inspected (gone?)"; return 1; }
  read -r status project rest <<<"$line"
  [[ "$status" == running ]] || { echo "is not running (status ${status:-unknown})"; return 1; }
  [[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "has no compose project label"; return 1; }
  want="${project}_$2"
  for kv in $rest; do
    if [[ "${kv%%=*}" == "$want" ]]; then
      found=$((found + 1))
      addr="${kv#*=}"
    fi
  done
  ((found <= 1)) || { echo "is on network $want more than once"; return 1; }
  [[ "$addr" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "has no IPv4 address on network $want"; return 1; }
  printf '%s\n' "$addr"
}

# refresh_monitoring: after a successful release, whose files are checked out, bring a running
# monitoring profile in line with them (#190). release.sh restarts only caddy, api and model;
# Prometheus and Alertmanager read their config and rules only when they start, and a checkout
# replaces those files with new ones, so a running container keeps the old ones. Which files a
# running one has cannot be told from the previous release (it may have missed a refresh), so
# every release recreates both: `--profile monitoring up -d` (starts new services, recreates
# changed ones), then `--force-recreate prometheus alertmanager`, then wait
# (RECS_MONITORING_WAIT seconds, default 180) until both run, Alertmanager is ready and
# Prometheus reports exactly the alerts of deploy/alerts/*.yml. The containers must be new ones
# (ids other than before the recreate), and the answers must come from them: each is asked at
# its own address on its compose network (Prometheus on `monitoring`, Alertmanager on
# `alerts`), never through the loopback ports. Returns non-zero, saying why, if any step fails.
# Nothing happens if Prometheus is neither running nor restarting (the profile is optional; a
# stopped one was stopped on purpose).
refresh_monitoring() {
  local wait="${RECS_MONITORING_WAIT:-180}" present want got diff deadline
  local old_prom old_am prom_id am_id prom_addr am_addr
  [[ "$wait" =~ ^[0-9]+$ ]] || { log "RECS_MONITORING_WAIT must be a number of seconds, not '$wait'"; return 1; }
  present="$(RECS_COMPOSE_LIMIT="$QUICK_LIMIT" compose --profile monitoring ps --status running --status restarting --services)" \
    || { log "docker compose --profile monitoring ps failed: monitoring not refreshed"; return 1; }
  if [[ " $(tr '\n' ' ' <<<"$present") " != *" prometheus "* ]]; then
    log "the monitoring profile is not running: not refreshed"
    return 0
  fi
  if ! old_prom="$(monitoring_id prometheus)" || ! old_am="$(monitoring_id alertmanager)"; then
    log "cannot tell which Prometheus and Alertmanager containers run: monitoring not refreshed"
    return 1
  fi
  log "recreating Prometheus and Alertmanager with this commit's config and rules"
  RECS_COMPOSE_LIMIT="${RECS_UP_TIMEOUT:-600}" compose --profile monitoring up -d || { log "docker compose --profile monitoring up -d failed"; return 1; }
  RECS_COMPOSE_LIMIT="${RECS_UP_TIMEOUT:-600}" compose --profile monitoring up -d --force-recreate --no-deps prometheus alertmanager \
    || { log "recreating Prometheus and Alertmanager failed"; return 1; }
  if ! prom_id="$(monitoring_id prometheus)" || ! am_id="$(monitoring_id alertmanager)" \
    || [[ -z "$prom_id" || -z "$am_id" ]]; then
    log "no Prometheus or Alertmanager container after the recreate"
    return 1
  fi
  if [[ "$prom_id" == "$old_prom" || "$am_id" == "$old_am" ]]; then
    log "Prometheus and Alertmanager were not recreated (same containers as before)"
    return 1
  fi
  want="$(rule_file_alerts "$DEPLOY_DIR/alerts")"
  deadline=$((SECONDS + wait))
  while :; do
    if ! prom_addr="$(container_addr "$prom_id" monitoring)"; then
      diff="Prometheus and Alertmanager are not both running: Prometheus container ${prom_id:0:12} $prom_addr"
    elif ! am_addr="$(container_addr "$am_id" alerts)"; then
      diff="Prometheus and Alertmanager are not both running: Alertmanager container ${am_id:0:12} $am_addr"
    elif ! curl -q -fs --noproxy '*' -o /dev/null --max-time 3 "http://$am_addr:9093/-/ready"; then
      diff="Alertmanager is not ready (container ${am_id:0:12} at $am_addr)"
    elif ! got="$(alert_names "http://$prom_addr:9090")"; then
      diff="no answer from Prometheus (container ${prom_id:0:12} at $prom_addr)"
    else
      diff="$({ diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") || true; } \
        | sed -n 's/^< /missing /p; s/^> /extra /p' | paste -sd' ' | tr -cd '[:alnum:]_ :-')"
      [[ -n "$diff" ]] || { log "monitoring runs this commit's files: Prometheus has its $(grep -c . <<<"$want" || true) alert rules"; return 0; }
      diff="Prometheus does not run this commit's alert rules: $diff"
    fi
    (( SECONDS < deadline )) || { log "monitoring not refreshed within $wait s: $diff"; return 1; }
    sleep 3
  done
}

# data_dir: the host data directory, as compose resolves RECS_DATA_DIR (relative to deploy/).
data_dir() {
  local d="${RECS_DATA_DIR:-$(env_get RECS_DATA_DIR)}"
  d="${d:-../data}"
  [[ "$d" == /* ]] || d="$DEPLOY_DIR/$d"
  printf '%s\n' "$d"
}

# require_data_dirs DIR...: fail unless each data subdirectory exists (otherwise Docker would
# create it owned by root and the non-root containers could not write it).
require_data_dirs() {
  local d base
  base="$(data_dir)"
  for d in "$@"; do
    [[ -d "$base/$d" ]] || die "$base/$d is missing: run sudo deploy/init-data.sh"
  done
}

# check_artifact TAG: ask TAG's recs-model whether it would serve the artifact production's
# CURRENT names (recs-model --check, run as the compose `model-check` service: the model image,
# user and artifacts read-only, no network, no model socket). A shell TAG overrides the env
# file's, so the running services are untouched. Prints the check's version=, git_sha= and
# models= lines on stdout. Exit codes:
#   0  the artifact loads with TAG's recs-model (or the check was skipped: nothing printed)
#   3  that recs-model would refuse the artifact: a retrain is needed first
#   4  there is no CURRENT pointer
#   other: the check could not be run (Docker or compose error, the reason is logged)
# Images built before --check existed (a rollback to an older release) cannot be asked; only for
# them is the check skipped with a warning. Any failure to even start the image stops instead.
# Each run may take RECS_CHECK_TIMEOUT seconds (default 120; it takes about 2). Stopping the docker
# client does not always stop its container, so the containers are named and removed after that.
check_artifact() {
  local help rc=0 seconds="${RECS_CHECK_TIMEOUT:-120}" name="intermission-model-check-$$"
  help="$(TAG="$1" RECS_COMPOSE_LIMIT="$seconds" compose run --rm --no-deps --pull never -T --name "$name" model-check --help 2>&1)" || rc=$?
  if ((rc)); then
    ! timed_out "$rc" || limit "$QUICK_LIMIT" docker rm -f "$name" >/dev/null 2>&1 || true
    log "ERROR: could not start recs-model:$1 to check the artifact:"
    printf '%s\n' "$help" >&2
    return 2
  fi
  if [[ "$help" != *--check* ]]; then
    log "WARNING: recs-model:$1 predates --check; skipping the artifact preflight"
    return 0
  fi
  TAG="$1" RECS_COMPOSE_LIMIT="$seconds" compose run --rm --no-deps --pull never -T --name "$name" model-check || rc=$?
  if timed_out "$rc"; then
    log "ERROR: recs-model:$1 --check was stopped after $seconds s, or killed (exit $rc; 137 can also mean out of memory)"
    limit "$QUICK_LIMIT" docker rm -f "$name" >/dev/null 2>&1 || true
  fi
  return "$rc"
}

# What decides the contents of an artifact: the training code and its configs, plus what builds
# it (dependency pins, compiler flags, the train image). Broad on purpose (all of core/, not just
# the models): an unneeded retrain costs machine time, a missed one leaves the site on a model the
# code has moved past.
TRAINING_PATHS=(core train configs cmake CMakeLists.txt CMakePresets.json deploy/docker/train.Dockerfile)

# commit_id PREFIX: the full id of the one commit whose id starts with PREFIX (7-40 lowercase
# hex), else nothing and exit 1. Looked up as an object id only, so a branch or tag that happens
# to be named like a hex string is never picked instead.
commit_id() {
  local prefix="$1" obj found=""
  [[ "$prefix" =~ ^[0-9a-f]{7,40}$ ]] || return 1
  for obj in $(git -C "$REPO_DIR" rev-parse --disambiguate="$prefix" 2>/dev/null); do
    [[ "$(git -C "$REPO_DIR" cat-file -t "$obj" 2>/dev/null)" == commit ]] || continue
    [[ -z "$found" ]] || return 1  # ambiguous
    found="$obj"
  done
  [[ -n "$found" ]] || return 1
  printf '%s\n' "$found"
}

# training_changed FROM TO: whether TRAINING_PATHS differ between commit FROM (the git_sha an
# artifact was trained at) and commit TO (the release). "Differ", not "newer": on a rollback the
# artifact can be the newer side, and a retrain with the older code is still what matches it.
# Exit 0: they differ, a retrain is recommended; 1: identical; 2: cannot tell (FROM is not
# exactly one commit in this repository, or git failed).
training_changed() {
  local from to rc=0
  from="$(commit_id "$1")" || return 2
  to="$(git -C "$REPO_DIR" rev-parse --verify --quiet --end-of-options "${2}^{commit}")" || return 2
  git -C "$REPO_DIR" diff --quiet "$from" "$to" -- "${TRAINING_PATHS[@]}" || rc=$?
  case "$rc" in
    0) return 1 ;;
    1) return 0 ;;
    *) return 2 ;;
  esac
}

# pause_auto_release REASON: stop the automatic deploys until the owner deletes AUTO_PAUSE_FILE.
pause_auto_release() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >> "$AUTO_PAUSE_FILE" \
    || { log "ERROR: could not write $AUTO_PAUSE_FILE: automatic deploys are NOT paused"; return 1; }
}

# origin_host ORIGIN: host[:port] part of scheme://host[:port].
origin_host() { local o="${1#*://}"; printf '%s\n' "${o%%/*}"; }

# job_status JOB CODE: record a job result for node-exporter's textfile collector
# (alerts: JobFailed, NightlyJobStale, RestoreDrillStale; release.sh's artifact_check and
# artifact_freshness: RetrainRequired, RetrainRecommended; obtain_images' image_verify and image_check:
# ImageVerifyRefused, ImageVerifyUnavailable; auto-release.sh's release: ReleaseFailed, AutoReleaseStale). Never fails the caller.
job_status() {
  local job="$1" code="$2" dir now
  dir="$(data_dir)/ops/textfile"
  now="$(date +%s)"
  {
    mkdir -p "$dir" && chmod 755 "$dir"
    local f="$dir/intermission_job_${job}.prom" prev_ok=0
    if [[ -f "$f" ]]; then
      prev_ok="$(sed -n 's/^intermission_job_last_success_timestamp_seconds{task="[a-z_]*"} //p' "$f")"
    fi
    [[ "$code" == 0 ]] && prev_ok="$now"
    local tmp
    tmp="$(mktemp "$dir/.tmp.XXXXXX")"
    {
      echo "# HELP intermission_job_last_status Exit status of the last run (0 = ok)."
      echo "# TYPE intermission_job_last_status gauge"
      echo "intermission_job_last_status{task=\"$job\"} $([[ "$code" == 0 ]] && echo 0 || echo 1)"
      echo "# HELP intermission_job_last_success_timestamp_seconds Unix time of the last successful run."
      echo "# TYPE intermission_job_last_success_timestamp_seconds gauge"
      echo "intermission_job_last_success_timestamp_seconds{task=\"$job\"} ${prev_ok:-0}"
    } > "$tmp"
    chmod 644 "$tmp"
    mv -f "$tmp" "$f"
  } || log "WARNING: could not write job status for $job"
}
