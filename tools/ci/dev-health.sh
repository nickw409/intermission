#!/usr/bin/env bash
# Keeps one GitHub issue, labelled ci-broken, open while CI on the dev branch is red
# (.github/workflows/dev-health.yml runs it after each ci or release run on a push to dev, and
# hourly).
#
# It reconciles instead of reacting: every run reads the newest run of each watched workflow on
# a push to dev and makes the issue match. A dropped or out-of-order event therefore costs
# nothing, and a late failure from an older commit does not count once a newer run exists.
#
#   any workflow's newest run red               open the issue, or, when the triggering run is one
#   (failure, timed_out, startup_failure)       of those red runs, comment on it
#   every workflow's newest run green           close the open issue
#   anything else (a newest run still queued or leave the issue as it is
#   running, e.g. a new commit or a re-run;
#   no run; neutral, action_required, ...)
#
# "Newest" passes over cancelled and skipped runs (superseded or not applicable), but not runs in
# progress: a re-run of a red run goes back to in progress under the same run, and judging by the
# run before it would close the issue while the re-run may still fail.
# An open issue is always locked (so only collaborators can comment; agents read it, rule 14); a
# lock that failed once is retried by the next run.
#
# Input (environment, set by the workflow):
#   EVENT        workflow_run, schedule or workflow_dispatch
#   CONCLUSION   for workflow_run: the triggering run's conclusion
#   RUN_URL      for workflow_run: the triggering run's page
# Needs the gh CLI with GH_TOKEN and GH_REPO set (issues: write, actions: read).
set -Eeuo pipefail

LABEL=ci-broken
TITLE="dev is red: CI failing on the dev branch"
WATCHED=(ci.yml release.yml)
RED_RE='^(failure|timed_out|startup_failure)$'

: "${EVENT:?}"
if [[ $EVENT == workflow_run ]]; then
	: "${CONCLUSION:?}" "${RUN_URL:?}"
fi

open_issue() { gh issue list --label "$LABEL" --state open --json number -q '.[0].number // empty'; }

# newest FILE: "STATE URL SHA" of the newest push run of a workflow on dev that was not cancelled
# or skipped, or nothing. STATE is the conclusion, or "pending" while the run is not completed.
# gh lists runs newest first.
newest() {
	gh run list --workflow "$1" --branch dev --event push --limit 20 --json status,conclusion,url,headSha \
		-q '[.[] | select(.conclusion != "cancelled" and .conclusion != "skipped")][0]
			// empty | "\(if .status == "completed" then .conclusion else "pending" end) \(.url) \(.headSha)"'
}

# ensure_locked NUMBER: lock the issue unless it already is.
ensure_locked() {
	local locked
	locked="$(gh issue view "$1" --json locked -q .locked)"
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
	out="$(newest "$w")" # its own step, so a failing gh stops the script
	read -r c url sha <<<"$out" || true
	if [[ ${c:-} =~ $RED_RE ]]; then
		red+=("- \`$w\`: \`$c\` at $sha: $url")
		red_urls+=("$url")
	fi
	[[ ${c:-} == success ]] || all_green=0
	c="" url="" sha=""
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
