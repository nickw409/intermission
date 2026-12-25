#!/usr/bin/env bash
# Tests for deploy/firewall.sh, against a fake host, containers, LAN and internet built from
# network namespaces. Nothing touches the real machine's firewall or network: the whole test
# runs in a new network and mount namespace (as root in CI, in a user namespace elsewhere).
#
#   host  (this namespace)  the production host: runs deploy/firewall.sh
#     br-intm-egress  172.30.0.1/24  fd30::1/64   recs-api's egress bridge (may reach the internet)
#     br-intm-alerts  172.29.0.1/24  fd29::1/64   Alertmanager's bridge (may reach the internet)
#     br-intm-verify  172.28.0.1/24  fd28::1/64   cosign's bridge (fetch-images.sh; may reach the internet)
#     docker0         172.31.0.1/24  fd31::1/64   any other Docker bridge (may not)
#     up0   192.168.77.2/24  198.51.100.2/24  fd77::2/64  2001:db8:77::2/64   the LAN uplink
#   api   172.30.0.2  fd30::2   a container on the egress bridge
#   am    172.29.0.2  fd29::2   Alertmanager, on the alerts bridge
#   vf    172.28.0.2  fd28::2   cosign verifying a pulled image, on the verify bridge
#   web   172.31.0.2  fd31::2   a container on docker0 (Caddy, Grafana, ...)
#   lan   the router and the rest of the world, routed through up0:
#         192.168.77.1  fd77::1          router (default gateway) and DNS resolver
#         192.168.77.50                  another LAN device
#         198.51.100.1  2001:db8:77::1   LAN devices on public-looking prefixes (caught only by
#                                        reading the host's routes)
#         100.101.102.103                a tailnet peer
#         203.0.113.10  2001:db8:ff::10  "the internet" (TMDB, a public DNS resolver)
#
# Every probe must succeed before the firewall is applied, so a "blocked" result afterwards is
# the firewall's doing and not a broken topology.
#
#   deploy/tests/test_firewall.sh          (needs nft, ip, python3, ping, sysctl)
# CI runs it as real root in a Debian bookworm container, the production host's nftables
# (.github/workflows/release.yml); only then do the non-root cases run.
#
# ok/bad always succeed, so `cond && ok || bad` is a safe if-then-else.
# shellcheck disable=SC2015
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -z ${FWTEST_IN_NS:-} ]]; then
	for c in nft ip python3 unshare ping sysctl; do
		command -v "$c" >/dev/null || { echo "test_firewall: $c not found" >&2; exit 1; }
	done
	userns=(--map-root-user)
	real_root=0
	if [[ $EUID -eq 0 ]]; then userns=(); real_root=1; fi
	exec env FWTEST_IN_NS=1 FWTEST_REAL_ROOT=$real_root \
		unshare "${userns[@]}" --net --mount --propagation private -- "$0" "$@"
fi

# ---- inside the namespaces from here on ----
mount -t tmpfs tmpfs /run # private to this mount namespace: room for `ip netns`
mkdir -p /run/netns
tmp="$(mktemp -d)"
chmod 0755 "$tmp" # the non-root probes read probe.py
cleanup() {
	jobs -p | xargs -r kill 2>/dev/null || true
	rm -rf "$tmp"
}
trap cleanup EXIT

fails=0
ok() { echo "  ok: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }

# --- topology ---
ip link set lo up
for ns in api am vf web lan; do
	ip netns add "$ns"
	ip -n "$ns" link set lo up
done

ip link add up0 type veth peer name lan0 netns lan
for a in 192.168.77.2/24 198.51.100.2/24; do ip addr add "$a" dev up0; done
for a in fd77::2/64 2001:db8:77::2/64; do ip addr add "$a" dev up0 nodad; done
ip link set up0 up
for a in 192.168.77.1/24 192.168.77.50/24 198.51.100.1/24; do ip -n lan addr add "$a" dev lan0; done
for a in fd77::1/64 2001:db8:77::1/64; do ip -n lan addr add "$a" dev lan0 nodad; done
ip -n lan link set lan0 up
ip -n lan addr add 100.101.102.103/32 dev lo
ip -n lan addr add 203.0.113.10/32 dev lo
ip -n lan addr add 2001:db8:ff::10/128 dev lo
ip route add default via 192.168.77.1
ip -6 route add default via fd77::1

# container NS BRIDGE V4_PREFIX V6_PREFIX: a bridge on the host (.1) with a container on it (.2)
container() {
	local ns=$1 br=$2 v4=$3 v6=$4
	ip link add "$br" type bridge
	ip link set "$br" up
	ip addr add "$v4.1/24" dev "$br"
	ip addr add "$v6::1/64" dev "$br" nodad
	ip link add "v-$ns" type veth peer name eth0 netns "$ns"
	ip link set "v-$ns" master "$br" up
	ip -n "$ns" addr add "$v4.2/24" dev eth0
	ip -n "$ns" addr add "$v6::2/64" dev eth0 nodad
	ip -n "$ns" link set eth0 up
	ip -n "$ns" route add default via "$v4.1"
	ip -n "$ns" -6 route add default via "$v6::1"
	ip -n lan route add "$v4.0/24" via 192.168.77.2
	ip -n lan -6 route add "$v6::/64" via fd77::2
}
container api br-intm-egress 172.30.0 fd30
container am br-intm-alerts 172.29.0 fd29
container vf br-intm-verify 172.28.0 fd28
container web docker0 172.31.0 fd31
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
# Prime the neighbour tables: the first IPv6 packet on a new path waits about a second for
# neighbour discovery, which a probe would otherwise read as a drop.
for a in 192.168.77.1 192.168.77.50 fd77::1 2001:db8:77::1; do ping -c1 -W2 "$a" >/dev/null || true; done
for ns in api am vf web; do
	for a in 203.0.113.10 2001:db8:ff::10; do ip netns exec "$ns" ping -c1 -W2 "$a" >/dev/null || true; done
done

# --- listeners and the probe ---
cat >"$tmp/server.py" <<'PY'
# server.py READY_FILE TCP_PORTS UDP_PORTS [ADDR/PORT...]: accept TCP and echo UDP on every
# address (dual stack). Each ADDR/PORT gets its own UDP socket bound to that address, so replies
# leave from it: a wildcard socket would answer from the outgoing interface's address, a reply
# no firewall (and no conntrack entry) would recognise.
import select, socket, sys
ready, tcp, udp = sys.argv[1], sys.argv[2].split(","), sys.argv[3].split(",")
socks = {}
for spec in sys.argv[4:]:
    addr, port = spec.rsplit("/", 1)
    fam = socket.AF_INET6 if ":" in addr else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((addr, int(port)))
    socks[s] = socket.SOCK_DGRAM
for kind, ports in ((socket.SOCK_STREAM, tcp), (socket.SOCK_DGRAM, udp)):
    for p in filter(None, ports):
        s = socket.socket(socket.AF_INET6, kind)
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("::", int(p)))
        if kind == socket.SOCK_STREAM:
            s.listen(64)
        socks[s] = kind
open(ready, "w").close()
while True:
    for s in select.select(list(socks), [], [])[0]:
        if socks[s] == socket.SOCK_STREAM:
            s.accept()[0].close()
        else:
            data, addr = s.recvfrom(512)
            s.sendto(data, addr)
PY
cat >"$tmp/probe.py" <<'PY'
# probe.py tcp|udp ADDR PORT [SOURCE_PORT]: exit 0 if it got through; 1 if it timed out; 3 if the
# local firewall refused to send it (EPERM); 2 if the far end refused (no listener: a test bug).
import errno, socket, sys
proto, addr, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
sport = int(sys.argv[4]) if len(sys.argv) > 4 else 0
fam = socket.AF_INET6 if ":" in addr else socket.AF_INET
s = socket.socket(fam, socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM)
s.settimeout(2.0)
if sport:
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("::" if fam == socket.AF_INET6 else "0.0.0.0", sport))
try:
    if proto == "tcp":
        s.connect((addr, port))
    else:
        s.sendto(b"ping", (addr, port))
        s.recvfrom(512)
except ConnectionRefusedError:
    sys.exit(2)
except OSError as e:
    sys.exit(3 if e.errno == errno.EPERM else 1)
sys.exit(0)
PY
chmod 0644 "$tmp/server.py" "$tmp/probe.py"

serve() { # serve NS TCP_PORTS UDP_PORTS [ADDR/PORT...]
	local ns=$1 ready="$tmp/ready.$1"
	if [[ $ns == host ]]; then
		python3 -I "$tmp/server.py" "$ready" "${@:2}" &
	else
		ip netns exec "$ns" python3 -I "$tmp/server.py" "$ready" "${@:2}" &
	fi
	for _ in $(seq 50); do [[ -e $ready ]] && return 0; sleep 0.1; done
	echo "test_firewall: listener in $ns did not start" >&2
	exit 1
}
serve lan 22,53,80,443 53,67,123,5351,41641 203.0.113.10/53 2001:db8:ff::10/53
serve host 2222 ""
serve api 8080 ""
serve am 9093 ""
serve vf 9094 ""

# run_probe FROM PROTO ADDR PORT [SPORT] -> the probe's exit code. FROM "host-nobody" runs it
# on the host as uid 65534 (real root only).
run_probe() {
	local from=$1
	shift
	local rc=0
	case $from in
	host) python3 -I "$tmp/probe.py" "$@" || rc=$? ;;
	host-nobody) setpriv --reuid=65534 --regid=65534 --clear-groups python3 -I "$tmp/probe.py" "$@" || rc=$? ;;
	*) ip netns exec "$from" python3 -I "$tmp/probe.py" "$@" || rc=$? ;;
	esac
	return "$rc"
}

# The expectations once the firewall is on: FROM PROTO ADDR PORT SPORT(-) EXPECT  # why
CASES="$(cat <<'EOF'
api  tcp 203.0.113.10    443  - open     # recs-api -> the internet on 443 (TMDB)
api  tcp 2001:db8:ff::10 443  - open     # ... over IPv6
api  udp 203.0.113.10    53   - open     # recs-api -> a public DNS resolver
api  tcp 203.0.113.10    53   - open     # ... over TCP
api  udp 2001:db8:ff::10 53   - open     # ... over IPv6
api  tcp 203.0.113.10    80   - blocked  # the internet on anything but 443 and 53
api  udp 192.168.77.1    53   - blocked  # the LAN's resolver: containers use public DNS only
api  udp fd77::1         53   - blocked  # ... over IPv6
api  tcp 192.168.77.1    80   - blocked  # the router's admin page
api  tcp 192.168.77.50   22   - blocked  # another LAN device
api  tcp 192.168.77.50   443  - blocked  # another LAN device, even on 443
api  tcp fd77::1         443  - blocked  # the router over IPv6 ULA, even on 443
api  udp 192.168.77.1    123  - blocked  # NTP on the LAN (allowed to the host only)
api  tcp 100.101.102.103 22   - blocked  # a tailnet peer
api  tcp 198.51.100.1    443  - blocked  # a LAN device on a public IPv4 subnet (route detection)
api  tcp 2001:db8:77::1  443  - blocked  # a LAN device on the LAN's public IPv6 prefix
api  tcp 172.30.0.1      2222 - blocked  # the host, on the bridge address
api  tcp 192.168.77.2    2222 - blocked  # the host, on its LAN address
am   tcp 203.0.113.10    443  - open     # Alertmanager -> ntfy.sh, Healthchecks.io
am   tcp 2001:db8:ff::10 443  - open     # ... over IPv6
am   udp 203.0.113.10    53   - open     # Alertmanager -> a public DNS resolver
am   tcp 203.0.113.10    53   - open     # ... over TCP
am   udp 2001:db8:ff::10 53   - open     # ... over IPv6
am   tcp 203.0.113.10    80   - blocked  # the internet on anything but 443 and 53
am   udp 192.168.77.1    53   - blocked  # the LAN's resolver
am   tcp 192.168.77.1    80   - blocked  # the router's admin page
am   tcp 192.168.77.50   443  - blocked  # another LAN device, even on 443
am   tcp fd77::1         443  - blocked  # the router over IPv6 ULA
am   tcp 100.101.102.103 22   - blocked  # a tailnet peer
am   tcp 198.51.100.1    443  - blocked  # a LAN device on a public IPv4 subnet
am   tcp 172.29.0.1      2222 - blocked  # the host, on the bridge address
vf   tcp 203.0.113.10    443  - open     # cosign -> ghcr.io, Sigstore (TUF, Rekor)
vf   tcp 2001:db8:ff::10 443  - open     # ... over IPv6
vf   udp 203.0.113.10    53   - open     # cosign -> a public DNS resolver
vf   tcp 203.0.113.10    53   - open     # ... over TCP
vf   udp 2001:db8:ff::10 53   - open     # ... over IPv6
vf   tcp 203.0.113.10    80   - blocked  # the internet on anything but 443 and 53
vf   udp 192.168.77.1    53   - blocked  # the LAN's resolver
vf   tcp 192.168.77.1    80   - blocked  # the router's admin page
vf   tcp 192.168.77.50   443  - blocked  # another LAN device, even on 443
vf   tcp fd77::1         443  - blocked  # the router over IPv6 ULA
vf   tcp 100.101.102.103 22   - blocked  # a tailnet peer
vf   tcp 198.51.100.1    443  - blocked  # a LAN device on a public IPv4 subnet
vf   tcp 172.28.0.1      2222 - blocked  # the host, on the bridge address
vf   tcp 192.168.77.2    2222 - blocked  # the host, on its LAN address
web  tcp 203.0.113.10    443  - blocked  # any other container: no internet at all
web  udp 203.0.113.10    53   - blocked  # ... not even DNS
web  tcp 2001:db8:ff::10 443  - blocked  # ... over IPv6
web  tcp 192.168.77.1    80   - blocked  # ... nor the LAN
web  tcp 172.31.0.1      2222 - blocked  # ... nor the host
lan  tcp 172.30.0.2      8080 - blocked  # the LAN reaching a container directly
lan  tcp 172.29.0.2      9093 - blocked  # ... Alertmanager on its bridge too
lan  tcp 172.28.0.2      9094 - blocked  # ... cosign on the verify bridge too
lan  tcp 192.168.77.2    2222 - open     # inbound from the LAN to the host (SSH) is untouched
host tcp 203.0.113.10    80   - open     # the host may reach the internet freely
host tcp 2001:db8:ff::10 443  - open     # ... over IPv6 too
host tcp 172.30.0.2      8080 - open     # the host reaching a container (published port path)
host tcp 192.168.77.2    2222 - open     # the host reaching its own LAN address (loopback)
host udp 192.168.77.1    53   - open     # DNS to its resolver
host udp fd77::1         53   - open     # DNS to its IPv6 resolver
host udp 192.168.77.50   53   - blocked  # DNS to a LAN device that is not a resolver
host udp 192.168.77.1    123  - open     # NTP from the router
host udp 192.168.77.1    67   68    open     # DHCP from the client port
host udp 192.168.77.1    67   40001 blocked  # ... but not from any other port
host udp 192.168.77.1    5351 - open     # NAT-PMP/PCP to the default gateway (tailscaled)
host udp 192.168.77.50   5351 - blocked  # ... but not to other LAN devices
host udp 192.168.77.50   41641 41641 open    # Tailscale's direct path to a LAN peer
host udp 192.168.77.50   41641 40000 blocked # ... but not from any other port
host tcp 192.168.77.1    80   - blocked  # the router's admin page
host tcp 192.168.77.50   22   - blocked  # another LAN device
host tcp 100.101.102.103 22   - blocked  # a tailnet peer
host tcp 198.51.100.1    443  - blocked  # a LAN device on a public IPv4 subnet
host tcp 2001:db8:77::1  80   - blocked  # a LAN device on the LAN's public IPv6 prefix
host tcp fd77::1         80   - blocked  # the router over IPv6 ULA
EOF
)"
# Cases that need another uid on the host; run only as real root (CI).
NOBODY_CASES="$(cat <<'EOF'
host-nobody udp 192.168.77.50 41641 41641 blocked # Tailscale's port is root's only
host-nobody udp 192.168.77.1  5351  -     blocked # NAT-PMP is root's only
host-nobody udp 192.168.77.1  123   -     blocked # NTP: root or the time daemon only
host-nobody udp 192.168.77.1  53    -     open    # DNS to the resolver works for everyone
EOF
)"

# check_all MODE CASES: MODE=baseline wants every case open; MODE=firewall wants its EXPECT.
check_all() {
	local from proto addr port sport want rc got label
	while read -r from proto addr port sport want _; do
		[[ -z $from ]] && continue
		[[ $1 == baseline ]] && want=open
		rc=0
		if [[ $sport == - ]]; then run_probe "$from" "$proto" "$addr" "$port" || rc=$?
		else run_probe "$from" "$proto" "$addr" "$port" "$sport" || rc=$?; fi
		case $rc in 0) got=open ;; 1 | 3) got=blocked ;; *) got="refused (no listener?)" ;; esac
		label="$from -> $proto $addr:$port"
		[[ $sport != - ]] && label="$label (from port $sport)"
		if [[ $got == "$want" ]]; then ok "$label $got"; else bad "$label: want $want, got $got"; fi
	done <<<"$2"
}

# counter CHAIN: the packet count of a drop chain (nft's output is captured first, never piped
# into grep -q, so an early grep exit cannot kill nft with SIGPIPE).
counter() {
	local out
	out="$(nft list chain inet intermission_fw "$1")"
	sed -n 's/.*counter packets \([0-9]*\).*/\1/p' <<<"$out" | head -1
}

printf 'nameserver 127.0.0.53\nnameserver 192.168.77.1\nnameserver fd77::1%%up0\n' >"$tmp/resolv.conf"
export RECS_FW_RESOLV_CONF="$tmp/resolv.conf" RECS_FW_STATE="$tmp/state.nft"
export RECS_FW_METRICS_DIR="$tmp/metrics"
fw() { "$here/firewall.sh" "$@"; }
# metric NAME: its value in the status file node-exporter reads (empty if missing).
metric() { sed -n "s/^$1 //p" "$RECS_FW_METRICS_DIR/intermission_firewall.prom" 2>/dev/null || true; }
# status WANT_LOADED WANT_APPLY_STATUS WHAT: check the status file after a command.
status() {
	local loaded apply ts now
	loaded="$(metric intermission_firewall_loaded)"
	apply="$(metric intermission_firewall_last_apply_status)"
	ts="$(metric intermission_firewall_last_run_timestamp_seconds)"
	now="$(date +%s)"
	[[ $loaded == "$1" ]] && ok "$3: loaded $loaded" || bad "$3: intermission_firewall_loaded is '$loaded', want $1"
	[[ $apply == "$2" ]] && ok "$3: apply status $apply" || bad "$3: last_apply_status is '$apply', want $2"
	[[ $ts =~ ^[0-9]+$ ]] && ((now - ts >= 0 && now - ts < 60)) && ok "$3: timestamp fresh" ||
		bad "$3: last_run_timestamp is '$ts', now $now"
}
# repaired WHAT: the last apply recorded a repair just now; not_repaired WHAT: the repair
# timestamp is still REPAIR_TS (the value before the command).
repair_ts() { metric intermission_firewall_last_repair_timestamp_seconds; }
repaired() {
	local ts now
	ts="$(repair_ts)" now="$(date +%s)"
	[[ $ts =~ ^[0-9]+$ ]] && ((ts > 0 && now - ts >= 0 && now - ts < 60)) && ok "$1: repair recorded" ||
		bad "$1: last_repair_timestamp is '$ts', now $now"
}
not_repaired() {
	[[ "$(repair_ts)" == "$REPAIR_TS" ]] && ok "$1: no repair recorded" ||
		bad "$1: last_repair_timestamp moved from '$REPAIR_TS' to '$(repair_ts)'"
}

echo "== baseline: every target is reachable without the firewall"
check_all baseline "$CASES"
if ((FWTEST_REAL_ROOT)); then check_all baseline "$NOBODY_CASES"; fi
if ((fails > 0)); then
	echo "test_firewall: the topology is broken; not testing the firewall" >&2
	exit 1
fi

echo "== apply"
fw apply >"$tmp/out" 2>&1 && ok "exit 0" || { bad "apply failed: $(cat "$tmp/out")"; exit 1; }
fw check && ok "check: loaded" || bad "check failed after apply"
status 1 0 "apply"
# apply's own temporary ruleset file is gone afterwards, also after a refused apply.
mkdir "$tmp/tmpd"
TMPDIR="$tmp/tmpd" fw apply >/dev/null 2>&1
TMPDIR="$tmp/tmpd" RECS_FW_TAILSCALE_PORT=99999 fw apply >/dev/null 2>&1 || true
TMPDIR="$tmp/tmpd" RECS_FW_EXTRA_BLOCK=bogus fw apply >/dev/null 2>&1 || true
[[ -z "$(ls -A "$tmp/tmpd")" ]] && ok "apply leaves no temporary file" || bad "left in TMPDIR: $(ls -A "$tmp/tmpd")"
fw apply >/dev/null 2>&1
[[ "$(repair_ts)" == 0 ]] && ok "first apply: repair timestamp 0" || bad "first apply: last_repair_timestamp is '$(repair_ts)'"
f="$RECS_FW_METRICS_DIR/intermission_firewall.prom"
[[ "$(stat -c '%u %a' "$RECS_FW_METRICS_DIR")" == "0 755" ]] && ok "status dir root 0755" ||
	bad "status dir is $(stat -c '%u %a' "$RECS_FW_METRICS_DIR")"
[[ "$(stat -c '%u %a' "$f")" == "0 644" ]] && ok "status file root 0644" || bad "status file is $(stat -c '%u %a' "$f")"
left="$(cd "$RECS_FW_METRICS_DIR" && shopt -s nullglob dotglob && echo *)"
[[ $left == intermission_firewall.prom ]] && ok "no temporary files left" || bad "files in the status dir: $left"
check_all firewall "$CASES"
if ((FWTEST_REAL_ROOT)); then
	check_all firewall "$NOBODY_CASES"
else
	echo "  skip: non-root cases (need real root, as in CI)"
fi

echo "== multicast from the host is dropped quietly"
rc=0; run_probe host udp 224.0.0.251 5353 || rc=$?
((rc == 3)) && ok "host -> 224.0.0.251:5353 refused locally" || bad "host -> 224.0.0.251:5353 rc=$rc"
(($(counter host_multicast) > 0)) && ok "host_multicast counted" || bad "host_multicast counter is 0"
out="$(nft list chain inet intermission_fw host_multicast)"
grep -q ' log ' <<<"$out" && bad "host_multicast logs" || ok "host_multicast does not log"

echo "== drops are counted"
for c in container_to_lan container_egress container_to_host lan_to_container host_to_lan; do
	(($(counter "$c") > 0)) && ok "$c counted" || bad "$c counter is 0"
done

echo "== resolvers"
state="$(cat "$tmp/state.nft")"
grep -Eq 'elements = \{ 192\.168\.77\.1 \}' <<<"$state" && grep -Eq 'elements = \{ fd77::1 \}' <<<"$state" &&
	ok "192.168.77.1 and fd77::1 (zone dropped)" || bad "resolver sets: $(grep -A4 'set dns' <<<"$state")"
grep -q '127.0.0.53' <<<"$state" && bad "127.0.0.53 in the ruleset" || ok "127.0.0.53 left out"
# Tailscale MagicDNS: resolv.conf has only 100.100.100.100; the real resolver is in the backup.
printf 'nameserver 100.100.100.100\n' >"$tmp/resolv.ts"
printf 'nameserver 192.168.77.1\n' >"$tmp/resolv.backup"
out="$(RECS_FW_RESOLV_CONF="$tmp/resolv.ts $tmp/resolv.backup" fw print 2>&1)"
grep -Eq 'elements = \{ (100\.100\.100\.100,192\.168\.77\.1|192\.168\.77\.1,100\.100\.100\.100) \}' <<<"$out" &&
	ok "MagicDNS: the backed-up resolver is allowed too" || bad "MagicDNS resolvers: $(grep -A4 'set dns4' <<<"$out")"
grep -q "only resolvers found are Tailscale's" <<<"$out" && bad "warned although a real resolver was found" ||
	ok "MagicDNS with a backup: no warning"
out="$(RECS_FW_RESOLV_CONF="$tmp/resolv.ts" fw print 2>&1)"
grep -q "only resolvers found are Tailscale's" <<<"$out" && ok "MagicDNS alone: warned" || bad "no warning for MagicDNS alone"
out="$(RECS_FW_EGRESS_BRIDGE=br-nosuch fw print 2>&1)"
grep -q 'no interface br-nosuch' <<<"$out" && ok "missing egress bridge: warned" || bad "no warning for a missing egress bridge"
out="$(RECS_FW_ALERT_BRIDGE=br-nosuch2 fw print 2>&1)"
grep -q 'no interface br-nosuch2' <<<"$out" && ok "missing alerts bridge: warned" || bad "no warning for a missing alerts bridge"
out="$(fw print 2>&1)"
grep -q 'no interface' <<<"$out" && bad "warned with both bridges present: $out" || ok "both bridges present: no bridge warning"

echo "== apply again: unchanged, counters kept"
before="$(counter container_to_lan)"
out="$(fw apply 2>&1)"
grep -q unchanged <<<"$out" && ok "second apply is a no-op" || bad "second apply re-applied: $out"
REPAIR_TS=0 not_repaired "unchanged apply"
[[ "$(counter container_to_lan)" == "$before" ]] && ok "counters kept" || bad "counters reset"

echo "== a tampered table is repaired"
nft flush chain inet intermission_fw from_containers
rc=0; run_probe api tcp 192.168.77.1 80 || rc=$?
((rc == 0)) && ok "tampering opened the path (control)" || bad "flush did not open the path: rc=$rc"
out="$(fw apply 2>&1)"
grep -q applied <<<"$out" && ok "apply re-applied" || bad "apply after tampering: $out"
repaired "flushed chain"
# Each case starts from an old repair time, so "recorded" means this apply recorded it.
old_repair() { sed -i 's/^\(intermission_firewall_last_repair_timestamp_seconds\) .*/\1 1/' "$RECS_FW_METRICS_DIR/intermission_firewall.prom"; }
old_repair
nft delete table inet intermission_fw
fw apply >/dev/null 2>&1
repaired "deleted table"
# Deleted, and the settings changed before the next run: still a repair (the live table is not
# what was loaded, whatever the new ruleset).
old_repair
nft delete table inet intermission_fw
RECS_FW_EXTRA_BLOCK="203.0.113.99/32" fw apply >/dev/null 2>&1
repaired "deleted table, then new settings"
fw apply >/dev/null 2>&1
# Flushed, and the next apply is refused (a bad setting): the tampering is still recorded.
old_repair
nft flush chain inet intermission_fw from_containers
RECS_FW_TAILSCALE_PORT=99999 fw apply >/dev/null 2>&1 && bad "bad port accepted" || true
repaired "flushed chain, then a refused apply"
fw apply >/dev/null 2>&1
REPAIR_TS="$(repair_ts)"
rc=0; run_probe api tcp 192.168.77.1 80 || rc=$?
((rc == 1)) && ok "api -> router:80 blocked again" || bad "api -> router:80 rc=$rc after repair"

echo "== bad settings are refused before anything changes"
before="$(nft -s list table inet intermission_fw)"
for bad_env in 'RECS_FW_DNS=1.2.3.4;drop' 'RECS_FW_DNS=0.0.0.0/0' 'RECS_FW_EXTRA_BLOCK=10.0.0.0/8}' \
	'RECS_FW_TAILSCALE_PORT=99999' 'RECS_FW_EGRESS_BRIDGE=br-"x"' 'RECS_FW_ALERT_BRIDGE=br-"x"' \
	'RECS_FW_ALERT_BRIDGE=br-intm-alerts-too-long' 'RECS_FW_ALERT_BRIDGE=' \
	'RECS_FW_ALERT_BRIDGE=br-intm-egress' 'RECS_FW_EGRESS_BRIDGE=br-intm-verify' 'RECS_FW_ALERT_BRIDGE=br-intm-verify'; do
	fw apply >/dev/null 2>&1 # a good apply first, so each case's status 1 is its own
	if env "$bad_env" "$here/firewall.sh" apply >"$tmp/out" 2>&1; then bad "$bad_env accepted"
	else ok "$bad_env refused"; fi
	status 1 1 "$bad_env"
done
[[ "$(nft -s list table inet intermission_fw)" == "$before" ]] && ok "table unchanged" || bad "table changed"
# A setting refused inside a nested step (resolvers, not render itself) is recorded too.
fw apply >/dev/null 2>&1
RECS_FW_DNS='0.0.0.0/0' fw apply >/dev/null 2>&1 && bad "RECS_FW_DNS=0.0.0.0/0 accepted" || ok "RECS_FW_DNS=0.0.0.0/0 refused"
status 1 1 "refused resolver"

echo "== a failing route lookup stops apply (no ruleset without the routed LAN)"
mkdir "$tmp/fakebin"
printf '%s\n' '#!/bin/sh' \
	'case " $* " in *" route show "*) echo "ip: stubbed failure" >&2; exit 1 ;; esac' \
	"exec $(command -v ip) \"\$@\"" >"$tmp/fakebin/ip"
chmod 0755 "$tmp/fakebin/ip"
fw apply >/dev/null 2>&1
before="$(nft -s list table inet intermission_fw)"
RECS_FW_EXTRA_BLOCK="203.0.113.10/32" PATH="$tmp/fakebin:$PATH" fw apply >"$tmp/out" 2>&1 &&
	bad "apply succeeded although ip route failed: $(cat "$tmp/out")" || ok "apply failed"
grep -q 'route failed' "$tmp/out" && ok "said why" || bad "no reason given: $(cat "$tmp/out")"
[[ "$(nft -s list table inet intermission_fw)" == "$before" ]] && ok "table unchanged" || bad "table changed"
status 1 1 "failed route lookup"

echo "== RECS_FW_EXTRA_BLOCK (e.g. the house's public IP)"
RECS_FW_EXTRA_BLOCK="203.0.113.10/32" fw apply >/dev/null 2>&1
status 1 0 "apply after a refused one"
not_repaired "changed settings"
rc=0; run_probe api tcp 203.0.113.10 443 || rc=$?
((rc == 1)) && ok "api -> 203.0.113.10:443 now blocked" || bad "api -> 203.0.113.10:443 rc=$rc"
fw apply >/dev/null 2>&1

echo "== status, remove, check"
out="$(fw status)"
grep -q 'chain container_to_lan' <<<"$out" && ok "status lists the table" || bad "status"
RECS_FW_TAILSCALE_PORT=99999 fw apply >/dev/null 2>&1 && bad "bad port accepted" || true
fw remove >/dev/null && ok "remove exit 0" || bad "remove failed"
nft list table inet intermission_fw >/dev/null 2>&1 && bad "table still loaded" || ok "table gone"
[[ ! -e $RECS_FW_STATE && ! -e $RECS_FW_STATE.live ]] && ok "state files gone" || bad "state files left"
status 0 1 "remove (keeps the failed apply's status)"
not_repaired "remove"
fw check 2>/dev/null && bad "check passed without the table" || ok "check fails without the table"
rc=0; run_probe api tcp 192.168.77.1 80 || rc=$?
((rc == 0)) && ok "api -> router:80 open again" || bad "api -> router:80 rc=$rc after remove"
fw apply >/dev/null 2>&1 && ok "apply after remove" || bad "apply after remove failed"
status 1 0 "apply after remove"
not_repaired "apply after remove"

echo "== apply and remove take a lock: a second one waits for the first"
python3 - "$RECS_FW_STATE.lock" 10 <<'PY' &
import fcntl, sys, time
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
time.sleep(float(sys.argv[2]))
PY
holder=$!
sleep 1
REPAIR_TS="$(repair_ts)"
RECS_FW_LOCK_WAIT=1 fw apply >"$tmp/out" 2>&1 && bad "apply ran while the lock was held" || ok "apply refused while the lock was held"
grep -q 'another intermission-firewall' "$tmp/out" && ok "said why" || bad "no reason: $(cat "$tmp/out")"
RECS_FW_LOCK_WAIT=1 fw remove >"$tmp/out" 2>&1 && bad "remove ran while the lock was held" || ok "remove refused while the lock was held"
nft list table inet intermission_fw >/dev/null 2>&1 && ok "table still loaded" || bad "remove deleted the table without the lock"
RECS_FW_LOCK_WAIT=30 fw apply >"$tmp/out" 2>&1 && ok "a waiting apply runs once the lock is free" ||
	bad "waiting apply: $(cat "$tmp/out")"
kill -0 "$holder" 2>/dev/null && bad "apply ran before the holder let go" || ok "it waited for the holder"
grep -q unchanged "$tmp/out" && ok "nothing to repair" || bad "apply after the lock: $(cat "$tmp/out")"
wait "$holder" || true

echo "== status file: a bad directory is never written through, and never fails apply"
mkdir "$tmp/elsewhere"
ln -s "$tmp/elsewhere" "$tmp/mlink"
RECS_FW_METRICS_DIR="$tmp/mlink" fw apply >"$tmp/out" 2>&1 && ok "apply exit 0 with a symlinked status dir" ||
	bad "apply failed with a symlinked status dir: $(cat "$tmp/out")"
[[ -z "$(ls -A "$tmp/elsewhere")" ]] && ok "nothing written through the symlink" || bad "wrote through the symlink: $(ls -A "$tmp/elsewhere")"
grep -q 'could not write' "$tmp/out" && ok "warned" || bad "no warning: $(cat "$tmp/out")"
printf 'x\n' >"$tmp/mfile"
RECS_FW_METRICS_DIR="$tmp/mfile" fw apply >"$tmp/out" 2>&1 && ok "apply exit 0 when the status dir is a file" ||
	bad "apply failed when the status dir is a file: $(cat "$tmp/out")"

echo "== default resolver files: Tailscale's backup is read (MagicDNS)"
# A copy of /etc bind-mounted over it, private to this mount namespace, so the script's own
# default file list is used: resolv.conf holds only MagicDNS, the backup the real resolver.
mkdir "$tmp/etc"
cp -a /etc/. "$tmp/etc/" 2>/dev/null || true
rm -f "$tmp/etc/resolv.conf" "$tmp/etc/resolv.pre-tailscale-backup.conf"
printf 'nameserver 100.100.100.100\n' >"$tmp/etc/resolv.conf"
printf 'nameserver 192.168.77.1\n' >"$tmp/etc/resolv.pre-tailscale-backup.conf"
mount --bind "$tmp/etc" /etc
out="$(env -u RECS_FW_RESOLV_CONF "$here/firewall.sh" print 2>&1)"
umount /etc
grep -Eq 'elements = \{ (100\.100\.100\.100,192\.168\.77\.1|192\.168\.77\.1,100\.100\.100\.100) \}' <<<"$out" &&
	ok "default files include the Tailscale backup" || bad "default resolvers: $(grep -A4 'set dns4' <<<"$out")"

echo
if ((fails > 0)); then
	echo "test_firewall: $fails failure(s)" >&2
	exit 1
fi
echo "test_firewall: all passed"
