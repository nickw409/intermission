#!/usr/bin/env bash
# Unit tests for deploy/lib.sh guards:
#   - placeholder secrets (change-me*) are refused before anything starts
#   - deploy/.env is forced to mode 0600
#   - short_sha only accepts commits that exist in this repository
#   - one shared lock serialises release/backup/nightly/restore-drill; nested calls pass
#   - training_changed: which commit pairs recommend a retrain
#   - acquire_lock: a busy lock is a temporary failure (exit 75)
#   - limit: passes output and exit code through; past the limit it exits 124 and leaves no child
#   - check_artifact: exit codes, the old-image skip and fail-closed start errors (compose stubbed)
#   - .env.example's TAG is lib.sh's TAG_PLACEHOLDER (release.sh reads it as nothing deployed yet)
#   - run_as_deploy_user: re-runs the command as the deploy user only when Docker refuses with
#     "permission denied" and that user exists and is not the caller (docker and sudo stubbed);
#     started as root (sudo deploy/release.sh), re-runs as the deploy user whenever one exists
#
#   deploy/tests/test_lib.sh
# ok/bad always succeed, so `cond && ok || bad` is a safe if-then-else; snippets passed to
# run_lib are single-quoted on purpose (they expand inside the child shell).
# shellcheck disable=SC2015,SC2016
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }

# run_lib SNIPPET: run SNIPPET in a fresh bash with lib.sh sourced; prints combined output.
run_lib() {
  RECS_ENV_FILE="$tmp/env" RECS_LOCK_FILE="$tmp/ops.lock" \
    bash -c "source '$here/lib.sh'; $1" 2>&1
}

good_env() {
  cat > "$tmp/env" <<'EOF'
TAG=0000000
RECS_SITE_ORIGIN=http://localhost:8080
SMOKE_USERNAME=smoke-test
SMOKE_PASSWORD=a-real-long-random-test-password
GRAFANA_ADMIN_PASSWORD=another-real-password
EOF
  chmod 600 "$tmp/env"
}

echo "== placeholder secrets"
good_env
if out="$(run_lib 'require_env_file; echo PASSED')" && grep -q PASSED <<<"$out"; then
  ok "real values accepted"
else
  bad "real values rejected: $out"
fi
for key in SMOKE_PASSWORD GRAFANA_ADMIN_PASSWORD TMDB_API_KEY; do
  good_env
  echo "$key=change-me-please" >> "$tmp/env"
  if out="$(run_lib 'require_env_file; echo PASSED')"; then
    bad "$key=change-me-please accepted"
  elif grep -q "$key" <<<"$out" && ! grep -q 'change-me-please' <<<"$out"; then
    ok "$key placeholder refused (value not echoed)"
  else
    bad "$key refusal message: $out"
  fi
done
good_env
cp "$here/.env.example" "$tmp/env"; chmod 600 "$tmp/env"
if run_lib 'require_env_file' >/dev/null; then bad ".env.example accepted as-is"; else ok ".env.example refused as-is"; fi

echo "== env file mode"
good_env
chmod 644 "$tmp/env"
run_lib 'require_env_file' >/dev/null
mode="$(stat -c %a "$tmp/env")"
[[ "$mode" == 600 ]] && ok "0644 env file tightened to 0600" || bad "env file mode is $mode after require_env_file"

echo "== short_sha"
good_env
head="$(git -C "$here" rev-parse --short=7 HEAD)"
out="$(run_lib 'short_sha HEAD')"
[[ "$out" == "$head" ]] && ok "HEAD -> $head" || bad "short_sha HEAD gave '$out'"
if out="$(run_lib 'short_sha deadbee')"; then bad "unknown SHA accepted: $out"; else ok "unknown SHA refused"; fi
if out="$(run_lib 'short_sha "x; rm -rf /"')"; then bad "garbage ref accepted: $out"; else ok "garbage ref refused"; fi

echo "== shared lock"
good_env
# Hold the lock in the background for 5 s.
RECS_ENV_FILE="$tmp/env" RECS_LOCK_FILE="$tmp/ops.lock" \
  bash -c "source '$here/lib.sh'; acquire_lock holder 5; touch '$tmp/held'; sleep 5" &
holder=$!
for _ in $(seq 1 50); do [[ -f "$tmp/held" ]] && break; sleep 0.1; done
out="$(run_lib 'acquire_lock second 1; echo GOT')"; rc=$?
if [[ $rc -eq 0 ]]; then
  bad "second holder got the lock: $out"
else
  [[ $rc -eq 75 ]] && ok "busy lock: exit 75 (temporary)" || bad "busy lock: exit $rc"
  grep -q 'holder' <<<"$out" && ok "second operation refused, names the holder" || bad "holder not named: $out"
fi
wait "$holder"
out="$(run_lib 'acquire_lock outer 1; bash -c "source \"$DEPLOY_DIR/lib.sh\"; acquire_lock inner 1; echo NESTED"')"
grep -q NESTED <<<"$out" && ok "nested script reuses the held lock" || bad "nested acquire failed: $out"
out="$(run_lib 'acquire_lock again 1; echo GOT')"
grep -q GOT <<<"$out" && ok "lock free again after the holder exits" || bad "lock not released: $out"

out="$(run_lib 'acquire_lock x notanumber; echo GOT')"; rc=$?
[[ $rc -eq 1 && "$out" != *GOT* ]] && ok "flock error: exit 1, not taken for a busy lock" || bad "flock error: rc=$rc $out"

echo "== limit"
# A command that ignores TERM takes the 10 s until KILL: started here, checked at the end.
run_lib "rc=0; limit 1 bash -c 'trap \"\" TERM; sleep 25' || rc=\$?; timed_out \$rc && echo timed_out=\$rc" > "$tmp/stubborn" </dev/null &
stubborn=$! stubborn_from=$SECONDS
out="$(run_lib 'rc=0; limit 5 bash -c "echo hi; exit 3" || rc=$?; echo "rc=$rc"')"
[[ "$out" == $'hi\nrc=3' ]] && ok "within the limit: output and exit code kept" || bad "within: $out"
s=$SECONDS
out="$(run_lib "rc=0; limit 1 bash -c 'sleep 30 >/dev/null 2>&1 & echo \$! > \"$tmp/child\"; wait' || rc=\$?; echo rc=\$rc" </dev/null)"   # not a terminal, whoever runs this
[[ "$out" == *rc=124* && $((SECONDS - s)) -lt 10 ]] && ok "over the limit: exit 124" || bad "over: $out ($((SECONDS - s)) s)"
sleep 0.2
[[ -s "$tmp/child" ]] && ! kill -0 "$(cat "$tmp/child")" 2>/dev/null && ok "its children are stopped too" || bad "child $(cat "$tmp/child") survived"

out="$(run_lib "acquire_lock x 1; limit 5 bash -c '[[ ! -e /proc/self/fd/9 ]] && echo CLOSED'")"
[[ "$out" == *CLOSED* ]] && ok "the command does not inherit the lock" || bad "lock inherited: $out"
for v in RECS_UP_TIMEOUT=5min RECS_SMOKE_TIMEOUT=0 RECS_CHECK_TIMEOUT=-1 RECS_VERIFY_TIMEOUT=x RECS_FETCH_TIMEOUT=1.5 RECS_QUICK_TIMEOUT=0; do
  out="$(env "$v" bash -c "source '$here/lib.sh'; require_limits; echo GOT" 2>&1)"; rc=$?
  [[ $rc -eq 1 && "$out" == *"${v%%=*}"* && "$out" != *GOT* ]] && ok "require_limits refuses $v" || bad "$v: rc=$rc $out"
done
out="$(RECS_UP_TIMEOUT=5 run_lib 'require_limits; echo GOT')"
[[ "$out" == GOT ]] && ok "require_limits accepts whole seconds" || bad "valid limit: $out"

echo "== training_changed"
# A throwaway repository: base commit, then one commit outside the training source, then one
# inside it. REPO_DIR is reassigned after lib.sh is sourced.
repo="$tmp/repo"
git init -q "$repo"
g() { git -C "$repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
mkdir -p "$repo/core" "$repo/web" "$repo/configs"
echo a > "$repo/core/model.cpp"; echo a > "$repo/web/app.tsx"; echo a > "$repo/configs/knn.json"
g add -A && g commit -q -m base
base="$(g rev-parse --short=7 HEAD)"
echo b > "$repo/web/app.tsx"; g commit -q -am web
web="$(g rev-parse --short=7 HEAD)"
echo b > "$repo/configs/knn.json"; g commit -q -am configs
cfg="$(g rev-parse --short=7 HEAD)"
tc() { run_lib "REPO_DIR='$repo'; training_changed $1 $2 && echo RC0 || echo RC\$?"; }
[[ "$(tc "$base" "$web")" == RC1 ]] && ok "web-only change: no retrain" || bad "web-only change gave $(tc "$base" "$web")"
[[ "$(tc "$base" "$cfg")" == RC0 ]] && ok "configs change: retrain recommended" || bad "configs change gave $(tc "$base" "$cfg")"
[[ "$(tc "$web" "$web")" == RC1 ]] && ok "same commit: no retrain" || bad "same commit gave $(tc "$web" "$web")"
[[ "$(tc unknown "$cfg")" == RC2 ]] && ok "git_sha unknown: cannot tell" || bad "unknown gave $(tc unknown "$cfg")"
[[ "$(tc deadbee "$cfg")" == RC2 ]] && ok "commit not in repo: cannot tell" || bad "missing commit gave $(tc deadbee "$cfg")"
[[ "$(tc "'-p'" "$cfg")" == RC2 ]] && ok "option-like git_sha refused" || bad "option-like gave $(tc "'-p'" "$cfg")"

for d in core train; do
  mkdir -p "$repo/$d"; echo a > "$repo/$d/x.cpp"; g add -A; g commit -q -m "add $d"
  before="$(g rev-parse HEAD)"  # full 40-character id as FROM
  echo b > "$repo/$d/x.cpp"; g commit -q -am "change $d"
  [[ "$(tc "$before" "$(g rev-parse --short=7 HEAD)")" == RC0 ]] && ok "$d/ change (full-length FROM): retrain recommended" || bad "$d/ change gave $(tc "$before" HEAD)"
done
[[ "$(tc "$(g rev-parse HEAD)" "$(g rev-parse --short=7 HEAD)")" == RC1 ]] && ok "full-length FROM, same commit: no retrain" || bad "full-length same commit"
[[ "$(tc "$(g rev-parse HEAD)a" HEAD)" == RC2 ]] && ok "41-character FROM: cannot tell" || bad "41 chars accepted"
[[ "$(tc "$(g rev-parse "HEAD^{tree}")" HEAD)" == RC2 ]] && ok "a tree id is not a commit: cannot tell" || bad "tree id accepted"
[[ "$(tc "$base" deadbeefdeadbeef)" == RC2 ]] && ok "TO not a commit: cannot tell" || bad "bad TO gave $(tc "$base" deadbeefdeadbeef)"

# A branch named like a commit id prefix must not be resolved instead of the commit.
g branch "$base" "$cfg"
[[ "$(tc "$base" "$cfg")" == RC0 ]] && ok "hex-named branch ignored, the commit is used" || bad "hex-named branch gave $(tc "$base" "$cfg")"
for f in cmake/deps.cmake CMakeLists.txt CMakePresets.json deploy/docker/train.Dockerfile; do
  mkdir -p "$repo/$(dirname "$f")"; echo a > "$repo/$f"; g add -A; g commit -q -m "add $f"
  before="$(g rev-parse --short=7 HEAD)"
  echo b > "$repo/$f"; g commit -q -am "change $f"
  [[ "$(tc "$before" "$(g rev-parse --short=7 HEAD)")" == RC0 ]] && ok "$f change: retrain recommended" || bad "$f change not detected"
done

echo "== check_artifact"
# compose is stubbed: --help prints $HELP (exit $HELP_RC); the check prints $OUT (exit $CHECK_RC).
# The stub also records the arguments, so the test sees which service and TAG were used.
ca() {
  run_lib "compose() { echo \"TAG=\$TAG \$*\" >> '$tmp/compose.args'
    if [[ \" \$* \" == *' --help '* ]]; then echo \"\$HELP\"; return \"\$HELP_RC\"; fi
    [[ -n \"\$OUT\" ]] && echo \"\$OUT\"; return \"\$CHECK_RC\"; }
  out=\"\$(check_artifact abc1234)\" && rc=0 || rc=\$?; echo \"rc=\$rc out=[\$out]\""
}
: > "$tmp/compose.args"
out="$(HELP='--artifacts --check' HELP_RC=0 OUT=$'version=v1\ngit_sha=abc1234' CHECK_RC=0 ca)"
grep -q 'rc=0 out=\[version=v1' <<<"$out" && ok "check passes: output passed through" || bad "pass case: $out"
grep -q '^TAG=abc1234 run --rm --no-deps --pull never -T --name intermission-model-check-[0-9]* model-check$' "$tmp/compose.args" \
  && ok "runs model-check with the release's TAG" || bad "compose called as: $(cat "$tmp/compose.args")"
grep -qw 'model' <(sed 's/model-check//g' "$tmp/compose.args") && bad "used the live model service" || ok "never uses the live model service"
out="$(HELP='--artifacts --check' HELP_RC=0 OUT='' CHECK_RC=3 ca)"
grep -q 'rc=3 out=\[\]' <<<"$out" && ok "refused artifact: exit 3" || bad "refused case: $out"
out="$(HELP='--artifacts --check' HELP_RC=0 OUT='' CHECK_RC=4 ca)"
grep -q 'rc=4 out=\[\]' <<<"$out" && ok "no CURRENT: exit 4" || bad "no-CURRENT case: $out"
out="$(HELP='--artifacts --socket' HELP_RC=0 OUT='' CHECK_RC=0 ca)"
grep -q 'rc=0 out=\[\]' <<<"$out" && grep -q 'predates --check' <<<"$out" \
  && ok "image without --check: skipped with a warning" || bad "old-image case: $out"
out="$(HELP='Error response from daemon: no such image' HELP_RC=1 OUT='' CHECK_RC=0 ca)"
grep -q 'rc=2 out=\[\]' <<<"$out" && grep -q 'no such image' <<<"$out" \
  && ok "image that cannot start: fails, with the reason" || bad "start-failure case: $out"

echo "== TAG placeholder"
out="$(run_lib 'grep -qx "TAG=$TAG_PLACEHOLDER" "$DEPLOY_DIR/.env.example" && echo match')"
grep -qx match <<<"$out" && ok ".env.example ships TAG=\$TAG_PLACEHOLDER" || bad ".env.example TAG is not lib.sh's TAG_PLACEHOLDER: $out"

echo "== run_as_deploy_user"
mkdir -p "$tmp/rbin"
# Stubs. docker: `docker version` prints $STUB_INFO_OUT on stderr (as Docker does) and exits
# $STUB_INFO_RC. sudo: prints each argument in brackets, so argument boundaries show. id: the
# caller is $STUB_ME with uid $STUB_MYUID (default 1000, not root); only user $STUB_USER exists,
# with uid $STUB_UID and groups $STUB_GROUPS. stat -c %U: the checkout belongs to $STUB_OWNER
# (default root); stat -c %u: uid $STUB_OWNER_UID (0 if the owner is root, else 1002).
cat > "$tmp/rbin/docker" <<'EOF'
#!/usr/bin/env bash
[[ -n "${STUB_INFO_OUT:-}" ]] && printf '%s\n' "$STUB_INFO_OUT" >&2
exit "${STUB_INFO_RC:-0}"
EOF
cat > "$tmp/rbin/sudo" <<'EOF'
#!/usr/bin/env bash
printf 'SUDO'; printf ' [%s]' "$@"; echo
exit "${STUB_SUDO_RC:-0}"
EOF
cat > "$tmp/rbin/id" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  -un) echo "${STUB_ME:-admin}" ;;
  -u) echo "${STUB_MYUID:-1000}" ;;
  "-u -- ${STUB_USER:-deploy}") echo "${STUB_UID:-1001}" ;;
  "-nG -- ${STUB_USER:-deploy}") echo "${STUB_GROUPS:-deploy docker}" ;;
  *) exit 1 ;;
esac
EOF
cat > "$tmp/rbin/stat" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2" == "-c %U" ]] && { echo "${STUB_OWNER:-root}"; exit 0; }
[[ "$1 $2" == "-c %u" ]] && { [[ "${STUB_OWNER:-root}" == root ]] && echo 0 || echo "${STUB_OWNER_UID:-1002}"; exit 0; }
exec /usr/bin/stat "$@"
EOF
chmod +x "$tmp/rbin/docker" "$tmp/rbin/sudo" "$tmp/rbin/id" "$tmp/rbin/stat"
denied='permission denied while trying to connect to the docker API at unix:///var/run/docker.sock'
# Overrides of the caller's own shell that a re-run refuses are dropped first (lib.sh's own list),
# so a developer shell that exports one does not fail these cases.
scrub=(-u DOCKER_HOST -u DOCKER_CONTEXT -u RECS_DEPLOY_USER)
for v in $(bash -c "source '$here/lib.sh'; dropped_overrides"); do scrub+=(-u "$v"); done
# rad [VAR=value...]: run_as_deploy_user for a sample command (an argument with a space, an empty
# one and an option); prints the output, "continued" if it returned, and "rc=N" on its own line.
rad() {
  env "${scrub[@]}" PATH="$tmp/rbin:$PATH" "$@" \
    bash -c "source '$here/lib.sh'; run_as_deploy_user /x/deploy/release.sh 'a b' '' --no-rollback; echo continued" 2>&1
  echo "rc=$?"
}
sudo_line='SUDO [-u] [deploy] [-H] [--] [/x/deploy/release.sh] [a b] [] [--no-rollback]'
out="$(rad STUB_INFO_RC=0)"
grep -qx continued <<<"$out" && ! grep -q SUDO <<<"$out" && ok "Docker reachable: runs as is" || bad "reachable case: $out"
out="$(rad STUB_INFO_RC=1 STUB_INFO_OUT='Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?')"
grep -qx continued <<<"$out" && ! grep -q SUDO <<<"$out" && ok "daemon down: left to the real command" || bad "daemon-down case: $out"
out="$(rad STUB_INFO_RC=1 STUB_INFO_OUT='Error response from daemon: denied: requested access to the resource is denied')"
grep -qx continued <<<"$out" && ! grep -q SUDO <<<"$out" && ok "registry 'denied': left to the real command" || bad "registry-denied case: $out"
out="$(rad STUB_INFO_RC=1 STUB_INFO_OUT="$denied")"
grep -qxF "$sudo_line" <<<"$out" && ! grep -qx continued <<<"$out" \
  && ok "permission denied: re-runs the same command, arguments intact, as deploy" || bad "re-run case: $out"
# build.sh does the same from an admin shell (the lift steps in deploy.md run it there).
out="$(env "${scrub[@]}" PATH="$tmp/rbin:$PATH" STUB_INFO_RC=1 \
  STUB_INFO_OUT="$denied" "$here/build.sh" --force HEAD 2>&1)"
grep -qxF "SUDO [-u] [deploy] [-H] [--] [$here/build.sh] [--force] [HEAD]" <<<"$out" \
  && ok "build.sh: re-runs itself as deploy" || bad "build.sh re-run: $out"
grep -q "re-running as deploy" <<<"$out" && ok "re-run logged" || bad "re-run not logged: $out"
# expect_refused LABEL PATTERN [VAR=value...]: exits 1 with PATTERN in the message, never runs sudo.
expect_refused() {
  local label="$1" pattern="$2"; shift 2
  out="$(rad STUB_INFO_RC=1 STUB_INFO_OUT="$denied" "$@")"
  grep -qx 'rc=1' <<<"$out" && grep -q -- "$pattern" <<<"$out" && ! grep -q SUDO <<<"$out" \
    && ok "$label" || bad "$label: $out"
}
expect_refused "already the deploy user: names the docker group" "add deploy to the docker group" STUB_ME=deploy
expect_refused "no such deploy user: says so" "no user deploy on this host" STUB_USER=someone-else
expect_refused "deploy user with uid 0: refused" "must not be root" STUB_UID=0
expect_refused "deploy user outside the docker group: refused" "not in the docker group either" STUB_GROUPS=deploy
expect_refused "deploy only in a docker-like group: refused" "not in the docker group either" STUB_GROUPS="deploy dockerroot"
expect_refused "DOCKER_HOST set: stops instead of switching daemon" "DOCKER_HOST" DOCKER_HOST=tcp://elsewhere:2375
expect_refused "DOCKER_CONTEXT set: stops" "DOCKER_CONTEXT" DOCKER_CONTEXT=other
expect_refused "RECS_DEPLOY_USER not a user name: refused" "not a user name" RECS_DEPLOY_USER=-x
# sudo resets the environment: an override the re-run would lose stops it instead (the drill's
# RECS_ENV_FILE would otherwise become the real deploy/.env).
expect_refused "RECS_* override would be dropped: refused, names it" "RECS_ENV_FILE" RECS_ENV_FILE=/x/env
expect_refused "COMPOSE_PROJECT_NAME would be dropped: refused" "COMPOSE_PROJECT_NAME" COMPOSE_PROJECT_NAME=scratch
expect_refused "TAG would be dropped: refused" "TAG" TAG=abc1234
# Every name compose interpolates or smoke.sh reads from the environment would be dropped by the
# re-run (the shell environment wins over deploy/.env): each one is refused.
names="$(grep -oh '\${[A-Z_][A-Z0-9_]*' "$here"/compose*.yaml "$here/smoke.sh" | tr -d '${' | sort -u | grep -vx BASH_SOURCE)"
missing=""
for n in $names; do
  out="$(rad STUB_INFO_RC=1 STUB_INFO_OUT="$denied" "$n=x")"
  grep -qx 'rc=1' <<<"$out" && grep -q -- "$n" <<<"$out" && ! grep -q SUDO <<<"$out" || missing+=" $n"
done
[[ -n "$names" && -z "$missing" ]] && ok "every compose and smoke.sh variable is refused ($(wc -w <<<"$names") names)" \
  || bad "not refused:${missing:- (no names found)}"

echo "== run_as_deploy_user as root (sudo deploy/release.sh, #156)"
# Root reaches Docker directly, so Docker's answer is not consulted: the stubbed docker succeeds.
# The caller's own overrides are dropped first ($scrub, above).
# radr [VAR=value...]: rad, as root.
radr() {
  env "${scrub[@]}" PATH="$tmp/rbin:$PATH" STUB_ME=root STUB_MYUID=0 STUB_INFO_RC=0 "$@" \
    bash -c "source '$here/lib.sh'; run_as_deploy_user /x/deploy/release.sh 'a b' '' --no-rollback; echo continued" 2>&1
  echo "rc=$?"
}
out="$(radr)"
grep -qxF "$sudo_line" <<<"$out" && ! grep -qx continued <<<"$out" \
  && ok "root, deploy user in the docker group: re-runs as deploy, arguments intact" || bad "root re-run: $out"
grep -q "running as root; re-running as deploy" <<<"$out" && ok "root re-run logged" || bad "root re-run not logged: $out"
out="$(radr STUB_USER=someone-else)"
grep -qx continued <<<"$out" && grep -qx 'rc=0' <<<"$out" && ! grep -q SUDO <<<"$out" \
  && ok "root, no deploy user (dev machine, drill): runs as root" || bad "root without deploy user: $out"
out="$(radr STUB_USER=someone-else RECS_HISTORY_FILE=/x/h)"
grep -qx continued <<<"$out" && ! grep -q SUDO <<<"$out" \
  && ok "root, no deploy user, RECS_* overrides: runs as root with them" || bad "root drill overrides: $out"
# expect_refused_root LABEL PATTERN [VAR=value...]: as root, exits 1 naming PATTERN, never sudo.
expect_refused_root() {
  local label="$1" pattern="$2"; shift 2
  out="$(radr "$@")"
  grep -qx 'rc=1' <<<"$out" && grep -q -- "$pattern" <<<"$out" && ! grep -q SUDO <<<"$out" \
    && ! grep -qx continued <<<"$out" && ok "$label" || bad "$label: $out"
}
expect_refused_root "root, deploy user outside the docker group: refused, not run as root" \
  "deploy is not in the docker group" STUB_GROUPS=deploy
expect_refused_root "root, deploy user with uid 0: refused (no loop)" "must not be root" STUB_UID=0
expect_refused_root "root, named RECS_DEPLOY_USER missing: refused" "no user ops on this host" \
  RECS_DEPLOY_USER=ops STUB_USER=deploy
expect_refused_root "root, RECS_* override would be dropped: refused, names it" "RECS_ENV_FILE" \
  RECS_ENV_FILE=/x/env
expect_refused_root "root, DOCKER_HOST set: refused" "DOCKER_HOST" DOCKER_HOST=tcp://elsewhere:2375
expect_refused_root "root, DOCKER_CONTEXT set: refused" "DOCKER_CONTEXT" DOCKER_CONTEXT=other
expect_refused_root "root, RECS_DATA_DIR override: refused, names it" "RECS_DATA_DIR" RECS_DATA_DIR=/x/d
out="$(radr RECS_DATA_DIR=/x/d RECS_HISTORY_FILE=/x/h)"
grep -q RECS_DATA_DIR <<<"$out" && grep -q RECS_HISTORY_FILE <<<"$out" && grep -qx 'rc=1' <<<"$out" \
  && ok "root, two RECS_* overrides: both named" || bad "root two overrides: $out"
expect_refused_root "root, deploy only in a docker-like group: refused" "not in the docker group" STUB_GROUPS="deploy dockerroot"
expect_refused_root "root, RECS_DEPLOY_USER not a user name: refused" "not a user name" RECS_DEPLOY_USER=-x
out="$(env "${scrub[@]}" PATH="$tmp/rbin:$PATH" STUB_ME=root STUB_MYUID=0 STUB_INFO_RC=0 STUB_SUDO_RC=7 \
  bash -c "source '$here/lib.sh'; run_as_deploy_user /x/r; echo continued" 2>&1; echo "rc=$?")"
grep -qx 'rc=7' <<<"$out" && ! grep -qx continued <<<"$out" \
  && ok "root re-run: its exit status is the script's" || bad "root re-run status: $out"
expect_refused_root "root, COMPOSE_FILE would be dropped: refused" "COMPOSE_FILE" COMPOSE_FILE=/x/c.yaml
expect_refused_root "root, TAG would be dropped: refused" "TAG" TAG=abc1234
# No user named deploy, but the checkout is someone's (a deploy user under another name): running
# as root would leave root-owned files again, so it refuses and names the owner.
expect_refused_root "root, no deploy user, checkout owned by ops: refused, names ops" "belongs to ops" \
  STUB_USER=someone-else STUB_OWNER=ops
expect_refused_root "root, no deploy user, checkout owner has no name: refused by uid" "belongs to" \
  STUB_USER=someone-else STUB_OWNER=UNKNOWN STUB_OWNER_UID=4242
out="$(radr STUB_USER=someone-else STUB_OWNER=ops RECS_RELEASE_CHECKOUT=off)"
grep -qx continued <<<"$out" && ! grep -q SUDO <<<"$out" \
  && ok "root, no deploy user, checkout not managed: runs as root" || bad "root checkout off: $out"
out="$(radr RECS_DEPLOY_USER=ops STUB_USER=ops)"
grep -qxF "SUDO [-u] [ops] [-H] [--] [/x/deploy/release.sh] [a b] [] [--no-rollback]" <<<"$out" \
  && ok "root, RECS_DEPLOY_USER=ops: re-runs as ops" || bad "root RECS_DEPLOY_USER: $out"
# The deploy user itself (Docker reachable): no re-run.
out="$(rad STUB_ME=deploy STUB_MYUID=1001 STUB_INFO_RC=0)"
grep -qx continued <<<"$out" && ! grep -q SUDO <<<"$out" && ok "deploy user: runs as is" || bad "deploy user case: $out"
# release.sh itself, as root: re-runs itself as deploy before touching anything.
out="$(env "${scrub[@]}" PATH="$tmp/rbin:$PATH" STUB_ME=root STUB_MYUID=0 "$here/release.sh" --no-rollback 'x y' 2>&1)"
grep -qxF "SUDO [-u] [deploy] [-H] [--] [$here/release.sh] [--no-rollback] [x y]" <<<"$out" \
  && ok "release.sh as root: re-runs itself as deploy" || bad "release.sh root re-run: $out"
# No loop: a sudo that really runs the command, as the user it names (the id stub follows
# STUB_ME/STUB_MYUID). The re-run must reach the command once, as deploy, with its arguments.
mkdir -p "$tmp/lbin"
cp "$tmp/rbin/docker" "$tmp/rbin/id" "$tmp/lbin/"
cat > "$tmp/lbin/sudo" <<'EOF'
#!/usr/bin/env bash
echo sudo >> "$STUB_SUDO_LOG"
[[ "$1 $3 $4" == "-u -H --" ]] || exit 99
export STUB_ME="$2" STUB_MYUID=1001
shift 4
exec "$@"
EOF
cat > "$tmp/lbin/target" <<EOF
#!/usr/bin/env bash
source '$here/lib.sh'
run_as_deploy_user "\$0" "\$@"
printf 'ran as %s:' "\$(id -un)"; printf ' [%s]' "\$@"; echo
EOF
chmod +x "$tmp/lbin/sudo" "$tmp/lbin/target"
: > "$tmp/sudo.log"
out="$(env "${scrub[@]}" PATH="$tmp/lbin:$PATH" STUB_SUDO_LOG="$tmp/sudo.log" STUB_ME=root STUB_MYUID=0 \
  timeout 10 "$tmp/lbin/target" 'a b' '' 2>&1)"
grep -qxF 'ran as deploy: [a b] []' <<<"$out" && [[ "$(wc -l < "$tmp/sudo.log")" -eq 1 ]] \
  && ok "root re-run: runs once, as deploy, no loop" || bad "loop check: $out (sudo calls: $(wc -l < "$tmp/sudo.log"))"

echo "== limit: a command that ignores TERM"
wait "$stubborn"
[[ "$(tail -n 1 "$tmp/stubborn")" == timed_out=137 && $((SECONDS - stubborn_from)) -ge 1 ]] && ok "killed, and counted as timed out" || bad "stubborn: $(cat "$tmp/stubborn")"

if [[ $fails -gt 0 ]]; then
  echo "FAIL: $fails lib check(s) failed" >&2
  exit 1
fi
echo "PASS: lib.sh guards"
