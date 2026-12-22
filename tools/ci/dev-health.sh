#!/usr/bin/env bash
# Keeps one GitHub issue, labelled ci-broken, open while CI on the dev branch is red
# (.github/workflows/dev-health.yml runs it after each ci or release run on a push to dev, and
# hourly).
#
# It reconciles instead of reacting: every run reads the runs of each watched workflow on a push
# to dev and makes the issue match. A dropped or out-of-order event therefore costs nothing, and
# a late failure from an older commit does not count once a newer run has finished.
#
#   any workflow's newest finished run red      open the issue, or, when the triggering run is one
#   (failure, timed_out, startup_failure)       of those red runs, comment on it
#   every workflow's newest run, finished or    close the open issue
#   not, has finished green
#   anything else                               leave the issue as it is
#
# Opening and closing look at different runs on purpose. Opening goes by the newest finished run,
# so a failure is reported even while newer commits' runs are still going (merges can come faster
# than CI). Closing waits for the newest run of all, finished: a re-run of a red run goes back to
# in progress under the same run, and closing on the run before it would be premature.
# Cancelled and skipped runs never count (superseded or not applicable).
# An open issue is always locked (so only collaborators can comment; agents read it, rule 14); a
# lock that failed once is retried by the next run.
#
# Input (environment, set by the workflow):
#   EVENT        workflow_run, schedule or workflow_dispatch
#   CONCLUSION   for workflow_run: the triggering run's conclusion
#   RUN_URL      for workflow_run: the triggering run's page
#   GH_REPO      owner/name (also read by gh); GH_TOKEN for gh (issues: write, actions: read)
set -Eeuo pipefail
: "${GH_REPO:?}"

LABEL=ci-broken
TITLE="dev is red: CI failing on the dev branch"
WATCHED=(ci.yml release.yml)
RED_RE='^(failure|timed_out|startup_failure)$'

: "${EVENT:?}"
if [[ $EVENT == workflow_run ]]; then
	: "${CONCLUSION:?}" "${RUN_URL:?}"
fi

open_issue() { gh issue list --label "$LABEL" --state open --json number -q '.[0].number // empty'; }

# runs FILE: "FINISHED URL SHA NEWEST" for the push runs of a workflow on dev, ignoring cancelled
# and skipped ones. FINISHED is the newest completed run's conclusion (URL and SHA are that run's);
# NEWEST is the newest run's conclusion, or "pending" while it is not completed. "none" (and "-")
# when there is no such run. gh lists runs newest first.
runs() {
	# shellcheck disable=SC2016 # $f and $n are jq variables
	gh run list --workflow "$1" --branch dev --event push --limit 20 --json status,conclusion,url,headSha \
		-q '[.[] | select(.conclusion != "cancelled" and .conclusion != "skipped")]
			| (map(select(.status == "completed"))[0]) as $f | .[0] as $n
			| "\($f.conclusion // "none") \($f.url // "-") \($f.headSha // "-") \(
				if $n == null then "none" elif $n.status == "completed" then $n.conclusion else "pending" end)"'
}

# ensure_locked NUMBER: lock the issue unless it already is. (gh issue view has no "locked"
# field; the REST API has.)
ensure_locked() {
	local locked
	locked="$(gh api "repos/$GH_REPO/issues/$1" -q .locked)"
	if [[ $locked != true ]]; then
		gh issue lock "$1"
		echo "locked #$1"
	fi
}

# is_red_run URL: whether URL is one of the newest red runs.
is_red_run() {
	local u
	for u in "${red_urls[@]}"; do [[ $u == "$1" ]] && return 0; done
	return 1
}

red=() red_urls=() all_green=1
for w in "${WATCHED[@]}"; do
	out="$(runs "$w")" # its own step, so a failing gh stops the script
	read -r finished url sha newest <<<"$out"
	if [[ $finished =~ $RED_RE ]]; then
		red+=("- \`$w\`: \`$finished\` at $sha: $url")
		red_urls+=("$url")
	fi
	[[ $newest == success ]] || all_green=0
done

issue="$(open_issue)"
if ((${#red[@]} > 0)); then
	summary="$(printf '%s\n' "${red[@]}")"
	if [[ -z $issue ]]; then
		gh label create "$LABEL" --color B60205 --description "CI is failing on the dev branch" >/dev/null 2>&1 || true
		url="$(gh issue create --label "$LABEL" --title "$TITLE" --body "Newest finished runs on \`dev\` that failed:

$summary

Fix \`dev\` before other work (CLAUDE.md rule 14). This issue closes itself once the newest \`ci\` and \`release\` runs on \`dev\` pass. It is locked: only collaborators can comment.")"
		echo "opened ${url##*/}"
		ensure_locked "${url##*/}"
	elif [[ $EVENT == workflow_run && $CONCLUSION =~ $RED_RE ]] && is_red_run "$RUN_URL"; then
		ensure_locked "$issue"
		gh issue comment "$issue" --body "Still red:

$summary"
		echo "commented on #$issue"
	else
		ensure_locked "$issue"
		echo "dev still red; #$issue already open"
	fi
elif ((all_green)); then
	if [[ -n $issue ]]; then
		gh issue close "$issue" --comment "The newest \`ci\` and \`release\` runs on \`dev\` pass again."
		echo "closed #$issue"
	else
		echo "dev green"
	fi
else
	echo "dev not finished or not conclusive yet: issue left as it is"
	if [[ -n $issue ]]; then ensure_locked "$issue"; fi
fi
