#!/usr/bin/env bash
# Tests for tools/ci/dev-health.sh with a stub `gh`: the stub records every call and answers
# `issue list` and `run list` from JSON fixtures, through the script's own jq filters (so those
# are tested too). Needs jq.
#
#   tools/ci/test_dev_health.sh
#
# ok/bad always succeed, so `cond && ok || bad` is a safe if-then-else.
# shellcheck disable=SC2015
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
command -v jq >/dev/null || { echo "test_dev_health: jq not found" >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"

# The stub. ISSUES: JSON array of open ci-broken issues. RUNS_<file>: JSON array of runs, newest
# first (file with . replaced by _). Every call is appended to $LOG, one line each.
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >>"$LOG"
q=""; wf=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
	case ${args[i]} in
	-q) q=${args[i + 1]} ;;
	--workflow) wf=${args[i + 1]} ;;
	esac
done
case "$1 $2" in
"issue list") jq -r "$q" <<<"${ISSUES:-[]}" ;;
"run list")
	var="RUNS_${wf//./_}"
	jq -r "$q" <<<"${!var:-[]}" ;;
*) ;;
esac
STUB
chmod +x "$tmp/bin/gh"

fails=0
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }

# run CONCLUSION [VAR=VALUE...]: run the script with the stub; its gh calls end up in $tmp/log.
run() {
	local conclusion=$1
	shift
	: >"$tmp/log"
	env PATH="$tmp/bin:$PATH" LOG="$tmp/log" WORKFLOW=ci CONCLUSION="$conclusion" \
		RUN_URL=https://example.invalid/run/1 SHA=abc1234 "$@" "$here/dev-health.sh" >"$tmp/out" 2>&1
}
calls() { cat "$tmp/log"; }

green='{"status":"completed","conclusion":"success"}'
red='{"status":"completed","conclusion":"failure"}'
cancelled='{"status":"completed","conclusion":"cancelled"}'
running='{"status":"in_progress","conclusion":""}'

echo "== failure with no open issue: label ensured, issue opened"
run failure && ok "exit 0" || bad "exit non-zero: $(cat "$tmp/out")"
grep -q '^gh label create ci-broken' <<<"$(calls)" && ok "label ensured" || bad "no label create: $(calls)"
grep -q '^gh issue create --label ci-broken' <<<"$(calls)" && ok "issue created" || bad "no issue create: $(calls)"
grep -q 'abc1234' <<<"$(calls)" && grep -q 'example.invalid/run/1' <<<"$(calls)" &&
	ok "body names the commit and the run" || bad "body: $(calls)"

echo "== failure with an open issue: comment, no second issue"
run failure ISSUES='[{"number":42}]'
grep -q '^gh issue comment 42 ' <<<"$(calls)" && ok "commented on #42" || bad "no comment: $(calls)"
grep -q 'issue create' <<<"$(calls)" && bad "created a second issue" || ok "no second issue"

echo "== timed_out and startup_failure count as red"
for c in timed_out startup_failure; do
	run "$c"
	grep -q 'issue create' <<<"$(calls)" && ok "$c opens an issue" || bad "$c: $(calls)"
done

echo "== success, no open issue: nothing written"
run success RUNS_ci_yml="[$green]" RUNS_release_yml="[$green]"
grep -Eq 'issue (create|comment|close)' <<<"$(calls)" && bad "wrote something: $(calls)" || ok "nothing written"

echo "== success, open issue, every workflow green: closed"
run success ISSUES='[{"number":42}]' RUNS_ci_yml="[$green]" RUNS_release_yml="[$green]"
grep -q '^gh issue close 42 ' <<<"$(calls)" && ok "closed #42" || bad "not closed: $(calls)"

echo "== success, open issue, the other workflow still red: stays open"
run success ISSUES='[{"number":42}]' RUNS_ci_yml="[$green]" RUNS_release_yml="[$red,$green]"
grep -q 'issue close' <<<"$(calls)" && bad "closed while release is red" || ok "stays open"

echo "== cancelled and in-progress runs are skipped when judging the latest run"
run success ISSUES='[{"number":42}]' RUNS_ci_yml="[$cancelled,$running,$green]" RUNS_release_yml="[$green]"
grep -q '^gh issue close 42 ' <<<"$(calls)" && ok "superseded runs ignored" || bad "not closed: $(calls)"
run success ISSUES='[{"number":42}]' RUNS_ci_yml="[$cancelled,$red,$green]" RUNS_release_yml="[$green]"
grep -q 'issue close' <<<"$(calls)" && bad "closed although the latest real ci run failed" || ok "latest real run counts"

echo "== success, open issue, no finished runs at all: stays open"
run success ISSUES='[{"number":42}]'
grep -q 'issue close' <<<"$(calls)" && bad "closed with no runs" || ok "stays open"

echo "== cancelled: nothing at all"
run cancelled ISSUES='[{"number":42}]'
grep -Eq 'issue (create|comment|close)|label create' <<<"$(calls)" && bad "acted on cancelled: $(calls)" || ok "no action"

echo "== missing input: refused"
if env PATH="$tmp/bin:$PATH" LOG="$tmp/log" CONCLUSION=failure "$here/dev-health.sh" >/dev/null 2>&1; then
	bad "ran without WORKFLOW/RUN_URL/SHA"
else
	ok "refused"
fi

echo
if ((fails > 0)); then
	echo "test_dev_health: $fails failure(s)" >&2
	exit 1
fi
echo "test_dev_health: all passed"
