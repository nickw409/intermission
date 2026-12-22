#!/usr/bin/env bash
# Keeps one GitHub issue, labelled ci-broken, open while CI on the dev branch is red
# (.github/workflows/dev-health.yml runs it after each ci or release run on a push to dev).
#
#   failure / timed_out / startup_failure  open the issue, or comment on the open one
#   success                                close the open issue, but only once the latest
#                                          finished run of every watched workflow on dev passed
#   cancelled / skipped / anything else    nothing (a newer push superseded the run)
#
# So agents need not wait on CI after merging into dev: a session checks for an open ci-broken
# issue when it starts (CLAUDE.md rule 14).
#
# Input (environment, set by the workflow from the workflow_run event):
#   WORKFLOW     name of the workflow that finished (ci, release)
#   CONCLUSION   its conclusion
#   RUN_URL      its run page
#   SHA          the dev commit it ran on
# Needs the gh CLI with GH_TOKEN and GH_REPO set (issues: write, actions: read).
set -Eeuo pipefail

LABEL=ci-broken
TITLE="dev is red: CI failing on the dev branch"
WATCHED=(ci.yml release.yml)

: "${WORKFLOW:?}" "${CONCLUSION:?}" "${RUN_URL:?}" "${SHA:?}"

open_issue() { gh issue list --label "$LABEL" --state open --json number -q '.[0].number // empty'; }

# latest_conclusion FILE: the conclusion of the newest finished, not superseded, push run of a
# workflow on dev (empty if there is none).
latest_conclusion() {
	gh run list --workflow "$1" --branch dev --event push --limit 20 --json status,conclusion \
		-q '[.[] | select(.status == "completed" and .conclusion != "cancelled" and .conclusion != "skipped")][0].conclusion // empty'
}

issue="$(open_issue)"
case "$CONCLUSION" in
failure | timed_out | startup_failure)
	msg="\`$WORKFLOW\` ended in \`$CONCLUSION\` on \`dev\` at $SHA: $RUN_URL"
	if [[ -n $issue ]]; then
		gh issue comment "$issue" --body "$msg"
		echo "commented on #$issue"
	else
		gh label create "$LABEL" --color B60205 --description "CI is failing on the dev branch" >/dev/null 2>&1 || true
		gh issue create --label "$LABEL" --title "$TITLE" --body "$msg

Fix \`dev\` before other work (CLAUDE.md rule 14). This issue closes itself once the latest \`ci\` and \`release\` runs on \`dev\` pass."
		echo "opened an issue"
	fi
	;;
success)
	[[ -n $issue ]] || { echo "dev green, no open issue"; exit 0; }
	for w in "${WATCHED[@]}"; do
		c="$(latest_conclusion "$w")"
		if [[ $c != success ]]; then
			echo "$w on dev is still '${c:-unknown}': #$issue stays open"
			exit 0
		fi
	done
	gh issue close "$issue" --comment "\`ci\` and \`release\` pass on \`dev\` again (at $SHA: $RUN_URL)."
	echo "closed #$issue"
	;;
*)
	echo "conclusion '$CONCLUSION': nothing to do"
	;;
esac
