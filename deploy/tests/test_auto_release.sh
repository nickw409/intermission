#!/usr/bin/env bash
# Tests for auto-release.sh, with curl (GitHub's API), docker and release.sh stubbed, in a throwaway
# clone whose origin/main has commits c1..c3:
#   - deploys only when the latest green commit is newer than the running one; no SHA is passed
#   - the running or an older commit is the latest green one: nothing to do, job status 0
#   - paused: release.sh never runs, GitHub is not asked, the job status stays
#   - the pause file exists while release.sh runs (a run that dies leaves the timer paused); it is
#     removed after success and after exit 75, and kept, with the reason, after any other failure
#   - temporary failures (GitHub down, lock busy, release.sh exit 75) exit 75 and pause nothing; the
#     first run ever still starts the clock of AutoReleaseStale
#   - nothing deployed yet, an unknown running TAG, no green commit: paused, job status 1, exit 1
#   - the lock is held before the pause file is looked at: a rollback by hand is never undone
#
#   deploy/tests/test_auto_release.sh
# ok/bad always succeed, so `cond && ok || bad` is a safe if-then-else.
# shellcheck disable=SC2015,SC2016  # SC2016: stubs expand later
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }
g() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@"; }

g init -q --bare "$tmp/origin.git"
g init -q "$tmp/seed"
for i in 1 2 3; do g -C "$tmp/seed" commit -q --allow-empty -m "c$i"; done
g -C "$tmp/seed" push -q "$tmp/origin.git" HEAD:main
g clone -q "$tmp/origin.git" "$tmp/repo"
mkdir -p "$tmp/repo/deploy" "$tmp/bin" "$tmp/stub" "$tmp/data"
cp "$here/lib.sh" "$here/auto-release.sh" "$tmp/repo/deploy/"
c() { git -C "$tmp/repo" rev-parse "origin/main~$((3 - $1))"; }
c1="$(c 1)" c2="$(c 2)" c3="$(c 3)"
paused="$tmp/auto-release.paused"
prom="$tmp/data/ops/textfile/intermission_job_release.prom"

# release.sh: logs its arguments, whether the pause file exists, and exits with STUB_RC.
cat > "$tmp/repo/deploy/release.sh" <<'EOF'
#!/usr/bin/env bash
echo "release args=[$*] paused=$([[ -e "$STUB_PAUSED" ]] && echo yes || echo no) lock=${INTERMISSION_LOCK_HELD:-none}" >> "$STUB_LOG"
[[ -z "${STUB_KILL:-}" ]] || kill -KILL "$PPID"
exit "${STUB_RC:-0}"
EOF
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="${*: -1}"; sha="${url#*head_sha=}"; sha="${sha%%&*}"
echo "api" >> "$STUB_LOG"
[[ -z "${STUB_API_DOWN:-}" ]] || exit 22
concl=failure; [[ " $STUB_GREEN " == *" $sha "* ]] && concl=success
r() { printf '{"id":1,"path":".github/workflows/%s","head_sha":"%s","event":"push","head_branch":"main","status":"completed","conclusion":"%s"}' "$1" "$sha" "$concl"; }
printf '{"total_count":2,"workflow_runs":[%s,%s]}' "$(r ci.yml)" "$(r release.yml)"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/docker"
chmod +x "$tmp/bin/"* "$tmp/repo/deploy/release.sh"

# fresh: as on a host where the timer has never run. tick TAG [VAR=value...]: one run.
fresh() { rm -rf "$paused" "$tmp/data/ops"; }
tick() {
  local t="$1"; shift
  printf 'TAG=%s\nSMOKE_PASSWORD=r\n' "$t" > "$tmp/env"; chmod 600 "$tmp/env"
  : > "$tmp/log"
  out="$(env PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_PAUSED="$paused" STUB_GREEN="$c1 $c2 $c3" \
    RECS_ENV_FILE="$tmp/env" RECS_LOCK_FILE="$tmp/ops.lock" RECS_DATA_DIR="$tmp/data" \
    RECS_HISTORY_FILE="$tmp/history" "$@" "$tmp/repo/deploy/auto-release.sh" 2>&1)"
  rc=$?
}
released() { grep -c '^release ' "$tmp/log" || true; }
status() { sed -n 's/^intermission_job_last_status{task="release"} //p' "$prom" 2>/dev/null; }

echo "== a newer green commit: deployed"
fresh; tick "${c2:0:7}"
[[ $rc -eq 0 && "$(status)" == 0 && ! -e "$paused" ]] && ok "exit 0, status 0, not paused" || bad "rc=$rc status=$(status): $out"
grep -qx 'release args=\[\] paused=yes lock=auto-release' "$tmp/log" && ok "release.sh: no SHA, pause file in place, under the lock" || bad "log: $(cat "$tmp/log")"

echo "== nothing newer: nothing to do"
fresh; tick "${c3:0:7}"
[[ $rc -eq 0 && "$(released)" -eq 0 && "$(status)" == 0 && ! -e "$paused" ]] && ok "latest is running" || bad "rc=$rc: $out"
fresh; tick "${c3:0:7}" STUB_GREEN="$c1 $c2"
[[ $rc -eq 0 && "$(released)" -eq 0 && "$(status)" == 0 && ! -e "$paused" ]] && ok "running is newer than the latest green: left alone, not paused" || bad "rc=$rc: $out"

echo "== paused: nothing runs"
fresh; tick "${c3:0:7}"
echo "by hand" > "$paused"; cp "$prom" "$tmp/prom.before"
tick "${c2:0:7}"
[[ $rc -eq 0 && ! -s "$tmp/log" && -e "$paused" ]] && ok "no release, GitHub not asked, still paused" || bad "rc=$rc log: $(cat "$tmp/log")"
cmp -s "$prom" "$tmp/prom.before" && ok "job status untouched (AutoReleaseStale keeps counting)" || bad "status changed"
grep -q "by hand" <<<"$out" && ok "logs the reason" || bad "out: $out"

echo "== temporary failures: exit 75, not paused, tried again"
fresh; tick "${c2:0:7}" STUB_RC=75
[[ $rc -eq 75 && ! -e "$paused" ]] && ok "release.sh exit 75" || bad "rc=$rc paused: $(cat "$paused" 2>/dev/null)"
grep -q 'last_success_timestamp_seconds{task="release"} [1-9]' "$prom" && ok "first run: the clock of AutoReleaseStale started" || bad "prom: $(cat "$prom" 2>/dev/null)"
sed -i 's/\(last_success_timestamp_seconds{.*} \).*/\1 5/' "$prom"
tick "${c2:0:7}" STUB_RC=75
grep -q 'last_success_timestamp_seconds{task="release"} *5$' "$prom" && ok "later ones do not reset it" || bad "prom: $(cat "$prom")"
fresh; tick "${c2:0:7}" STUB_API_DOWN=1
[[ $rc -eq 75 && "$(released)" -eq 0 && ! -e "$paused" ]] && ok "GitHub down" || bad "rc=$rc: $out"

echo "== a failure that needs a person: paused with the reason, status 1"
fresh; tick "${c2:0:7}" STUB_RC=1
[[ $rc -eq 1 && "$(status)" == 1 ]] && grep -q "release ${c3:0:7} failed (exit 1)" "$paused" && ok "release.sh exit 1" || bad "rc=$rc status=$(status) paused: $(cat "$paused" 2>/dev/null)"
tick "${c2:0:7}"
[[ $rc -eq 0 && "$(released)" -eq 0 && "$(status)" == 1 ]] && ok "the next tick does not try again" || bad "rc=$rc status=$(status)"
rm "$paused"; tick "${c2:0:7}"
[[ $rc -eq 0 && "$(released)" -eq 1 && "$(status)" == 0 ]] && ok "pause file deleted: deploys, status 0" || bad "rc=$rc status=$(status): $out"
for t in 0000000 1234abc; do
  fresh; tick "$t"
  [[ $rc -eq 1 && "$(released)" -eq 0 && "$(status)" == 1 && -s "$paused" ]] && ok "running TAG $t: paused" || bad "TAG $t: rc=$rc: $out"
done
fresh; tick "${c2:0:7}" STUB_GREEN=none
[[ $rc -eq 1 && "$(released)" -eq 0 && "$(status)" == 1 && -s "$paused" ]] && ok "no green commit: paused" || bad "rc=$rc: $out"
fresh; mkdir "$paused.d"; tick "${c2:0:7}" RECS_HISTORY_FILE="$tmp/no-such-dir/history"
[[ $rc -eq 1 && "$(released)" -eq 0 && "$(status)" == 1 ]] && ok "the pause file cannot be written: no release" || bad "rc=$rc: $out"

echo "== a run that dies during the release leaves the timer paused"
fresh; tick "${c2:0:7}" STUB_KILL=1
[[ $rc -ne 0 ]] && grep -q "${c3:0:7} started and did not finish" "$paused" && ok "paused" || bad "rc=$rc paused: $(cat "$paused" 2>/dev/null)"
tick "${c3:0:7}"
[[ $rc -eq 0 && ! -s "$tmp/log" && -e "$paused" ]] && ok "TAG already new: still not taken for a good release" || bad "rc=$rc: $out"

echo "== a rollback by hand holds the lock: its pause file is seen"
fresh
( exec 9<>"$tmp/ops.lock"; flock 9; touch "$tmp/held"; sleep 2; echo "rolled back by hand" > "$paused" ) &
for _ in $(seq 50); do [[ -e "$tmp/held" ]] && break; sleep 0.1; done
tick "${c2:0:7}"
[[ $rc -eq 0 && "$(released)" -eq 0 ]] && grep -q "rolled back by hand" <<<"$out" && ok "waited, then saw the pause" || bad "rc=$rc: $out"
wait
( exec 9<>"$tmp/ops.lock"; flock 9; rm -f "$paused"; touch "$tmp/held2"; sleep 4 ) &
for _ in $(seq 50); do [[ -e "$tmp/held2" ]] && break; sleep 0.1; done
tick "${c2:0:7}" RELEASE_LOCK_WAIT=1
[[ $rc -eq 75 && "$(released)" -eq 0 && ! -e "$paused" ]] && ok "lock busy: exit 75, not paused" || bad "rc=$rc: $out"
wait

if [[ $fails -gt 0 ]]; then
  echo "$fails check(s) failed" >&2
  exit 1
fi
echo "PASS: auto-release.sh"
