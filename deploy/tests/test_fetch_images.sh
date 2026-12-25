#!/usr/bin/env bash
# Unit tests for deploy/fetch-images.sh and lib.sh obtain_images (#97), with docker stubbed:
#   - a fully signed set is verified by digest with the exact signer policy, then tagged
#   - an unsigned or tampered image (cosign verify fails) is refused (exit 3): nothing tagged
#   - a missing image (pull fails) is "not available" (exit 2), before any verification
#   - a pull whose output has no digest, or more than one, is not trusted
#   - a tag failure part-way removes the tags already made
#   - obtain_images: already present → nothing; fetched → no build; not available → build;
#     refused → stops without building and records the image_verify status
#
#   deploy/tests/test_fetch_images.sh
# ok/bad always succeed, so `cond && ok || bad` is a safe if-then-else.
# shellcheck disable=SC2015,SC2016  # SC2016: stub scripts are written single-quoted on purpose
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }

full="$(git -C "$here" rev-parse HEAD)"
tag="${full:0:7}"
reg="ghcr.io/nickw409"

# Stub docker: records every call in $STUB_LOG, one line each.
#   STUB_PULL_FAIL=<name>       `docker pull` of that image fails
#   STUB_PULL_DENIED=1          every `docker pull` fails: no permission to reach the daemon
#   STUB_PULL_REG_DENIED=1      every `docker pull` fails: the registry denies access (private)
#   STUB_NO_DIGEST=<name>       its pull output has no Digest line
#   STUB_TWO_DIGESTS=<name>     its pull output has two Digest lines
#   STUB_VERIFY_FAIL=<name>     cosign verify of that image fails (unsigned / tampered)
#   STUB_TAG_FAIL=<name>        `docker tag ... intermission-<name>:...` fails
#   STUB_NET="<driver> <bridge> icc=<x>"  `docker network inspect` finds the verify network,
#                               with that driver, bridge name and ICC option (unset: no such network)
#   STUB_NET_CREATE_FAIL=1      `docker network create` fails
#   STUB_NET_INSPECT_FAIL=1     `docker network inspect` fails, not because the network is missing
#   STUB_NET_RACE=1             the network is missing, but `docker network create` finds it
#                               created meanwhile (by another run): inspect then finds it
#   STUB_DISK_FULL=1            `docker pull` fails on a full disk
#   STUB_RM_HANG=1              `docker image rm` hangs
#   STUB_ONLY_PULL_DENIED=1     only `docker pull` is refused by the daemon socket
#   STUB_NET_OLD_CLI=1          a missing network is reported as older Docker CLIs do
mkdir -p "$tmp/bin"
cat > "$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
digest_of() { printf 'sha256:%s' "$(printf '%s' "$1" | sha256sum | cut -c1-64)"; }
is() { [[ -n "${!1:-}" && "$2" == *"intermission-${!1}"[:@]* ]]; }
denied() { echo "permission denied while trying to connect to the docker API at unix:///var/run/docker.sock" >&2; exit 1; }
case "$1" in
  network)
    [[ -n "${STUB_PULL_DENIED:-}" ]] && denied
    case "$2" in
      inspect)
        # Only the exact question fetch-images.sh asks gets an answer.
        want='--format {{.Driver}} {{index .Options "com.docker.network.bridge.name"}} icc={{index .Options "com.docker.network.bridge.enable_icc"}} internal={{.Internal}} intermission-verify'
        [[ "${*:3}" == "$want" ]] || { echo "stub: unexpected inspect: ${*:3}" >&2; exit 1; }
        [[ -n "${STUB_NET_OLD_CLI:-}" && -z "${STUB_NET:-}" ]] && { echo "Error: No such network: intermission-verify" >&2; exit 1; }
        [[ -n "${STUB_NET_RACE:-}" && -e "$STUB_LOG.raced" ]] && { echo "bridge br-intm-verify icc=false internal=false"; exit 0; }
        [[ -n "${STUB_NET_INSPECT_FAIL:-}" ]] && { echo "Error response from daemon: context deadline exceeded" >&2; exit 1; }
        [[ -n "${STUB_NET:-}" ]] || { echo "Error response from daemon: network ${*: -1} not found" >&2; exit 1; }
        echo "$STUB_NET"; exit 0 ;;
      create) [[ -n "${STUB_NET_RACE:-}" ]] && { touch "$STUB_LOG.raced"; echo "Error response from daemon: network with name intermission-verify already exists" >&2; exit 1; }
        [[ -n "${STUB_NET_CREATE_FAIL:-}" ]] && { echo "Error response from daemon: failed to create network" >&2; exit 1; }
        echo "0123456789ab"; exit 0 ;;
    esac
    exit 1 ;;
  pull)
    ref="${*: -1}"; repo="${ref%:*}"; name="${repo##*/intermission-}"
    [[ -n "${STUB_PULL_DENIED:-}${STUB_ONLY_PULL_DENIED:-}" ]] && denied
    [[ -n "${STUB_PULL_REG_DENIED:-}" ]] && { echo "Error response from daemon: denied: requested access to the resource is denied" >&2; exit 1; }
    [[ -n "${STUB_DISK_FULL:-}" ]] && { echo "failed to register layer: write /x: no space left on device" >&2; exit 1; }
    is STUB_PULL_FAIL "$ref" && { echo "Error response from daemon: manifest unknown"; exit 1; }
    echo "$name: Pulling from nickw409/intermission-$name"
    is STUB_NO_DIGEST "$ref" || echo "Digest: $(digest_of "$name")"
    is STUB_TWO_DIGESTS "$ref" && echo "Digest: sha256:$(printf '%064d' 7)"
    echo "Status: Downloaded newer image for $ref"
    exit 0 ;;
  run)
    ref="${*: -1}"
    if [[ -n "${STUB_COSIGN_ERR:-}" ]]; then printf '%b\n' "$STUB_COSIGN_ERR" >&2; exit "${STUB_COSIGN_RC:-1}"; fi
    [[ "${STUB_COSIGN_RC:-}" != 137 ]] || exit 137
    [[ -z "${STUB_COSIGN_HANG:-}" ]] || sleep 8
    is STUB_VERIFY_FAIL "$ref" && { echo "Error: no signatures found" >&2; exit 1; }
    exit 0 ;;
  image)
    [[ "$2" == rm && -n "${STUB_RM_HANG:-}" ]] && sleep 8
    exit 0 ;;
  tag)
    is STUB_TAG_FAIL "$3" && exit 1
    exit 0 ;;
esac
exit 0
EOF
chmod +x "$tmp/bin/docker"

# run_fetch [VAR=value...]: run fetch-images.sh for HEAD with the stub; sets $rc; log in $tmp/log.
run_fetch() {
  : > "$tmp/log"
  out="$(env PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" "$@" "$here/fetch-images.sh" "$full" 2>&1)"
  rc=$?
}
tags_made() { grep -c '^tag ' "$tmp/log" || true; }
# The digest the stub's pull reports for an image: distinct per image, like the registry's.
dg() { printf 'sha256:%s' "$(printf '%s' "$1" | sha256sum | cut -c1-64)"; }
# removed NAME...: every pulled reference (tag and digest) of each NAME was removed again.
removed() {
  local n
  for n in "$@"; do
    grep -qx "image rm $reg/intermission-$n:$tag" "$tmp/log" || return 1
    grep -qx "image rm $reg/intermission-$n@$(dg "$n")" "$tmp/log" || return 1
  done
}

echo "== signed set: verified by digest, then tagged"
run_fetch
[[ $rc -eq 0 ]] && ok "exit 0" || bad "exit $rc: $out"
[[ "$(tags_made)" -eq 5 ]] && ok "5 images tagged" || bad "tags: $(tags_made)"
verify_lines="$(grep '^run ' "$tmp/log")"
for name in api model train web backup; do
  grep -qx "tag $reg/intermission-$name@$(dg "$name") intermission-$name:$tag" "$tmp/log" \
    && ok "$name tagged from the digest its pull reported" || bad "$name not tagged from its pulled digest"
  grep -q " $reg/intermission-$name@$(dg "$name")\$" <<<"$verify_lines" \
    && ok "$name verified at the digest its pull reported" || bad "$name not verified at its pulled digest"
done
grep -q '^image rm ' "$tmp/log" && bad "removed references after a good fetch" || ok "nothing removed on success"
[[ "$(wc -l <<<"$verify_lines")" -eq 5 ]] && ok "5 verifications" || bad "verifications: $verify_lines"
# The signer policy must stay exact: this pins it against accidental loosening.
policy=(
  "--certificate-identity https://github.com/nickw409/intermission/.github/workflows/release.yml@refs/heads/main"
  "--certificate-oidc-issuer https://token.actions.githubusercontent.com"
  "--certificate-github-workflow-repository nickw409/intermission"
  "--certificate-github-workflow-ref refs/heads/main"
  "--certificate-github-workflow-trigger push"
  "--certificate-github-workflow-sha $full"
)
for p in "${policy[@]}"; do
  [[ "$(grep -cF -- "$p" <<<"$verify_lines")" -eq 5 ]] && ok "policy: ${p%% *}" || bad "policy missing: $p"
done
grep -q -- '-regexp\|--insecure-ignore\|--allow-insecure\|--private-infrastructure' <<<"$verify_lines" \
  && bad "a loose verification flag is used" || ok "no regexp or insecure flags"
grep -v "intermission-[a-z]*@sha256:[0-9a-f]\{64\}$" <<<"$verify_lines" | grep -q . \
  && bad "a verification targets a tag, not a digest" || ok "every verification targets a digest"
grep -v 'cosign/cosign:v[0-9.]*@sha256:[0-9a-f]\{64\} verify ' <<<"$verify_lines" | grep -q . \
  && bad "cosign image not pinned by digest" || ok "cosign image pinned by digest"
for flag in --read-only "--cap-drop ALL" "--security-opt no-new-privileges:true"; do
  [[ "$(grep -cE -- "^run .*$flag .*cosign/cosign:v[0-9.]+@sha256:[0-9a-f]{64} verify " <<<"$verify_lines")" -eq 5 ]] \
    && ok "cosign container: $flag" || bad "cosign container lacks $flag (before the image)"
done

echo "== cosign runs on its own network, the one bridge the host firewall lets it out of"
# The bridge name must be the one deploy/firewall.sh allows out (TCP 443 and DNS only).
fw_bridge="$(sed -n 's/^VERIFY_BRIDGE=\([A-Za-z0-9_.-]*\)$/\1/p' "$here/firewall.sh")"
[[ "$fw_bridge" == br-intm-verify ]] && ok "firewall.sh allows br-intm-verify" || bad "firewall.sh VERIFY_BRIDGE: '$fw_bridge'"
run_fetch
create="$(grep '^network create ' "$tmp/log")"
[[ "$(grep -c . <<<"$create")" -eq 1 ]] && ok "the missing network is created once" || bad "network create: '$create'"
for opt in "--driver bridge" "--opt com.docker.network.bridge.name=$fw_bridge" \
    "--opt com.docker.network.bridge.enable_icc=false"; do
  grep -qF -- "$opt" <<<"$create" && ok "network: $opt" || bad "network lacks $opt: $create"
done
[[ "${create##* }" == intermission-verify ]] && ok "named intermission-verify" || bad "network name: $create"
first_create="$(grep -n '^network create ' "$tmp/log" | head -1 | cut -d: -f1)"
first_run="$(grep -n '^run ' "$tmp/log" | head -1 | cut -d: -f1)"
((first_create < first_run)) && ok "created before cosign runs" || bad "created at line $first_create, cosign at $first_run"
verify_lines="$(grep '^run ' "$tmp/log")"
# Docker's options, so before the image: after it they would be cosign's arguments.
for flag in "--network intermission-verify" "--dns 9.9.9.9" "--dns 149.112.112.112"; do
  [[ "$(grep -cE -- "^run .*$flag .*cosign/cosign:v[0-9.]+@sha256:[0-9a-f]{64} verify " <<<"$verify_lines")" -eq 5 ]] \
    && ok "cosign container: $flag" || bad "cosign container lacks $flag (before the image)"
done

run_fetch STUB_NET_OLD_CLI=1
[[ $rc -eq 0 ]] && ok "older CLI's 'No such network': exit 0" || bad "older CLI: exit $rc: $out"
grep -q '^network create ' "$tmp/log" && ok "older CLI: network created" || bad "older CLI: not created"

run_fetch STUB_NET="bridge $fw_bridge icc=false internal=false"
[[ $rc -eq 0 ]] && ok "existing network: exit 0" || bad "existing network: exit $rc: $out"
grep -q '^network create ' "$tmp/log" && bad "re-created an existing network" || ok "existing network reused"

for net in "bridge br-other icc=false internal=false" "bridge  icc=false internal=false" \
    "macvlan $fw_bridge icc=false internal=false" "bridge $fw_bridge icc=true internal=false" \
    "bridge $fw_bridge icc= internal=false" "bridge $fw_bridge icc=false internal=true" \
    "bridge $fw_bridge icc=false"; do
  run_fetch STUB_NET="$net"
  [[ $rc -eq 1 ]] && ok "network '$net': exit 1" || bad "network '$net': exit $rc"
  grep -q 'intermission-verify' <<<"$out" && ok "network '$net': named in the error" || bad "network '$net': message: $out"
  grep -q '^pull \|^run \|^network create ' "$tmp/log" && bad "network '$net': went on" || ok "network '$net': stopped before pulling"
done

run_fetch STUB_NET_INSPECT_FAIL=1
[[ $rc -eq 1 ]] && ok "network inspect fails: exit 1" || bad "network inspect fails: exit $rc"
grep -q '^pull \|^network create ' "$tmp/log" && bad "went on after a failed inspect" || ok "stopped after a failed inspect"

run_fetch STUB_NET_RACE=1
[[ $rc -eq 0 ]] && ok "created by another run meanwhile: exit 0" || bad "create race: exit $rc: $out"
rm -f "$tmp/log.raced"

run_fetch STUB_NET_CREATE_FAIL=1
grep -q 'could not create network' <<<"$out" && ok "says it could not create it" || bad "create failure message: $out"
grep -q 'docker group' <<<"$out" && bad "create failure misreported as a permission problem" || ok "no docker-group hint"
[[ $rc -eq 1 ]] && ok "network create fails: exit 1" || bad "network create fails: exit $rc"
grep -q '^pull ' "$tmp/log" && bad "pulled without a network" || ok "nothing pulled"

echo "== unsigned or tampered image: refused (exit 3), nothing tagged"
for name in api model backup; do
  run_fetch STUB_VERIFY_FAIL="$name"
  [[ $rc -eq 3 ]] && ok "$name: exit 3" || bad "$name: exit $rc"
  [[ "$(tags_made)" -eq 0 ]] && ok "$name: no tags" || bad "$name: $(tags_made) tags made"
  grep -q "REFUSED .*intermission-$name@" <<<"$out" && ok "$name: refusal logged" || bad "$name: no refusal: $out"
  removed api "$name" && ok "$name: pulled references removed" || bad "$name: pulled refs left"
done

# release.sh's time limit may stop the script while it cleans up after a refusal: the mark it reads
# (lib.sh obtain_images) must be there by then.
rm -f "$tmp/refused"
: > "$tmp/log"
env PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_VERIFY_FAIL=api STUB_RM_HANG=1 INTERMISSION_REFUSED_FILE="$tmp/refused" \
  timeout 3 "$here/fetch-images.sh" "$full" >/dev/null 2>&1 </dev/null; rc=$?
[[ $rc -eq 124 && -s "$tmp/refused" ]] && ok "refusal marked before the cleanup" || bad "rc=$rc, mark: $(cat "$tmp/refused" 2>&1)"
rm -f "$tmp/refused"
run_fetch INTERMISSION_REFUSED_FILE="$tmp/refused"
[[ $rc -eq 0 && ! -s "$tmp/refused" ]] && ok "no mark on a good fetch" || bad "rc=$rc, marked"

run_fetch STUB_VERIFY_FAIL=api INTERMISSION_REFUSED_FILE="$tmp/no-such-dir/refused"
[[ $rc -eq 3 ]] && ok "mark cannot be written: still exit 3" || bad "exit $rc: $out"

echo "== Sigstore or the registry out of reach: exit 4, not a refusal (#207)"
# What cosign v3.1.4 printed on 2026-12-25 with the service blocked, and docker for its own image.
tuf='Error: setting trusted material: error getting live trusted root: tuf refresh failed: Get "https://tuf-repo-cdn.sigstore.dev/15.root.json": dial tcp 127.0.0.1:443: connect: connection refused\nerror during command execution: setting trusted material: error getting live trusted root: tuf refresh failed: Get "https://tuf-repo-cdn.sigstore.dev/15.root.json": dial tcp 127.0.0.1:443: connect: connection refused'
dns='error during command execution: setting up clients and keys: tuf: failed to download 13.root.json: Get "https://tuf-repo-cdn.sigstore.dev/13.root.json": dial tcp: lookup tuf-repo-cdn.sigstore.dev on 9.9.9.9:53: dial udp 9.9.9.9:53: connect: network is unreachable'
ghcr='error during command execution: Get "https://ghcr.io/v2/": dial tcp 127.0.0.1:443: connect: connection refused'
cpull="docker: Error response from daemon: Get \"https://ghcr.io/v2/\": dial tcp 127.0.0.1:443: connect: connection refused\n\nRun 'docker run --help' for more information"
pre='error during command execution: Get "https://tuf-repo-cdn.sigstore.dev/15.root.json"'
for c in "1|$tuf" "1|$dns" "1|$ghcr" "125|$cpull" "125|${cpull/Run /See }" "1|$pre: net/http: TLS handshake timeout" \
         "1|$pre: read tcp 10.0.0.2:4000->1.2.3.4:443: i/o timeout" "1|$pre: context deadline exceeded" \
         "1|$pre: read tcp 10.0.0.2:4000->1.2.3.4:443: read: connection reset by peer" \
         "1|$pre: dial tcp: lookup tuf-repo-cdn.sigstore.dev: no such host" \
         "1|$pre: net/http: request canceled (Client.Timeout exceeded while awaiting headers)"; do
  run_fetch STUB_COSIGN_RC="${c%%|*}" STUB_COSIGN_ERR="${c#*|}" INTERMISSION_REFUSED_FILE="$tmp/refused"
  [[ $rc -eq 4 && "$(tags_made)" -eq 0 && ! -s "$tmp/refused" ]] && ! grep -q REFUSED <<<"$out" && ok "exit 4, no tags: ${c:0:60}" || bad "rc=$rc: $out"
done
removed api && ok "pulled references removed" || bad "pulled refs left"
run_fetch STUB_COSIGN_HANG=1 RECS_VERIFY_TIMEOUT=1
[[ $rc -eq 4 && "$(tags_made)" -eq 0 ]] && ok "cosign hangs: stopped, exit 4" || bad "rc=$rc: $out"

echo "== anything else cosign says stays a refusal"
# A verdict keeps its own exit code; one that also mentions the network, a network error that is not
# the last word, and errors nobody has seen yet are refusals too.
for c in "10|error during command execution: no signatures found" \
         "12|error during command execution: dial tcp 1.2.3.4:443: connect: connection refused" \
         "12|error during command execution: no matching signatures: dial tcp 1.2.3.4:443: connect: connection refused" \
         "1|error during command execution: no matching signatures: dial tcp 1.2.3.4:443: connect: connection refused" \
         "1|WARNING: dial tcp 1.2.3.4:443: connect: connection refused\nerror during command execution: bundle does not contain cert" \
         "1|error during command execution: something new" \
         "1|error during command execution: GET https://ghcr.io/v2/x: DENIED: dial tcp" \
         "1|error during command execution: expected identity x, got https://github.com/x/dial tcp: connection refused.yml" \
         "1|$pre: 503 Service Unavailable" \
         "137|" \
         "125|docker: Error response from daemon: failed to create task for container"; do
  run_fetch STUB_COSIGN_RC="${c%%|*}" STUB_COSIGN_ERR="${c#*|}"
  [[ $rc -eq 3 && "$(tags_made)" -eq 0 ]] && grep -q REFUSED <<<"$out" && ok "exit 3: ${c:0:75}" || bad "rc=$rc for $c: $out"
done

echo "== full disk: an error (exit 1), not 'not published'"
run_fetch STUB_DISK_FULL=1
[[ $rc -eq 1 ]] && grep -q 'disk is full' <<<"$out" && ok "exit 1, says why" || bad "exit $rc: $out"

echo "== missing image: not available (exit 2), never verified"
run_fetch STUB_PULL_FAIL=web
[[ $rc -eq 2 ]] && ok "exit 2" || bad "exit $rc"
[[ "$(tags_made)" -eq 0 ]] && ok "no tags" || bad "$(tags_made) tags made"
grep -q '^run .*intermission-web@' "$tmp/log" && bad "verified an image it could not pull" || ok "web never verified"
removed api model train && ok "earlier pulls removed" || bad "earlier pulls left"

echo "== no permission to reach the Docker daemon: a hard error (exit 1), not 'not published'"
run_fetch STUB_PULL_DENIED=1
[[ $rc -eq 1 ]] && ok "exit 1 (no local-build fallback)" || bad "exit $rc"
grep -q 'docker group' <<<"$out" && ok "names the docker group" || bad "no docker-group hint: $out"
grep -q 'no published image' <<<"$out" && bad "misreported as not published: $out" || ok "not reported as unpublished"
[[ "$(tags_made)" -eq 0 ]] && ok "no tags" || bad "$(tags_made) tags made"

echo "== the daemon refuses only the pull: still a hard error (exit 1)"
run_fetch STUB_ONLY_PULL_DENIED=1
[[ $rc -eq 1 ]] && ok "exit 1" || bad "exit $rc"
grep -q 'docker group' <<<"$out" && ok "names the docker group" || bad "no docker-group hint: $out"
grep -q '^network create ' "$tmp/log" && ok "got past the network" || bad "stopped before pulling"

echo "== registry denies access (private package): still 'not available' (exit 2)"
run_fetch STUB_PULL_REG_DENIED=1
[[ $rc -eq 2 ]] && ok "exit 2" || bad "exit $rc"
grep -q 'no published image' <<<"$out" && ok "reported as not published" || bad "message: $out"
grep -q 'docker group' <<<"$out" && bad "misreported as a Docker permission problem: $out" || ok "no docker-group hint"

echo "== pull output without exactly one digest: not trusted"
for v in STUB_NO_DIGEST STUB_TWO_DIGESTS; do
  run_fetch "$v=model"
  [[ $rc -eq 2 ]] && ok "$v: exit 2" || bad "$v: exit $rc"
  [[ "$(tags_made)" -eq 0 ]] && ok "$v: no tags" || bad "$v: $(tags_made) tags made"
  grep -q '^run .*intermission-model@' "$tmp/log" && bad "$v: verified anyway" || ok "$v: model never verified"
  removed api && grep -qx "image rm $reg/intermission-model:$tag" "$tmp/log" \
    && ok "$v: pulled references removed" || bad "$v: pulled refs left"
done

echo "== tag fails part-way: the tags already made are removed"
run_fetch STUB_TAG_FAIL=train
[[ $rc -ne 0 ]] && ok "exit non-zero" || bad "exit 0"
for name in api model train web backup; do
  grep -q "^image rm intermission-$name:$tag$" "$tmp/log" && ok "$name tag removed" || bad "$name tag left"
done
removed api model train web backup && ok "pulled references removed" || bad "pulled refs left"

echo "== unknown commit"
: > "$tmp/log"
if env PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" "$here/fetch-images.sh" 0000000deadbeef >/dev/null 2>&1; then
  bad "exit 0"
else
  ok "exit non-zero"
fi
grep -q . "$tmp/log" && bad "docker called for an unknown commit" || ok "docker never called"

echo "== obtain_images"
# A copy of lib.sh in a scratch repository, next to stub fetch-images.sh and build.sh.
repo="$tmp/repo"
mkdir -p "$repo/deploy" "$tmp/data"
git -C "$repo" init -q && git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
rtag="$(git -C "$repo" rev-parse --short=7 HEAD)"
cp "$here/lib.sh" "$repo/deploy/lib.sh"
for s in fetch-images build; do
  v="STUB_${s//-/_}_RC"
  printf '#!/usr/bin/env bash\necho %s >> "$STUB_LOG"\nrc="${%s:-0}"\n[[ "$rc" -eq 0 ]] && touch "$STUB_PRESENT"\nexit "$rc"\n' \
    "$s" "$v" > "$repo/deploy/$s.sh"
  chmod +x "$repo/deploy/$s.sh"
done
# docker stub for images_present: the images exist once $STUB_PRESENT exists.
mkdir -p "$tmp/bin2"
printf '#!/usr/bin/env bash\n[[ -e "$STUB_PRESENT" ]]\n' > "$tmp/bin2/docker"
# systemctl stub: the firewall timer is active only with STUB_FW_TIMER set (is-active's exit 3).
printf '#!/usr/bin/env bash\necho "systemctl $*" >> "$STUB_LOG"\n[[ -n "${STUB_FW_TIMER:-}" ]] || exit 3\n' > "$tmp/bin2/systemctl"
chmod +x "$tmp/bin2/docker" "$tmp/bin2/systemctl"
status_file="$tmp/data/ops/textfile/intermission_job_image_verify.prom"
run_obtain() {
  : > "$tmp/log"; rm -f "$tmp/present" "$status_file"
  out="$(env PATH="$tmp/bin2:$PATH" STUB_LOG="$tmp/log" STUB_PRESENT="$tmp/present" \
    RECS_DATA_DIR="$tmp/data" RECS_ENV_FILE="$tmp/no-env" RECS_FW_STATE="$tmp/no-fw-state" "$@" \
    bash -c "source '$repo/deploy/lib.sh'; obtain_images HEAD" 2>&1)"
  rc=$?
}
calls() { tr '\n' ' ' < "$tmp/log"; }

: > "$tmp/log"; touch "$tmp/present"
out="$(env PATH="$tmp/bin2:$PATH" STUB_LOG="$tmp/log" STUB_PRESENT="$tmp/present" RECS_DATA_DIR="$tmp/data" \
  RECS_ENV_FILE="$tmp/no-env" RECS_FW_STATE="$tmp/no-fw-state" bash -c "source '$repo/deploy/lib.sh'; obtain_images HEAD" 2>&1)"; rc=$?
[[ $rc -eq 0 && -z "$(calls)" ]] && ok "already present: neither fetch nor build" || bad "rc=$rc calls=$(calls)"

run_obtain
[[ $rc -eq 0 && "$(calls)" == "fetch-images " ]] && ok "verified fetch used, no build" || bad "rc=$rc calls=$(calls)"
grep -q "images for $rtag: pulled from the registry and verified" <<<"$out" && ok "fetch path logged" || bad "not logged: $out"
grep -q 'intermission_job_last_status{task="image_verify"} 0' "$status_file" 2>/dev/null \
  && ok "image_verify status cleared" || bad "image_verify status not 0"

run_obtain STUB_fetch_images_RC=2
[[ $rc -eq 0 && "$(calls)" == "fetch-images systemctl is-active --quiet intermission-firewall.timer build " ]] && ok "not available: fell back to build" || bad "rc=$rc calls=$(calls)"
grep -q "images for $rtag: not available from the registry; building locally" <<<"$out" && ok "fallback logged" || bad "not logged: $out"

run_obtain STUB_fetch_images_RC=3
[[ $rc -ne 0 && "$(calls)" == "fetch-images " ]] && ok "refused: stopped, no build" || bad "rc=$rc calls=$(calls)"
grep -q "REFUSED" <<<"$out" && ok "refusal logged" || bad "not logged: $out"
grep -q 'intermission_job_last_status{task="image_verify"} 1' "$status_file" 2>/dev/null \
  && ok "image_verify status recorded (alert ImageVerifyRefused)" || bad "image_verify status not 1"

run_obtain STUB_fetch_images_RC=4
grep -q 'last_status{task="image_check"} 1' "$tmp/data/ops/textfile/intermission_job_image_check.prom" 2>/dev/null && ok "could not verify: image_check 1 (ImageVerifyUnavailable)" || bad "no image_check 1"
[[ $rc -eq 75 && "$(calls)" == "fetch-images " && ! -e "$status_file" ]] && ok "could not verify: temporary, no build, no refusal" || bad "rc=$rc calls=$(calls)"

# --verified-only: images already here (say a local build) are fetched and verified all the same.
for want in 0:0 3:1 4:75 2:75; do
  : > "$tmp/log"; touch "$tmp/present"
  out="$(env PATH="$tmp/bin2:$PATH" STUB_LOG="$tmp/log" STUB_PRESENT="$tmp/present" RECS_DATA_DIR="$tmp/data" \
    RECS_ENV_FILE="$tmp/no-env" RECS_FW_STATE="$tmp/no-fw-state" STUB_fetch_images_RC="${want%:*}" \
    bash -c "source '$repo/deploy/lib.sh'; obtain_images HEAD --verified-only" 2>&1)"; rc=$?
  if [[ $want == 0:* || $want == 3:* ]]; then
    grep -q 'last_status{task="image_check"} 0' "$tmp/data/ops/textfile/intermission_job_image_check.prom" && ok "fetch exit ${want%:*}: image_check 0" || bad "image_check not cleared"
  fi
  [[ $rc -eq ${want#*:} && "$(calls)" == "fetch-images " ]] && ok "present, --verified-only, fetch exit ${want%:*}: exit $rc" || bad "want $want: rc=$rc calls=$(calls): $out"
done

run_obtain STUB_fetch_images_RC=1
[[ $rc -ne 0 && "$(calls)" == "fetch-images " ]] && ok "unexpected fetch error: stopped, no build" || bad "rc=$rc calls=$(calls)"

run_obtain STUB_fetch_images_RC=2 STUB_build_RC=1
[[ $rc -ne 0 ]] && ok "not available and build fails: exit non-zero" || bad "exit 0"

echo "== the host firewall is loaded: no local build, a clear reason instead (#183)"
# firewall.sh apply leaves its state file; the firewall gives build steps no way out.
touch "$tmp/fw-state"
run_obtain STUB_fetch_images_RC=2 RECS_FW_STATE="$tmp/fw-state"
[[ $rc -eq 1 ]] && ok "exit 1" || bad "exit $rc"
[[ "$(calls)" == "fetch-images " ]] && ok "build.sh never run" || bad "calls=$(calls)"
grep -q 'host firewall' <<<"$out" && ok "names the host firewall" || bad "no reason: $out"
grep -q 'release workflow' <<<"$out" && ok "says to publish the images" || bad "no way forward: $out"
grep -q 'run deploy/release.sh <sha> again' <<<"$out" && ok "says a registry blip only needs a retry" || bad "no retry hint: $out"
grep -q 'building locally' <<<"$out" && bad "claims to build locally: $out" || ok "does not claim a build"
run_obtain RECS_FW_STATE="$tmp/fw-state"
[[ $rc -eq 0 && "$(calls)" == "fetch-images " ]] && ok "verified images still deploy under the firewall" || bad "rc=$rc calls=$(calls)"
grep -q 'release.sh <sha> again' <<<"$out" && bad "a deploy that worked printed the refusal" || ok "no refusal on a verified deploy"

# Removed by hand but its timer still running: it would be back within 15 minutes, mid-build.
run_obtain STUB_fetch_images_RC=2 STUB_FW_TIMER=1
[[ $rc -eq 1 && "$(calls)" == "fetch-images systemctl is-active --quiet intermission-firewall.timer " ]] \
  && ok "timer active: no build" || bad "timer active: rc=$rc calls=$(calls)"
grep -q "timer is active" <<<"$out" && ok "timer active: says why" || bad "timer active: $out"
run_obtain STUB_fetch_images_RC=2
grep -q '^systemctl is-active --quiet intermission-firewall.timer$' "$tmp/log" && ok "asks about the timer" || bad "timer never checked"
[[ $rc -eq 0 ]] && grep -q '^build$' "$tmp/log" && ok "no firewall, no timer: builds" || bad "no firewall: rc=$rc calls=$(calls)"

# Both must look for the state file where firewall.sh writes it by default.
fw_state="$(sed -n 's/^STATE="\${RECS_FW_STATE:-\(.*\)}"$/\1/p' "$here/firewall.sh")"
lib_state="$(sed -n 's/^  local state="\${RECS_FW_STATE:-\([^}]*\)}".*$/\1/p' "$here/lib.sh")"
[[ -n "$fw_state" && "$fw_state" == "$lib_state" ]] && ok "lib.sh looks where firewall.sh writes ($fw_state)" \
  || bad "state file: firewall.sh '$fw_state', lib.sh '$lib_state'"

echo "== build.sh under the host firewall"
# The no-firewall case runs the real build.sh, which adds (and removes) a worktree of this
# repository; after a killed run, `git worktree prune` clears a stale entry.
mkdir -p "$tmp/bin3"
cat > "$tmp/bin3/docker" <<'EOF'
#!/usr/bin/env bash
# Records every call. The images exist only once $STUB_PRESENT exists, except for build.sh's
# closing summary (inspect --format), which always succeeds.
printf '%s\n' "$*" >> "$STUB_LOG"
[[ "$1 $2" == "image inspect" && "$*" != *--format* && ! -e "${STUB_PRESENT:-/nonexistent}" ]] && exit 1
exit 0
EOF
# git: logged, then the real one (build.sh's cleanup trap removes its worktree again, so only
# the log can tell whether one was made).
printf '#!/usr/bin/env bash\nprintf "git %%s\\n" "$*" >> "$STUB_LOG"\nexec %q "$@"\n' "$(command -v git)" > "$tmp/bin3/git"
cp "$tmp/bin2/systemctl" "$tmp/bin3/systemctl"
chmod +x "$tmp/bin3/docker" "$tmp/bin3/git"
run_build() {
  : > "$tmp/log"
  out="$(env PATH="$tmp/bin3:$PATH" STUB_LOG="$tmp/log" RECS_ENV_FILE="$tmp/no-env" TMPDIR="$tmp" "$@" \
    "$here/build.sh" "${build_args[@]}" 2>&1)"
  rc=$?
}
build_args=("$full")
run_build RECS_FW_STATE="$tmp/fw-state"
[[ $rc -eq 1 ]] && ok "exit 1" || bad "exit $rc: $out"
grep -q '^build ' "$tmp/log" && bad "ran docker build" || ok "no docker build"
grep -q '^git .*worktree add' "$tmp/log" && bad "a worktree was made" || ok "no worktree made"
grep -q 'host firewall' <<<"$out" && ok "names the host firewall" || bad "no reason: $out"
run_build RECS_FW_STATE="$tmp/no-fw-state" STUB_FW_TIMER=1
[[ $rc -eq 1 ]] && ok "timer active: exit 1" || bad "timer active: exit $rc: $out"
grep -q '^build \|^git .*worktree add' "$tmp/log" && bad "timer active: went on to build" || ok "timer active: no worktree, no build"
touch "$tmp/present"
run_build RECS_FW_STATE="$tmp/fw-state" STUB_PRESENT="$tmp/present"
[[ $rc -eq 0 ]] && ok "images already there: exit 0 under the firewall" || bad "images there: exit $rc: $out"
grep -q 'already exist' <<<"$out" && ok "images already there: says so" || bad "images there: $out"
build_args=(--force "$full")
run_build RECS_FW_STATE="$tmp/fw-state" STUB_PRESENT="$tmp/present"
[[ $rc -eq 1 ]] && ok "--force under the firewall: exit 1" || bad "--force: exit $rc"
grep -q '^build ' "$tmp/log" && bad "--force: ran docker build" || ok "--force: no docker build"
rm -f "$tmp/present"; build_args=("$full")
run_build RECS_FW_STATE="$tmp/no-fw-state"
[[ $rc -eq 0 ]] && ok "no firewall: builds" || bad "no firewall: exit $rc: $out"
grep -q '^git .*worktree add' "$tmp/log" && ok "no firewall: worktree made (the wrapper sees it)" || bad "no firewall: no worktree add logged"
[[ "$(grep -c '^build ' "$tmp/log")" -eq 5 ]] && ok "no firewall: 5 docker builds" || bad "builds: $(grep -c '^build ' "$tmp/log")"

if [[ $fails -gt 0 ]]; then
  echo "$fails check(s) failed" >&2
  exit 1
fi
echo "all fetch-images checks passed"
