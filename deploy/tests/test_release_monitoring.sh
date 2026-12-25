#!/usr/bin/env bash
# Tests for lib.sh refresh_monitoring, which release.sh runs after a successful release: when the
# monitoring profile runs, it brings it in line with the deployed commit's files. Prometheus and
# Alertmanager read their config and rules only at start, and a checkout replaces those files, so
# a running one keeps the old ones until it is recreated (#190). Docker and curl are stubbed; the
# stub Prometheus "loads" the checkout's alert names only when it is (re)created.
#   - monitoring not running (or stopped): nothing is started or recreated, success
#   - running or restarting: `--profile monitoring up -d` (new or changed services start), then
#     Prometheus and Alertmanager are recreated on every release: what a running one holds
#     cannot be told from the previous release (it may have missed a refresh, or be the same
#     commit deployed again)
#   - afterwards both must run, Alertmanager must be ready and Prometheus must report exactly the
#     commit's alerts (added and removed ones); otherwise it fails within RECS_MONITORING_WAIT
#   - the containers must be new (ids other than before), and the answers must come from them:
#     each is asked at its address on its compose network, never through 127.0.0.1, so whatever
#     else answers on a loopback port cannot make the check pass
#   - a failing `ps` or `up -d`, or a RECS_MONITORING_WAIT that is not a number, fails
#   - rule_file_alerts reads the names from `- alert: Name` lines only
#
#   deploy/tests/test_release_monitoring.sh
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

# ---- fixture: A, then B (alerts change, a second rules file), C (no monitoring change), D (prometheus.yml only),
# E (an alert removed) ----
g init -q "$tmp/repo"
mkdir -p "$tmp/repo/deploy/alerts" "$tmp/repo/deploy/monitoring"
cp "$here/lib.sh" "$tmp/repo/deploy/"
rules() { # rules NAME...: an alert rules file with these alerts
	printf 'groups:\n  - name: intermission\n    rules:\n'
	for n in "$@"; do printf '      - alert: %s\n        expr: vector(1)\n' "$n"; done
}
commit() { g -C "$tmp/repo" add -A && g -C "$tmp/repo" commit -qm "$1" && git -C "$tmp/repo" rev-parse HEAD; }
rules Watchdog SiteDown >"$tmp/repo/deploy/alerts/intermission.yml"
echo "# prometheus A" >"$tmp/repo/deploy/monitoring/prometheus.yml"
echo "# compose" >"$tmp/repo/deploy/compose.yaml"
A="$(commit A)"
rules Watchdog SiteDown FirewallNotLoaded >"$tmp/repo/deploy/alerts/intermission.yml"
rules HostDiskFull >"$tmp/repo/deploy/alerts/host.yml" # a second rules file: all *.yml count
B="$(commit B)"
echo "readme" >"$tmp/repo/README"
C="$(commit C)"
echo "# prometheus D" >"$tmp/repo/deploy/monitoring/prometheus.yml"
D="$(commit D)"
rules Watchdog FirewallNotLoaded >"$tmp/repo/deploy/alerts/intermission.yml"
E="$(commit E)"

# ---- stubs ----
# docker compose `ps ... --services`: with STUB_MON set (and --profile monitoring given), lists
# the services in state STUB_PROM_STATE (default running) for prometheus; alertmanager is
# running unless STUB_AM_DOWN is set. STUB_PS_FAIL makes ps fail. `ps -a -q SERVICE` prints the
# service's container id from $STUB_STATE/SERVICE (STUB_PSQ_FAIL fails it). STUB_UP_FAIL=all
# fails every `up -d`, =plain only the one without --force-recreate, =recreate only that one; an
# `up -d` that recreates prometheus gives both containers new ids and addresses (unless
# STUB_NO_RECREATE is set: same containers) and makes the stub Prometheus load the checkout's
# alert names (unless STUB_STALE is set). `docker inspect --type container` reports a known
# container's state (prometheus: STUB_PROM_STATE; alertmanager: exited with STUB_AM_DOWN) and
# its compose project label (intermission) and its addresses on the compose networks
# (Prometheus on intermission_monitoring, Alertmanager on intermission_alerts; STUB_NO_NET
# leaves those out; STUB_LOOKALIKE also attaches look-alike x_monitoring / x_alerts networks,
# whose addresses 10.9.9.1 / 10.9.9.2 answer like the squatter below); an unknown id fails.
# curl: only the current containers' addresses answer: Prometheus' :9090/api/v1/rules with the
# loaded names (STUB_PROM_DOWN fails it; STUB_LAG=N fails the first N calls, a Prometheus still
# starting), Alertmanager's :9093/-/ready (fails with STUB_AM_NOTREADY). 127.0.0.1 is not the
# containers: it answers only with STUB_SQUAT set, and then with whatever makes the check pass
# (ready, and exactly the checkout's alert names).
mkdir -p "$tmp/bin"
cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
a=" $* "
if [[ "$1" == inspect ]]; then
  id="${*: -1}" st=$(cat "$STUB_STATE/prometheus") am=$(cat "$STUB_STATE/alertmanager") n=$(cat "$STUB_STATE/n")
  if [[ "$id" == "$st" ]]; then
    printf '%s intermission intermission_backend=172.30.0.%s intermission_metrics=172.31.0.%s' "${STUB_PROM_STATE:-running}" "$n" "$n"
    [[ -n "${STUB_NO_NET:-}" ]] || printf ' intermission_monitoring=172.32.0.%s' "$n"
    [[ -z "${STUB_LOOKALIKE:-}" ]] || printf ' x_monitoring=10.9.9.1'
    echo
  elif [[ "$id" == "$am" ]]; then
    printf '%s intermission' "$([[ -n "${STUB_AM_DOWN:-}" ]] && echo exited || echo running)"
    [[ -z "${STUB_LOOKALIKE:-}" ]] || printf ' x_alerts=10.9.9.2'
    [[ -n "${STUB_NO_NET:-}" ]] || printf ' intermission_alerts=172.33.0.%s' "$n"
    printf ' intermission_metrics=172.31.1.%s\n' "$n"
  else
    echo "Error: No such container: $id" >&2; exit 1
  fi
  exit 0
fi
[[ "$1" == compose ]] || exit 0
case "$a" in
  *" ps "*" --services "*)
    [[ -z "${STUB_PS_FAIL:-}" ]] || exit 1
    [[ -n "${STUB_MON:-}" && "$a" == *" --profile monitoring "* ]] || exit 0
    printf '%s\n' caddy api model node-exporter
    [[ "$a" == *" --status ${STUB_PROM_STATE:-running} "* ]] && echo prometheus
    [[ -z "${STUB_AM_DOWN:-}" && "$a" == *" --status running "* ]] && echo alertmanager
    exit 0 ;;
  *" ps -a -q "*)
    case "${STUB_PSQ_FAIL:-}" in
      "") ;;
      after) [[ $(cat "$STUB_STATE/n") == 0 ]] || exit 1 ;;
      *) exit 1 ;;
    esac
    [[ $(cat "$STUB_STATE/n") != 0 && "${STUB_GONE:-}" == "${*: -1}" ]] && exit 0
    cat "$STUB_STATE/${*: -1}"
    [[ -z "${STUB_PSQ_MULTI:-}" ]] || printf '%064x\n' $((0xc000))
    exit 0 ;;
  *" up -d"*)
    case "${STUB_UP_FAIL:-}" in
      all) exit 1 ;;
      plain) [[ "$a" == *" --force-recreate "* ]] || exit 1 ;;
      recreate) [[ "$a" != *" --force-recreate "* ]] || exit 1 ;;
    esac
    if [[ "$a" == *" --force-recreate "* && "$a" == *" prometheus "* ]]; then
      if [[ "${STUB_NO_RECREATE:-}" != both ]]; then
        n=$(( $(cat "$STUB_STATE/n") + 1 )); echo "$n" > "$STUB_STATE/n"
        [[ "${STUB_NO_RECREATE:-}" == prometheus ]] || printf '%064x\n' "$((0xa000 + n))" > "$STUB_STATE/prometheus"
        [[ "${STUB_NO_RECREATE:-}" == alertmanager ]] || printf '%064x\n' "$((0xb000 + n))" > "$STUB_STATE/alertmanager"
      fi
      [[ -n "${STUB_STALE:-}" ]] || sed -n 's/^ *- alert: *//p' "$STUB_REPO"/deploy/alerts/*.yml > "$STUB_LOADED"
    fi ;;
esac
exit 0
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="${*: -1}"
echo "curl $url" >> "$STUB_LOG"
np=""; prev=""; for x in "$@"; do [[ "$prev" == --noproxy && "$x" == '*' ]] && np=1; prev="$x"; done
[[ -n "$np" ]] || { echo "curl without --noproxy '*': $url" >> "$STUB_LOG"; exit 5; } # http_proxy is set: it would go there
n=$(cat "$STUB_STATE/n")
names() { # names FILE: a rules API answer with the alert names in FILE
  printf '{"status":"success","data":{"groups":[{"name":"intermission","file":"/x.yml","rules":['
  sep=""
  while read -r x; do [[ -n $x ]] && printf '%s{"state":"inactive","name":"%s","query":"vector(1)"}' "$sep" "$x" && sep=","; done < "$1"
  printf ']}]}}\n'
}
case "$url" in
  http://127.0.0.1:9093/-/ready) [[ -n "${STUB_SQUAT:-}" ]] || exit 7 ;;
  http://10.9.9.2:9093/-/ready) ;;
  http://10.9.9.1:9090/api/v1/rules*)
    sed -n 's/^ *- alert: *//p' "$STUB_REPO"/deploy/alerts/*.yml > "$STUB_LOADED.squat"
    names "$STUB_LOADED.squat" ;;
  http://127.0.0.1:9090/api/v1/rules*)
    [[ -n "${STUB_SQUAT:-}" ]] || exit 7
    sed -n 's/^ *- alert: *//p' "$STUB_REPO"/deploy/alerts/*.yml > "$STUB_LOADED.squat"
    names "$STUB_LOADED.squat" ;;
  "http://172.33.0.$n:9093/-/ready") [[ -z "${STUB_AM_NOTREADY:-}" ]] || exit 22 ;;
  "http://172.32.0.$n:9090/api/v1/rules"*)
    [[ -z "${STUB_PROM_DOWN:-}" ]] || exit 7
    calls=$(( $(cat "$STUB_LOADED.calls" 2>/dev/null || echo 0) + 1 )); echo "$calls" > "$STUB_LOADED.calls"
    (( calls > ${STUB_LAG:-0} )) || exit 7
    names "$STUB_LOADED" ;;
  *) exit 7 ;; # nothing else answers
esac
exit 0
EOF
chmod 755 "$tmp/bin/"*

# refresh LOADED TO [VAR=value...]: check out TO, Prometheus running with LOADED's alerts (a
# commit, or empty for none), then run refresh_monitoring. Sets $rc, $out; the docker/curl calls
# are in $tmp/log.
refresh() {
	local from="$1" to="$2"
	shift 2
	git -C "$tmp/repo" checkout -q --detach "$to"
	: >"$tmp/log"
	if [[ -n $from ]]; then
		git -C "$tmp/repo" archive "$from" deploy/alerts | tar -xO | sed -n 's/^ *- alert: *//p' >"$tmp/loaded"
	else
		: >"$tmp/loaded"
	fi
	rm -f "$tmp/loaded.calls"
	# the containers before the release: ids ...a000 and ...b000, addresses .0
	mkdir -p "$tmp/state"
	echo 0 >"$tmp/state/n"
	printf '%064x\n' $((0xa000)) >"$tmp/state/prometheus"
	printf '%064x\n' $((0xb000)) >"$tmp/state/alertmanager"
	printf 'TAG=x\n' >"$tmp/env"
	# timeout: a refresh that ignores its deadline fails here instead of hanging the job
	out="$(timeout 30 env PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_STATE="$tmp/state" STUB_REPO="$tmp/repo" STUB_LOADED="$tmp/loaded" \
		RECS_ENV_FILE="$tmp/env" RECS_LOCK_FILE="$tmp/ops.lock" RECS_MONITORING_WAIT=2 "$@" \
		http_proxy=http://proxy.invalid:3128 bash -c "source '$tmp/repo/deploy/lib.sh'; refresh_monitoring || exit 1" 2>&1)" # as release.sh calls it: errexit off
	rc=$?
}
ran() { grep -q -- "$1" "$tmp/log"; }
recreated() { grep -q -- '--profile monitoring up -d --force-recreate --no-deps prometheus alertmanager' "$tmp/log"; }

echo "== monitoring not running: nothing started, success"
refresh "$A" "$B"
((rc == 0)) && ok "exit 0" || bad "rc=$rc: $out"
ran ' up -d' && bad "ran up: $(cat "$tmp/log")" || ok "no up -d"
grep -q 'monitoring profile is not running' <<<"$out" && ok "said so" || bad "output: $out"

echo "== Prometheus stopped (exited, not restarting): left alone"
refresh "$A" "$B" STUB_MON=1 STUB_PROM_STATE=exited
((rc == 0)) && ok "exit 0" || bad "rc=$rc: $out"
ran ' up -d' && bad "ran up: $(cat "$tmp/log")" || ok "no up -d"

echo "== alerts changed: profile up, Prometheus and Alertmanager recreated, new rules checked"
refresh "$A" "$B" STUB_MON=1
((rc == 0)) && ok "exit 0" || bad "rc=$rc: $out"
ran 'compose .*--profile monitoring up -d$' && ok "profile up -d" || bad "no profile up: $(cat "$tmp/log")"
recreated && ok "recreated" || bad "not recreated: $(cat "$tmp/log")"
ran 'curl http://172.32.0.1:9090/api/v1/rules' && ok "asked the new Prometheus, at its address, for its rules" || bad "rules not checked: $(cat "$tmp/log")"
ran 'curl http://172.33.0.1:9093/-/ready' && ok "asked the new Alertmanager, at its address, whether it is ready" || bad "Alertmanager not checked: $(cat "$tmp/log")"
ran "curl without --noproxy" && bad "a curl would go through http_proxy: $(cat "$tmp/log")" || ok "every curl bypasses proxies"
ran 'curl http://127.0.0.1' && bad "asked a loopback port: $(cat "$tmp/log")" || ok "never asked a loopback port"
[[ "$(grep -n -- '--force-recreate' "$tmp/log" | cut -d: -f1)" -lt "$(grep -n 'api/v1/rules' "$tmp/log" | head -n 1 | cut -d: -f1)" ]] &&
	ok "checked after the recreate" || bad "order: $(cat "$tmp/log")"

echo "== prometheus.yml changed only: recreated"
refresh "$C" "$D" STUB_MON=1
((rc == 0)) && recreated && ok "recreated" || bad "rc=$rc: $(cat "$tmp/log")"

echo "== no monitoring change: still recreated (it may hold files older than the last release)"
refresh "$B" "$C" STUB_MON=1
((rc == 0)) && recreated && ok "recreated" || bad "rc=$rc: $(cat "$tmp/log")"

echo "== Prometheus missed an earlier refresh (holds A's rules), release C: recreated, now in line"
refresh "$A" "$C" STUB_MON=1
((rc == 0)) && recreated && ok "recreated and passes" || bad "rc=$rc: $out"
[[ "$(sort -u "$tmp/loaded")" == "$(printf '%s\n' FirewallNotLoaded HostDiskFull SiteDown Watchdog)" ]] &&
	ok "Prometheus now has C's alerts" || bad "loaded: $(cat "$tmp/loaded")"

echo "== the same commit deployed again: recreated"
refresh "$C" "$C" STUB_MON=1
((rc == 0)) && recreated && ok "recreated" || bad "rc=$rc: $(cat "$tmp/log")"

echo "== Prometheus restarting (crash loop): refreshed, not skipped"
refresh "$A" "$B" STUB_MON=1 STUB_PROM_STATE=restarting
recreated && ok "recreated" || bad "skipped: $(cat "$tmp/log")"
((rc != 0)) && ok "fails while it does not run" || bad "rc=0: $out"
grep -q 'Prometheus container [0-9a-f]* is not running (status restarting)' <<<"$out" && ok "names the status" || bad "output: $out"

echo "== an alert removed: Prometheus must drop it too"
refresh "$D" "$E" STUB_MON=1
((rc == 0)) && ok "exit 0 once it has exactly the new alerts" || bad "rc=$rc: $out"
refresh "$D" "$E" STUB_MON=1 STUB_STALE=1
((rc != 0)) && ok "old rules (SiteDown still there): fails" || bad "passed with stale rules: $out"
grep -q 'extra SiteDown' <<<"$out" && ok "names the difference" || bad "output: $out"

echo "== Prometheus keeps its old rules: fails, naming what is missing"
refresh "$A" "$B" STUB_MON=1 STUB_STALE=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
grep -q 'missing FirewallNotLoaded' <<<"$out" && ok "names the missing alert" || bad "output: $out"

echo "== Prometheus answers only after a few polls (still starting): waits, then passes"
refresh "$A" "$B" STUB_MON=1 STUB_LAG=2 RECS_MONITORING_WAIT=20
((rc == 0)) && ok "exit 0" || bad "rc=$rc: $out"
(($(grep -c 'api/v1/rules' "$tmp/log") > 2)) && ok "polled again" || bad "polls: $(grep -c 'api/v1/rules' "$tmp/log")"

echo "== the second rules file counts: Prometheus without it fails"
refresh "$A" "$B" STUB_MON=1 STUB_STALE=1
grep -q 'missing HostDiskFull' <<<"$out" && ok "names HostDiskFull" || bad "output: $out"

echo "== Prometheus never answers: fails"
start=$SECONDS
refresh "$A" "$B" STUB_MON=1 STUB_PROM_DOWN=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
((SECONDS - start < 15)) && ok "gave up after RECS_MONITORING_WAIT" || bad "took $((SECONDS - start)) s"

echo "== Alertmanager not running after the recreate: fails"
refresh "$A" "$B" STUB_MON=1 STUB_AM_DOWN=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
grep -q 'not both running' <<<"$out" && ok "says why" || bad "output: $out"

echo "== Alertmanager not ready: fails"
refresh "$A" "$B" STUB_MON=1 STUB_AM_NOTREADY=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
grep -q 'Alertmanager is not ready' <<<"$out" && ok "says why" || bad "output: $out"

echo "== the new containers do not answer, something else does on the loopback ports: fails"
refresh "$A" "$B" STUB_MON=1 STUB_SQUAT=1 STUB_PROM_DOWN=1
((rc != 0)) && ok "Prometheus: exit non-zero" || bad "rc=0, passed on a loopback answer: $out"
grep -q 'no answer from Prometheus' <<<"$out" && ok "says why" || bad "output: $out"
refresh "$A" "$B" STUB_MON=1 STUB_SQUAT=1 STUB_AM_NOTREADY=1
((rc != 0)) && ok "Alertmanager: exit non-zero" || bad "rc=0, passed on a loopback answer: $out"
grep -q 'Alertmanager is not ready' <<<"$out" && ok "says why" || bad "output: $out"
refresh "$A" "$B" STUB_MON=1 STUB_SQUAT=1 STUB_STALE=1
((rc != 0)) && ok "new Prometheus has old rules: exit non-zero" || bad "rc=0, passed on a loopback answer: $out"

echo "== the containers have no address on their compose network: fails"
refresh "$A" "$B" STUB_MON=1 STUB_SQUAT=1 STUB_NO_NET=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
grep -q 'no IPv4 address on network intermission_monitoring' <<<"$out" && ok "names the network" || bad "output: $out"

echo "== look-alike networks (x_monitoring, x_alerts) attached too: only the project's count"
refresh "$A" "$B" STUB_MON=1 STUB_LOOKALIKE=1
((rc == 0)) && ok "exit 0 on the project's networks" || bad "rc=$rc: $out"
ran 'curl http://10.9.9' && bad "asked a look-alike network's address: $(cat "$tmp/log")" || ok "never asked the look-alikes"
refresh "$A" "$B" STUB_MON=1 STUB_LOOKALIKE=1 STUB_NO_NET=1
((rc != 0)) && ok "only look-alikes: exit non-zero" || bad "rc=0 on a look-alike network: $out"

echo "== the recreate leaves the same containers: fails, without polling"
refresh "$A" "$B" STUB_MON=1 STUB_NO_RECREATE=both
((rc != 0)) && ok "exit non-zero" || bad "rc=0 with the old containers: $out"
grep -q 'not recreated' <<<"$out" && ok "says why" || bad "output: $out"
ran 'curl ' && bad "polled anyway: $(cat "$tmp/log")" || ok "no poll"

echo "== the recreate leaves one of the containers: fails, without polling"
for svc in prometheus alertmanager; do
	refresh "$A" "$B" STUB_MON=1 STUB_NO_RECREATE=$svc
	((rc != 0)) && ok "$svc kept: exit non-zero" || bad "rc=0 with the old $svc: $out"
	grep -q 'not recreated' <<<"$out" && ok "says why" || bad "output: $out"
	ran 'curl ' && bad "polled anyway: $(cat "$tmp/log")" || ok "no poll"
done

echo "== a container is gone after the recreate: fails, without polling"
for svc in prometheus alertmanager; do
	refresh "$A" "$B" STUB_MON=1 STUB_GONE=$svc
	((rc != 0)) && ok "no $svc: exit non-zero" || bad "rc=0: $out"
	grep -q 'no Prometheus or Alertmanager container after the recreate' <<<"$out" && ok "says why" || bad "output: $out"
	ran 'curl ' && bad "polled anyway: $(cat "$tmp/log")" || ok "no poll"
done

echo "== the new container ids cannot be read: fails, without polling"
refresh "$A" "$B" STUB_MON=1 STUB_PSQ_FAIL=after
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
grep -q 'no Prometheus or Alertmanager container after the recreate' <<<"$out" && ok "says why" || bad "output: $out"
ran 'curl ' && bad "polled anyway: $(cat "$tmp/log")" || ok "no poll"

echo "== compose lists more than one container for a service: fails before touching anything"
refresh "$A" "$B" STUB_MON=1 STUB_PSQ_MULTI=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
grep -q 'more than one prometheus container' <<<"$out" && ok "says so" || bad "output: $out"
grep -q -- 'remove them with `docker compose --profile monitoring rm -sf prometheus`, then run `docker compose --profile monitoring up -d`' <<<"$out" && ok "gives the way out" || bad "output: $out"
ran ' up -d' && bad "ran up: $(cat "$tmp/log")" || ok "no up -d"

echo "== the old container ids cannot be read: fails before touching anything"
refresh "$A" "$B" STUB_MON=1 STUB_PSQ_FAIL=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
ran ' up -d' && bad "ran up: $(cat "$tmp/log")" || ok "no up -d"

echo "== docker compose ps fails: fails, not skipped"
refresh "$A" "$B" STUB_MON=1 STUB_PS_FAIL=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
ran ' up -d' && bad "ran up: $(cat "$tmp/log")" || ok "no up -d"

echo "== up -d fails: fails"
for f in all plain recreate; do
	refresh "$A" "$B" STUB_MON=1 STUB_UP_FAIL=$f
	((rc != 0)) && ok "$f: exit non-zero" || bad "$f: rc=0: $out"
	ran 'api/v1/rules' && bad "$f: went on to poll Prometheus" || ok "$f: stopped there"
done
refresh "$A" "$B" STUB_MON=1 STUB_UP_FAIL=recreate
grep -q 'recreating Prometheus and Alertmanager failed' <<<"$out" && ok "says the recreate failed" || bad "output: $out"

echo "== RECS_MONITORING_WAIT not a number: fails before touching anything"
for w in 90s 'a[$(touch '"$tmp"'/pwned)]'; do
	refresh "$A" "$B" STUB_MON=1 RECS_MONITORING_WAIT="$w"
	((rc != 0)) && ok "'$w' refused" || bad "rc=0 for '$w': $out"
	ran ' up -d' && bad "ran up for '$w'" || ok "no up -d for '$w'"
done
[[ ! -e "$tmp/pwned" ]] && ok "not evaluated" || bad "RECS_MONITORING_WAIT was evaluated"

echo "== rule_file_alerts: '- alert: Name' lines only"
mkdir -p "$tmp/rf"
printf '%s\n' 'groups:' '  - name: g' '    rules:' '      - alert: Foo' '        expr: up' \
	'      -   alert: Bar  ' '      # - alert: Commented' '      - record: job:x' '        expr: up' >"$tmp/rf/a.yml"
printf '%s\n' '      - alert: Foo' '      - alert: Baz' >"$tmp/rf/b.yml"
got="$(bash -c "source '$tmp/repo/deploy/lib.sh'; rule_file_alerts '$tmp/rf'" 2>&1 | paste -sd' ')"
[[ "$got" == "Bar Baz Foo" ]] && ok "Bar Baz Foo" || bad "got '$got'"
got="$(bash -c "source '$tmp/repo/deploy/lib.sh'; rule_file_alerts '$tmp/none'" 2>&1)"
[[ -z "$got" ]] && ok "no files: none" || bad "got '$got'"

echo
if ((fails > 0)); then
	echo "test_release_monitoring: $fails failure(s)" >&2
	exit 1
fi
echo "test_release_monitoring: all passed"
