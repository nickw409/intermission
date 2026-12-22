#!/usr/bin/env bash
# Tests for deploy/firewall.sh, against a fake host, container, LAN and internet built from
# network namespaces. Nothing touches the real machine's firewall or network: the whole test
# runs in a new network and mount namespace (as root in CI, in a user namespace elsewhere).
#
#   host  (this namespace)  the production host: runs deploy/firewall.sh
#     br-fwtest  172.30.0.1/24  fd30::1/64    a Docker-style bridge
#     up0        192.168.77.2/24  198.51.100.2/24  fd77::2/64  2001:db8:77::2/64   the "LAN" uplink
#   ctr   172.30.0.2  fd30::2                  a container on br-fwtest
#   lan   the router and the rest of the world, routed through up0:
#         192.168.77.1  fd77::1                router + DNS resolver
#         192.168.77.50                        another LAN device
#         198.51.100.1  2001:db8:77::1         LAN devices on public-looking prefixes (caught only
#                                              by the "routes of the host" detection)
#         100.101.102.103                      a tailnet peer
#         203.0.113.10  2001:db8:ff::10        "the internet" (TMDB)
#
# Every probe must succeed before the firewall is applied, so a "blocked" result afterwards is
# the firewall's doing and not a broken topology.
#
#   deploy/tests/test_firewall.sh          (needs nft, ip, python3)
# ok/bad always succeed, so `cond && ok || bad` is a safe if-then-else.
# shellcheck disable=SC2015
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -z ${FWTEST_IN_NS:-} ]]; then
	for c in nft ip python3 unshare; do
		command -v "$c" >/dev/null || { echo "test_firewall: $c not found" >&2; exit 1; }
	done
	userns=(--map-root-user)
	[[ $EUID -eq 0 ]] && userns=()
	exec env FWTEST_IN_NS=1 unshare "${userns[@]}" --net --mount --propagation private -- "$0" "$@"
fi

# ---- inside the namespaces from here on ----
mount -t tmpfs tmpfs /run # private to this mount namespace: room for `ip netns`
mkdir -p /run/netns
tmp="$(mktemp -d)"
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
ip netns add ctr
ip netns add lan
ip -n ctr link set lo up
ip -n lan link set lo up

ip link add br-fwtest type bridge
ip link set br-fwtest up
ip addr add 172.30.0.1/24 dev br-fwtest
ip addr add fd30::1/64 dev br-fwtest nodad
ip link add vc0 type veth peer name eth0 netns ctr
ip link set vc0 master br-fwtest up
ip -n ctr addr add 172.30.0.2/24 dev eth0
ip -n ctr addr add fd30::2/64 dev eth0 nodad
ip -n ctr link set eth0 up
ip -n ctr route add default via 172.30.0.1
ip -n ctr -6 route add default via fd30::1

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
ip -n lan route add 172.30.0.0/24 via 192.168.77.2
ip -n lan -6 route add fd30::/64 via fd77::2
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
# Prime the neighbour tables: the first IPv6 packet on a new path waits about a second for
# neighbour discovery, which a probe would otherwise read as a drop.
for a in 192.168.77.1 192.168.77.50 fd77::1 2001:db8:77::1; do ping -c1 -W2 "$a" >/dev/null || true; done
for a in 203.0.113.10 2001:db8:ff::10; do ip netns exec ctr ping -c1 -W2 "$a" >/dev/null || true; done

# --- listeners and the probe ---
cat >"$tmp/server.py" <<'PY'
# server.py READY_FILE TCP_PORTS UDP_PORTS: accept TCP and echo UDP on every address (dual stack).
import select, socket, sys
ready, tcp, udp = sys.argv[1], sys.argv[2].split(","), sys.argv[3].split(",")
socks = {}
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
# probe.py tcp|udp ADDR PORT [SOURCE_PORT]: exit 0 if it got through, 1 if blocked (timeout or
# refused locally by the firewall), 2 if the far end refused (a listener is missing: test bug).
import socket, sys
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
except OSError:
    sys.exit(1)
sys.exit(0)
PY

serve() { # serve NS TCP_PORTS UDP_PORTS
	local ns=$1 ready="$tmp/ready.$1"
	if [[ $ns == host ]]; then
		python3 -I "$tmp/server.py" "$ready" "$2" "$3" &
	else
		ip netns exec "$ns" python3 -I "$tmp/server.py" "$ready" "$2" "$3" &
	fi
	for _ in $(seq 50); do [[ -e $ready ]] && return 0; sleep 0.1; done
	echo "test_firewall: listener in $ns did not start" >&2
	exit 1
}
serve lan 22,53,80,443 53,123,41641
serve host 2222 ""
serve ctr 8080 ""

# run_probe FROM PROTO ADDR PORT [SPORT] -> the probe's exit code
run_probe() {
	local from=$1
	shift
	local rc=0
	if [[ $from == host ]]; then
		python3 -I "$tmp/probe.py" "$@" || rc=$?
	else
		ip netns exec "$from" python3 -I "$tmp/probe.py" "$@" || rc=$?
	fi
	return "$rc"
}

# The expectations once the firewall is on: FROM PROTO ADDR PORT SPORT(-) EXPECT  # why
CASES="$(cat <<'EOF'
ctr  tcp 203.0.113.10    443 - open     # the internet on 443 (TMDB)
ctr  tcp 2001:db8:ff::10 443 - open     # the internet on 443, IPv6
ctr  udp 192.168.77.1    53  - open     # DNS to the host's resolver
ctr  tcp 192.168.77.1    53  - open     # DNS over TCP to the host's resolver
ctr  tcp 203.0.113.10    80  - blocked  # the internet on anything but 443
ctr  tcp 192.168.77.1    80  - blocked  # the router's admin page
ctr  tcp 192.168.77.50   22  - blocked  # another LAN device
ctr  tcp 192.168.77.50   443 - blocked  # another LAN device, even on 443
ctr  tcp fd77::1         443 - blocked  # the router over IPv6 ULA, even on 443
ctr  udp 192.168.77.50   53  - blocked  # DNS to a LAN device that is not a resolver
ctr  udp 192.168.77.1    123 - blocked  # NTP on the LAN (allowed to the host only)
ctr  tcp 100.101.102.103 22  - blocked  # a tailnet peer
ctr  tcp 198.51.100.1    443 - blocked  # a LAN device on a public IPv4 subnet (route detection)
ctr  tcp 2001:db8:77::1  443 - blocked  # a LAN device on the LAN's public IPv6 prefix
ctr  tcp fd77::1         80  - blocked  # the router over IPv6 ULA
ctr  tcp 172.30.0.1      2222 - blocked # the host, on the bridge address
ctr  tcp 192.168.77.2    2222 - blocked # the host, on its LAN address
host tcp 203.0.113.10    80  - open     # the host may reach the internet freely
host tcp 2001:db8:ff::10 443 - open     # ... over IPv6 too
host tcp 172.30.0.2      8080 - open    # the host reaching a container (published port path)
host tcp 192.168.77.2    2222 - open    # the host reaching its own LAN address (loopback)
host udp 192.168.77.1    53  - open     # DNS to its resolver
host udp fd77::1         53  - open     # DNS to its IPv6 resolver
host udp 192.168.77.1    123 - open     # NTP from the router
host udp 192.168.77.50   41641 41641 open    # Tailscale's direct path to a LAN peer
host udp 192.168.77.50   41641 40000 blocked # ... but not from any other port
host tcp 192.168.77.1    80  - blocked  # the router's admin page
host tcp 192.168.77.50   22  - blocked  # another LAN device
host tcp 100.101.102.103 22  - blocked  # a tailnet peer
host tcp 198.51.100.1    443 - blocked  # a LAN device on a public IPv4 subnet
host tcp 2001:db8:77::1  80  - blocked  # a LAN device on the LAN's public IPv6 prefix
host tcp fd77::1         80  - blocked  # the router over IPv6 ULA
lan  tcp 192.168.77.2    2222 - open    # inbound from the LAN (SSH) is never touched
EOF
)"

# check_all MODE: MODE=baseline wants every case open; MODE=firewall wants each case's EXPECT.
check_all() {
	local from proto addr port sport want rc got label
	while read -r from proto addr port sport want _; do
		[[ -z $from ]] && continue
		[[ $1 == baseline ]] && want=open
		rc=0
		if [[ $sport == - ]]; then run_probe "$from" "$proto" "$addr" "$port" || rc=$?
		else run_probe "$from" "$proto" "$addr" "$port" "$sport" || rc=$?; fi
		case $rc in 0) got=open ;; 1) got=blocked ;; *) got="refused (no listener?)" ;; esac
		label="$from -> $proto $addr:$port"
		[[ $sport != - ]] && label="$label (from port $sport)"
		if [[ $got == "$want" ]]; then ok "$label $got"; else bad "$label: want $want, got $got"; fi
	done <<<"$CASES"
}

printf 'nameserver 127.0.0.53\nnameserver 192.168.77.1\nnameserver fd77::1%%up0\n' >"$tmp/resolv.conf"
export RECS_FW_RESOLV_CONF="$tmp/resolv.conf" RECS_FW_STATE="$tmp/state.nft"
fw() { "$here/firewall.sh" "$@"; }

echo "== baseline: every target is reachable without the firewall"
check_all baseline
if ((fails > 0)); then
	echo "test_firewall: the topology is broken; not testing the firewall" >&2
	exit 1
fi

echo "== apply"
fw apply >"$tmp/out" 2>&1 && ok "exit 0" || { bad "apply failed: $(cat "$tmp/out")"; exit 1; }
check_all firewall

echo "== drops are counted"
nft list chain inet intermission_fw container_to_lan | grep -Eq 'packets [1-9]' &&
	ok "container_to_lan counter > 0" || bad "container_to_lan counter is 0"
nft list chain inet intermission_fw host_to_lan | grep -Eq 'packets [1-9]' &&
	ok "host_to_lan counter > 0" || bad "host_to_lan counter is 0"

echo "== resolvers: loopback and zone suffix dropped; loopback-only falls back to Docker's"
grep -q '192.168.77.1' "$tmp/state.nft" && grep -Eq 'elements = \{ fd77::1 \}' "$tmp/state.nft" &&
	ok "192.168.77.1 and fd77::1 allowed" || bad "resolver sets: $(grep -A4 'set dns' "$tmp/state.nft")"
grep -q '127.0.0.53' "$tmp/state.nft" && bad "127.0.0.53 in the ruleset" || ok "127.0.0.53 left out"
printf 'nameserver 127.0.0.53\n' >"$tmp/resolv.loop"
RECS_FW_RESOLV_CONF="$tmp/resolv.loop" fw print | grep -q '8.8.8.8' &&
	ok "loopback-only -> 8.8.8.8" || bad "loopback-only resolv.conf: no fallback"

echo "== apply again: unchanged"
fw apply | grep -q unchanged && ok "second apply is a no-op" || bad "second apply re-applied"

echo "== bad settings are refused before anything changes"
before="$(nft list table inet intermission_fw)"
for bad_env in 'RECS_FW_DNS=1.2.3.4;drop' 'RECS_FW_EXTRA_BLOCK=10.0.0.0/8}' 'RECS_FW_TAILSCALE_PORT=99999'; do
	if env "$bad_env" "$here/firewall.sh" apply >"$tmp/out" 2>&1; then bad "$bad_env accepted"
	else ok "$bad_env refused"; fi
done
[[ "$(nft list table inet intermission_fw)" == "$before" ]] && ok "table unchanged" || bad "table changed"

echo "== RECS_FW_EXTRA_BLOCK (e.g. the house's public IP)"
RECS_FW_EXTRA_BLOCK="203.0.113.10/32" fw apply >/dev/null
rc=0; run_probe ctr tcp 203.0.113.10 443 || rc=$?
((rc == 1)) && ok "ctr -> 203.0.113.10:443 now blocked" || bad "ctr -> 203.0.113.10:443 rc=$rc"
fw apply >/dev/null

echo "== status and remove"
fw status | grep -q 'chain container_to_lan' && ok "status lists the table" || bad "status"
fw remove >/dev/null && ok "remove exit 0" || bad "remove failed"
nft list table inet intermission_fw >/dev/null 2>&1 && bad "table still loaded" || ok "table gone"
[[ ! -e $RECS_FW_STATE ]] && ok "state file gone" || bad "state file left"
rc=0; run_probe ctr tcp 192.168.77.1 80 || rc=$?
((rc == 0)) && ok "ctr -> router:80 open again" || bad "ctr -> router:80 rc=$rc after remove"
fw apply >/dev/null && ok "apply after remove" || bad "apply after remove failed"

echo
if ((fails > 0)); then
	echo "test_firewall: $fails failure(s)" >&2
	exit 1
fi
echo "test_firewall: all passed"
