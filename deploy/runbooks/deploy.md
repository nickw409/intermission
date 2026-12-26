# Deploy

Every production change is one image set, tagged with a short git SHA, deployed by one command.
Commands run from the repo root on the host, as the deploy user (a member of the `docker` group):
`sudo -u deploy -H deploy/release.sh`, or from the deploy user's own shell. Two safety nets catch
the other ways of starting it, and re-run the same command as the deploy user through `sudo -u
deploy` (`build.sh` does the same):
- from an admin account outside that group, when Docker refuses it with "permission denied"
  (asking for your sudo password);
- as root (`sudo deploy/release.sh`), so `deploy/.env`, `deploy/history`, the lock and
  `data/ops/` stay the deploy user's files (as root they would be root-owned and mode 0600, and
  the nightly and backup jobs could no longer read them). Root still reads `deploy/lib.sh` from the
  checkout before it switches, so prefer starting it as the deploy user. As root it runs as root
  only on a host with no deploy user, and there only if the checkout is root's own or
  `RECS_RELEASE_CHECKOUT=off` (a dev machine); it refuses if
  the deploy user exists but is not in the `docker` group (add it: `sudo usermod -aG docker
  deploy`), and if there is no user `deploy` but the checkout belongs to someone else (set
  `RECS_DEPLOY_USER` to that user).

`sudo` resets the environment, so overrides would not reach the re-run: with any of `RECS_*`
(other than `RECS_DEPLOY_USER`), `COMPOSE_*`, `TAG`, `DOCKER_HOST`, `DOCKER_CONTEXT`, the names
`compose.yaml` reads (`MODEL_*`, `TRAIN_*`, `TMDB_API_KEY`, `GRAFANA_*`, `NODE_EXPORTER_*`) or
`smoke.sh`'s `SMOKE_*` set it stops instead of switching, and names them. Pass overrides as the deploy user yourself, from the repo
root: `sudo -u deploy -H env RELEASE_LOCK_WAIT=600 deploy/release.sh` (`RELEASE_LOCK_WAIT` and
`BUILD_JOBS` are simply dropped by a re-run). `RECS_DEPLOY_USER` names a deploy user other than
`deploy`; it must exist, be in the `docker` group and not be root.

If an earlier release ran as root (before this safety net), `deploy/.env`, `deploy/history` and
the lock are root's, and the next run as the deploy user fails reading them. Give them back:
`sudo chown deploy: deploy/.env deploy/history deploy/ops.lock` (whichever exist; `ls -l
deploy/` shows them) and `sudo chown -R deploy: data/ops`.

## Routine deploy

```bash
deploy/release.sh                                 # newest green, published commit on main
deploy/release.sh <sha>                           # or a specific commit on main (any git ref works)
```

Either way the commit must be on `origin/main` (with a SHA, `release.sh` fetches first): the
release checks the commit out, so its `compose.yaml`, Caddyfile and alert rules configure the
host, and the docker group they run under is root-equivalent. **A push to `main` therefore
decides what runs on the host as root** at the next deploy: that is what the promotion rules
and `main`'s branch protection guard.

With no SHA, `release.sh` runs `git fetch` and walks back from `origin/main` (first parent, at most
20 commits) to the newest commit whose latest push runs of `ci.yml` and `release.yml` on `main`
both succeeded. `release.yml`'s push run publishes and signs the image set, so such a commit has
one. Other workflows (the scheduled security scan) and check runs from other apps are ignored.
Each skipped commit is logged with the reason (a workflow still running, failed, or not run). It
asks GitHub's public Actions API without credentials (one request per commit checked; the limit
is 60 an hour).

In this mode the images **must** come from the registry and pass `fetch-images.sh`; there is no
local-build fallback. It stops, deploying nothing:

- if the API cannot be reached or answers something unreadable (it never falls back to an older
  commit for that reason),
- if no commit in the window qualifies,
- if the commit it found is not newer than the running `TAG` (older, or on another line of
  history), or the running `TAG` is not a commit in this clone (`git fetch`): a rollback names
  its SHA. The `.env.example` placeholder `TAG=0000000` is not refused: it means nothing is
  deployed yet, unless `deploy/history` lists a deploy (then `deploy/.env` was re-created on a
  running host: set `TAG` to the SHA the error names),
- if the commit's images are not in the registry, or fail verification.

It fetches and verifies the images every time, also when the host already has a set under that SHA
(a named-SHA local build, a `docker load`): the tags then name the verified images. Layers already
here are not downloaded again.

With a SHA it does no CI check (make sure CI is green for it), and the local-build fallback
applies when nothing is published (not while the host firewall is loaded: "Local builds under the
host firewall").

`release.sh`:

1. refuses a checkout with local changes to tracked files, or one owned by another user than
   the one it runs as (the deploy user): it moves the checkout (step 4),
2. makes sure `intermission-{api,model,train,web,backup}:<sha>` are loaded. If they are not, it
   pulls and verifies the set CI published (`deploy/fetch-images.sh <sha>`, see "Images from the
   registry" below). Only if nothing is published for the commit does it build them from a clean
   `git worktree` of the commit (`deploy/build.sh <sha>`; ~10 min cold on the desktop, C++
   dominates; much longer on the Pi), and not at all while the host firewall is loaded ("Local
   builds under the host firewall" below). Published images that **fail verification stop the
   release**. It logs which path it took,
3. runs the new image's `recs-model --check` against the artifact `CURRENT` points at (see
   "Retrain detection" below) and **stops, changing nothing,** if it would not load or the check
   cannot run,
4. checks the commit out (`git checkout --detach <sha>`): `compose.yaml`, the Caddyfile, the
   alert rules and the monitoring config are read from the working tree, so they are the
   deployed commit's too. The checkout stays detached at the running commit (`git log -1`);
   don't pull or edit it on the host. Untracked files (`deploy/.env`, `deploy/history`) are
   left alone; a commit that adds a file already there (untracked or ignored, which git would
   silently replace) is refused before anything runs, as is one whose rollback target (the
   running `TAG`) is not exactly one commit on main (`--no-rollback` deploys without one). The
   run itself, and `fetch-images.sh`'s verification, are the code of the commit the checkout
   was at when it started; `smoke.sh` and everything compose reads are the new commit's,
5. writes `TAG=<sha>` to `deploy/.env` (never edit it by hand to deploy; the `.env.example`
   placeholder `0000000` counts as nothing deployed yet),
6. `docker compose up -d caddy api model`, then checks that all three run the new tag,
7. waits up to 120 s for `/healthz` through Caddy,
8. runs `deploy/smoke.sh` (healthz, SPA headers, login as the smoke account, `/api/me`,
   `/api/recommend`, logout),
9. records the SHA in `deploy/history` (last 5),
10. if the `monitoring` profile runs (Prometheus running or restarting): `--profile monitoring
    up -d` (new or changed monitoring services start), then recreates Prometheus and
    Alertmanager, on every release (they read their files only at start, and whether a running
    one has the files of the previous release cannot be known), and waits up to 180 s
    (`RECS_MONITORING_WAIT`) until both run, Alertmanager is ready and Prometheus reports
    exactly the commit's alert rules. Both must be new containers (other ids than before), and
    the check asks each one at its own address on its compose network (Prometheus on
    `monitoring`, Alertmanager on `alerts`), not through the loopback ports, so the answers
    come from the recreated containers. If that fails, the release stays (the site is fine), job
    status `monitoring_reload` goes to 1 and the exit code is non-zero: recreate them by hand
    (`monitoring.md`, step 6). `JobFailed` reports it only if Prometheus and Alertmanager run
    and Prometheus has the rules of this commit or later; the exit code always does. A stopped
    profile is left alone, and so is a running Grafana (`dashboards`),
11. notes whether the serving artifact was trained by older training code (see below).

Step 10 arrived with the commit that added it: the first release onto that commit still runs
the older `release.sh`, so do step 6 of `monitoring.md` by hand that once.

If a step after the check fails it prints the last 50 log lines and **rolls back automatically** to the
previous `TAG`, with its files (pass `--no-rollback` to keep the failed version up for debugging). Exit code is
non-zero either way. Re-running the same SHA is safe: it just re-checks it.

Exit codes:

| `release.sh` exit | Meaning | What to do |
|---|---|---|
| 0 | Deployed, or the running SHA re-checked | Nothing |
| 75 | Probably temporary, nothing changed: another operation holds the lock, fetching the images took too long, or Sigstore did not answer. With no SHA also: GitHub or the registry could not be reached (with a SHA, a commit or image set it cannot get is exit 1) | Run it again later; if it keeps happening, read the log |
| anything else (normally 1) | Refused before any change; or failed after it (the log says whether it rolled back); or deployed, but monitoring was not refreshed | Read the log |

Steps that could hang have time limits, in seconds. Past its limit a step is stopped and counts as
failed, so after the switch it rolls back. To change one, set the variable in the environment
(`deploy/.env` is not read for these):

| Step | Limit | Variable |
|---|---|---|
| Fetching and verifying the images (exit 75, no local build) | 1800 | `RECS_FETCH_TIMEOUT` |
| Verifying one image's signature, within the fetch (exit 75) | 300 | `RECS_VERIFY_TIMEOUT` |
| Each run of the artifact check (normally about 2 s) | 120 | `RECS_CHECK_TIMEOUT` |
| `docker compose up` of caddy, api and model | 300 | `RECS_UP_TIMEOUT` |
| `/healthz` answering through Caddy | 120 | none |
| `smoke.sh` | 180 | `RECS_SMOKE_TIMEOUT` |
| Each of the two monitoring `up`s (a failure leaves the release in place) | 600 | `RECS_UP_TIMEOUT` |
| Monitoring running the commit's rules | 180 | `RECS_MONITORING_WAIT` |
| `git fetch`, and each short Docker call (`ps`, `inspect`, `logs`, `rm`) | 120 | `RECS_QUICK_TIMEOUT` |

Don't wrap `release.sh` itself in `timeout`: killed after the switch, it cannot roll back. A local
build (`build.sh`) has no limit.

Database migrations run automatically when recs-api starts and must work with both the old
and new recs-api (add columns, never rename or drop in the same release; spec "Build and
deploy"). recs-api takes its own backup before migrating.

### Images from the registry

On every push to `main` that passes its gates, the `release` workflow publishes
`ghcr.io/nickw409/intermission-<name>:<sha>` for `api`, `model`, `train`, `web` and `backup`.
Each one is an image index with `linux/amd64` and `linux/arm64` builds, each built natively and
gated (non-root/no-shell, edge) on its own architecture, and the index is signed with cosign
keyless signing. The packages are public, so the host needs **no GitHub credentials**.

`deploy/fetch-images.sh <sha>` (run by `release.sh`; it can also be run on its own):

1. `docker pull`s each image (Docker picks the host's architecture from the index),
2. reads the digest it actually pulled,
3. verifies that digest with cosign (pinned image, run by Docker on its own network,
   `intermission-verify`, which the script creates the first time) against a fixed policy: a
   certificate from `https://token.actions.githubusercontent.com` for
   `https://github.com/nickw409/intermission/.github/workflows/release.yml@refs/heads/main`,
   trigger `push`, built from exactly `<sha>`, logged in Rekor,
4. tags all five `intermission-<name>:<sha>` only when every one verifies.

On any failure nothing is tagged and the pulled references are removed. Failures are
handled by kind:

| `fetch-images.sh` exit | Meaning | `release.sh` |
|---|---|---|
| 1, error | No permission to reach the Docker daemon (not the deploy user, or not in the `docker` group), a full disk, an unknown commit, or another unexpected failure | **Stops**, no local build |
| 2, not available | Not published (yet), a package not public, the pull output had no single digest, or no network | Builds locally with `build.sh`; with the host firewall loaded, **stops** instead (below) |
| 3, **REFUSED** | Published images that fail verification: unsigned, another signer or commit, tampered | **Stops** before any change, writes `image_verify` status 1, which fires **ImageVerifyRefused** (`page`) |
| 4, could not verify | Sigstore or the registry did not answer cosign, so nothing is known about the images | **Stops** before any change with exit 75, no local build; run it again later. **ImageVerifyUnavailable** after an hour |

After an ImageVerifyRefused alert:

1. Run `deploy/fetch-images.sh <sha>` by hand; it prints cosign's error.
2. A network failure reaching Sigstore is normally exit 4, not a refusal. If the error is one that
   was not recognised (Sigstore answering 5xx, for example), wait and re-run `release.sh <sha>`.
3. Otherwise treat it as a possible compromise of the registry or of CI. Do not deploy that
   commit, do not build it locally to "get around" the check, and look at the `release` run for
   that commit (its job summary lists the index digests it signed) against what GHCR serves.
4. A release that verifies its images clears the alert: finish with `deploy/release.sh` without a
   SHA, which always verifies. `fetch-images.sh` by hand does not clear it, and neither does
   `release.sh <sha>` when the images are already loaded.

With a SHA, images already loaded on the host (`intermission-<name>:<sha>` exists) are deployed
without re-verification (with no SHA they are verified again): only the docker group, which is root-equivalent, can load them.

Outbound connections for this: `ghcr.io` and its blob host `pkg-containers.githubusercontent.com`,
`tuf-repo-cdn.sigstore.dev` (Sigstore trust root) and `rekor.sigstore.dev` (transparency log).
They belong on the host's outbound allowlist (#98). Docker pulls from the host itself; cosign
runs in a container on the `intermission-verify` network, whose bridge `br-intm-verify` the host
firewall lets out on TCP 443 and DNS to public addresses only (`firewall.md`), resolving through
Quad9 like recs-api. The `build.sh` fallback needs more: Docker Hub and `gcr.io` for the base
images, `snapshot.ubuntu.com` and the Ubuntu archive (plain HTTP), and the npm and Go module
proxies. Its build steps run on Docker's default bridge, which the host firewall does not let out.

After an ImageVerifyUnavailable alert (no answer for an hour, exit 4): nothing was deployed. Run
`deploy/fetch-images.sh <sha>` by hand to see the error. If Sigstore's status page shows no outage,
the host firewall may be blocking cosign ("cosign's network" below). If neither explains it, treat it
like a refusal: someone who controls the network can block the check to hide a bad image. Finish with
`deploy/release.sh` without a SHA: a check that gets an answer clears the alert.

### Local builds under the host firewall

While the host firewall is loaded (`firewall.md`), `build.sh`, and `release.sh`'s fallback to it,
stop at once with "cannot be built on this host" instead of failing half an hour into a build
(#183). They tell by the state file `intermission-firewall apply` leaves in `/run`, and also stop
while the firewall's timer is active (it would load the firewall again mid-build). So on the
production host every release needs a published image set:

0. If the set is published and the registry was only unreachable, run `release.sh <sha>` again.
1. Publish it: open the `release` workflow run for that commit on GitHub (Actions → release,
   push to `main`) and re-run its failed jobs, or `gh run rerun <run-id> --failed` from a machine
   with GitHub credentials (the Pi has none). Then run `release.sh <sha>` again. GitHub re-runs
   only runs less than 30 days old, and re-running the failed jobs of a green run does nothing.
2. Only if it cannot be published, build it locally. That covers a commit older
   than the publish jobs, a run more than 30 days old, a green run whose packages were since
   pruned, and a commit that reached `main` only inside a promotion (a `dev` commit, never pushed
   to `main` itself, so it has no `release` run). Lift the firewall for the build. While it is
   lifted, no container is kept off the LAN, the
   live recs-api included, so keep it short. `FirewallNotLoaded` pages for as long as it lasts,
   and `FirewallStatusStale` too once it passes about an hour (both expected; they clear once the
   firewall is back). Stop the timer too: it
   re-applies the rules every 15 minutes, which would cut a long build off part-way. The
   `systemd-run` line arms a restore that runs by itself in 3 hours, in case the build fails or
   the session drops before the last lines (if it fires mid-build, the build fails: start the
   steps again from the top). Run them one at a time from the admin shell, and stop if any line
   before `build.sh` fails: without the restore armed, do not lift the firewall.

   ```bash
   cd /srv/intermission/repo
   sudo systemctl stop intermission-firewall-restore.timer 2>/dev/null || true   # an earlier attempt's
   sudo systemd-run --on-active=3h --timer-property=RemainAfterElapse=no \
     --unit=intermission-firewall-restore \
     systemctl start intermission-firewall.service intermission-firewall.timer
   sudo systemctl stop intermission-firewall.timer
   sudo intermission-firewall remove
   deploy/build.sh <sha>
   sudo systemctl start intermission-firewall.service intermission-firewall.timer
   sudo intermission-firewall check && echo firewall back
   sudo systemctl stop intermission-firewall-restore.timer   # no longer needed
   deploy/release.sh <sha>
   ```

   `build.sh`, like `release.sh`, re-runs itself as the deploy user from an admin shell (sudo
   asks for the password). That re-run drops the environment, `BUILD_JOBS` included: to set it,
   run `sudo -u deploy -H env BUILD_JOBS=2 deploy/build.sh <sha>` instead. `release.sh` then
   finds the images loaded and deploys them.

   This refusal comes with the commit that added it: the first release onto that commit still
   runs the deployed commit's older `lib.sh`, whose fallback tries the build and fails part-way.
   Release only a commit whose image set is published, and it does not come up.

Not every `main` commit is guaranteed an image set: a publish can fail (the `release` run is
red), and commits older than the publish jobs have none. Those fall back to `build.sh` (on the
production host: "Local builds under the host firewall").

**First publish (owner, once):** after the first green push to `main` with the publish jobs, set
each of the five `intermission-*` packages to public (GitHub → profile → Packages → package →
Package settings → Change visibility). Until then `fetch-images.sh` fails and every release
builds locally (or, under the host firewall, stops).

**Rolling back to an image older than the registry switch** (commits before the publish jobs
existed, or more than the packages keep): nothing is published for them, so `release.sh <sha>`
falls back to `build.sh` and builds them on the host (on the production host only with the
firewall lifted for the build: "Local builds under the host firewall"). On arm64 (the Pi), only commits that
build with `-ffp-contract=off` produce models bit-identical to the x86 training build
(`docs/plans/2026-11-12-pi-migration.md` §2.1); roll back no further than that.

The old route still works on an amd64 host: download the `images-<sha>` artifact from the
`release` workflow run (needs a GitHub token; kept 7 days), `zstd -dc images-<sha>.tar.zst |
docker load`, `git fetch`, then `deploy/release.sh <sha>`.

Before any of this, the scripts check `deploy/.env`: it is forced to mode 0600, and they stop if
any value still starts with `change-me` (the `.env.example` placeholders). Release, backup,
nightly and restore-drill also share one lock (`deploy/ops.lock`), so they never overlap; a
release waits at most 2 minutes for it (`RELEASE_LOCK_WAIT`), then stops and names the holder.

Development uses a separate compose project (`intermission-dev`), port 127.0.0.1:8088 and data
directory `data/dev/` (see `deploy/compose.dev.yaml`), so it never touches production.
Run `npm --prefix web run build` before the first `up`: dev serves `web/dist` from the checkout,
and caddy does not start without it.

Config files mounted from the checkout (the Prometheus, Alertmanager and Grafana configs, the
alert rules, dev's Caddyfile) use `create_host_path: false`. A container whose file is missing
fails to start with "bind source path does not exist" instead of getting an empty root-owned
directory in its place: restore the file (`git status`, `git checkout -- <path>`) and start it
again.

### cosign's network

The host firewall lets no container out except from named bridges, so cosign runs on its own
network, `intermission-verify` (bridge `br-intm-verify`), which `fetch-images.sh` creates the
first time and the firewall lets out on TCP 443 and DNS to public addresses only. Both halves
must be on the host: `ip link show br-intm-verify` exists (after a first run), and
`sudo intermission-firewall status | grep br-intm-verify` finds it in the loaded rules.

A release runs the `fetch-images.sh` of the commit that is deployed, and `host-setup.sh` installs
that commit's firewall. So the first move from a commit without this (before the
`br-intm-verify` change) to one with it fails as REFUSED, and re-running `host-setup.sh` does not
help yet. Once, for that move, use the new commit's two files directly (`<sha>` is the commit to
deploy; git as the checkout's owner, the deploy user):

```bash
cd /srv/intermission/repo
sudo -u deploy -H git fetch origin main
# 1. the new firewall (look at the diff first)
sudo -u deploy -H git show <sha>:deploy/firewall.sh > /tmp/intermission-firewall.new
diff -u /usr/local/sbin/intermission-firewall /tmp/intermission-firewall.new
sudo install -o root -g root -m 0755 /tmp/intermission-firewall.new /usr/local/sbin/intermission-firewall
sudo systemctl start intermission-firewall.service
sudo intermission-firewall status | grep br-intm-verify
# 2. the new fetch-images.sh, from a temporary worktree: it verifies and tags the images
sudo -u deploy -H git worktree add --detach /tmp/intm-verify <sha>
sudo -u deploy -H /tmp/intm-verify/deploy/fetch-images.sh <sha>
sudo -u deploy -H git worktree remove /tmp/intm-verify
# 3. the release finds the verified images and deploys them
deploy/release.sh <sha>
```

Rolling back to a commit from before this change brings the problem back for the next release
(that commit's `fetch-images.sh` runs cosign on Docker's default bridge): roll forward with the
same steps.

### Retrain detection

`release.sh` answers "does this release need a retrain?" in two parts:

- **Required (the release stops).** Before touching anything it runs the new image's
  `recs-model --check` as the one-off compose service `model-check` (`deploy/lib.sh`
  `check_artifact`): the model image, user and artifacts (read-only), no network and no model
  socket. It loads and verifies the artifact `CURRENT` names through the same code the server
  uses, and exits:
  - **0**: it loads; the release continues.
  - **3**: that recs-model would refuse it (a model file format it no longer reads, or, on a
    rollback, one newer than it knows). The release stops, the running version keeps serving, and
    `RetrainRequired` fires (`intermission_job_last_status{task="artifact_check"}`). Retrain with
    the new train image as below, then run `release.sh <sha>` again. A later passing check, or
    any later successful release, clears the alert.
  - **4**: there is no `CURRENT`. The release stops; train a first artifact (first-time setup).
  - anything else, or the image does not start: the check could not run. The release stops with
    the reason; no alert is recorded.
- **Recommended (the release goes ahead).** The check prints the artifact's `git_sha` (the
  commit whose train image built it). After a successful release, `release.sh` diffs the training
  code between that commit and the release (`TRAINING_PATHS` in `lib.sh`: `core/`, `train/`,
  `configs/`, `cmake/`, `CMakeLists.txt`, `CMakePresets.json`, `train.Dockerfile`). Any
  difference, in either direction (a rollback can leave the artifact newer than the code), logs a
  note and fires `RetrainRecommended` (severity info, `task="artifact_freshness"`). It is
  deliberately broad: a comment edit in `core/` also counts. After retraining, re-run
  `deploy/release.sh <running sha>` (quick: images are present) to re-check and clear it. An
  artifact whose `git_sha` is not exactly one commit in this repository is reported as "cannot
  tell" and records nothing.

**Images built before `--check` existed** (every release up to and including `3cdeb1d`) cannot
be asked. For a rollback to one of them, the preflight and the freshness check are skipped with a
warning, so the protection against an artifact newer than the code (the format 3 KNN case below)
does not apply: that case still fails at the smoke test and rolls back automatically. Only a
target image that has `--check` is checked.

Run training (`compose run --rm train train ... --set-current`) and `release.sh` one after the
other, never at the same time: the training run does not take `ops.lock`, so `CURRENT` could
change between the check and `compose up`.

The check loads the full artifact next to the running recs-model, so it briefly needs as much
memory again (`MODEL_MEM_LIMIT`, 4 GB by default). On the production artifact (ml-32m, six
models) it took about a second. Alerts show at http://127.0.0.1:9090/alerts until a delivery
channel exists (`monitoring.md`, "Known gaps").

### Model artifacts that need a retrain first

 A content model saved before the profile-centering
change (Phase 1, `docs/phase-1.md` "Content centering (option b)") has no `content/centering.bin`.
The new recs-model refuses it ("content artifact predates centering.bin; retrain"), and because an
artifact loads as one unit, the whole artifact would be rejected. Before deploying that change (or
any later SHA), train a new artifact with the new image (below) so `CURRENT` points at an
artifact that has the file. Production has no such artifact yet, but check `data/artifacts/CURRENT` first.

The MF model file went to format 2 with the min_support ranking floor (it now stores each
movie's training rating count). recs-model refuses a format 1 `mf/item_factors.bin` ("format 1
has no per-item rating counts (min_support); retrain"), which again rejects the whole artifact.
Order for that release: `deploy/build.sh <sha>` (under the host firewall,
`deploy/fetch-images.sh <sha>` instead), then a new artifact from the new image (the
running recs-model keeps serving the artifact it already loaded):

```bash
TAG=<sha> docker compose -f deploy/compose.yaml run --rm train train --dataset ml-32m \
  --models pop,pop_count,knn,content,mf,als --default-model knn --set-current --seed 42
```

then `deploy/release.sh <sha>`, which starts the new recs-model on the new artifact. (`recs-train
retrain`, the nightly merge-and-train step, is still a stub that exits with "retrain is not
implemented yet", so use `train` as above.) Run the release straight after the training: if
the old recs-model restarts in between, it finds only the format 2 artifact in `CURRENT` and
cannot load it, so recommendations are down until the release. Point `CURRENT` back at the
previous artifact if the release has to wait.

The KNN model file went to format 3 with `mean_damping` (it stores the damping and the global
mean). The new recs-model still loads format 2 KNN files (as `mean_damping` 0, the old
behaviour), so the release itself needs no retrain; the damped mean reaches the site with the
next artifact trained by the new image. Rollback in the other direction does not work: an older
recs-model refuses a format 3 `knn/item_knn.bin` ("unsupported format version"). Once a format 3
artifact is `CURRENT`, rolling the code back to a pre-format-3 SHA also needs `CURRENT` pointed
at an older artifact (keep the previous artifact until the new one has been live for a while).

## Automatic deploys

`intermission-auto-release.timer` runs `deploy/auto-release.sh` every 10 minutes as the deploy
user. If the newest green commit on `main` is newer than the running version, it runs
`deploy/release.sh` with no SHA. **With the timer on, merging to `main` deploys**, urgent fixes and
Dependabot security updates included.

| What happens | Result |
|---|---|
| Deployed, or nothing newer | Job status `release` 0 |
| Temporary failure (`release.sh` exit 75) | Tried again at the next tick; `AutoReleaseStale` after 6 hours without a success |
| Any other failure | Automatic deploys pause; `ReleaseFailed` |

### Paused

While `deploy/auto-release.paused` exists the timer deploys nothing. The file holds the reason. It
is written:

- by an automatic deploy that fails,
- when a release died half-way, automatic or by hand (a reboot, a lost SSH session). `release.sh`
  leaves `deploy/release.unfinished` behind then, and the next tick pauses,
- by any `release.sh`, also by hand, that fails after the switch,
- by `release.sh <sha>` going back to an older version: otherwise the next tick would deploy the
  newer one again.

To go on:

```bash
sudo -u deploy cat deploy/auto-release.paused                # why (the last line is the newest)
journalctl -u intermission-auto-release.service -n 200       # what the automatic run did
deploy/release.sh --list; sudo -u deploy grep ^TAG= deploy/.env   # what runs now
# Fix the cause. After "did not finish", run deploy/release.sh <running sha>: it checks the site and
# clears the mark. Until a release has passed its smoke test, the next tick pauses again.
sudo -u deploy rm deploy/auto-release.paused
```

If that release stops with "the checkout has local changes" and nobody edited it, the last one died
while git was replacing files. As the deploy user (`sudo -u deploy -H bash`), in the repo root:

```bash
git status                       # files of another version; anything you want to keep?
rm -f .git/index.lock            # only if no git is running (pgrep git)
git checkout --force HEAD        # put the tracked files back
```

Files the new version adds may be left behind untracked, and a later release then refuses and
names them: move those away. Then run `deploy/release.sh <running sha>` again.

The next tick then deploys the newest green commit, so after a rollback merge the fix to `main`
first. To pause by hand: `echo "reason" | sudo -u deploy tee -a deploy/auto-release.paused`. A
run that is still fetching images stops before the switch; one past it finishes
(`systemctl is-active intermission-auto-release.service`: wait for "inactive"). Scripts never delete
the file. `AutoReleaseStale` reminds you after 6 hours.

### Turn it on or off (owner)

Before turning it on: the GitHub settings under "What the host trusts" below hold; alerts reach your phone (`monitoring.md`, "Alert delivery"), the version
running was deployed by `release.sh`, and that version contains `deploy/auto-release.sh`. From the
admin account, in the repo root:

```bash
repo="$(pwd)"; user=deploy
for u in intermission-auto-release.service intermission-auto-release.timer; do
  sed -e "s|@REPO@|$repo|g" -e "s|@USER@|$user|g" "deploy/systemd/$u" | sudo tee "/etc/systemd/system/$u" >/dev/null
done
sudo systemctl daemon-reload
sudo systemctl start intermission-auto-release.service      # one run now; it may deploy
journalctl -u intermission-auto-release.service -n 50
sudo systemctl enable --now intermission-auto-release.timer
```

To turn it off for good, also remove its status, or `AutoReleaseStale` fires:

```bash
sudo systemctl disable --now intermission-auto-release.timer
sudo -u deploy rm -f <data dir>/ops/textfile/intermission_job_release.prom
```

Don't stop `intermission-auto-release.service` while it is deploying: it cannot roll back then.
After a rollback to a version without `deploy/auto-release.sh` the service fails at every tick and
deploys nothing until a newer version is deployed by hand.

### What the host trusts, and where it connects

- **Whoever can get a commit onto `main` can run code as root on this host**, with no person in
  between: the commit brings its images, `compose.yaml`, `smoke.sh` and the next `auto-release.sh`.
  Signatures do not help against that, because CI signs what is on `main`. So before the timer is on,
  check on GitHub that `main` is protected with required checks and no bypass, that every account
  with write access uses strong two-factor login, and that few tokens can write to the repo or its
  packages.
- The timer runs as the `deploy` user, which exists only for this. It is in the `docker` group,
  which is root-equivalent, so it gets nothing else.
- The host holds **no GitHub credentials**: the repo, the Actions API and the image packages are
  public. Never add a token to `deploy/.env`.
- Never register a self-hosted Actions runner on this host: the repo is public, so a fork's pull
  request could run code here.

Outbound allowlist. It is documented, not enforced for the host itself (owner decision,
2026-12-25: these services change their addresses). The host firewall does limit what containers
can reach (`firewall.md`).

| Host | Why |
|---|---|
| `github.com`, `api.github.com` | `git fetch`, CI status |
| `ghcr.io`, `pkg-containers.githubusercontent.com` | Images and signatures, the cosign image |
| `tuf-repo-cdn.sigstore.dev`, `rekor.sigstore.dev` | Signature checks |
| `api.themoviedb.org`, `image.tmdb.org` | recs-api: movie details and posters |
| `ntfy.sh`, `hc-ping.com` | Alerts and the heartbeat |
| `9.9.9.9`, `149.112.112.112` | DNS for recs-api and cosign (Quad9) |

On top of that come the system's own: OS updates, time sync, Tailscale, and Docker Hub for the
monitoring images when their pinned version changes.

## First-time setup (once per machine)

1. Install Docker Engine (with the compose plugin), `curl`, `python3` and `git`. Tailscale is
   installed on the host, not in a container (see `funnel-setup.md`; owner only).
2. Clone the repo. Production data lives in `data/` (gitignored). To keep local development
   runs from touching it, you can point production elsewhere with `RECS_DATA_DIR=/srv/intermission/data`
   in `deploy/.env`.
3. `sudo RECS_OPS_OWNER=<deploy user> deploy/init-data.sh` creates the data directories with
   the owners the containers use (UIDs 10001–10004, group 10000), and gives `data/ops/textfile/`
   to the deploy user, who writes the job status files there (`data/ops/` itself stays root's).
   Idempotent. Pass `RECS_OPS_OWNER` on every run (and `RECS_DATA_DIR` if the data lives outside
   the repo): without it `textfile/` goes to the user who ran `sudo`, and the deploy scripts then
   warn "could not write job status". It refuses to run if any directory it manages is a
   symlink.
4. `install -m 0600 deploy/.env.example deploy/.env`, then edit it: `RECS_SITE_ORIGIN`
   (`https://intermission.<tailnet-name>.ts.net`), `SMOKE_PASSWORD` (long, random),
   `GRAFANA_ADMIN_PASSWORD`. The TMDB key is added by the owner (`rotate-tmdb-key.md`).
5. Get MovieLens into `data/raw/` (`tools/download_movielens.sh ml-32m`), build the images
   (`deploy/build.sh <sha>`; once the host firewall is loaded, `deploy/fetch-images.sh <sha>`
   instead), set `TAG=<sha>` in `deploy/.env` (only so the `compose run train`
   commands below use those images: `release.sh` needs no hand-set TAG, and treats the
   `.env.example` placeholder `TAG=0000000` as "nothing deployed yet"), then build the first artifact:

   ```bash
   docker compose -f deploy/compose.yaml run --rm train ingest --dataset ml-32m
   docker compose -f deploy/compose.yaml run --rm train train --dataset ml-32m \
     --models pop,pop_count,knn,content,mf,als --default-model knn --set-current --seed 42
   ```

   The train job mounts `configs/` read-only (`RECS_CONFIG_DIR`). Each model uses
   `configs/<model>.<dataset>.tuned.json` when it exists (for example
   `knn.ml-32m.tuned.json`), else `configs/<model>.json`, else its built-in defaults; the
   train log prints which file each model used (`config <model>: <path>`).

6. Create the smoke-test account (needs an invite; `create-invites.md`):

   ```bash
   # admin never migrates; on a brand-new database apply the schema first:
   docker compose -f deploy/compose.yaml run --rm --no-deps api migrate
   code=$(docker compose -f deploy/compose.yaml run --rm --no-deps api admin invite create --uses 1 --expires 1d --note smoke)
   # then sign up as SMOKE_USERNAME with that code through the site (or curl /api/auth/signup
   # with headers Origin: <RECS_SITE_ORIGIN> and X-Requested-With: recs)
   ```

7. `deploy/release.sh <sha>`.
8. Install the timers (`nightly-jobs.md`) and, optionally, monitoring (`monitoring.md`).

## Checks after a deploy

- `deploy/release.sh --list` shows the new SHA at the bottom.
- `docker compose -f deploy/compose.yaml ps`: caddy, api, model are `running`.
- `docker compose -f deploy/compose.yaml logs --since 10m api | grep -c '"level":"ERROR"'` is 0.

## Accepted risk: recs-api is reachable from the host itself

Only Caddy publishes a port, and only on 127.0.0.1. But Docker routes every bridge network to
the host, **including networks marked `internal`** (verified on the build host: a container
on an internal network answered a TCP connection from the host). So any process
running on the host can connect to recs-api's container address (on `backend` or `egress`,
port 8081) and skip Caddy: no security headers, no 64 KB body cap, no access log line.
recs-api's own checks (auth, CSRF, body limits, rate limits) still apply, and nothing on the
internet or the tailnet can reach those addresses (Funnel forwards only to 127.0.0.1:8080).

Decision: **accepted as a local-only risk.** Anyone who can run processes on the host can
already reach the Docker socket or the data directory, which is strictly more access. An egress
proxy for the TMDB fetch was considered and rejected: it would take api off the `egress`
bridge, but the host could still reach it on the internal `backend` bridge, so it would add an
image and its config without closing the path. Revisit this if the host ever runs untrusted
local users or workloads; the fix then is host firewall rules (the `DOCKER-USER` chain)
dropping host-originated traffic to the bridge subnets.

The host firewall (`firewall.md`) does not change this: it limits what containers and the host
can reach on the LAN, not what the host can reach in its containers.
