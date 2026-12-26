#!/usr/bin/env bash
# Gate for deploy/monitoring/alertmanager.yml, with the Alertmanager image compose.yaml pins
# (read from it, so CI and production never run different versions):
#   - the config is valid (amtool check-config)
#   - each kind of alert reaches the receiver it should (amtool config routes test): the
#     Watchdog heartbeat only Healthchecks.io, whatever its severity; page, warn and info their
#     own ntfy priorities; an alert with no or an unknown severity still reaches the phone
#
#   deploy/tests/check_alertmanager.sh        (needs docker; no network)
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image="$(grep -Eo 'prom/alertmanager:[^[:space:]]+@sha256:[0-9a-f]{64}' "$here/compose.yaml")"
[[ $(wc -l <<<"$image") -eq 1 && -n $image ]] || { echo "check_alertmanager: no single pinned image in compose.yaml" >&2; exit 1; }

amtool() {
	docker run --rm --network none --entrypoint /bin/amtool -v "$here/monitoring:/m:ro" "$image" "$@"
}

fails=0
if amtool check-config /m/alertmanager.yml >/dev/null; then
	echo "  ok: config valid"
else
	echo "  FAIL: amtool check-config" >&2
	fails=$((fails + 1))
fi

# route WANT LABEL...: the alert with these labels goes to exactly receiver WANT.
route() {
	local want=$1
	shift
	if amtool config routes test --config.file=/m/alertmanager.yml --verify.receivers="$want" "$@" >/dev/null; then
		echo "  ok: $* -> $want"
	else
		echo "  FAIL: $* -> $(amtool config routes test --config.file=/m/alertmanager.yml "$@" 2>&1), want $want" >&2
		fails=$((fails + 1))
	fi
}
route healthchecks alertname=Watchdog severity=none
route healthchecks alertname=Watchdog severity=page
route ntfy-page alertname=SiteDown severity=page
route ntfy-page alertname=ImageVerifyRefused severity=page
route ntfy-warn alertname=JobFailed severity=warn task=backup
route ntfy-warn alertname=ReleaseFailed severity=warn task=release
route ntfy-info alertname=RetrainRecommended severity=info
route ntfy-warn alertname=Something
route ntfy-warn alertname=Something severity=critical

if ((fails)); then
	echo "check_alertmanager: $fails failure(s)" >&2
	exit 1
fi
echo "PASS: alertmanager config and routes"
