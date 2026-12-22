#!/usr/bin/env bash
# Host firewall for the production host: keeps the containers, and the host itself, from opening
# connections into the network the host sits on (the home LAN), and into the tailnet.
#
#   sudo deploy/firewall.sh print    # show the ruleset it would apply (needs no root)
#   sudo deploy/firewall.sh apply    # check it with `nft -c`, then apply it atomically
#   sudo deploy/firewall.sh status   # the live table, with drop counters
#   sudo deploy/firewall.sh remove   # take the table away again
#
# Why: the host shares a network with machines it does not own and the owner does not
# administer, so the router cannot isolate it. These rules are the next best thing: a container
# that gets compromised cannot reach the LAN at all, and only a process that already has root on
# the host can lift them. Runbook: deploy/runbooks/firewall.md. Security audit item SA5-5.
#
# What the rules allow (everything else that matches is dropped, with a counter and a
# rate-limited kernel log line):
#   containers -> other containers on the same bridge      (Docker's own business, untouched)
#   containers -> the host's DNS resolvers, port 53        (Docker's embedded DNS forwards there)
#   containers -> public addresses, TCP 443                (recs-api's TMDB fetches)
#   containers -> the host itself                          replies only, no new connections
#   host -> LAN and tailnet                                DNS to its resolvers, DHCP, NTP, IPv6
#                                                          neighbour discovery, and Tailscale's
#                                                          direct WireGuard path (root, UDP port)
#   host -> containers, host -> internet, anything -> host (inbound: SSH, Funnel)   untouched
#
# "LAN" means: every private and link-local range (RFC 1918, 169.254/16, 100.64/10 which includes
# the tailnet, fc00::/7, fe80::/10), plus every subnet in the host's main routing table that is
# not Docker's or Tailscale's (this catches a LAN with public IPv6 addresses), plus anything in
# RECS_FW_EXTRA_BLOCK.
#
# The rules live in their own nftables table, never in Docker's chains, so Docker restarts do not
# remove them; a drop in any table wins, so Docker's accept rules cannot undo them. Each chain
# has policy accept: this table only ever adds drops. Docker may use iptables-nft or
# iptables-legacy; both run alongside it.
#
# Settings (environment; the systemd unit reads /etc/default/intermission-firewall):
#   RECS_FW_DNS              resolvers to allow, space-separated (default: read from
#                            RECS_FW_RESOLV_CONF; Docker's fallback 8.8.8.8 etc. when only
#                            loopback resolvers are listed)
#   RECS_FW_RESOLV_CONF      resolv.conf files to read (default: /etc/resolv.conf and
#                            systemd-resolved's /run/systemd/resolve/resolv.conf)
#   RECS_FW_EXTRA_BLOCK      extra addresses or CIDRs to treat as LAN, space-separated (for
#                            example the house's public IP, so a container cannot reach the
#                            router's admin page or another device's port forward by hairpin)
#   RECS_FW_TAILSCALE_PORT   tailscaled's UDP port (default 41641)
#   RECS_FW_STATE            where the last applied ruleset is kept (default
#                            /run/intermission-firewall.nft); `apply` skips an unchanged ruleset
set -Eeuo pipefail

TABLE=intermission_fw
STATE="${RECS_FW_STATE:-/run/intermission-firewall.nft}"
RESOLV_FILES="${RECS_FW_RESOLV_CONF:-/etc/resolv.conf /run/systemd/resolve/resolv.conf}"
TS_PORT="${RECS_FW_TAILSCALE_PORT:-41641}"

# Private, shared (CGNAT, the tailnet) and link-local ranges: never a container's business.
STATIC_LAN4=(10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10)
STATIC_LAN6=(fc00::/7 fe80::/10)
# What Docker's embedded DNS falls back to when the host lists only loopback resolvers.
DOCKER_FALLBACK_DNS=(8.8.8.8 8.8.4.4 2001:4860:4860::8888 2001:4860:4860::8844)
# Interfaces whose routes are not "the LAN": loopback, Docker bridges and veths, Tailscale.
SKIP_DEV_RE='^(lo|docker0|br-.*|veth.*|tailscale.*)$'

die() { echo "firewall: $*" >&2; exit 1; }

is_v4() { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; }
is_v6() { [[ $1 == *:* && $1 =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]]; }

# resolvers: one address per line, without loopback ones (those are answered on the host
# itself) and without an IPv6 zone suffix (fe80::1%eth0).
resolvers() {
	local addrs=() a f
	if [[ -n ${RECS_FW_DNS:-} ]]; then
		read -r -a addrs <<<"$RECS_FW_DNS"
	else
		for f in $RESOLV_FILES; do
			[[ -r $f ]] || continue
			while read -r a; do addrs+=("$a"); done < <(awk '$1 == "nameserver" { print $2 }' "$f")
		done
	fi
	local out=()
	for a in "${addrs[@]}"; do
		a="${a%%%*}"
		[[ $a == 127.* || $a == ::1 ]] && continue
		is_v4 "$a" || is_v6 "$a" || die "not an IP address in the resolver list: '$a'"
		out+=("$a")
	done
	if ((${#out[@]} == 0)); then
		[[ -n ${RECS_FW_DNS:-} ]] && die "RECS_FW_DNS lists no usable resolver"
		out=("${DOCKER_FALLBACK_DNS[@]}")
	fi
	printf '%s\n' "${out[@]}" | sort -u
}

# local_routes: the destinations of every non-default route in the main table that is not on a
# Docker or Tailscale interface, i.e. the networks the host is attached to (or routes to via a
# LAN gateway).
local_routes() {
	local fam line dst dev
	for fam in -4 -6; do
		while read -r line; do
			[[ -z $line ]] && continue
			read -r dst _ <<<"$line"
			[[ $dst == default ]] && continue
			is_v4 "$dst" || is_v6 "$dst" || continue # unreachable, blackhole, multicast, ...
			dev="$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<<"$line")"
			[[ $dev =~ $SKIP_DEV_RE ]] && continue
			echo "$dst"
		done < <(ip "$fam" route show table main)
	done | sort -u
}

# set_decl NAME TYPE ELEMENT...: an interval set; auto-merge folds overlaps such as a
# 192.168.1.0/24 LAN inside 192.168.0.0/16.
set_decl() {
	local name=$1 type=$2
	shift 2
	printf '\tset %s {\n\t\ttype %s\n\t\tflags interval\n\t\tauto-merge\n' "$name" "$type"
	if (($# > 0)); then
		local IFS=,
		printf '\t\telements = { %s }\n' "$*"
	fi
	printf '\t}\n'
}

# drop_chain NAME LOG_PREFIX: count, log (at most 6 lines a minute) and drop. Logged are the
# packet's addresses and ports only, never its payload.
drop_chain() {
	printf '\tchain %s {\n\t\tcounter\n\t\tlimit rate 6/minute burst 5 packets log prefix "%s " level warn\n\t\tdrop\n\t}\n' "$1" "$2"
}

render() {
	if ! [[ $TS_PORT =~ ^[0-9]+$ ]] || ((TS_PORT < 1 || TS_PORT > 65535)); then
		die "RECS_FW_TAILSCALE_PORT is not a port: '$TS_PORT'"
	fi

	local lan4=("${STATIC_LAN4[@]}") lan6=("${STATIC_LAN6[@]}") dns4=() dns6=() a extra=()
	while read -r a; do
		[[ -z $a ]] && continue
		if is_v6 "$a"; then lan6+=("$a"); else lan4+=("$a"); fi
	done < <(local_routes)
	read -r -a extra <<<"${RECS_FW_EXTRA_BLOCK:-}"
	for a in "${extra[@]}"; do
		if is_v4 "$a"; then lan4+=("$a")
		elif is_v6 "$a"; then lan6+=("$a")
		else die "not an address or CIDR in RECS_FW_EXTRA_BLOCK: '$a'"; fi
	done
	local dns
	dns="$(resolvers)" # its own step, so a bad resolver stops the script
	while read -r a; do
		if is_v6 "$a"; then dns6+=("$a"); else dns4+=("$a"); fi
	done <<<"$dns"

	# The first two lines make `delete table` valid when the table does not exist yet; nft
	# applies the whole file as one transaction, so there is never a moment without rules.
	cat <<EOF
# Generated by deploy/firewall.sh. Do not edit: re-run it.
table inet $TABLE
delete table inet $TABLE
table inet $TABLE {
$(set_decl lan4 ipv4_addr "${lan4[@]}")
$(set_decl lan6 ipv6_addr "${lan6[@]}")
$(set_decl dns4 ipv4_addr "${dns4[@]}")
$(set_decl dns6 ipv6_addr "${dns6[@]}")

	# Traffic routed out of a Docker bridge: a container talking to anything that is not on its
	# own bridge.
	chain forward {
		type filter hook forward priority filter - 10; policy accept;
		iifname "docker0" jump from_containers
		iifname "br-*" jump from_containers
	}

	chain from_containers {
		oifname "docker0" return
		oifname "br-*" return
		ct state established,related return
		meta l4proto { tcp, udp } th dport 53 ip daddr @dns4 return
		meta l4proto { tcp, udp } th dport 53 ip6 daddr @dns6 return
		ip daddr @lan4 jump container_to_lan
		ip6 daddr @lan6 jump container_to_lan
		tcp dport 443 return
		jump container_to_internet
	}

	# A container opening a connection to the host itself (sshd, tailscaled, anything listening
	# on the host's addresses). Nothing in the stack needs to.
	chain input {
		type filter hook input priority filter - 10; policy accept;
		iifname "docker0" jump from_containers_to_host
		iifname "br-*" jump from_containers_to_host
	}

	chain from_containers_to_host {
		ct state established,related return
		jump container_to_host
	}

	# The host's own new connections into the LAN and the tailnet.
	chain output {
		type filter hook output priority filter - 10; policy accept;
		oifname "lo" return
		ct state established,related return
		oifname "docker0" return
		oifname "br-*" return
		meta l4proto { tcp, udp } th dport 53 ip daddr @dns4 return
		meta l4proto { tcp, udp } th dport 53 ip6 daddr @dns6 return
		udp dport { 67, 547 } return
		udp dport 123 return
		icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert, mld2-listener-report } return
		meta skuid 0 udp sport $TS_PORT return
		ip daddr @lan4 jump host_to_lan
		ip6 daddr @lan6 jump host_to_lan
	}

$(drop_chain container_to_lan "intermission-fw: container to LAN")
$(drop_chain container_to_internet "intermission-fw: container non-443")
$(drop_chain container_to_host "intermission-fw: container to host")
$(drop_chain host_to_lan "intermission-fw: host to LAN")
}
EOF
}

need() { command -v "$1" >/dev/null || die "$1 not found (install: $2)"; }

cmd_apply() {
	[[ $EUID -eq 0 ]] || die "apply needs root"
	need nft nftables
	need ip iproute2
	local new tmp
	new="$(render)"
	tmp="$(mktemp)"
	# shellcheck disable=SC2064 # expand now: tmp is local
	trap "rm -f '$tmp'" EXIT
	printf '%s\n' "$new" >"$tmp"
	nft -c -f "$tmp" || die "nft rejected the ruleset; nothing was changed"
	if [[ -f $STATE ]] && cmp -s "$tmp" "$STATE" && nft list table inet "$TABLE" >/dev/null 2>&1; then
		echo "firewall: unchanged"
		return 0
	fi
	nft -f "$tmp"
	install -m 0600 "$tmp" "$STATE"
	echo "firewall: applied table inet $TABLE"
	nft list set inet "$TABLE" lan4 | sed -n 's/^\s*elements = /  LAN (IPv4): /p'
	nft list set inet "$TABLE" lan6 | sed -n 's/^\s*elements = /  LAN (IPv6): /p'
	echo "  resolvers: $(resolvers | paste -sd ' ')"
}

cmd_remove() {
	[[ $EUID -eq 0 ]] || die "remove needs root"
	need nft nftables
	if nft list table inet "$TABLE" >/dev/null 2>&1; then
		nft delete table inet "$TABLE"
		echo "firewall: removed table inet $TABLE"
	else
		echo "firewall: table inet $TABLE was not loaded"
	fi
	rm -f "$STATE"
}

cmd_status() {
	need nft nftables
	nft list table inet "$TABLE" || die "table inet $TABLE is not loaded"
}

case "${1:-}" in
print) need ip iproute2; render ;;
apply) cmd_apply ;;
status) cmd_status ;;
remove) cmd_remove ;;
*) die "usage: $0 print|apply|status|remove" ;;
esac
