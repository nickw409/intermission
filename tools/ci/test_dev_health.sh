#!/usr/bin/env bash
# Tests for tools/ci/dev-health.sh with a stub `gh`. The stub records every call, refuses calls
# without the filter flags the script must pass (so dropping one fails a test), and answers
# `issue list` and `run list` from JSON fixtures through the script's own jq filters (so those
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

# The stub. ISSUES: JSON array of open ci-broken issues; ISSUE_LOCKED: whether they are locked,
# as `gh api repos/o/r/issues/N -q .locked` reports it (default false); LOCK_FAIL=1 makes `issue lock` fail. RUNS_<file>: JSON array of runs, newest
# first (file with . replaced by _). Every call is appended to $LOG, one line each.
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >>"$LOG"
all=" $* "
need() { [[ $all == *" $1 "* ]] || { echo "stub gh: '$*' lacks '$1'" >&2; exit 9; }; }
q=""; wf=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
	case ${args[i]} in
	-q) q=${args[i + 1]} ;;
	--workflow) wf=${args[i + 1]} ;;
	esac
done
if [[ $1 == api ]]; then
	[[ $2 =~ ^repos/o/r/issues/[0-9]+$ ]] || { echo "stub gh: unexpected api path $2" >&2; exit 9; }
	need "-q .locked"
	echo "${ISSUE_LOCKED:-false}"
	exit 0
fi
case "$1 $2" in
"issue list")
	need "--label ci-broken"; need "--state open"
	jq -r "$q" <<<"${ISSUES:-[]}" ;;
"run list")
	need "--branch dev"; need "--event push"; need "--limit 20"; need "--json status,conclusion,url,headSha"
	[[ -n $wf ]] || need "--workflow"
	var="RUNS_${wf//./_}"
	jq -r "$q" <<<"${!var:-[]}" ;;
"issue lock") if [[ ${LOCK_FAIL:-0} == 1 ]]; then exit 1; fi ;;
"issue create") echo "https://github.com/o/r/issues/77" ;;
*) ;;
esac
STUB
chmod +x "$tmp/bin/gh"

fails=0
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }

# run [VAR=VALUE...]: run the script with the stub (EVENT defaults to schedule); its gh calls end
# up in $tmp/log. A non-zero exit is a failure unless WANT_FAIL=1.
run() {
	: >"$tmp/log"
	local rc=0
	env PATH="$tmp/bin:$PATH" LOG="$tmp/log" GH_REPO=o/r EVENT=schedule "$@" "$here/dev-health.sh" >"$tmp/out" 2>&1 || rc=$?
	if ((rc != 0)); then bad "script exited $rc: $(cat "$tmp/out")"; fi
	return 0
}
# run_fail [VAR=VALUE...]: like run, but the script must exit non-zero.
run_fail() {
	: >"$tmp/log"
	if env PATH="$tmp/bin:$PATH" LOG="$tmp/log" GH_REPO=o/r EVENT=schedule "$@" "$here/dev-health.sh" >"$tmp/out" 2>&1; then
		bad "script exited 0, want a failure: $(cat "$tmp/out")"
	fi
	return 0
}
calls() { cat "$tmp/log"; }
wrote() { grep -Eq "^gh (issue (create|comment|close|lock)|label create)" <<<"$(calls)"; }

# run_json CONCLUSION URL SHA [STATUS]
run_json() { printf '{"status":"%s","conclusion":"%s","url":"%s","headSha":"%s"}' "${4:-completed}" "$1" "$2" "$3"; }
ci_green="$(run_json success https://x/ci/2 bbb)"
ci_red="$(run_json failure https://x/ci/2 bbb)"
ci_red_old="$(run_json failure https://x/ci/1 aaa)"
rel_green="$(run_json success https://x/rel/2 bbb)"
rel_red="$(run_json failure https://x/rel/2 bbb)"
cancelled="$(run_json cancelled https://x/ci/3 ccc)"
skipped="$(run_json skipped https://x/ci/3 ccc)"
running="$(run_json "" https://x/ci/3 ccc in_progress)"
neutral="$(run_json neutral https://x/ci/3 ccc)"
open42='[{"number":42},{"number":41}]'
locked=ISSUE_LOCKED=true

echo "== red, no open issue: label ensured, issue opened and locked"
run RUNS_ci_yml="[$ci_red]" RUNS_release_yml="[$rel_green]"
grep -q '^gh label create ci-broken' <<<"$(calls)" && ok "label ensured" || bad "no label create: $(calls)"
grep -q '^gh issue create --label ci-broken' <<<"$(calls)" && ok "issue created" || bad "no issue create: $(calls)"
grep -q '^gh issue lock 77$' <<<"$(calls)" && ok "new issue locked" || bad "not locked: $(calls)"
grep -q 'https://x/ci/2' <<<"$(calls)" && grep -q 'bbb' <<<"$(calls)" && ok "body names the run and commit" || bad "body: $(calls)"
grep -q 'https://x/rel/2' <<<"$(calls)" && bad "body lists the green release run" || ok "only red runs listed"

echo "== timed_out and startup_failure count as red"
for c in timed_out startup_failure; do
	run RUNS_ci_yml="[$(run_json "$c" https://x/ci/2 bbb)]" RUNS_release_yml="[$rel_green]"
	grep -q 'issue create' <<<"$(calls)" && ok "$c opens an issue" || bad "$c: $(calls)"
done

echo "== a dropped failure event is recovered: a success event still finds the other workflow red"
run EVENT=workflow_run CONCLUSION=success RUN_URL=https://x/ci/2 RUNS_ci_yml="[$ci_green]" RUNS_release_yml="[$rel_red]"
grep -q 'issue create' <<<"$(calls)" && ok "issue opened from a success event" || bad "not opened: $(calls)"

echo "== red, issue open: the failing run's own event comments; other events do not"
run "$locked" EVENT=workflow_run CONCLUSION=failure RUN_URL=https://x/ci/2 ISSUES="$open42" RUNS_ci_yml="[$ci_red]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue comment 42 ' <<<"$(calls)" && ok "commented on #42 (the first open issue)" || bad "no comment: $(calls)"
grep -q 'issue create' <<<"$(calls)" && bad "created a second issue" || ok "no second issue"
run "$locked" ISSUES="$open42" RUNS_ci_yml="[$ci_red]" RUNS_release_yml="[$rel_green]"
wrote && bad "the hourly run wrote: $(calls)" || ok "hourly run: no comment"
run "$locked" EVENT=workflow_run CONCLUSION=success RUN_URL=https://x/rel/2 ISSUES="$open42" RUNS_ci_yml="[$ci_red]" RUNS_release_yml="[$rel_green]"
wrote && bad "a success event commented: $(calls)" || ok "success event: no comment"
run "$locked" EVENT=workflow_run CONCLUSION=failure RUN_URL=https://x/ci/1 ISSUES="$open42" RUNS_ci_yml="[$ci_green,$ci_red_old]" RUNS_release_yml="[$rel_red]"
wrote && bad "a superseded failure commented: $(calls)" || ok "superseded failure event: no comment"

echo "== a late failure from an older commit does not count"
run EVENT=workflow_run CONCLUSION=failure RUN_URL=https://x/ci/1 RUNS_ci_yml="[$ci_green,$ci_red_old]" RUNS_release_yml="[$rel_green]"
wrote && bad "acted on a superseded failure: $(calls)" || ok "no issue for a superseded failure"
run EVENT=workflow_run CONCLUSION=failure RUN_URL=https://x/ci/1 ISSUES="$open42" RUNS_ci_yml="[$ci_green,$ci_red_old]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue close 42 ' <<<"$(calls)" && ok "and an open issue closes" || bad "not closed: $(calls)"

echo "== green, issue open: closed; green, no issue: nothing"
run ISSUES="$open42" RUNS_ci_yml="[$ci_green]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue close 42 ' <<<"$(calls)" && ok "closed #42" || bad "not closed: $(calls)"
run RUNS_ci_yml="[$ci_green]" RUNS_release_yml="[$rel_green]"
wrote && bad "wrote while green with no issue: $(calls)" || ok "nothing written"

echo "== cancelled, skipped and running runs are passed over"
run ISSUES="$open42" RUNS_ci_yml="[$cancelled,$skipped,$ci_green]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue close 42 ' <<<"$(calls)" && ok "cancelled and skipped runs passed over" || bad "not closed: $(calls)"
run RUNS_ci_yml="[$cancelled,$ci_red]" RUNS_release_yml="[$rel_green]"
grep -q 'issue create' <<<"$(calls)" && ok "a red run behind a cancelled one still counts" || bad "missed: $(calls)"

echo "== nothing conclusive: the issue is left as it is"
for fixture in "[$running]" "[]" "[$neutral]" "[$(run_json action_required https://x/ci/3 ccc)]"; do
	run "$locked" ISSUES="$open42" RUNS_ci_yml="$fixture" RUNS_release_yml="[$rel_green]"
	wrote && bad "wrote for ci=$fixture: $(calls)" || ok "left open for ci=${fixture:0:40}"
	run RUNS_ci_yml="$fixture" RUNS_release_yml="[$rel_green]"
	wrote && bad "opened for ci=$fixture: $(calls)" || ok "none opened for ci=${fixture:0:40}"
done

echo "== a re-run of the red run (in progress again) does not close the issue"
rerun="$(run_json "" https://x/ci/2 bbb in_progress)"
run "$locked" ISSUES="$open42" RUNS_ci_yml="[$rerun,$(run_json success https://x/ci/1 aaa)]" RUNS_release_yml="[$rel_green]"
wrote && bad "acted during the re-run: $(calls)" || ok "issue left open while the re-run runs"
run "$locked" EVENT=workflow_run CONCLUSION=failure RUN_URL=https://x/ci/2 ISSUES="$open42" RUNS_ci_yml="[$ci_red,$(run_json success https://x/ci/1 aaa)]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue comment 42 ' <<<"$(calls)" && ok "the re-run failing again comments on the same issue" || bad "no comment: $(calls)"

echo "== a red run is reported while newer commits' runs are still going"
run RUNS_ci_yml="[$running,$(run_json "" https://x/ci/4 ddd queued),$ci_red]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue create ' <<<"$(calls)" && ok "issue opened behind running and queued runs" || bad "not opened: $(calls)"
run "$locked" ISSUES="$open42" RUNS_ci_yml="[$running,$ci_green]" RUNS_release_yml="[$rel_green]"
grep -q 'issue close' <<<"$(calls)" && bad "closed before the newest run finished" || ok "close waits for the newest run"

echo "== an open issue that is not locked gets locked"
run ISSUES="$open42" RUNS_ci_yml="[$ci_red]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue lock 42$' <<<"$(calls)" && ok "locked #42 (still red)" || bad "not locked: $(calls)"
grep -q 'issue comment' <<<"$(calls)" && bad "the hourly run commented" || ok "and no comment"
run ISSUES="$open42" RUNS_ci_yml="[$running]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue lock 42$' <<<"$(calls)" && ok "locked #42 (inconclusive)" || bad "not locked: $(calls)"
run "$locked" ISSUES="$open42" RUNS_ci_yml="[$ci_red]" RUNS_release_yml="[$rel_green]"
grep -q 'issue lock' <<<"$(calls)" && bad "locked an issue already locked" || ok "an already locked issue is left alone"

echo "== a lock that fails on create is retried by the next run"
run_fail LOCK_FAIL=1 RUNS_ci_yml="[$ci_red]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue create ' <<<"$(calls)" && ok "issue created, then the lock failed (exit non-zero)" || bad "calls: $(calls)"
run ISSUES='[{"number":77}]' RUNS_ci_yml="[$ci_red]" RUNS_release_yml="[$rel_green]"
grep -q '^gh issue lock 77$' <<<"$(calls)" && ok "next run locks #77" || bad "not locked: $(calls)"

echo "== missing input: refused"
for env_args in "EVENT=" "GH_REPO= EVENT=schedule" "EVENT=workflow_run RUN_URL=https://x/ci/2" "EVENT=workflow_run CONCLUSION=failure"; do
	# shellcheck disable=SC2086 # split on purpose: VAR=VALUE words
	if env PATH="$tmp/bin:$PATH" LOG="$tmp/log" GH_REPO=o/r $env_args "$here/dev-health.sh" >/dev/null 2>&1; then
		bad "ran with: $env_args"
	else
		ok "refused: $env_args"
	fi
done

echo "== a failing gh stops the script"
cat >"$tmp/bin/gh-fail" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
mkdir "$tmp/failbin" && cp "$tmp/bin/gh-fail" "$tmp/failbin/gh" && chmod +x "$tmp/failbin/gh"
if env PATH="$tmp/failbin:$PATH" GH_REPO=o/r EVENT=schedule "$here/dev-health.sh" >/dev/null 2>&1; then
	bad "exit 0 with a failing gh"
else
	ok "exit non-zero"
fi

echo
if ((fails > 0)); then
	echo "test_dev_health: $fails failure(s)" >&2
	exit 1
fi
echo "test_dev_health: all passed"
