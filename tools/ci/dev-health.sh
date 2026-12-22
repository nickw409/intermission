#!/usr/bin/env bash
# Keeps one GitHub issue, labelled ci-broken, open while CI on the dev branch is red
# (.github/workflows/dev-health.yml runs it after each ci or release run on a push to dev, and
# hourly).
#
# It reconciles instead of reacting: every run reads the newest finished run of each watched
# workflow on a push to dev and makes the issue match. A dropped or out-of-order event therefore
# costs nothing, and a late failure from an older commit does not count once a newer run of the
# same workflow has finished.
#
#   any workflow's newest finished run red     open the issue (locked), or, when the triggering
#   (failure, timed_out, startup_failure)      run is one of those red runs, comment on it
#   every workflow's newest finished run green close the open issue
#   anything else (no finished run yet,        leave the issue as it is
#   neutral, action_required, ...)
#
# "Finished" leaves out cancelled and skipped runs (superseded or not applicable).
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

# newest FILE: "CONCLUSION URL SHA" of the newest finished push run of a workflow on dev, or
# nothing. gh lists runs newest first.
newest() {
	gh run list --workflow "$1" --branch dev --event push --limit 20 --json status,conclusion,url,headSha \
		-q '[.[] | select(.status == "completed" and .conclusion != "cancelled" and .conclusion != "skipped")][0]
			// empty | "\(.conclusion) \(.url) \(.headSha)"'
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
		# Locked so only collaborators can comment: agents read this issue (rule 14).
		gh issue lock "${url##*/}"
		echo "opened ${url##*/}"
	elif [[ $EVENT == workflow_run && $CONCLUSION =~ $RED_RE ]] && printf '%s\n' "${red_urls[@]}" | grep -qxF "$RUN_URL"; then
		gh issue comment "$issue" --body "Still red:

$summary"
		echo "commented on #$issue"
	else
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
fi
