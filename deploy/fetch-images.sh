#!/usr/bin/env bash
# Fetch the image set CI published for one commit and verify it before use (#97).
#
#   deploy/fetch-images.sh <commit>
#
# The release workflow (.github/workflows/release.yml, push to main) publishes
# ghcr.io/nickw409/intermission-{api,model,train,web,backup}:<sha7> as amd64 + arm64 image indexes
# and signs each one with cosign keyless signing. For every image this script:
#   1. pulls it from GHCR (public packages: no credentials on this host),
#   2. reads the digest Docker actually pulled from `docker pull`'s own output (the index digest;
#      never the tag, and never RepoDigests, which can list several digests),
#   3. verifies that digest with cosign: a Fulcio certificate issued by GitHub Actions to
#      release.yml on refs/heads/main, triggered by a push, built from exactly <commit>,
#      and logged in Rekor,
#   4. only when all five verify, tags each one intermission-<name>:<sha7> (what release.sh uses).
#
# Exit codes (nothing is tagged on any failure; the pulled GHCR references are removed again, unless
# release.sh's time limit stops this script first: they then stay, under their ghcr.io names, unused):
#   0  all five verified and tagged
#   1  error: no permission to reach the Docker daemon (not the deploy user), an unknown commit,
#      a full disk, a failed tag, or cosign's network (below) cannot be inspected or created, or exists with
#      other settings. release.sh stops; a local build could not do better.
#   2  not available: an image is not published (yet), the package is not public, or the
#      registry cannot be reached. release.sh builds locally instead (deploy/build.sh), unless
#      the host firewall is loaded: no build step could get out, so it stops (#183).
#   3  REFUSED: an image is there but fails verification (unsigned, another signer or commit,
#      tampered). A security event, not a missing build: release.sh stops.
#   4  could not verify: Sigstore or the registry did not answer cosign (#207). Nothing is known
#      about the image, so nothing is deployed or built; a later try can work (release.sh exit 75).
# Cosign runs from a pinned image, so the host needs only Docker.
#
# Network: ghcr.io (and its blob host), plus the Sigstore public-good instance for verification
# (tuf-repo-cdn.sigstore.dev, rekor.sigstore.dev). See deploy/runbooks/deploy.md. Docker pulls
# from the host, but cosign runs in a container, and the host firewall (deploy/firewall.sh) lets
# only named bridges out. So cosign runs on its own network, intermission-verify, whose bridge
# is br-intm-verify (TCP 443 and DNS to public addresses only), with the same public resolvers
# as recs-api (deploy/compose.yaml). This script creates the network the first time. A release
# runs the fetch-images.sh of the commit already deployed, so the first move to a commit with
# this needs the one-time step in deploy/runbooks/deploy.md ("cosign's network").
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ $# -eq 1 ]] || die "usage: deploy/fetch-images.sh <commit>"

# Where the images come from and who may have produced them. Fixed on purpose: no overrides.
REGISTRY="ghcr.io/nickw409"
SIGNER_IDENTITY="https://github.com/nickw409/intermission/.github/workflows/release.yml@refs/heads/main"
SIGNER_ISSUER="https://token.actions.githubusercontent.com"
# cosign v3.1.4, multi-arch index, pinned by digest.
COSIGN_IMAGE="ghcr.io/sigstore/cosign/cosign:v3.1.4@sha256:0f06154836d2de34f887a5c273506d52ca43edaa1d9e53e6510fa78a48f69c2d"
# cosign's network. The bridge name must match VERIFY_BRIDGE in deploy/firewall.sh.
VERIFY_NETWORK="intermission-verify"
VERIFY_BRIDGE="br-intm-verify"

full="$(git -C "$REPO_DIR" rev-parse --verify --quiet --end-of-options "${1}^{commit}")" \
  || die "unknown commit '$1' (git fetch first?)"
tag="${full:0:7}"

# docker_failed OUTPUT WHAT: stop (exit 1) after a docker command that is not about the registry.
docker_failed() {
  printf '%s\n' "$1" | tail -n 2 >&2
  if docker_denied "$1"; then
    die "cannot reach the Docker daemon (permission denied): run this as the deploy user, or another member of the docker group"
  fi
  die "$2"
}

# The verify network: created once, and never trusted if it exists with another driver or
# bridge (cosign would then be blocked by the firewall, or let out some other way), as an
# internal network (no way out: every verification would fail as REFUSED), or with traffic
# between its containers allowed.
want_net="bridge $VERIFY_BRIDGE icc=false internal=false"
inspect_net() {
  docker network inspect --format \
    '{{.Driver}} {{index .Options "com.docker.network.bridge.name"}} icc={{index .Options "com.docker.network.bridge.enable_icc"}} internal={{.Internal}}' \
    "$VERIFY_NETWORK" 2>&1
}
check_net() {
  [[ "$1" == "$want_net" ]] \
    || die "network $VERIFY_NETWORK exists as '$1', not '$want_net': remove it (docker network rm $VERIFY_NETWORK) and run again"
}
if net="$(inspect_net)"; then
  check_net "$net"
elif grep -Eq 'not found|No such network' <<<"$net"; then
  log "creating network $VERIFY_NETWORK (bridge $VERIFY_BRIDGE)"
  if ! out="$(docker network create --driver bridge \
      --opt "com.docker.network.bridge.name=$VERIFY_BRIDGE" \
      --opt com.docker.network.bridge.enable_icc=false \
      "$VERIFY_NETWORK" 2>&1)"; then
    # Another run (fetch-images.sh can run outside release.sh's lock) may have created it.
    if net="$(inspect_net)"; then check_net "$net"; else docker_failed "$out" "could not create network $VERIFY_NETWORK"; fi
  fi
else
  docker_failed "$net" "could not inspect network $VERIFY_NETWORK"
fi

pulled=()
# cosign_unreachable STATUS TIMED_OUT OUTPUT: whether a failed cosign run says nothing about the image
# because it could not reach a service. Strict: only a run past its time limit (TIMED_OUT 1), or
# cosign's general error (exit 1; "no signatures" and "no matching signatures" have codes of their
# own) or docker's (125: the cosign image could not be pulled) whose last line ends in a network error
# of Go's net package. Anything else, and anything unknown, is a refusal. Someone in control of the
# network can still pass a refusal off as an outage by blocking the check: nothing is deployed
# either way, and ImageVerifyUnavailable fires if it lasts.
cosign_unreachable() {
  ! grep -qiE 'no (matching )?signatures' <<<"$3" || return 1
  [[ "$2" != 1 ]] || return 0
  [[ "$1" == 1 || "$1" == 125 ]] || return 1
  grep -v '^[[:space:]]*$' <<<"$3" | grep -v "^See 'docker run --help'\|^Run 'docker run --help'" | tail -n 1 \
    | grep -qE '(: (connection refused|network is unreachable|no route to host|connection timed out|no such host|server misbehaving|i/o timeout|TLS handshake timeout|context deadline exceeded|connection reset by peer)|\(Client\.Timeout exceeded while awaiting headers\))\.?$'
}

cleanup_pulled() {
  local ref
  for ref in "${pulled[@]}"; do docker image rm "$ref" >/dev/null 2>&1 || true; done
}

verified=()
for name in "${IMAGES[@]}"; do
  ref="$REGISTRY/intermission-$name:$tag"
  log "pulling $ref"
  if ! pull_out="$(docker pull "$ref" 2>&1)"; then
    printf '%s\n' "$pull_out" | tail -n 2 >&2
    cleanup_pulled
    # Not a registry problem: a local build could not reach Docker either, so stop (exit 1).
    if docker_denied "$pull_out"; then
      die "cannot reach the Docker daemon (permission denied): run this as the deploy user, or another member of the docker group"
    fi
    if grep -qi 'no space left on device' <<<"$pull_out"; then
      die "the disk is full: could not pull $ref"
    fi
    log "no published image $ref (not published yet, the package is not public, or no network)"
    exit 2
  fi
  pulled+=("$ref")

  # The digest this pull resolved the tag to: exactly one "Digest: sha256:..." line. Verifying
  # this digest (not the tag) and tagging it afterwards means a tag moved on the registry in
  # between cannot slip through.
  digests="$(sed -n 's/^Digest: \(sha256:[0-9a-f]\{64\}\)$/\1/p' <<<"$pull_out")"
  if [[ ! "$digests" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    log "cannot read exactly one pulled digest for $ref"
    cleanup_pulled
    exit 2
  fi
  digest_ref="$REGISTRY/intermission-$name@$digests"
  pulled+=("$digest_ref")

  log "verifying $digest_ref"
  verify_rc=0 verify_from=$SECONDS verify_late=0
  out="$(limit "${RECS_VERIFY_TIMEOUT:-300}" docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges:true \
      --network "$VERIFY_NETWORK" --dns 9.9.9.9 --dns 149.112.112.112 \
      --tmpfs /tmp:size=32m --env HOME=/tmp "$COSIGN_IMAGE" verify \
      --certificate-identity "$SIGNER_IDENTITY" \
      --certificate-oidc-issuer "$SIGNER_ISSUER" \
      --certificate-github-workflow-repository nickw409/intermission \
      --certificate-github-workflow-ref refs/heads/main \
      --certificate-github-workflow-trigger push \
      --certificate-github-workflow-sha "$full" \
      "$digest_ref" 2>&1)" || verify_rc=$?
  # 137 alone could also be cosign running out of memory: then the clock decides.
  if [[ $verify_rc -eq 124 ]] || [[ $verify_rc -eq 137 && $((SECONDS - verify_from)) -ge ${RECS_VERIFY_TIMEOUT:-300} ]]; then
    verify_late=1
  fi
  if ((verify_rc)); then
    printf '%s\n' "$out" | tail -n 5 >&2
    if cosign_unreachable "$verify_rc" "$verify_late" "$out"; then
      log "could not verify $digest_ref: Sigstore or the registry did not answer (nothing is known about the image)"
      cleanup_pulled
      exit 4
    fi
    log "REFUSED $digest_ref: no valid signature from the release workflow for commit $full"
    # Before the cleanup: release.sh's time limit may stop this script during it (obtain_images).
    [[ -z "${INTERMISSION_REFUSED_FILE:-}" ]] || echo refused > "$INTERMISSION_REFUSED_FILE" || true
    cleanup_pulled
    exit 3
  fi
  verified+=("$name=$digest_ref")
done

for entry in "${verified[@]}"; do
  name="${entry%%=*}"
  if ! docker tag "${entry#*=}" "intermission-$name:$tag"; then
    # Remove the tags made so far: images_present must never see a partial set.
    for e in "${verified[@]}"; do docker image rm "intermission-${e%%=*}:$tag" >/dev/null 2>&1 || true; done
    cleanup_pulled
    die "could not tag intermission-$name:$tag"
  fi
  log "verified intermission-$name:$tag = ${entry#*=}"
done
