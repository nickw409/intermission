#!/usr/bin/env bash
# Deploy one image set (spec: "Build and deploy"). Rollback is the same command with an older SHA.
#
#   deploy/release.sh                        # deploy the newest green commit on main (verified
#                                            # registry images only, never a local build)
#   deploy/release.sh <sha>                  # deploy; on smoke failure, roll back automatically
#   deploy/release.sh --no-rollback <sha>    # deploy; on smoke failure, leave it running
#   deploy/release.sh --list                 # the last 5 deployed SHAs (deploy/history;
#                                            # RECS_HISTORY_FILE overrides it, tests only)
#
# Steps: make sure the checkout has no local changes, make sure the images exist (if not: pull and verify the CI-published set with
# fetch-images.sh, or build them from git when that fails), check that the new recs-model
# loads the current model artifact (stop, changing nothing, if not: a retrain is needed), check out
# the commit (detached: compose.yaml, the Caddyfile and the alert rules are read from the working
# tree, so they must be the commit's), set TAG=<sha> in deploy/.env, `docker compose up -d`, wait for /healthz, run deploy/smoke.sh, then record the
# SHA in deploy/history (last 5 kept). If the monitoring profile runs, recreate Prometheus and
# Alertmanager so they run the commit's files too (lib.sh refresh_monitoring). Safe to re-run:
# deploying the running SHA again just re-checks it.
#
# Automatic deploys (auto-release.sh) are paused by a release that fails after the switch, and by
# going back to an older version on purpose: the next tick would deploy the newer one again.
#
# Exit codes:
#   0   deployed (or re-checked)
#   75  probably temporary: nothing changed, and trying again later may work. Another operation holds
#       the lock, the image fetch took too long, or Sigstore did not answer; with no SHA also: GitHub or the registry cannot
#       be reached (with one, a commit or image set it cannot get is exit 1)
#   other (1 unless a command failed unexpectedly): needs a person. Refused before any change, or
#       failed after it (rolled back, or not: the log says), or deployed with monitoring not refreshed
#
# Steps that could hang have a time limit of their own, so one that does fails like any other (after
# the switch: with a rollback). Do not wrap the whole script in `timeout`: killed between the switch
# and the smoke test, it cannot roll back.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# Started as root, or from an account outside the docker group: re-run as the deploy user.
run_as_deploy_user "$DEPLOY_DIR/release.sh" "$@"

# The deploy checks out another commit, which can replace this file while it runs. That is safe:
# git writes a changed file as a new file in its place, and bash keeps reading the one it opened
# (deploy/tests/test_release_checkout.sh checks it). So the release logic, and fetch-images.sh's
# verification, are those of the commit the checkout was at when this started; smoke.sh, and
# everything compose reads, are the new commit's.
HISTORY="$HISTORY_FILE"
rollback=1
case "${1:-}" in
  --list) [[ -f "$HISTORY" ]] && cat "$HISTORY"; exit 0 ;;
  --no-rollback) rollback=0; shift ;;
esac
[[ $# -le 1 ]] || die "usage: deploy/release.sh [--no-rollback] [<sha>] | --list"

require_limits
require_env_file
require_clean_checkout
command -v curl >/dev/null || die "curl is required"
command -v python3 >/dev/null || die "python3 is required"
require_data_dirs db exports posters reports artifacts

# One operation at a time (shared with backup, nightly and restore-drill). A deploy waits at
# most 2 minutes rather than queueing behind a long retrain.
acquire_lock release "${RELEASE_LOCK_WAIT:-120}"

previous="$(running_tag)"
image_args=()
if [[ $# -eq 0 ]]; then
  # No SHA: the newest commit on main whose ci.yml and release.yml push runs passed. Its images
  # must come from the registry and verify; there is no local-build fallback in this mode.
  latest="$(latest_green_main)"
  fwd=0
  moves_forward "$latest" "$previous" || fwd=$?
  case "$fwd" in
    0) ;;
    1) die "the latest green commit ${latest:0:7} is not newer than the running version $previous (older, or on another line of history); nothing deployed (name a SHA to roll back on purpose)" ;;
    *) die "the running version '$previous' is not a commit in this repository (git fetch?); nothing deployed (name a SHA)" ;;
  esac
  log "latest green commit on main: ${latest:0:7}"
  set -- "$latest"
  image_args=(--verified-only)
fi
# With a SHA, fetch first, so a commit pushed since the last fetch is known and origin/main is
# current for the checks below (no SHA: latest_green_main just fetched).
if [[ ${#image_args[@]} -eq 0 ]] && checkout_managed; then
  git_fetch || log "WARNING: git fetch failed; using the commits this checkout has"
fi
tag="$(short_sha "$1")"
new_commit="$(git_repo rev-parse --verify --quiet --end-of-options "$1^{commit}")"

# The checkout, before any image is fetched or built: the commit (and the one a rollback would go
# back to) must be on origin/main, and nothing untracked may be in its way.
prev_commit=""
if checkout_managed; then
  require_checkout_ok "$new_commit"
  if [[ -n "$previous" && $rollback -eq 1 ]]; then
    prev_commit="$(commit_id "$previous")" \
      || die "the running version $previous is not exactly one commit in this repository, so a failed release could not roll back to its files; nothing deployed (git fetch, or deploy/release.sh --no-rollback $1)"
    require_checkout_ok "$prev_commit" "a failed release could not roll back to its files; nothing deployed (deploy/release.sh --no-rollback $1 deploys without one)"
  fi
fi

going_back=0
if [[ -n "$previous" ]]; then moves_forward "$new_commit" "$previous" || going_back=1; fi

obtain_images "$1" "${image_args[@]}"

# Preflight, before anything changes: the new recs-model must accept the artifact CURRENT points
# at. It refuses one whose model file format it no longer reads (or, on a rollback to an image
# that has --check, a newer format it does not know yet); that release needs a retrain with its own
# train image first. The running version keeps serving in every case below.
log "checking that $tag's recs-model can load the current model artifact"
check_rc=0
# With the new commit's compose.yaml: the check runs model-check as that commit defines it.
check_compose="$COMPOSE_FILE"
if checkout_managed; then
  check_compose="$(mktemp)"
  git_repo show "$new_commit:deploy/compose.yaml" > "$check_compose" \
    || { rm -f "$check_compose"; die "release $tag stopped before any change: cannot read its deploy/compose.yaml"; }
fi
check_out="$(COMPOSE_FILE="$check_compose" check_artifact "$tag")" || check_rc=$?
[[ "$check_compose" == "$COMPOSE_FILE" ]] || rm -f "$check_compose"
case "$check_rc" in
  0) ;;
  3) job_status artifact_check 1
     die "release $tag stopped before any change: its recs-model refuses the current model artifact (reason above). Retrain with the $tag train image first: deploy/runbooks/deploy.md, \"Model artifacts that need a retrain first\"" ;;
  4) die "release $tag stopped before any change: there is no CURRENT model artifact. Train one first: deploy/runbooks/deploy.md, \"First-time setup\" step 5" ;;
  *) die "release $tag stopped before any change: the artifact check could not run (exit $check_rc, reason above)" ;;
esac
artifact_version="$(sed -n 's/^version=//p' <<<"$check_out")"
artifact_sha="$(sed -n 's/^git_sha=//p' <<<"$check_out")"
if [[ -n "$artifact_version" ]]; then  # empty: the image predates --check (skipped, see above)
  job_status artifact_check 0
  log "artifact $artifact_version (trained at $artifact_sha) loads with $tag"
fi

# deploy TAG COMMIT [--force]: deploy runs inside `if`, where `set -e` is off, so every step
# checks its own status. The checkout comes first: TAG is only written once its files are there.
deploy() {
  local t="$1"
  log "deploying $t"
  checkout_commit "$2" "${3:-}" || return 1
  env_set TAG "$t" || return 1
  RECS_COMPOSE_LIMIT="${RECS_UP_TIMEOUT:-300}" compose up -d caddy api model \
    || { log "docker compose up failed (or took more than ${RECS_UP_TIMEOUT:-300} s)"; return 1; }
  # Every service must now run the new image (guards against a half-applied `up`).
  local svc cid img
  for svc in caddy api model; do
    cid="$(RECS_COMPOSE_LIMIT="$QUICK_LIMIT" compose ps -q "$svc")" || cid=""
    [[ -n "$cid" ]] || { log "$svc has no container, or docker did not answer"; return 1; }
    img="$(limit "$QUICK_LIMIT" docker inspect --format '{{.Config.Image}}' "$cid" 2>/dev/null)" || img=""
    [[ "$img" == *":$t" ]] || { log "$svc is running '${img:-nothing}', expected tag $t"; return 1; }
  done
  local origin port
  origin="$(env_get RECS_SITE_ORIGIN)"
  port="${RECS_HTTP_PORT:-$(env_get RECS_HTTP_PORT)}"
  wait_healthy "http://127.0.0.1:${port:-8080}/healthz" "$(origin_host "$origin")" 120 \
    || { log "/healthz did not become healthy within 120 s"; return 1; }
  limit "${RECS_SMOKE_TIMEOUT:-180}" "$DEPLOY_DIR/smoke.sh" \
    || { log "smoke test failed (or took more than ${RECS_SMOKE_TIMEOUT:-180} s)"; return 1; }
}

if ((going_back)); then
  pause_auto_release "$tag was deployed by hand over $previous, and is not newer" || die "release $tag stopped before any change"
  log "automatic deploys are paused ($AUTO_PAUSE_FILE), or the next one would undo this"
fi

# Started by the timer: the owner may have paused it since (the image fetch can take a while).
if [[ -n "${INTERMISSION_AUTO_RELEASE:-}" && -e "$AUTO_PAUSE_FILE" ]]; then
  die_temporary "automatic deploys were paused meanwhile; nothing deployed"
fi

# From here on, a run that dies leaves this file behind. Synced: it must survive a power cut that TAG
# survives.
{ printf '%s release %s over %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$tag" "${previous:-nothing}" > "$UNFINISHED_FILE" \
    && sync "$UNFINISHED_FILE"; } \
  || die "release $tag stopped before any change: cannot write $UNFINISHED_FILE"

if deploy "$tag" "$new_commit"; then
  {
    if [[ -f "$HISTORY" ]]; then grep -v "^$tag " "$HISTORY" || true; fi  # grep: 1 = no other lines
    printf '%s %s\n' "$tag" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } | tail -n 5 > "$HISTORY.tmp"
  mv -f "$HISTORY.tmp" "$HISTORY"
  log "release $tag OK (previous: ${previous:-none})"
  # Monitoring reads its config and rules only when it starts: bring it in line with this commit.
  # A failure leaves the release in place (the site is fine) but exits non-zero.
  monitoring_rc=0
  refresh_monitoring || monitoring_rc=1
  job_status monitoring_reload "$monitoring_rc"
  # Only now: a run that dies during the refresh leaves the old alert rules running, unnoticed.
  rm -f "$UNFINISHED_FILE"
  # A successful release supersedes any earlier one the preflight blocked (RetrainRequired).
  job_status artifact_check 0
  # The artifact loads, but was it trained by different training code? Then the site serves a
  # model that does not match the code (a change such as KNN's mean_damping only arrives with a
  # retrain). Recorded only now, against the version that is actually running.
  if [[ -z "$artifact_version" ]]; then
    log "NOTE: artifact freshness not checked ($tag predates --check)"
  else
    stale=0
    training_changed "$artifact_sha" "$tag" || stale=$?
    case "$stale" in
      0) log "NOTE: the training code differs between $tag and $artifact_sha, which trained artifact $artifact_version; a retrain is recommended"
         job_status artifact_freshness 1 ;;
      1) job_status artifact_freshness 0 ;;
      *) log "NOTE: cannot tell whether artifact $artifact_version matches $tag (trained at '$artifact_sha', not a single commit in this repository)" ;;
    esac
  fi
  if ((monitoring_rc)); then
    log "release $tag is deployed, but the monitoring profile does not run its files (above): recreate Prometheus and Alertmanager by hand (deploy/runbooks/monitoring.md, step 6)"
    exit 1
  fi
  exit 0
fi

log "release $tag FAILED"
paused=1
pause_auto_release "release $tag failed after the switch (see the log of that run)" || paused=0
RECS_COMPOSE_LIMIT="$QUICK_LIMIT" compose logs --no-color --tail 50 api model caddy >&2 || true
# Only images known to be missing rule a rollback out: if Docker did not answer in time, try it
# (compose never pulls them, so it fails cleanly if they are gone).
have_previous=0
[[ -z "$previous" ]] || images_present "$previous" || have_previous=$?
if [[ $rollback -eq 1 && -n "$previous" && "$previous" != "$tag" && $have_previous -ne 1 ]] \
   && { [[ -n "$prev_commit" ]] || ! checkout_managed; }; then
  log "rolling back to $previous"
  if deploy "$previous" "$prev_commit" --force; then
    log "rolled back to $previous; $tag is NOT deployed"
    # Not paused: the unfinished mark is what stops the timer from trying again.
    ((paused == 0)) || rm -f "$UNFINISHED_FILE"
  else
    log "ROLLBACK TO $previous ALSO FAILED: the site is degraded. See deploy/runbooks/rollback.md"
  fi
else
  log "no automatic rollback (previous: ${previous:-none}); see deploy/runbooks/rollback.md"
fi
exit 1
