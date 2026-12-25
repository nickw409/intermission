#!/usr/bin/env bash
# Deploy the newest green commit on main if it is newer than the running one. Run every 10 minutes by
# deploy/systemd/intermission-auto-release.timer (deploy/runbooks/deploy.md, "Automatic deploys").
#
#   deploy/auto-release.sh
#
# It decides only whether to start `deploy/release.sh` (no SHA: verified registry images only). It
# does nothing while AUTO_PAUSE_FILE (deploy/auto-release.paused) exists. The file is written before
# every release and removed only when that is known to be safe, so a run that dies half-way (a
# reboot, a kill) leaves the timer paused too, although TAG then already names the new version.
# release.sh also writes it, see there.
#
# Job status `release`: 0 when nothing is left to deploy (deployed, or nothing newer); 1 when a
# person is needed (ReleaseFailed). A temporary failure (exit 75) records nothing and the next tick
# tries again; when nothing has succeeded for hours AutoReleaseStale fires.
#
# Exit codes: 0 deployed, nothing to do, or paused; 75 temporary; 1 paused just now, needs a person.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[[ $# -eq 0 ]] || die "usage: deploy/auto-release.sh"
run_as_deploy_user "$DEPLOY_DIR/auto-release.sh"
require_env_file

# Held from the pause check to the end (release.sh inherits it): a rollback by hand that this tick
# waited for must have written its pause file by the time it looks.
acquire_lock auto-release "${RELEASE_LOCK_WAIT:-120}"

if [[ -e "$AUTO_PAUSE_FILE" ]]; then
  log "paused: $(head -c 300 "$AUTO_PAUSE_FILE" | tr -cd '[:print:]'); delete $AUTO_PAUSE_FILE to go on"
  exit 0
fi

# Start AutoReleaseStale's clock on the first run ever, even if that one fails.
[[ -e "$(data_dir)/ops/textfile/intermission_job_release.prom" ]] || job_status release 0

# needs_person REASON: pause, record the failure for ReleaseFailed and stop.
needs_person() {
  pause_auto_release "$1" || true
  job_status release 1
  die "$1; automatic deploys are paused ($AUTO_PAUSE_FILE)"
}

running="$(running_tag)" || needs_person "cannot tell which version is running (deploy/.env)"
[[ -n "$running" ]] || needs_person "nothing is deployed yet: the first release is made by hand"

rc=0
latest="$(latest_green_main)" || rc=$?
case "$rc" in
  0) ;;
  75) exit 75 ;;
  *) needs_person "cannot choose a commit to deploy (exit $rc)" ;;
esac

rc=0
moves_forward "$latest" "$running" || rc=$?
case "$rc" in
  0) ;;
  # Older or on another line: CI is being re-run on the running commit, or a newer one was
  # deployed by hand before its CI finished.
  1) log "nothing to do: the latest green commit ${latest:0:7} is not newer than the running $running"
     job_status release 0
     exit 0 ;;
  *) needs_person "the running version $running is not a commit in this repository" ;;
esac
if [[ "$(commit_id "$running")" == "$latest" ]]; then
  log "nothing to do: $running is the latest green commit"
  job_status release 0
  exit 0
fi

log "deploying ${latest:0:7} over $running"
pause_auto_release "release ${latest:0:7} started and did not finish" || needs_person "cannot write the pause file"
rc=0
"$DEPLOY_DIR/release.sh" || rc=$?
case "$rc" in
  0) rm -f "$AUTO_PAUSE_FILE"
     job_status release 0 ;;
  75) rm -f "$AUTO_PAUSE_FILE"
      exit 75 ;;
  *) needs_person "release ${latest:0:7} failed (exit $rc)" ;;
esac
