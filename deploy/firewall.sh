#!/usr/bin/env bash
# Host firewall for the production host: keeps the containers, and the host itself, from opening
# connections into the network the host is plugged into (the home LAN) and into the tailnet.
#
#   deploy/firewall.sh print         # show the ruleset it would apply (no root needed)
#   sudo deploy/firewall.sh apply    # check it with `nft -c`, then apply it atomically
#   sudo deploy/firewall.sh check    # exit 0 only if the table is loaded (Docker's start gate)
#   sudo deploy/firewall.sh status   # the live table, with drop counters
#   sudo deploy/firewall.sh remove   # take the table away again
#
# apply and remove also leave a status file for Prometheus (served by the firewall-exporter
# container, a node-exporter that reads nothing else), in
# /run/intermission-firewall-metrics/intermission_firewall.prom:
#   intermission_firewall_loaded                      1 if the table is loaded after the run
#   intermission_firewall_last_apply_status           0 if the last apply succeeded, else 1
#   intermission_firewall_last_run_timestamp_seconds  when apply or remove last ran
#   intermission_firewall_last_repair_timestamp_seconds  when an apply last found the table
#                                                     changed or gone since this script loaded
#                                                     it, and loaded it again (0: never)
# Alerts (deploy/alerts/intermission.yml): FirewallNotLoaded, FirewallRepaired and
# FirewallStatusStale page (a stale file means the 15-minute timer is not running),
# FirewallApplyFailed warns. Only root can write the directory, and its own exporter serves it
# as its own scrape job, so a status file anywhere else cannot stand in for it. Writing it never
# fails the command. The table is only looked at when apply or remove runs: this catches a
# removed or edited table, and accidents (`systemctl restart nftables` flushes everything), not
# root putting the table back before the next run.
#
# apply and remove hold a lock ($STATE.lock), so a manual run and the timer's never overlap.
#
# Why: the host shares a network whose router the owner does not administer, so the router
# cannot isolate it. The host limits itself instead. A compromised container cannot reach the
# LAN; only root on the host (or anyone in the docker group, which is root-equivalent) can lift
# the rules. Runbook: deploy/runbooks/firewall.md. Security audit item SA5-5.
#
# What is allowed (everything else that matches is dropped, counted and, except multicast noise,
# logged at most 6 lines a minute per kind; addresses and ports only, never payloads):
#   container -> container on a Docker bridge   untouched (Docker's own rules)
#   recs-api's bridge (EGRESS_BRIDGE) -> internet   TCP 443 and DNS (port 53), public addresses only
#   Alertmanager's bridge (ALERT_BRIDGE) -> internet   the same (ntfy.sh, Healthchecks.io)
#   any other container -> anywhere outside Docker  nothing
#   container -> the host itself                 replies only
#   LAN / tailnet -> a container                 nothing (only 127.0.0.1-published ports exist)
#   host -> LAN, tailnet                         DNS to its resolvers; as root: DHCP (client ports),
#                                                NAT-PMP/PCP to the gateway, Tailscale's WireGuard
#                                                port; NTP as root or the time daemon; IGMP; IPv6
#                                                neighbour discovery and MLD
#   host -> internet, host -> containers, anything inbound (SSH, Funnel)   untouched
#
# "LAN" means: private, shared, link-local and other special-purpose ranges (including the
# tailnet's 100.64/10 and fd7a:115c:a1e0::/48, and NAT64/6to4/IPv4-mapped forms of private
# IPv4), every route in any routing table that is not a Docker interface's (this catches a LAN
# with public IPv6 addresses and Tailscale subnet routes), and RECS_FW_EXTRA_BLOCK.
#
# The rules live in their own nftables table, never in Docker's chains, so Docker restarts do not
# remove them; a drop in any table is final, so Docker's accept rules cannot undo them. Every
# base chain has policy accept: this table only ever adds drops.
#
# Settings (environment; the systemd unit reads /etc/default/intermission-firewall):
#   RECS_FW_EGRESS_BRIDGE    recs-api's egress bridge (default br-intm-egress; must match
#                            RECS_EGRESS_BRIDGE in deploy/.env)
#   RECS_FW_ALERT_BRIDGE     Alertmanager's bridge (default br-intm-alerts; must match
#                            RECS_ALERT_BRIDGE in deploy/.env)
#   (cosign's bridge, br-intm-verify, is fixed: deploy/fetch-images.sh creates its network)
#   RECS_FW_EXTRA_BLOCK      extra addresses or CIDRs to treat as LAN, space-separated: the
#                            house's public IPv4 (hairpin NAT to the router), a delegated IPv6
#                            prefix such as a /56
#   RECS_FW_DNS              the host's resolvers, space-separated (default: read from the
#                            RECS_FW_RESOLV_CONF files)
#   RECS_FW_RESOLV_CONF      resolv.conf files to read (default: see RESOLV_FILES below)
#   RECS_FW_TAILSCALE_PORT   tailscaled's UDP port (default 41641)
#   RECS_FW_STATE            where the last applied ruleset is kept (default
#                            /run/intermission-firewall.nft). For tests only: deploy/lib.sh
#                            looks at the default path to refuse local builds while this
#                            firewall is loaded, and does not read this file's settings.
#   RECS_FW_METRICS_DIR      where the status file goes (default
#                            /run/intermission-firewall-metrics). For tests only: compose.yaml
#                            mounts the default path into firewall-exporter.
#   RECS_FW_LOCK_WAIT        seconds to wait for another apply or remove (default 120)
set -Eeuo pipefail
# Without this, bash turns -e off inside $(...), and apply runs render as $(render): a failed
# step there would not stop it. (-e is still off inside a substitution tested with ||, so each
# step render captures also ends in an explicit `|| exit 1`.)
shopt -s inherit_errexit

TABLE=intermission_fw
STATE="${RECS_FW_STATE:-/run/intermission-firewall.nft}"
METRICS_DIR="${RECS_FW_METRICS_DIR:-/run/intermission-firewall-metrics}"
LOCK_WAIT="${RECS_FW_LOCK_WAIT:-120}"
EGRESS_BRIDGE="${RECS_FW_EGRESS_BRIDGE:-br-intm-egress}"
# Unset means the default; set but empty is refused (render), not read as "no alerts bridge".
ALERT_BRIDGE="${RECS_FW_ALERT_BRIDGE-br-intm-alerts}"
# cosign's bridge while deploy/fetch-images.sh verifies pulled images (same name there). Fixed:
# that script creates the network itself and reads no settings.
VERIFY_BRIDGE=br-intm-verify
TS_PORT="${RECS_FW_TAILSCALE_PORT:-41641}"
# Where the host's real resolvers can be listed. With Tailscale MagicDNS, /etc/resolv.conf holds
# only 100.100.100.100 and tailscaled forwards other names to the resolvers it saved in the
# backup file; systemd-resolved and NetworkManager keep theirs under /run.
RESOLV_FILES="${RECS_FW_RESOLV_CONF:-/etc/resolv.conf /etc/resolv.pre-tailscale-backup.conf \
/run/systemd/resolve/resolv.conf /run/NetworkManager/no-stub-resolv.conf}"
TAILSCALE_DNS_RE='^(100\.100\.100\.100|fd7a:115c:a1e0::53)$'

STATIC_LAN4=(
	10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 # RFC 1918
	100.64.0.0/10                           # shared address space: CGNAT, the tailnet
	169.254.0.0/16                          # link-local
	0.0.0.0/8 192.0.0.0/24 198.18.0.0/15    # "this network", IETF protocol (DS-Lite), benchmarking
	240.0.0.0/4                             # reserved, and 255.255.255.255
)
STATIC_LAN6=(
	fc00::/7 fe80::/10 # unique local (includes the tailnet's fd7a:115c:a1e0::/48), link-local
	::ffff:0:0/96      # IPv4-mapped
	2002::/16          # 6to4 (embeds an IPv4 address)
	64:ff9b:1::/48     # local-use NAT64
	64:ff9b::a00:0/104 64:ff9b::ac10:0/108 64:ff9b::c0a8:0/112 # NAT64 of RFC 1918
	64:ff9b::6440:0/106 64:ff9b::a9fe:0/112                    # NAT64 of 100.64/10, 169.254/16
)
# Multicast: the host must not use it to reach LAN devices (mDNS, SSDP, ...). Dropped quietly,
# because avahi and tailscaled's UPnP probe send it all the time. (Broadcast is in 240.0.0.0/4.)
STATIC_MCAST4=(224.0.0.0/4)
STATIC_MCAST6=(ff00::/8)
# Interfaces whose routes are not "the LAN": loopback and Docker's bridges and veths.
SKIP_DEV_RE='^(lo|docker0|br-.*|veth.*)$'
# Users that may send NTP to the LAN besides root (whichever exist on the host).
NTP_USERS=(systemd-timesync _chrony chrony ntpsec ntp)

die() { echo "firewall: $*" >&2; exit 1; }
warn() { echo "firewall: WARNING: $*" >&2; }

is_v4() { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; }
is_v6() { [[ $1 == *:* && $1 =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]]; }
is_multicast() { [[ $1 =~ ^(22[4-9]|23[0-9])\. || $1 =~ ^[fF][fF] ]]; }

# resolvers: the host's DNS servers, one per line: single addresses only (no CIDR), without
# loopback ones (answered on the host itself) and without an IPv6 zone (fe80::1%eth0).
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
	for a in "${addrs[@]}"; do
		a="${a%%%*}"
		[[ $a == 127.* || $a == ::1 ]] && continue
		[[ $a == */* ]] && die "a resolver must be one address, not a range: '$a'"
		is_v4 "$a" || is_v6 "$a" || die "not an IP address in the resolver list: '$a'"
		echo "$a"
	done | sort -u
}

# routes: every unicast route in every table as "DST DEV GATEWAY" (GATEWAY "-" when there is
# none). Other route types (local, broadcast, unreachable, ...) start with a keyword and are
# skipped; so is anything on a Docker interface.
routes() {
	local fam out line dst dev via
	for fam in -4 -6; do
		out="$(ip "$fam" route show table all)" || die "ip $fam route failed"
		while read -r line; do
			[[ -z $line ]] && continue
			read -r dst _ <<<"$line"
			dev="$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<<"$line")"
			via="$(sed -n 's/.* via \([^ ]*\).*/\1/p' <<<"$line")"
			[[ $dev =~ $SKIP_DEV_RE ]] && continue
			[[ $dst == default ]] || is_v4 "$dst" || is_v6 "$dst" || continue
			echo "$dst ${dev:--} ${via:--}"
		done <<<"$out"
	done
}

# lan_routes: destinations of the non-default, non-multicast routes: the networks the host is
# attached to, or reaches through a LAN or tailnet gateway.
lan_routes() {
	local d
	awk '$1 != "default" { print $1 }' | while read -r d; do
		is_multicast "$d" || echo "$d"
	done | sort -u
}
# gateways: the default routes' next hops.
gateways() { awk '$1 == "default" && $3 != "-" { print $3 }' | sort -u; }

# ntp_uids: root plus whichever time-daemon users exist, as numeric uids, comma-separated.
ntp_uids() {
	local u uid uids=(0)
	for u in "${NTP_USERS[@]}"; do
		uid="$(getent passwd "$u" | cut -d: -f3)" || true
		[[ -n $uid ]] && uids+=("$uid")
	done
	local IFS=,
	echo "${uids[*]}"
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

# drop_chain NAME [LOG_PREFIX]: count, log (only with a prefix; at most 6 lines a minute), drop.
drop_chain() {
	printf '\tchain %s {\n\t\tcounter\n' "$1"
	if [[ -n ${2:-} ]]; then
		printf '\t\tlimit rate 6/minute burst 5 packets log prefix "%s " level warn\n' "$2"
	fi
	printf '\t\tdrop\n\t}\n'
}

# chains NTP_UIDS: the hooks and the rules (the sets are declared by render).
chains() {
	cat <<EOF
	# Routed traffic that leaves a Docker bridge (a container talking to something outside
	# Docker) or enters one from outside (the LAN or tailnet reaching a container directly).
	chain forward {
		type filter hook forward priority filter - 10; policy accept;
		iifname "docker0" jump from_containers
		iifname "br-*" jump from_containers
		oifname "docker0" jump to_containers
		oifname "br-*" jump to_containers
	}

	chain from_containers {
		oifname "docker0" return
		oifname "br-*" return
		ct state established,related return
		ip daddr @lan4 jump container_to_lan
		ip6 daddr @lan6 jump container_to_lan
		iifname != { "$EGRESS_BRIDGE", "$ALERT_BRIDGE", "$VERIFY_BRIDGE" } jump container_egress
		tcp dport 443 return
		meta l4proto { tcp, udp } th dport 53 return
		jump container_egress
	}

	chain to_containers {
		iifname "docker0" return
		iifname "br-*" return
		ct state established,related return
		jump lan_to_container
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
		meta skuid 0 udp sport 68 udp dport 67 return
		meta skuid 0 udp sport 546 udp dport 547 return
		meta skuid { $1 } udp dport 123 return
		meta skuid 0 udp dport 5351 ip daddr @gw4 return
		meta skuid 0 udp dport 5351 ip6 daddr @gw6 return
		meta skuid 0 udp sport $TS_PORT return
		ip protocol igmp return
		icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert, mld-listener-report, mld2-listener-report } return
		ip daddr @mcast4 jump host_multicast
		ip6 daddr @mcast6 jump host_multicast
		udp sport 5353 jump host_multicast
		ip daddr @lan4 jump host_to_lan
		ip6 daddr @lan6 jump host_to_lan
	}

$(drop_chain container_to_lan "intermission-fw: container to LAN")
$(drop_chain container_egress "intermission-fw: container egress")
$(drop_chain container_to_host "intermission-fw: container to host")
$(drop_chain lan_to_container "intermission-fw: LAN to container")
$(drop_chain host_to_lan "intermission-fw: host to LAN")
$(drop_chain host_multicast)
EOF
}

render() {
	if ! [[ $TS_PORT =~ ^[0-9]+$ ]] || ((TS_PORT < 1 || TS_PORT > 65535)); then
		die "RECS_FW_TAILSCALE_PORT is not a port: '$TS_PORT'"
	fi
	if ! [[ $EGRESS_BRIDGE =~ ^[A-Za-z0-9_.-]{1,15}$ ]]; then
		die "RECS_FW_EGRESS_BRIDGE is not an interface name: '$EGRESS_BRIDGE'"
	fi
	if ! [[ $ALERT_BRIDGE =~ ^[A-Za-z0-9_.-]{1,15}$ ]]; then
		die "RECS_FW_ALERT_BRIDGE is not an interface name: '$ALERT_BRIDGE'"
	fi
	local b
	for b in EGRESS_BRIDGE ALERT_BRIDGE; do
		[[ ${!b} != "$VERIFY_BRIDGE" ]] || die "RECS_FW_$b is '$VERIFY_BRIDGE', cosign's bridge: give it its own"
	done
	if [[ $ALERT_BRIDGE == "$EGRESS_BRIDGE" ]]; then
		die "RECS_FW_ALERT_BRIDGE and RECS_FW_EGRESS_BRIDGE are both '$ALERT_BRIDGE': they must differ"
	fi

	local lan4=("${STATIC_LAN4[@]}") lan6=("${STATIC_LAN6[@]}") dns4=() dns6=() gw4=() gw6=()
	local a extra=() rt dns uids lr gws
	# Each its own step, so a failure stops render (|| exit: apply runs render in a subshell).
	# Captured first, never read from a process substitution, whose failure nothing would see.
	rt="$(routes)" || exit 1
	dns="$(resolvers)" || exit 1
	uids="$(ntp_uids)" || exit 1
	lr="$(lan_routes <<<"$rt")" || exit 1
	gws="$(gateways <<<"$rt")" || exit 1
	while read -r a; do
		[[ -z $a ]] && continue
		if is_v6 "$a"; then lan6+=("$a"); else lan4+=("$a"); fi
	done <<<"$lr"
	while read -r a; do
		[[ -z $a ]] && continue
		a="${a%%%*}"
		if is_v6 "$a"; then gw6+=("$a"); else gw4+=("$a"); fi
	done <<<"$gws"
	read -r -a extra <<<"${RECS_FW_EXTRA_BLOCK:-}"
	for a in "${extra[@]}"; do
		if is_v4 "$a"; then lan4+=("$a")
		elif is_v6 "$a"; then lan6+=("$a")
		else die "not an address or CIDR in RECS_FW_EXTRA_BLOCK: '$a'"; fi
	done
	while read -r a; do
		[[ -z $a ]] && continue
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
$(set_decl mcast4 ipv4_addr "${STATIC_MCAST4[@]}")
$(set_decl mcast6 ipv6_addr "${STATIC_MCAST6[@]}")
$(set_decl dns4 ipv4_addr "${dns4[@]}")
$(set_decl dns6 ipv6_addr "${dns6[@]}")
$(set_decl gw4 ipv4_addr "${gw4[@]}")
$(set_decl gw6 ipv6_addr "${gw6[@]}")

$(chains "$uids")
}
EOF
}

# warnings: settings that leave a gap or break something without being invalid.
warnings() {
	local dns
	dns="$(resolvers)"
	if [[ -n $dns ]] && ! grep -Evq "$TAILSCALE_DNS_RE" <<<"$dns"; then
		warn "the only resolvers found are Tailscale's ($(paste -sd' ' <<<"$dns")). tailscaled" \
			"forwards other names to resolvers that are not listed, and those are dropped: set RECS_FW_DNS"
	fi
	if [[ -z ${RECS_FW_EXTRA_BLOCK:-} ]]; then
		warn "RECS_FW_EXTRA_BLOCK is empty: recs-api can still reach the house's public IP (hairpin NAT)"
	fi
	if ! ip link show "$EGRESS_BRIDGE" >/dev/null 2>&1; then
		warn "no interface $EGRESS_BRIDGE: is RECS_EGRESS_BRIDGE=$EGRESS_BRIDGE in deploy/.env and" \
			"the stack up? Until then recs-api cannot reach TMDB"
	fi
	if ! ip link show "$ALERT_BRIDGE" >/dev/null 2>&1; then
		warn "no interface $ALERT_BRIDGE: is RECS_ALERT_BRIDGE=$ALERT_BRIDGE in deploy/.env and" \
			"the monitoring profile up? Until then Alertmanager cannot deliver alerts"
	fi
}

need() { command -v "$1" >/dev/null || die "$1 not found (install: $2)"; }

# live: the loaded table without counters, to tell whether anyone changed it since apply.
live() { nft -s list table inet "$TABLE" 2>/dev/null || true; }

# write_status APPLY_STATUS: write the status file (see the top of this file). APPLY_STATUS is
# 0 or 1, or "keep" for the value already there (remove is not an apply). Returns non-zero
# without writing anything if the directory is not a real, root-owned directory that only
# root can write: it is never followed through a symlink.
write_status() {
	local apply="$1" loaded=0 f="$METRICS_DIR/intermission_firewall.prom" t now repair
	if command -v nft >/dev/null && nft list table inet "$TABLE" >/dev/null 2>&1; then loaded=1; fi
	if [[ ! -e $METRICS_DIR && ! -L $METRICS_DIR ]]; then
		mkdir -m 0755 -- "$METRICS_DIR" || return 1
	fi
	[[ -d $METRICS_DIR && ! -L $METRICS_DIR ]] || return 1
	[[ "$(stat -c '%u %a' -- "$METRICS_DIR")" == "0 755" ]] || return 1
	if [[ $apply == keep ]]; then
		apply="$(sed -n 's/^intermission_firewall_last_apply_status \([01]\)$/\1/p' "$f" 2>/dev/null || true)"
		apply="${apply:-0}"
	fi
	now="$(date +%s)" || return 1
	repair="$(sed -n 's/^intermission_firewall_last_repair_timestamp_seconds \([0-9]*\)$/\1/p' "$f" 2>/dev/null || true)"
	if ((REPAIRED)); then repair="$now"; fi
	t="$(mktemp -- "$METRICS_DIR/.tmp.XXXXXX")" || return 1
	if ! printf '%s\n' \
		"# HELP intermission_firewall_loaded 1 if the host firewall's table was loaded after its last run." \
		"# TYPE intermission_firewall_loaded gauge" \
		"intermission_firewall_loaded $loaded" \
		"# HELP intermission_firewall_last_apply_status 0 if the last intermission-firewall apply succeeded, else 1." \
		"# TYPE intermission_firewall_last_apply_status gauge" \
		"intermission_firewall_last_apply_status $apply" \
		"# HELP intermission_firewall_last_run_timestamp_seconds Unix time of the last apply or remove." \
		"# TYPE intermission_firewall_last_run_timestamp_seconds gauge" \
		"intermission_firewall_last_run_timestamp_seconds $now" \
		"# HELP intermission_firewall_last_repair_timestamp_seconds Unix time an apply last restored a changed or missing table (0: never)." \
		"# TYPE intermission_firewall_last_repair_timestamp_seconds gauge" \
		"intermission_firewall_last_repair_timestamp_seconds ${repair:-0}" >"$t" ||
		! chmod 0644 -- "$t" || ! mv -fT -- "$t" "$f"; then
		rm -f -- "$t"
		return 1
	fi
}

# status_on_exit: apply's EXIT trap. Records the result whatever ended the run (a refused
# setting dies inside render's command substitution, so only the exit status tells), then
# exits with that status.
APPLY_TMP=""
REPAIRED=0
status_on_exit() {
	local rc=$?
	trap - EXIT
	[[ -z $APPLY_TMP ]] || rm -f -- "$APPLY_TMP"
	write_status "$((rc == 0 ? 0 : 1))" ||
		warn "could not write the status file in $METRICS_DIR (it must be a root-owned 0755 directory): the firewall alerts will report it as missing or stale"
	exit "$rc"
}

# take_lock: wait for any other apply or remove (the timer's, or one by hand) to finish.
take_lock() {
	need flock util-linux
	exec 9>>"$STATE.lock"
	flock -w "$LOCK_WAIT" 9 ||
		die "another intermission-firewall apply or remove is still running after ${LOCK_WAIT}s ($STATE.lock)"
}

cmd_apply() {
	[[ $EUID -eq 0 ]] || die "apply needs root"
	trap status_on_exit EXIT
	take_lock
	need nft nftables
	need ip iproute2
	# The live table is not what this script last loaded: something else deleted, flushed or
	# edited it since. Looked at first, so it is recorded (alert FirewallRepaired) whatever the
	# new ruleset is, and also when this apply is then refused.
	if [[ -f $STATE.live ]] && [[ "$(live)" != "$(cat "$STATE.live")" ]]; then
		REPAIRED=1
		warn "table inet $TABLE was changed or removed since it was applied: restoring it"
	fi
	local new tmp
	new="$(render)"
	tmp="$(mktemp)"
	APPLY_TMP="$tmp"
	printf '%s\n' "$new" >"$tmp"
	nft -c -f "$tmp" || die "nft rejected the ruleset; nothing was changed"
	warnings
	# Skip only if the ruleset is the same AND the live table is still exactly what was loaded,
	# so a flushed chain or a deleted rule gets repaired. Skipping keeps the drop counters.
	if ((!REPAIRED)) && [[ -f $STATE && -f $STATE.live ]] && cmp -s "$tmp" "$STATE"; then
		echo "firewall: unchanged"
		return 0
	fi
	nft -f "$tmp"
	# What was loaded, as nft lists it, first and atomically: a STATE.live that is missing,
	# empty or out of date would read as tampering on the next run.
	local lv
	lv="$(live)"
	[[ -n $lv ]] || die "table inet $TABLE does not list after loading it"
	printf '%s\n' "$lv" >"$STATE.live.new"
	chmod 0600 "$STATE.live.new"
	mv -fT "$STATE.live.new" "$STATE.live"
	install -m 0600 "$tmp" "$STATE"
	echo "firewall: applied table inet $TABLE (egress bridges $EGRESS_BRIDGE, $ALERT_BRIDGE, $VERIFY_BRIDGE)"
	echo "  resolvers: $(resolvers | paste -sd ' ')"
}

cmd_check() {
	need nft nftables
	nft list table inet "$TABLE" >/dev/null 2>&1 ||
		die "table inet $TABLE is not loaded: run 'intermission-firewall apply' (deploy/runbooks/firewall.md)"
}

cmd_remove() {
	[[ $EUID -eq 0 ]] || die "remove needs root"
	take_lock
	need nft nftables
	if nft list table inet "$TABLE" >/dev/null 2>&1; then
		nft delete table inet "$TABLE"
		echo "firewall: removed table inet $TABLE"
	else
		echo "firewall: table inet $TABLE was not loaded"
	fi
	rm -f "$STATE" "$STATE.live"
	write_status keep ||
		warn "could not write the status file in $METRICS_DIR (it must be a root-owned 0755 directory)"
}

cmd_status() {
	need nft nftables
	nft list table inet "$TABLE" || die "table inet $TABLE is not loaded"
}

case "${1:-}" in
print) need ip iproute2; render; warnings ;;
apply) cmd_apply ;;
check) cmd_check ;;
status) cmd_status ;;
remove) cmd_remove ;;
*) die "usage: $0 print|apply|check|status|remove" ;;
esac
