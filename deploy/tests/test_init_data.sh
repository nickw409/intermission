#!/usr/bin/env bash
# Tests for deploy/init-data.sh, run as root in a throwaway container (it needs root to chown):
#   - default: data/ops/textfile belongs to the user who ran sudo (SUDO_UID/SUDO_GID)
#   - RECS_OPS_OWNER=<user> gives data/ops/textfile (and files already in it) to that user, so a
#     re-run with sudo from an admin account no longer takes it away from the deploy user
#   - an unknown RECS_OPS_OWNER is refused before anything is created or changed
#   - data/ops itself stays root:root, and a symlink planted at data/ops or data/ops/textfile is
#     refused instead of followed (root would otherwise chown the link target to the deploy user)
#   - the container directories keep their fixed owners and modes
#
#   deploy/tests/test_init_data.sh
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The Ubuntu image the C++ Dockerfiles already pin (multi-arch), so no new dependency.
image="ubuntu@sha256:fe81560990fae86dc4743202b2cb4d3df98d0bcf949173cecef15ce1127ef852"

docker run --rm --network none -v "$here:/deploy:ro" "$image" bash -c '
set -uo pipefail
fails=0
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }
owner() { stat -c "%U:%G" "$1"; }
useradd -m admin && useradd -m deploy

echo "== default: the sudo user owns ops"
D=/tmp/d1
RECS_DATA_DIR=$D SUDO_UID=$(id -u admin) SUDO_GID=$(id -g admin) /deploy/init-data.sh >/dev/null
[[ "$(owner $D/ops/textfile)" == admin:admin ]] && ok "ops/textfile admin:admin" || bad "ops/textfile $(owner $D/ops/textfile)"

echo "== RECS_OPS_OWNER=deploy, re-run by the admin: deploy keeps ops"
touch $D/ops/textfile/intermission_job_backup.prom; chown admin:admin $D/ops/textfile/intermission_job_backup.prom
RECS_DATA_DIR=$D RECS_OPS_OWNER=deploy SUDO_UID=$(id -u admin) SUDO_GID=$(id -g admin) /deploy/init-data.sh >/dev/null \
  && ok "exit 0" || bad "exit non-zero"
for p in ops/textfile ops/textfile/intermission_job_backup.prom; do
  [[ "$(owner $D/$p)" == deploy:deploy ]] && ok "$p deploy:deploy" || bad "$p $(owner $D/$p)"
done
[[ "$(owner $D/ops) $(stat -c %a $D/ops)" == "root:root 755" ]] && ok "ops root:root 0755" || bad "ops $(owner $D/ops) $(stat -c %a $D/ops)"
[[ "$(stat -c %a $D/ops/textfile)" == 755 ]] && ok "ops/textfile 0755" || bad "ops/textfile mode $(stat -c %a $D/ops/textfile)"
su deploy -s /bin/bash -c "touch $D/ops/textfile/.w" && ok "deploy can write ops/textfile" || bad "deploy cannot write"

echo "== numeric RECS_OPS_OWNER"
D=/tmp/d2
RECS_DATA_DIR=$D RECS_OPS_OWNER=$(id -u deploy) /deploy/init-data.sh >/dev/null
[[ "$(owner $D/ops/textfile)" == deploy:deploy ]] && ok "uid accepted" || bad "ops/textfile $(owner $D/ops/textfile)"

echo "== unknown RECS_OPS_OWNER: refused, nothing created"
D=/tmp/d3
if out=$(RECS_DATA_DIR=$D RECS_OPS_OWNER=nosuchuser /deploy/init-data.sh 2>&1); then bad "exit 0"; else ok "exit non-zero"; fi
grep -q nosuchuser <<<"$out" && ok "error names the user" || bad "error: $out"
[[ ! -e $D ]] && ok "nothing created" || bad "created $D"

echo "== symlink planted at ops/textfile (legacy deploy-owned ops): refused, target untouched"
D=/tmp/d4
RECS_DATA_DIR=$D RECS_OPS_OWNER=deploy /deploy/init-data.sh >/dev/null
chown deploy:deploy $D/ops                               # how hosts set up before this fix look
su deploy -s /bin/bash -c "rm -rf $D/ops/textfile && ln -s /etc $D/ops/textfile"
if out=$(RECS_DATA_DIR=$D RECS_OPS_OWNER=deploy /deploy/init-data.sh 2>&1); then bad "exit 0"; else ok "exit non-zero"; fi
grep -q symlink <<<"$out" && ok "error says symlink" || bad "error: $out"
[[ "$(owner /etc) $(stat -c %a /etc)" == "root:root 755" ]] && ok "/etc untouched" || bad "/etc now $(owner /etc) $(stat -c %a /etc)"
[[ -L $D/ops/textfile ]] && ok "link left for inspection" || bad "link removed or replaced"

echo "== symlink planted at ops: refused, target untouched"
D=/tmp/d5
mkdir -p $D /tmp/victim && chown deploy:deploy $D && chmod 0700 /tmp/victim
su deploy -s /bin/bash -c "ln -s /tmp/victim $D/ops"
if RECS_DATA_DIR=$D RECS_OPS_OWNER=deploy /deploy/init-data.sh >/dev/null 2>&1; then bad "exit 0"; else ok "exit non-zero"; fi
[[ "$(owner /tmp/victim) $(stat -c %a /tmp/victim)" == "root:root 700" ]] && ok "/tmp/victim untouched" || bad "/tmp/victim now $(owner /tmp/victim) $(stat -c %a /tmp/victim)"

echo "== ops/alerting: the deploy user writes the alert URLs, Alertmanager (10005) reads them"
D=/tmp/d6
groupadd -g 10005 am && useradd -u 10005 -g 10005 -M -s /usr/sbin/nologin am
RECS_DATA_DIR=$D RECS_OPS_OWNER=deploy /deploy/init-data.sh >/dev/null
got="$(stat -c "%U:%g %a" $D/ops/alerting)"
[[ "$got" == "deploy:10005 2750" ]] && ok "ops/alerting $got" || bad "ops/alerting $got (want deploy:10005 2750)"
su deploy -s /bin/bash -c "umask 027; printf https://hc.example/p > $D/ops/alerting/healthchecks_url"
got="$(stat -c "%U:%g %a" $D/ops/alerting/healthchecks_url)"
[[ "$got" == "deploy:10005 640" ]] && ok "the runbook way (umask 027, no re-run): $got" || bad "healthchecks_url $got (want deploy:10005 640)"
su am -s /bin/bash -c "cat $D/ops/alerting/healthchecks_url" >/dev/null 2>&1 && ok "uid 10005 reads it without a re-run" || bad "uid 10005 cannot read it"
su deploy -s /bin/bash -c "umask 077; printf https://ntfy.example/t > $D/ops/alerting/ntfy_url" && ok "deploy can write" || bad "deploy cannot write"
RECS_DATA_DIR=$D RECS_OPS_OWNER=deploy /deploy/init-data.sh >/dev/null
got="$(stat -c "%U:%g %a" $D/ops/alerting/ntfy_url)"
[[ "$got" == "deploy:10005 640" ]] && ok "a re-run makes ntfy_url $got" || bad "ntfy_url $got (want deploy:10005 640)"
su am -s /bin/bash -c "cat $D/ops/alerting/ntfy_url" >/dev/null 2>&1 && ok "uid 10005 can read it" || bad "uid 10005 cannot read it"
su admin -s /bin/bash -c "cat $D/ops/alerting/ntfy_url" >/dev/null 2>&1 && bad "another user can read it" || ok "other users cannot read it"
[[ "$(owner $D/ops) $(stat -c %a $D/ops)" == "root:root 755" ]] && ok "ops still root:root 0755" || bad "ops $(owner $D/ops)"

echo "== symlink planted inside ops/alerting: its target keeps its owner and mode"
install -m 0755 /dev/null /tmp/victim3
su deploy -s /bin/bash -c "ln -s /tmp/victim3 $D/ops/alerting/evil"
RECS_DATA_DIR=$D RECS_OPS_OWNER=deploy /deploy/init-data.sh >/dev/null 2>&1 && ok "exit 0" || bad "exit non-zero"
[[ "$(owner /tmp/victim3) $(stat -c %a /tmp/victim3)" == "root:root 755" ]] && ok "/tmp/victim3 untouched" || bad "/tmp/victim3 now $(owner /tmp/victim3) $(stat -c %a /tmp/victim3)"
rm -f $D/ops/alerting/evil

echo "== symlink planted at ops/alerting: refused, target untouched"
mkdir -p /tmp/victim2 && chmod 0700 /tmp/victim2
rm -rf $D/ops/alerting && ln -s /tmp/victim2 $D/ops/alerting
if RECS_DATA_DIR=$D RECS_OPS_OWNER=deploy /deploy/init-data.sh >/dev/null 2>&1; then bad "exit 0"; else ok "exit non-zero"; fi
[[ "$(owner /tmp/victim2) $(stat -c %a /tmp/victim2)" == "root:root 700" ]] && ok "/tmp/victim2 untouched" || bad "/tmp/victim2 now $(owner /tmp/victim2) $(stat -c %a /tmp/victim2)"

echo "== container directories unchanged"
D=/tmp/d1
while read -r dir want mode; do
  got="$(stat -c "%u:%g %a" $D/$dir)"
  [[ "$got" == "$want $mode" ]] && ok "$dir $got" || bad "$dir $got (want $want $mode)"
done <<EOF
db 10001:10001 700
exports 10001:10003 2750
posters 10001:10001 700
backups 10001:10001 700
artifacts 10003:10000 2750
reports 10003:10001 2750
reports-private 10003:10003 700
cache 10003:10003 700
EOF

[[ $fails -eq 0 ]] || { echo "$fails check(s) failed" >&2; exit 1; }
echo "PASS: init-data.sh"
'
