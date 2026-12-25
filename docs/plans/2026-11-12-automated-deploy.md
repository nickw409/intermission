# Automated deploy (follow-up plan)

Status: **step 0 done** (PR #68, 2026-11-12). **Step 1 built** (2026-12-21): Alertmanager with ntfy.sh push and a Healthchecks.io heartbeat; live once deployed and set up (`deploy/runbooks/monitoring.md`, "Alert delivery"); the owner confirmed alerts work on the Pi (2026-12-25). **Step 2 built**
(2026-12-25): live once the owner enables the timer (`deploy/runbooks/deploy.md`, "Automatic
deploys"). Steps 3–4 have not started.

Production is a Raspberry Pi 4 that only serves; training runs on the desktop
(`2026-11-12-pi-migration.md`). A release reaches the site only when someone runs
`deploy/release.sh` on the Pi. CI publishes and signs images on every push to `main` but has no
access to the host. The goal is continuous deployment of green `main` commits, with releases that need a
retrain handled safely.

## Step 0: retrain detection (done, PR #68)

- `recs-model --check` loads and verifies the artifact `CURRENT` names through the server's own
  watcher code, prints `version=`, `git_sha=`, `models=`, and exits 0 or 1.
- `release.sh` runs it with the new image before changing anything and stops if it fails
  (`RetrainRequired`, task `artifact_check`). After a successful release it diffs `core/`,
  `train/` and `configs/` against the artifact's `git_sha` (`RetrainRecommended`, task
  `artifact_freshness`).
- Runbook: `deploy/runbooks/deploy.md`, "Retrain detection".
- Known limits: rollbacks to images older than `--check` skip it; manual training runs do not take
  `ops.lock`. Closed since: the check has a time limit, and `deploy/tests/test_release_checkout.sh`
  runs the full `release.sh` flow with Docker stubbed.

## Step 1: alert delivery (built 2026-12-21)

Owner decisions: ntfy.sh push for alerts and Healthchecks.io for a dead-man's-switch heartbeat
(the always-firing `Watchdog` rule), both as outbound exceptions to the network rule. The URLs
are secret files in `data/ops/alerting/`, not `deploy/.env`. The proposal it replaced:

Nothing pushes alerts to the owner yet (`deploy/runbooks/monitoring.md`, "Known gaps"; audit
follow-up SA6-2). Unattended deploys are not safe until a blocked or failed one reaches a person.

- Add Alertmanager to the `monitoring` profile with one receiver. Proposed: ntfy push (a long
  random topic in `deploy/.env`, or self-hosted ntfy). Alternatives: SMTP email, Discord webhook.
- Owner decisions: the channel, and allowing an outbound connection from the host for it (the
  project's network rule allows only the TMDB poster fetch at runtime).
- Send a test alert as the acceptance check.

## Step 2: auto-deploy trigger

With the timer on, merging to `main` is the decision to deploy. That includes urgent fixes and
Dependabot security updates, not only promotions.

### 2a. `release.sh` for an unattended caller (built 2026-12-25)

- Already there: with no SHA it deploys the newest commit on `main` whose `ci.yml` and
  `release.yml` passed (GitHub's public API, no token), from verified registry images only, and
  refuses to go back to an older version.
- Exit 75 means a failure that changed nothing and is probably temporary; any other non-zero code needs a person.
- The steps that could hang have their own time limits. `timeout` around the whole script, as this
  plan first proposed, could kill it between the switch and the smoke test, with no rollback.
- Runbook: `deploy/runbooks/deploy.md`, "Exit codes".

### 2b. The timer (built 2026-12-25)

`intermission-auto-release.timer` runs `deploy/auto-release.sh` every 10 minutes as the deploy user.
Runbook: `deploy/runbooks/deploy.md`, "Automatic deploys". What the first version of this plan missed:

- **Going back by hand must pause the timer**, or the next tick deploys the bad version again. So
  must any release that fails after the switch, whoever started it: `release.sh` writes the pause
  file in both cases.
- **A run that dies half-way** (a reboot) leaves `TAG` at the new version, which would then look up
  to date. So does a release by hand that dies. `release.sh` marks every release as unfinished
  just before the switch, and clears the mark once a version has passed its smoke test.
- Only the owner deletes the pause file. Taking the site offline and restoring the database pause
  the timer first (their runbooks).
- The pause file is `deploy/auto-release.paused`, not in `data/ops/`, which is root's.
- `ReleaseFailed` fires when a deploy needs a person, `AutoReleaseStale` after 6 hours without a
  success: temporary failures that go on, a pause by hand, a stopped timer.
- With no SHA, images already on the host are verified again before every deploy. A Sigstore outage
  is a temporary failure, not a refusal (#207); `ImageVerifyUnavailable` fires if it lasts an hour.

### Before the timer is enabled (#98)

- Met: no GitHub credentials on the host, a dedicated `deploy` user, signature checks before every
  deploy, alert delivery.
- No self-hosted Actions runner on the production host: the repo is public, so a fork's pull
  request could run code there.
- **Owner decision (2026-12-25):** the host's outbound allowlist is documented, not enforced.
  GitHub, GHCR and Sigstore change their addresses, which makes firewall rules by address fragile.
- Documented in `deploy/runbooks/deploy.md`, "What the host trusts, and where it connects".
- With the timer on, a commit on `main` runs as root on the host with no person in between: the owner
  checks the GitHub settings the runbook lists.
- The owner enables the timer.

## Step 3: automatic retrain when required

The first version of this step assumed one host that trains and serves. The Pi cannot train ml-32m
(2.5 GiB peak on a 4 GB host), so the retrain runs on the desktop and the artifact is copied over
(`2026-11-12-pi-migration.md` §4). Until this is built, a release that needs a retrain stops,
fires `RetrainRequired` and pauses the timer. The order that never leaves recs-model without a
loadable artifact:

1. The preflight on the Pi refuses the current artifact.
2. The desktop trains with that commit's `train` image, **without** `--set-current`.
3. The new artifact is copied to a staging path on the Pi, over Tailscale, with the separate
   transfer account.
4. The Pi checks it with the new recs-model: needs `--check --version <v>` (check a named version
   instead of `CURRENT`; small addition to `model-service/src/check.cpp`).
5. Switch `CURRENT` and run `release.sh` straight away. The old recs-model also watches `CURRENT`,
   rejects the new format and keeps serving until it is replaced.
6. If the release rolls back, point `CURRENT` back at the previous artifact too
   (`release.sh --artifact <version>` could own both).

Open questions:
- How the desktop learns that a retrain is needed, and what happens while it is off. The Pi gets
  no access to the desktop, so the desktop would have to ask.
- Whether a deploy may wait for the training time: 37–41 min for a full ml-32m train
  (2026-11-12), nearly all of it MF.
- Lock: steps 5 and 6 must hold `ops.lock` on the Pi; training on the desktop does not need it.

## Step 4: retrain when recommended

`RetrainRecommended` does not block. Fold it into the desktop's training loop once
`recs-train retrain` (still a stub, #72; Phase 5) is implemented: retrain when the flag is set, copy
the artifact over as in step 3, then re-run the check.
