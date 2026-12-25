#!/usr/bin/env bash
# Tests that release.sh deploys a commit's files along with its images: compose runs with the
# compose file, Caddyfile and alert rules of the commit it deploys, not whatever the checkout
# last had. Docker, curl and the smoke test are stubbed; the checkout is a throwaway clone with
# commits A and B (B changes deploy/compose.yaml and release.sh itself):
#   - B over A: the checkout is at B (detached) before `compose up`, and compose saw B's file
#   - files the checkout writes are 0644 (lib.sh's umask 077 would hide them from the containers)
#   - a failed smoke test rolls back to A's images and A's files, also when the failed run left
#     changes in the tree or HEAD never moved; --no-rollback leaves B's
#   - recs-model --check runs with the new commit's compose.yaml
#   - refused before anything runs: a commit not on origin/main; a running TAG that is not one
#     commit here (no rollback target) unless --no-rollback; a file the new commit adds that is
#     already there untracked or ignored (git would silently replace an ignored one: deploy/.env)
#   - release.sh changing between A and B (both past bash's 8 KiB buffer) does not break the run
#     that moves the checkout
#   - a checkout with local changes to tracked files (staged or not), owned by another user, or
#     whose git status fails, is refused before any docker call (no compose, TAG and HEAD unchanged)
#   - a checkout that fails: B never starts, and TAG is not written
#   - re-deploying the running commit leaves HEAD alone; RECS_RELEASE_CHECKOUT=off never moves it
#   - untracked files in the checkout survive a deploy
#   - an artifact the new recs-model refuses (3), no CURRENT (4), or a check that hangs: exit 1,
#     nothing changed; only a refusal records artifact_check 1; a hung check's container is removed
#   - automatic deploys: paused (auto-release.paused, next to the history) by a release that fails
#     after the switch and, before the switch, by going back to an older version; not by a forward
#     release, a re-check or a release refused before any change
#   - Docker calls that hang after the switch (ps, logs) do not hold up the rollback; a hung
#     monitoring `up` leaves the release in place
#   - a `compose up` or a smoke test that hangs is stopped and rolled back, never left half-done
#   - a release that succeeds refreshes a running monitoring profile (after caddy, api and model);
#     one that fails, or with monitoring not running, does not; a failed refresh exits non-zero
#     but keeps the release (no rollback) and records job status monitoring_reload
#
#   deploy/tests/test_release_checkout.sh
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

# ---- fixture: origin with A and B on main --------------------------------------------------
g init -q --bare "$tmp/origin.git"
g init -q "$tmp/seed"
mkdir -p "$tmp/seed/deploy"
cp "$here/lib.sh" "$tmp/seed/deploy/"
# padded N: release.sh with N comment lines (64 bytes each) after its first line. bash buffers a
# script of up to 8 KiB whole, so the copies are padded past that, A by 10 KiB and B by 14. git
# replaces a changed file with a new one, so the running bash keeps reading A's; if a checkout
# ever wrote in place, the run would read B's text at A's offsets and these cases would break.
padded() { head -n 1 "$here/release.sh"; for _ in $(seq "$1"); do printf '# %s\n' "$(printf 'x%.0s' $(seq 61))"; done
           tail -n +2 "$here/release.sh"; }
padded 160 > "$tmp/seed/deploy/release.sh"
# The smoke test: fails while TAG is STUB_SMOKE_FAIL (read from the env file, as compose would).
cat > "$tmp/seed/deploy/smoke.sh" <<'EOF'
#!/usr/bin/env bash
t="$(sed -n 's/^TAG=//p' "$RECS_ENV_FILE" | tail -n 1)"
echo "smoke $t" >> "$STUB_LOG"
[[ "${STUB_HANG:-}" != "smoke $t" ]] || sleep 8
echo "mark $(cat "$STUB_REPO/../release.unfinished" 2>&1)" >> "$STUB_LOG"
# STUB_KILL: release.sh dies here, as in a reboot (its pid is in the lock file).
[[ "${STUB_KILL:-}" != "$t" ]] || kill -KILL "$(sed -n 's/.* pid \([0-9]*\) .*/\1/p' "$RECS_LOCK_FILE")"
[[ "$t" != "${STUB_SMOKE_FAIL:-none}" ]] && exit 0
# STUB_SMASH: a failing release that also left a change in a tracked file. STUB_PLANT: one that
# left an untracked file where A has one (as Docker does with a missing bind-mount source).
[[ -z "${STUB_SMASH:-}" ]] || echo "# smashed" >> "$STUB_REPO/deploy/compose.yaml"
[[ -z "${STUB_PLANT:-}" ]] || echo "planted" > "$STUB_REPO/deploy/only-in-a.yml"
exit 1
EOF
printf 'deploy/history\ndeploy/ops.lock\ndeploy/local.secret\ndeploy/local.state\n*.cache\n' > "$tmp/seed/.gitignore"
mkdir -p "$tmp/seed/deploy/dirfile" && echo a > "$tmp/seed/deploy/dirfile/a"   # B makes it a file
echo "# only in A" > "$tmp/seed/deploy/only-in-a.yml"                           # B deletes it
mkdir -p "$tmp/seed/confsrc" && echo x > "$tmp/seed/confsrc/x" && ln -s ../confsrc "$tmp/seed/deploy/conf"   # B: a directory
echo "# compose A" > "$tmp/seed/deploy/compose.yaml"
chmod 755 "$tmp/seed/deploy/"*.sh
g -C "$tmp/seed" add -A && g -C "$tmp/seed" commit -qm A
A="$(git -C "$tmp/seed" rev-parse HEAD)"
echo "# compose B" > "$tmp/seed/deploy/compose.yaml"
padded 224 > "$tmp/seed/deploy/release.sh"
echo "# new in B" > "$tmp/seed/deploy/new-in-b.yml"   # files B adds (see "in the way")
echo "# from B" > "$tmp/seed/deploy/local.secret"     # ignored: tracked by B only by force
mkdir -p "$tmp/seed/deploy/local.state" && echo x > "$tmp/seed/deploy/local.state/x"   # under an ignored path
git -C "$tmp/seed" rm -rq deploy/dirfile deploy/only-in-a.yml deploy/conf && echo "now a file" > "$tmp/seed/deploy/dirfile"
mkdir -p "$tmp/seed/deploy/conf" && echo x > "$tmp/seed/deploy/conf/x"   # was a symlink to ../confsrc
mkdir -p "$tmp/seed/deploy/space dir" && echo s > "$tmp/seed/deploy/space dir/x y.yml"
g -C "$tmp/seed" add -A && g -C "$tmp/seed" add -f deploy/local.secret deploy/local.state/x && g -C "$tmp/seed" commit -qm B
B="$(git -C "$tmp/seed" rev-parse HEAD)"
g -C "$tmp/seed" push -q "$tmp/origin.git" HEAD:main
# S: a commit on another branch of origin, never on main.
g -C "$tmp/seed" checkout -q -b side && echo "# compose S" > "$tmp/seed/deploy/compose.yaml" \
  && g -C "$tmp/seed" commit -qam S && g -C "$tmp/seed" push -q "$tmp/origin.git" side
S="$(git -C "$tmp/seed" rev-parse HEAD)"
# A tag named like the remote branch, on S: release.sh must look at refs/remotes/origin/main.
g -C "$tmp/seed" tag origin/main "$S" && g -C "$tmp/seed" push -q "$tmp/origin.git" refs/tags/origin/main
a="${A:0:7}" b="${B:0:7}"

# ---- stubs ---------------------------------------------------------------------------------
# docker: every image is present; `compose up` logs the compose file it would use; containers
# run the TAG the env file names; recs-model --check accepts the artifact (trained at A). The
# monitoring containers get new ids on every --force-recreate and are running, each with an
# address on its compose network.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
tag() { sed -n 's/^TAG=//p' "$RECS_ENV_FILE" | tail -n 1; }
echo "$*" >> "$STUB_LOG.docker"
case "$1 ${2:-}" in
  "image inspect")
    [[ "${STUB_HANG:-}" != "image ${3##*:}" ]] || sleep 8
    [[ "${STUB_MISSING:-}" != "${3##*:}" ]] || exit 1
    exit 0 ;;
  "version "*) [[ "${STUB_HANG:-}" != version ]] || sleep 8; exit 0 ;;
  "inspect --format") echo "intermission-x:$(tag)"; exit 0 ;;
  "inspect --type") echo "running intermission intermission_monitoring=172.32.0.2 intermission_alerts=172.33.0.2"; exit 0 ;;
esac
[[ "$1" == compose ]] || exit 0
a=" $* "
# STUB_HANG: the call that hangs (help, check, "up TAG", "smoke TAG", "ps TAG", logs, monitoring).
case "${STUB_HANG:-}|$a" in
  "help|"*" model-check --help "* | "logs|"*" logs "* | "ps $(tag)|"*" ps -q "* | "monitoring|"*" --profile monitoring up "*) sleep 8 ;;
esac
case "$a" in
  *" ps "*" --services "*)
    [[ -n "${STUB_MON:-}" && "$a" == *" --profile monitoring "* ]] && printf '%s\n' prometheus alertmanager
    exit 0 ;;
  *" --profile monitoring ps -a -q "*) printf '%064x\n' "$(cat "$STUB_LOG.recreated" 2>/dev/null || echo 0)" ;;
  *" --profile monitoring up -d "*)
    [[ -z "${STUB_KILL_MON:-}" ]] || kill -KILL "$(sed -n 's/.* pid \([0-9]*\) .*/\1/p' "$RECS_LOCK_FILE")"
    [[ -z "${STUB_MON_UP_FAIL:-}" ]] || exit 1
    [[ "$a" != *" --force-recreate "* ]] || echo $(( $(cat "$STUB_LOG.recreated" 2>/dev/null || echo 0) + 1 )) > "$STUB_LOG.recreated" ;;
  *" up -d "*) echo "up $(tag) $(cat "$STUB_REPO/deploy/compose.yaml") head=$(git -C "$STUB_REPO" rev-parse --short=7 HEAD)" >> "$STUB_LOG"
    [[ "${STUB_HANG:-}" != "up $(tag)" ]] || sleep 8 ;;
  *" ps -q "*) echo "cid" ;;
  *" model-check --help "*) echo "usage: recs-model --check" ;;
  *" model-check "*)
    f=""; prev=""; for x in "$@"; do [[ "$prev" == -f ]] && f="$x"; prev="$x"; done
    echo "check $(cat "$f")" >> "$STUB_LOG"
    [[ "${STUB_HANG:-}" != check ]] || sleep 8
    [[ -z "${STUB_CHECK_RC:-}" ]] || exit "$STUB_CHECK_RC"
    printf 'version=v1\ngit_sha=%s\nmodels=knn\n' "$STUB_TRAINED_AT" ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/curl"
# git, on PATH first only where a case puts it there: STUB_GIT_FAIL=checkout makes a checkout
# that is not --force write part of the tree and fail; STUB_GIT_FAIL=status fails git status.
mkdir -p "$tmp/gitwrap"
cat > "$tmp/gitwrap/git" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" checkout "*) if [[ "\${STUB_GIT_FAIL:-}" == checkout && " \$* " != *" --force "* ]]; then
                    echo "# half-written" >> "\$STUB_REPO/deploy/compose.yaml"; exit 1; fi ;;
  *" status "*) [[ "\${STUB_GIT_FAIL:-}" != status ]] || exit 128 ;;
  *" diff "*) [[ "\${STUB_GIT_FAIL:-}" != diff ]] || exit 128 ;;
esac
exec $(command -v git) "\$@"
EOF
chmod 755 "$tmp/bin/"* "$tmp/gitwrap/git"

# host [HEAD]: a fresh clone at HEAD (default A), running A.
host() {
  rm -rf "$tmp/repo" "$tmp/data" "$tmp/history" "$tmp/log" "$tmp/log.docker" "$tmp/auto-release.paused" "$tmp/release.unfinished"
  g clone -q "$tmp/origin.git" "$tmp/repo"
  git -C "$tmp/repo" checkout -q "${1:-$A}" 2>/dev/null || git -C "$tmp/repo" reset -q --hard "${1:-$A}"
  mkdir -p "$tmp/data"/{db,exports,posters,reports,artifacts}
  printf 'TAG=%s\nRECS_SITE_ORIGIN=http://x\nSMOKE_PASSWORD=r\nGRAFANA_ADMIN_PASSWORD=r\n' "$a" > "$tmp/env"
  chmod 600 "$tmp/env"
  : > "$tmp/log"; : > "$tmp/log.docker"
}
# rel ARGS... [-- VAR=value...]: run the checkout's release.sh; sets $rc and $out.
rel() {
  local args=() envs=()
  while [[ $# -gt 0 && "$1" != -- ]]; do args+=("$1"); shift; done
  [[ "${1:-}" == -- ]] && { shift; envs=("$@"); }
  out="$(env PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_REPO="$tmp/repo" STUB_TRAINED_AT="$A" \
    RECS_ENV_FILE="$tmp/env" RECS_LOCK_FILE="$tmp/ops.lock" RECS_DATA_DIR="$tmp/data" \
    RECS_HISTORY_FILE="$tmp/history" "${envs[@]}" "$tmp/repo/deploy/release.sh" "${args[@]}" 2>&1)"
  rc=$?
}
unfinished="$tmp/release.unfinished"
head_() { git -C "$tmp/repo" rev-parse HEAD; }
# no_docker: release.sh made no docker call but the access probe (docker version).
no_docker() { ! grep -qv '^version ' "$tmp/log.docker"; }
tag_() { sed -n 's/^TAG=//p' "$tmp/env"; }

echo "== B over A: the checkout moves to B before compose up"
host
rel "$B"
[[ $rc -eq 0 ]] && ok "exit 0" || bad "exit $rc: $out"
[[ "$(head_)" == "$B" ]] && ok "checkout at B" || bad "checkout at $(head_)"
git -C "$tmp/repo" symbolic-ref -q HEAD >/dev/null && bad "HEAD on a branch" || ok "HEAD detached"
grep -qx "up $b # compose B head=$b" "$tmp/log" && ok "compose up saw B's compose file" || bad "log: $(cat "$tmp/log")"
grep -q 'compose A' "$tmp/log" && bad "compose up saw A's file" || ok "never A's file"
[[ "$(stat -c %a "$tmp/repo/deploy/compose.yaml")" == 644 ]] && ok "changed file is 0644" || bad "mode $(stat -c %a "$tmp/repo/deploy/compose.yaml")"
grep -q "release $b OK" <<<"$out" && ok "release OK logged" || bad "out: $out"
grep -Eq 'command not found|syntax error' <<<"$out" && bad "the run read its replaced file: $out" || ok "no stray commands after the checkout"
grep -qx "check # compose B" "$tmp/log" && ok "the artifact check ran with B's compose.yaml" || bad "log: $(cat "$tmp/log")"

echo "== a failed smoke test: back to A's images and A's files"
host
rel "$B" -- STUB_SMOKE_FAIL="$b"
[[ $rc -ne 0 ]] && ok "exit non-zero" || bad "exit 0"
[[ "$(tag_)" == "$a" ]] && ok "TAG back at A" || bad "TAG $(tag_)"
[[ "$(head_)" == "$A" ]] && ok "checkout back at A" || bad "checkout at $(head_)"
grep -qx "up $a # compose A head=$a" "$tmp/log" && ok "rollback's compose up saw A's file" || bad "log: $(cat "$tmp/log")"
grep -q "rolled back to $a" <<<"$out" && ok "rollback logged" || bad "out: $out"

echo "== a failed release that also changed a tracked file: the rollback puts A's files back"
host
rel "$B" -- STUB_SMOKE_FAIL="$b" STUB_SMASH=1
[[ $rc -ne 0 && "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "back at A" || bad "rc=$rc head=$(head_) TAG=$(tag_)"
[[ -z "$(git -C "$tmp/repo" status --porcelain --untracked-files=no)" ]] && ok "tree is exactly A's" || bad "tree: $(git -C "$tmp/repo" status --porcelain)"
grep -q "rolled back to $a" <<<"$out" && ok "rollback logged" || bad "out: $out"

echo "== a failed release left an untracked file where A has one: the rollback does not overwrite it"
host
rel "$B" -- STUB_SMOKE_FAIL="$b" STUB_PLANT=1
[[ $rc -ne 0 ]] && ok "exit non-zero" || bad "exit 0"
[[ "$(cat "$tmp/repo/deploy/only-in-a.yml")" == planted ]] && ok "untracked file kept" || bad "overwritten by the rollback"
grep -q 'ROLLBACK TO .* ALSO FAILED' <<<"$out" && ok "says the rollback failed" || bad "out: $out"
grep -q 'deploy/only-in-a.yml' <<<"$out" && ok "names the file" || bad "out: $out"

echo "== a replace ref for B in the checkout: B's own tree is checked out"
host
git -C "$tmp/repo" fetch -q origin side && git -C "$tmp/repo" replace "$B" "$S"
rel "$B"
[[ $rc -eq 0 ]] && grep -qx "up $b # compose B head=$b" "$tmp/log" && ok "compose saw B's file" || bad "rc=$rc log: $(cat "$tmp/log")"

echo "== a checkout that fails halfway: B never starts, the rollback restores A's files"
host
rel "$B" -- PATH="$tmp/gitwrap:$tmp/bin:$PATH" STUB_GIT_FAIL=checkout
[[ $rc -ne 0 ]] && ok "exit non-zero" || bad "exit 0"
grep -q "^up $b " "$tmp/log" && bad "B started: $(cat "$tmp/log")" || ok "B never started"
[[ "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "still A" || bad "head=$(head_) TAG=$(tag_)"
[[ -z "$(git -C "$tmp/repo" status --porcelain --untracked-files=no)" ]] && ok "half-written file put back" || bad "tree: $(git -C "$tmp/repo" status --porcelain)"
grep -q 'git checkout .* failed' <<<"$out" && ok "says why" || bad "out: $out"
host
rel --no-rollback "$B" -- PATH="$tmp/gitwrap:$tmp/bin:$PATH" STUB_GIT_FAIL=checkout
[[ $rc -ne 0 && "$(tag_)" == "$a" ]] && ok "--no-rollback: TAG not written" || bad "rc=$rc TAG=$(tag_)"
grep -q "^up " "$tmp/log" && bad "compose up ran" || ok "--no-rollback: no compose up"

echo "== a commit not on origin/main: refused before anything runs"
host
rel "$S"
[[ $rc -ne 0 && "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "refused, nothing changed" || bad "rc=$rc head=$(head_) TAG=$(tag_)"
no_docker && ok "no docker call" || bad "docker: $(cat "$tmp/log.docker")"
grep -q 'not on origin/main' <<<"$out" && ok "says why" || bad "out: $out"
git -C "$tmp/repo" rev-parse -q --verify refs/tags/origin/main >/dev/null && ok "fixture: the shadowing tag is in the clone" || bad "fixture: no origin/main tag"

echo "== a running TAG off main: no rollback to its files, so refused"
host
sed -i "s/^TAG=.*/TAG=${S:0:7}/" "$tmp/env"
rel "$B"
[[ $rc -ne 0 && "$(head_)" == "$A" ]] && ok "refused" || bad "rc=$rc head=$(head_)"
grep -q "${S:0:7} is not on origin/main" <<<"$out" && ok "says why" || bad "out: $out"

echo "== with a SHA, release.sh fetches: a commit pushed after the clone deploys"
host
g -C "$tmp/seed" checkout -q main && echo "# compose C" > "$tmp/seed/deploy/compose.yaml" \
  && g -C "$tmp/seed" commit -qam C && g -C "$tmp/seed" push -q "$tmp/origin.git" HEAD:main
C="$(git -C "$tmp/seed" rev-parse HEAD)"
rel "$C"
[[ $rc -eq 0 && "$(head_)" == "$C" ]] && ok "fetched and deployed C" || bad "rc=$rc head=$(head_): $out"
g -C "$tmp/seed" push -q -f "$tmp/origin.git" "$B:main"   # origin's main back to B for the cases below

echo "== git hooks in the checkout never run"
host
mkdir -p "$tmp/hooks" && printf '#!/bin/sh\ntouch "%s/hook-ran"\n' "$tmp" > "$tmp/hooks/post-checkout" && chmod 755 "$tmp/hooks/post-checkout"
git -C "$tmp/repo" config core.hooksPath "$tmp/hooks"
rm -f "$tmp/hook-ran"
rel "$B"
[[ $rc -eq 0 && "$(head_)" == "$B" ]] && ok "deployed" || bad "rc=$rc: $out"
[[ ! -e "$tmp/hook-ran" ]] && ok "post-checkout hook not run" || bad "hook ran"

echo "== a running TAG that is not a commit here: refused, unless --no-rollback"
host
sed -i "s/^TAG=.*/TAG=1234abc/" "$tmp/env"
rel "$B"
[[ $rc -ne 0 && "$(head_)" == "$A" ]] && ok "refused" || bad "rc=$rc head=$(head_)"
no_docker && ok "no docker call" || bad "docker: $(cat "$tmp/log.docker")"
grep -q 'could not roll back' <<<"$out" && ok "says why" || bad "out: $out"
rel --no-rollback "$B"
[[ $rc -eq 0 && "$(head_)" == "$B" ]] && ok "--no-rollback: deployed" || bad "rc=$rc head=$(head_): $out"

echo "== --no-rollback: B's images and B's files stay"
host
rel --no-rollback "$B" -- STUB_SMOKE_FAIL="$b"
[[ $rc -ne 0 && "$(head_)" == "$B" && "$(tag_)" == "$b" ]] && ok "B left in place" || bad "rc=$rc head=$(head_) TAG=$(tag_)"

echo "== local changes to tracked files, staged or not: refused before any docker call"
for how in unstaged staged; do
  host
  echo "# local edit" >> "$tmp/repo/deploy/compose.yaml"
  [[ $how == staged ]] && git -C "$tmp/repo" add deploy/compose.yaml
  rel "$B"
  [[ $rc -ne 0 ]] && ok "$how: exit non-zero" || bad "$how: exit 0"
  [[ "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "$how: HEAD and TAG unchanged" || bad "$how: head=$(head_) TAG=$(tag_)"
  no_docker && ok "$how: no docker call" || bad "$how: docker: $(cat "$tmp/log.docker")"
  grep -q 'local changes' <<<"$out" && ok "$how: says why" || bad "$how: out: $out"
  grep -q 'local edit' "$tmp/repo/deploy/compose.yaml" && ok "$how: the edit is kept" || bad "$how: edit lost"
done

echo "== git status fails: refused"
host
rel "$B" -- PATH="$tmp/gitwrap:$tmp/bin:$PATH" STUB_GIT_FAIL=status
[[ $rc -ne 0 && "$(head_)" == "$A" ]] && ok "refused" || bad "rc=$rc head=$(head_)"
no_docker && ok "no docker call" || bad "docker: $(cat "$tmp/log.docker")"

echo "== a checkout owned by another user: refused before anything changes"
host
mkdir -p "$tmp/other"
printf '#!/usr/bin/env bash\n[[ "$*" == -un ]] && { echo someone-else; exit 0; }\nexec /usr/bin/id "$@"\n' > "$tmp/other/id"
chmod 755 "$tmp/other/id"
rel "$B" -- PATH="$tmp/other:$tmp/bin:$PATH"
[[ $rc -ne 0 && "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "refused, nothing changed" || bad "rc=$rc head=$(head_) TAG=$(tag_)"
grep -q '^up ' "$tmp/log" && bad "compose up ran" || ok "no compose up"
grep -q 'belongs to' <<<"$out" && ok "says why" || bad "out: $out"

echo "== re-deploying the running commit: HEAD left alone"
host "$B"
sed -i "s/^TAG=.*/TAG=$b/" "$tmp/env"
git -C "$tmp/repo" checkout -q main
rel "$B"
[[ $rc -eq 0 ]] && ok "exit 0" || bad "exit $rc: $out"
[[ "$(git -C "$tmp/repo" symbolic-ref -q --short HEAD)" == main ]] && ok "still on main (nothing to move)" || bad "HEAD moved"

echo "== a checkout behind the running commit is brought to it on re-deploy"
host
sed -i "s/^TAG=.*/TAG=$b/" "$tmp/env"
rel "$B"
[[ $rc -eq 0 && "$(head_)" == "$B" ]] && ok "checkout at B" || bad "rc=$rc head=$(head_)"

echo "== RECS_RELEASE_CHECKOUT: only off turns it off"
host
rel "$B" -- RECS_RELEASE_CHECKOUT=no
[[ $rc -eq 0 && "$(head_)" == "$B" ]] && ok "=no: still moved" || bad "rc=$rc head=$(head_)"

echo "== RECS_RELEASE_CHECKOUT=off: the checkout never moves"
host
echo "# local edit" >> "$tmp/repo/deploy/compose.yaml"
rel "$B" -- RECS_RELEASE_CHECKOUT=off
[[ $rc -eq 0 ]] && ok "exit 0" || bad "exit $rc: $out"
[[ "$(head_)" == "$A" ]] && ok "checkout still at A" || bad "checkout at $(head_)"
grep -q 'local edit' "$tmp/repo/deploy/compose.yaml" && ok "edit kept" || bad "edit lost"
grep -q 'RECS_RELEASE_CHECKOUT=off' <<<"$out" && ok "warns" || bad "no warning: $out"

echo "== in B's way, untracked or ignored: refused before anything runs"
# new-in-b.yml / local.secret: a file B adds (local.secret ignored); local.state: an ignored file
# where B adds a directory; dirfile/x.cache: an ignored file in a directory B makes a file.
for f in new-in-b.yml local.secret local.state dirfile/x.cache; do
  host
  echo "# local, keep" > "$tmp/repo/deploy/$f"
  rel "$B"
  [[ $rc -ne 0 && "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "$f: refused, nothing changed" || bad "$f: rc=$rc head=$(head_) TAG=$(tag_)"
  no_docker && ok "$f: no docker call" || bad "$f: docker: $(cat "$tmp/log.docker")"
  [[ "$(cat "$tmp/repo/deploy/$f")" == "# local, keep" ]] && ok "$f: kept" || bad "$f: replaced"
  grep -q "deploy/${f%%/*}" <<<"$out" && ok "$f: named" || bad "$f: out: $out"
done

echo "== in B's way through a path with spaces, or an untracked symlinked directory: refused"
host
echo keep > "$tmp/repo/deploy/space dir"   # a file where B needs a directory
rel "$B"
[[ $rc -ne 0 && "$(head_)" == "$A" ]] && ok "spaces: refused" || bad "spaces: rc=$rc head=$(head_)"
grep -q 'deploy/space dir' <<<"$out" && ok "spaces: named" || bad "spaces: out: $out"
host
mkdir -p "$tmp/elsewhere" && ln -s "$tmp/elsewhere" "$tmp/repo/deploy/space dir"
rel "$B"
[[ $rc -ne 0 && "$(head_)" == "$A" && -z "$(ls -A "$tmp/elsewhere")" ]] && ok "symlinked directory: refused, nothing written through it" || bad "rc=$rc head=$(head_) elsewhere: $(ls -A "$tmp/elsewhere")"
no_docker && ok "symlinked directory: refused before any docker call" || bad "docker: $(cat "$tmp/log.docker")"

echo "== a local change hidden from git status (skip-worktree): refused, kept"
host
git -C "$tmp/repo" update-index --skip-worktree deploy/compose.yaml
echo "# hidden edit" >> "$tmp/repo/deploy/compose.yaml"
rel "$B"
[[ $rc -ne 0 && "$(head_)" == "$A" ]] && ok "refused" || bad "rc=$rc head=$(head_)"
grep -q 'hidden edit' "$tmp/repo/deploy/compose.yaml" && ok "edit kept" || bad "edit lost"
grep -q 'hidden from git status' <<<"$out" && ok "says why" || bad "out: $out"

echo "== git diff fails during the check: refused, never read as nothing in the way"
host
rel "$B" -- PATH="$tmp/gitwrap:$tmp/bin:$PATH" STUB_GIT_FAIL=diff
[[ $rc -ne 0 && "$(head_)" == "$A" ]] && ok "refused" || bad "rc=$rc head=$(head_)"
grep -q 'git failed' <<<"$out" && ok "says why" || bad "out: $out"

echo "== a tracked symlink B makes a directory: allowed (B over A above), and back"
host
rel "$B"
[[ $rc -eq 0 && -d "$tmp/repo/deploy/conf" && ! -L "$tmp/repo/deploy/conf" ]] && ok "deploy/conf is a directory" || bad "rc=$rc: $out"
rel "$A"
[[ $rc -eq 0 && -L "$tmp/repo/deploy/conf" ]] && ok "and back: a symlink again" || bad "rc=$rc: $out"

echo "== a tracked directory that B makes a file, with nothing untracked in it: allowed"
host
rel "$B"
[[ $rc -eq 0 && -f "$tmp/repo/deploy/dirfile" ]] && ok "deploy/dirfile is a file" || bad "rc=$rc: $out"
rel "$A"
[[ $rc -eq 0 && -f "$tmp/repo/deploy/dirfile/a" ]] && ok "and back: a directory again" || bad "rc=$rc: $out"

echo "== first deploy (placeholder TAG, no history): checked out, no rollback target needed"
host
sed -i "s/^TAG=.*/TAG=0000000/" "$tmp/env"
rel "$B"
[[ $rc -eq 0 && "$(head_)" == "$B" && "$(tag_)" == "$b" ]] && ok "deployed B" || bad "rc=$rc head=$(head_) TAG=$(tag_): $out"

echo "== monitoring: refreshed after a successful release only"
host
rel "$B"
[[ $rc -eq 0 ]] && ! grep -q -- '--profile monitoring up' "$tmp/log.docker" && ok "not running: left alone" || bad "rc=$rc docker: $(cat "$tmp/log.docker")"
host
rel "$B" -- STUB_MON=1
[[ $rc -eq 0 ]] && ok "running: exit 0" || bad "exit $rc: $out"
core="$(grep -n ' up -d caddy api model' "$tmp/log.docker" | tail -n 1 | cut -d: -f1)"
mon="$(grep -n -- '--profile monitoring up -d' "$tmp/log.docker" | head -n 1 | cut -d: -f1)"
[[ -n "$core" && -n "$mon" && "$mon" -gt "$core" ]] && ok "profile up after caddy, api and model" || bad "order: core=${core:-none} monitoring=${mon:-none}"
host
rel "$B" -- STUB_MON=1 STUB_SMOKE_FAIL="$b"
[[ $rc -ne 0 ]] && ! grep -q -- '--profile monitoring up' "$tmp/log.docker" && ok "failed release: not refreshed" || bad "rc=$rc docker: $(cat "$tmp/log.docker")"
host
rel "$B" -- STUB_MON=1 STUB_KILL_MON=1
[[ $rc -ne 0 && -e "$unfinished" ]] && ok "killed during the refresh: marked unfinished" || bad "rc=$rc $(cat "$unfinished" 2>/dev/null)"
host
rel "$B" -- STUB_MON=1 STUB_MON_UP_FAIL=1
[[ ! -e "$unfinished" ]] && ok "refresh failed: the release itself is finished" || bad "still marked"
[[ $rc -ne 0 ]] && ok "refresh failed: exit non-zero" || bad "exit 0: $out"
[[ "$(head_)" == "$B" && "$(tag_)" == "$b" ]] && ok "the release stays (no rollback)" || bad "head=$(head_) TAG=$(tag_)"
grep -q "^$b " "$tmp/history" && ok "recorded in the history" || bad "history: $(cat "$tmp/history" 2>/dev/null)"
grep -q 'monitoring' <<<"$out" && ok "says what failed" || bad "out: $out"
grep -q 'intermission_job_last_status{task="monitoring_reload"} 1' "$tmp/data/ops/textfile/intermission_job_monitoring_reload.prom" 2>/dev/null &&
  ok "job status monitoring_reload 1" || bad "no monitoring_reload status"
host
rel "$B" -- STUB_MON=1
grep -q 'intermission_job_last_status{task="monitoring_reload"} 0' "$tmp/data/ops/textfile/intermission_job_monitoring_reload.prom" 2>/dev/null &&
  ok "job status monitoring_reload 0 after a good refresh" || bad "no monitoring_reload 0"

echo "== the artifact check stops the release: exit 1, nothing changed"
prom="$tmp/data/ops/textfile/intermission_job_artifact_check.prom"
for how in 3 4 help check; do
  host
  if [[ $how == help || $how == check ]]; then rel "$B" -- STUB_HANG="$how" RECS_CHECK_TIMEOUT=3
  else rel "$B" -- STUB_CHECK_RC="$how"; fi
  [[ $rc -eq 1 ]] && ok "$how: exit 1" || bad "$how: exit $rc: $out"
  [[ "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ! grep -q '^up ' "$tmp/log" && ok "$how: nothing changed" || bad "$how: head=$(head_) TAG=$(tag_) log: $(cat "$tmp/log")"
  if [[ $how == 3 ]]; then
    grep -q 'last_status{task="artifact_check"} 1' "$prom" 2>/dev/null && ok "3: artifact_check 1 recorded" || bad "3: no artifact_check 1"
  else
    [[ ! -e "$prom" ]] && ok "$how: no artifact_check recorded" || bad "$how: $(cat "$prom")"
  fi
  [[ $how == help || $how == check ]] || continue
  name="$(sed -n 's/.* --name \([^ ]*\) model-check\( --help\)\{0,1\}$/\1/p' "$tmp/log.docker" | tail -n 1)"
  [[ -n "$name" ]] && grep -qx "rm -f $name" "$tmp/log.docker" && ok "$how hangs: its container is removed" || bad "docker: $(cat "$tmp/log.docker")"
done

echo "== a step that hangs after the switch is stopped and rolled back"
for how in up smoke; do
  host
  rel "$B" -- STUB_HANG="$how $b" RECS_UP_TIMEOUT=2 RECS_SMOKE_TIMEOUT=2
  [[ $rc -eq 1 && "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "$how: back at A, exit 1" || bad "$how: rc=$rc head=$(head_) TAG=$(tag_): $out"
  grep -q "rolled back to $a" <<<"$out" && ok "$how: rollback logged" || bad "$how: out: $out"
done
host
rel "$B" -- STUB_HANG="ps $b" RECS_QUICK_TIMEOUT=2
[[ $rc -eq 1 && "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "docker ps hangs: back at A" || bad "ps: rc=$rc TAG=$(tag_): $out"
host
s=$SECONDS
rel "$B" -- STUB_HANG=logs STUB_SMOKE_FAIL="$b" RECS_QUICK_TIMEOUT=2
[[ $rc -eq 1 && "$(tag_)" == "$a" && $((SECONDS - s)) -lt 8 ]] && ok "docker logs hangs: does not hold up the rollback" || bad "logs: rc=$rc TAG=$(tag_) $((SECONDS - s)) s: $out"
host
rel "$B" -- STUB_HANG="image $a" STUB_SMOKE_FAIL="$b" RECS_QUICK_TIMEOUT=2
[[ $rc -eq 1 && "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "docker image inspect hangs: rolled back anyway" || bad "image: rc=$rc TAG=$(tag_): $out"
host
rel "$B" -- STUB_MISSING="$a" STUB_SMOKE_FAIL="$b"
[[ $rc -eq 1 && "$(tag_)" == "$b" ]] && grep -q 'no automatic rollback' <<<"$out" && ok "previous images missing: no rollback" || bad "missing: rc=$rc TAG=$(tag_): $out"
host
s=$SECONDS
rel "$B" -- STUB_HANG=version RECS_QUICK_TIMEOUT=2
[[ $((SECONDS - s)) -lt 8 ]] && ok "the first docker call is limited too" || bad "version: $((SECONDS - s)) s: $out"
host
rel "$B" -- STUB_MON=1 STUB_HANG=monitoring RECS_UP_TIMEOUT=2
[[ $rc -eq 1 && "$(tag_)" == "$b" ]] && grep -q 'monitoring up -d failed' <<<"$out" && ok "monitoring up hangs: stopped, the release stays" || bad "monitoring: rc=$rc TAG=$(tag_): $out"

echo "== automatic deploys are paused by a failure after the switch and by going back"
paused="$tmp/auto-release.paused"
host
rel "$B"
[[ $rc -eq 0 && ! -e "$paused" ]] && ok "forward: not paused" || bad "rc=$rc $(cat "$paused" 2>/dev/null)"
rel "$B"
[[ $rc -eq 0 && ! -e "$paused" ]] && ok "re-check: not paused" || bad "rc=$rc $(cat "$paused" 2>/dev/null)"
rel "$A" -- STUB_CHECK_RC=3
[[ $rc -eq 1 && ! -e "$paused" ]] && ok "refused before any change: not paused" || bad "rc=$rc $(cat "$paused" 2>/dev/null)"
rel "$A"
[[ $rc -eq 0 && "$(tag_)" == "$a" ]] && grep -q "$a was deployed by hand over $b" "$paused" && ok "back to A: paused, says why" || bad "rc=$rc $(cat "$paused" 2>/dev/null): $out"
host
rel "$B" -- STUB_SMOKE_FAIL="$b"
[[ $rc -eq 1 ]] && grep -q "release $b failed" "$paused" && ok "failed and rolled back: paused" || bad "rc=$rc $(cat "$paused" 2>/dev/null)"
rel "$B" -- STUB_KILL="$a" STUB_SMOKE_FAIL="$b"
[[ $rc -ne 0 && -e "$unfinished" ]] && grep -q "release $b failed" "$paused" && ok "killed during the rollback: already paused, and marked unfinished" || bad "rc=$rc $(cat "$paused" 2>/dev/null)"
host; echo "by hand" > "$paused"
rel "$B"
[[ $rc -eq 0 && "$(cat "$paused")" == "by hand" ]] && ok "a successful release keeps the owner's pause" || bad "rc=$rc $(cat "$paused" 2>/dev/null)"
host; echo "by hand" > "$paused"
rel "$B" -- INTERMISSION_AUTO_RELEASE=1
[[ $rc -eq 75 && "$(tag_)" == "$a" && ! -e "$unfinished" ]] && ok "paused during an automatic run: stops before the switch" || bad "rc=$rc TAG=$(tag_): $out"

echo "== a release that dies half-way leaves its mark; a version that passes the smoke test clears it"
host
rel "$B"
grep -q "^mark .*release $b over $a" "$tmp/log" && [[ ! -e "$unfinished" ]] && ok "marked during the release, cleared after it" || bad "log: $(cat "$tmp/log") $(cat "$unfinished" 2>/dev/null)"
host
rel "$B" -- STUB_KILL="$b"
[[ $rc -ne 0 && "$(tag_)" == "$b" ]] && grep -q "release $b over $a" "$unfinished" && ok "killed before the smoke test ended: TAG is new, but marked" || bad "rc=$rc TAG=$(tag_) $(cat "$unfinished" 2>/dev/null)"
rel "$B"
[[ $rc -eq 0 && ! -e "$unfinished" ]] && ok "re-checked by hand: cleared" || bad "rc=$rc $(cat "$unfinished" 2>/dev/null)"
host
rel "$B" -- STUB_SMOKE_FAIL="$b"
[[ $rc -eq 1 && ! -e "$unfinished" ]] && ok "rolled back: cleared" || bad "rc=$rc $(cat "$unfinished" 2>/dev/null)"
host
rel --no-rollback "$B" -- STUB_SMOKE_FAIL="$b"
[[ $rc -eq 1 && -e "$unfinished" ]] && ok "failed and not rolled back: stays" || bad "rc=$rc"
host; mkdir "$paused"
rel "$B" -- STUB_SMOKE_FAIL="$b"
[[ $rc -eq 1 && "$(tag_)" == "$a" && -e "$unfinished" ]] && ok "rolled back but could not pause: stays" || bad "rc=$rc TAG=$(tag_)"
rmdir "$paused"
host; mkdir "$unfinished"
rel "$B"
[[ $rc -eq 1 && "$(tag_)" == "$a" ]] && ! grep -q '^up ' "$tmp/log" && ok "cannot be marked: nothing deployed" || bad "rc=$rc TAG=$(tag_)"
rmdir "$unfinished"
host "$B"; sed -i "s/^TAG=.*/TAG=$b/" "$tmp/env"; mkdir "$paused"
rel "$A"
[[ $rc -eq 1 && "$(tag_)" == "$b" ]] && ! grep -q '^up ' "$tmp/log" && ok "cannot pause: does not go back" || bad "rc=$rc TAG=$(tag_)"
rmdir "$paused"

echo "== untracked files survive"
host
echo keep > "$tmp/repo/deploy/notes.txt"
rel "$B"
[[ $rc -eq 0 && "$(cat "$tmp/repo/deploy/notes.txt" 2>/dev/null)" == keep ]] && ok "untracked file kept" || bad "rc=$rc"

if [[ $fails -gt 0 ]]; then
  echo "$fails check(s) failed" >&2
  exit 1
fi
echo "PASS: release.sh deploys the commit's files"
