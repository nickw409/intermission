#!/usr/bin/env bash
# Tests for lib.sh refresh_monitoring, which release.sh runs after a successful release: when the
# monitoring profile runs, it brings it in line with the deployed commit's files. Prometheus and
# Alertmanager read their config and rules only at start, and a checkout replaces those files, so
# a running one keeps the old ones until it is recreated (#190). Docker and curl are stubbed; the
# stub Prometheus "loads" the checkout's alert names only when it is (re)created.
#   - monitoring not running: nothing is started or recreated, success
#   - running: `--profile monitoring up -d` (new or changed services start); Prometheus and
#     Alertmanager are recreated only when deploy/monitoring/ or deploy/alerts/ changed between
#     the two commits, or the previous commit is unknown
#   - afterwards Prometheus must report exactly the commit's alerts (added and removed ones);
#     a Prometheus that keeps old rules, or never answers, fails within RECS_MONITORING_WAIT
#   - a failing `up -d` fails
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

# ---- fixture: A, then B (alerts change), C (no monitoring change), D (prometheus.yml only),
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
B="$(commit B)"
echo "readme" >"$tmp/repo/README"
C="$(commit C)"
echo "# prometheus D" >"$tmp/repo/deploy/monitoring/prometheus.yml"
D="$(commit D)"
rules Watchdog FirewallNotLoaded >"$tmp/repo/deploy/alerts/intermission.yml"
E="$(commit E)"

# ---- stubs ----
# docker compose: `ps --status running --services` lists the monitoring services when STUB_MON is
# set (and --profile monitoring is given). `up -d` fails when STUB_UP_FAIL is set; one that
# recreates prometheus makes the stub Prometheus load the checkout's alert names, unless
# STUB_STALE is set. curl: /api/v1/rules answers with the loaded names; STUB_PROM_DOWN fails it.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
[[ "$1" == compose ]] || exit 0
a=" $* "
case "$a" in
  *" ps --status running --services "*)
    [[ -n "${STUB_MON:-}" && "$a" == *" --profile monitoring "* ]] && printf '%s\n' caddy api model prometheus alertmanager node-exporter
    exit 0 ;;
  *" up -d"*)
    [[ -z "${STUB_UP_FAIL:-}" ]] || exit 1
    if [[ "$a" == *" --force-recreate "* && "$a" == *" prometheus "* && -z "${STUB_STALE:-}" ]]; then
      sed -n 's/^ *- alert: *//p' "$STUB_REPO"/deploy/alerts/*.yml > "$STUB_LOADED"
    fi ;;
esac
exit 0
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="${*: -1}"
echo "curl $url" >> "$STUB_LOG"
[[ -z "${STUB_PROM_DOWN:-}" ]] || exit 7
case "$url" in
  *9090/api/v1/rules*)
    printf '{"status":"success","data":{"groups":[{"name":"intermission","file":"/x.yml","rules":['
    sep=""
    while read -r n; do [[ -n $n ]] && printf '%s{"state":"inactive","name":"%s","query":"vector(1)"}' "$sep" "$n" && sep=","; done < "$STUB_LOADED"
    printf ']}]}}\n' ;;
esac
exit 0
EOF
chmod 755 "$tmp/bin/"*

# refresh FROM TO [VAR=value...]: check out TO, Prometheus running with FROM's alerts loaded,
# then run refresh_monitoring FROM TO. Sets $rc, $out; the docker/curl calls are in $tmp/log.
refresh() {
	local from="$1" to="$2"
	shift 2
	git -C "$tmp/repo" checkout -q --detach "$to"
	: >"$tmp/log"
	if [[ -n $from ]]; then
		git -C "$tmp/repo" show "$from:deploy/alerts/intermission.yml" | sed -n 's/^ *- alert: *//p' >"$tmp/loaded"
	else
		: >"$tmp/loaded"
	fi
	printf 'TAG=x\n' >"$tmp/env"
	out="$(env PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_REPO="$tmp/repo" STUB_LOADED="$tmp/loaded" \
		RECS_ENV_FILE="$tmp/env" RECS_LOCK_FILE="$tmp/ops.lock" RECS_MONITORING_WAIT=2 "$@" \
		bash -c "source '$tmp/repo/deploy/lib.sh'; refresh_monitoring '$from' '$to'" 2>&1)"
	rc=$?
}
ran() { grep -q -- "$1" "$tmp/log"; }
recreated() { grep -q -- '--profile monitoring up -d --force-recreate --no-deps prometheus alertmanager' "$tmp/log"; }

echo "== monitoring not running: nothing started, success"
refresh "$A" "$B"
((rc == 0)) && ok "exit 0" || bad "rc=$rc: $out"
ran ' up -d' && bad "ran up: $(cat "$tmp/log")" || ok "no up -d"
grep -q 'monitoring profile is not running' <<<"$out" && ok "said so" || bad "output: $out"

echo "== alerts changed: profile up, Prometheus and Alertmanager recreated, new rules checked"
refresh "$A" "$B" STUB_MON=1
((rc == 0)) && ok "exit 0" || bad "rc=$rc: $out"
ran 'compose .*--profile monitoring up -d$' && ok "profile up -d" || bad "no profile up: $(cat "$tmp/log")"
recreated && ok "recreated" || bad "not recreated: $(cat "$tmp/log")"
ran 'curl http://127.0.0.1:9090/api/v1/rules' && ok "asked Prometheus for its rules" || bad "rules not checked"
[[ "$(grep -n -- '--force-recreate' "$tmp/log" | cut -d: -f1)" -lt "$(grep -n 'api/v1/rules' "$tmp/log" | head -n 1 | cut -d: -f1)" ]] &&
	ok "checked after the recreate" || bad "order: $(cat "$tmp/log")"

echo "== prometheus.yml changed only: recreated"
refresh "$C" "$D" STUB_MON=1
((rc == 0)) && recreated && ok "recreated" || bad "rc=$rc: $(cat "$tmp/log")"

echo "== no monitoring change: profile up, nothing recreated"
refresh "$B" "$C" STUB_MON=1
((rc == 0)) && ok "exit 0" || bad "rc=$rc: $out"
ran 'compose .*--profile monitoring up -d$' && ok "profile up -d" || bad "no profile up: $(cat "$tmp/log")"
recreated && bad "recreated without a change" || ok "not recreated"

echo "== previous commit unknown: recreated"
refresh "" "$B" STUB_MON=1
((rc == 0)) && recreated && ok "recreated" || bad "rc=$rc: $(cat "$tmp/log")"

echo "== an alert removed: Prometheus must drop it too"
refresh "$D" "$E" STUB_MON=1
((rc == 0)) && ok "exit 0 once it has exactly the new alerts" || bad "rc=$rc: $out"
refresh "$D" "$E" STUB_MON=1 STUB_STALE=1
((rc != 0)) && ok "old rules (SiteDown still there): fails" || bad "passed with stale rules: $out"
grep -q 'SiteDown' <<<"$out" && ok "names the difference" || bad "output: $out"

echo "== Prometheus keeps its old rules: fails, naming what is missing"
refresh "$A" "$B" STUB_MON=1 STUB_STALE=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
grep -q 'FirewallNotLoaded' <<<"$out" && ok "names the missing alert" || bad "output: $out"

echo "== Prometheus never answers: fails"
start=$SECONDS
refresh "$A" "$B" STUB_MON=1 STUB_PROM_DOWN=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"
((SECONDS - start < 15)) && ok "gave up after RECS_MONITORING_WAIT" || bad "took $((SECONDS - start)) s"

echo "== up -d fails: fails"
refresh "$A" "$B" STUB_MON=1 STUB_UP_FAIL=1
((rc != 0)) && ok "exit non-zero" || bad "rc=0: $out"

echo
if ((fails > 0)); then
	echo "test_release_monitoring: $fails failure(s)" >&2
	exit 1
fi
echo "test_release_monitoring: all passed"
