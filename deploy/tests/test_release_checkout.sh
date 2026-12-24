#!/usr/bin/env bash
# Tests that release.sh deploys a commit's files along with its images: compose runs with the
# compose file, Caddyfile and alert rules of the commit it deploys, not whatever the checkout
# last had. Docker, curl and the smoke test are stubbed; the checkout is a throwaway clone with
# commits A and B (B changes deploy/compose.yaml and release.sh itself):
#   - B over A: the checkout is at B (detached) before `compose up`, and compose saw B's file
#   - files the checkout writes are 0644 (lib.sh's umask 077 would hide them from the containers)
#   - a failed smoke test rolls back to A's images and A's files; --no-rollback leaves B's
#   - release.sh changing between A and B (both past bash's 8 KiB buffer) does not break the run
#     that moves the checkout
#   - a checkout with local changes to tracked files, or owned by another user, is refused
#     before anything changes (no compose, TAG and HEAD unchanged)
#   - re-deploying the running commit leaves HEAD alone; RECS_RELEASE_CHECKOUT=off never moves it
#   - untracked files in the checkout survive a deploy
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
[[ "$t" != "${STUB_SMOKE_FAIL:-none}" ]]
EOF
printf 'deploy/history\ndeploy/ops.lock\n' > "$tmp/seed/.gitignore"
echo "# compose A" > "$tmp/seed/deploy/compose.yaml"
chmod 755 "$tmp/seed/deploy/"*.sh
g -C "$tmp/seed" add -A && g -C "$tmp/seed" commit -qm A
A="$(git -C "$tmp/seed" rev-parse HEAD)"
echo "# compose B" > "$tmp/seed/deploy/compose.yaml"
padded 224 > "$tmp/seed/deploy/release.sh"
echo "# new in B" > "$tmp/seed/deploy/new-in-b.yml"   # a file B adds (see "checkout fails")
g -C "$tmp/seed" add -A && g -C "$tmp/seed" commit -qm B
B="$(git -C "$tmp/seed" rev-parse HEAD)"
g -C "$tmp/seed" push -q "$tmp/origin.git" HEAD:main
a="${A:0:7}" b="${B:0:7}"

# ---- stubs ---------------------------------------------------------------------------------
# docker: every image is present; `compose up` logs the compose file it would use; containers
# run the TAG the env file names; recs-model --check accepts the artifact (trained at A).
mkdir -p "$tmp/bin"
cat > "$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
tag() { sed -n 's/^TAG=//p' "$RECS_ENV_FILE" | tail -n 1; }
case "$1 ${2:-}" in
  "image inspect") exit 0 ;;
  "inspect --format") echo "intermission-x:$(tag)"; exit 0 ;;
esac
[[ "$1" == compose ]] || exit 0
a=" $* "
case "$a" in
  *" up -d "*) echo "up $(tag) $(cat "$STUB_REPO/deploy/compose.yaml") head=$(git -C "$STUB_REPO" rev-parse --short=7 HEAD)" >> "$STUB_LOG" ;;
  *" ps -q "*) echo "cid" ;;
  *" model-check --help "*) echo "usage: recs-model --check" ;;
  *" model-check "*) printf 'version=v1\ngit_sha=%s\nmodels=knn\n' "$STUB_TRAINED_AT" ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/curl"
chmod 755 "$tmp/bin/"*

# host [HEAD]: a fresh clone at HEAD (default A), running A.
host() {
  rm -rf "$tmp/repo" "$tmp/data" "$tmp/history" "$tmp/log"
  g clone -q "$tmp/origin.git" "$tmp/repo"
  git -C "$tmp/repo" checkout -q "${1:-$A}" 2>/dev/null || git -C "$tmp/repo" reset -q --hard "${1:-$A}"
  mkdir -p "$tmp/data"/{db,exports,posters,reports,artifacts}
  printf 'TAG=%s\nRECS_SITE_ORIGIN=http://x\nSMOKE_PASSWORD=r\nGRAFANA_ADMIN_PASSWORD=r\n' "$a" > "$tmp/env"
  chmod 600 "$tmp/env"
  : > "$tmp/log"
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
head_() { git -C "$tmp/repo" rev-parse HEAD; }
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

echo "== a failed smoke test: back to A's images and A's files"
host
rel "$B" -- STUB_SMOKE_FAIL="$b"
[[ $rc -ne 0 ]] && ok "exit non-zero" || bad "exit 0"
[[ "$(tag_)" == "$a" ]] && ok "TAG back at A" || bad "TAG $(tag_)"
[[ "$(head_)" == "$A" ]] && ok "checkout back at A" || bad "checkout at $(head_)"
grep -qx "up $a # compose A head=$a" "$tmp/log" && ok "rollback's compose up saw A's file" || bad "log: $(cat "$tmp/log")"
grep -q "rolled back to $a" <<<"$out" && ok "rollback logged" || bad "out: $out"

echo "== --no-rollback: B's images and B's files stay"
host
rel --no-rollback "$B" -- STUB_SMOKE_FAIL="$b"
[[ $rc -ne 0 && "$(head_)" == "$B" && "$(tag_)" == "$b" ]] && ok "B left in place" || bad "rc=$rc head=$(head_) TAG=$(tag_)"

echo "== local changes to tracked files: refused before anything changes"
host
echo "# local edit" >> "$tmp/repo/deploy/compose.yaml"
rel "$B"
[[ $rc -ne 0 ]] && ok "exit non-zero" || bad "exit 0"
[[ "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "HEAD and TAG unchanged" || bad "head=$(head_) TAG=$(tag_)"
grep -q '^up ' "$tmp/log" && bad "compose up ran" || ok "no compose up"
grep -q 'local changes' <<<"$out" && ok "says why" || bad "out: $out"
grep -q 'local edit' "$tmp/repo/deploy/compose.yaml" && ok "the edit is kept" || bad "edit lost"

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

echo "== RECS_RELEASE_CHECKOUT=off: the checkout never moves"
host
echo "# local edit" >> "$tmp/repo/deploy/compose.yaml"
rel "$B" -- RECS_RELEASE_CHECKOUT=off
[[ $rc -eq 0 ]] && ok "exit 0" || bad "exit $rc: $out"
[[ "$(head_)" == "$A" ]] && ok "checkout still at A" || bad "checkout at $(head_)"
grep -q 'local edit' "$tmp/repo/deploy/compose.yaml" && ok "edit kept" || bad "edit lost"

echo "== the checkout fails (an untracked file B would overwrite): B is not started"
host
echo "# local, untracked" > "$tmp/repo/deploy/new-in-b.yml"
rel "$B"
[[ $rc -ne 0 ]] && ok "exit non-zero" || bad "exit 0"
grep -q "^up $b " "$tmp/log" && bad "B started with A's files: $(cat "$tmp/log")" || ok "B never started"
[[ "$(head_)" == "$A" && "$(tag_)" == "$a" ]] && ok "still A" || bad "head=$(head_) TAG=$(tag_)"
grep -q 'git checkout .* failed' <<<"$out" && ok "says why" || bad "out: $out"
[[ "$(cat "$tmp/repo/deploy/new-in-b.yml")" == "# local, untracked" ]] && ok "untracked file kept" || bad "untracked file overwritten"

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
