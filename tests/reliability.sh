#!/bin/sh
# Run as root on Linux with an OpenWrt rootfs including dnsmasq, uhttpd and nft.
# OPENWRT_ROOTFS=/path/to/openwrt-root.tar.gz sh tests/reliability.sh
set -eu

: "${OPENWRT_ROOTFS:?Set OPENWRT_ROOTFS to the OpenWrt rootfs archive}"
if [ "${1:-}" != isolated ]; then
	exec unshare -n -m -p -f --kill-child sh "$0" isolated
fi

lab=$(mktemp -d)
root="$lab/root"
children=
trap 'if [ -n "$children" ]; then kill $children 2>/dev/null || true; fi; wait || true; umount "$root/proc" 2>/dev/null || true; rm -rf "$lab"' EXIT
mkdir "$root"
tar -xzf "$OPENWRT_ROOTFS" -C "$root"
mount -t proc proc "$root/proc"
cp -R package/root/. "$root/"
run="$root/tmp/run/xboxdownload_openwrt"
data="$root/usr/share/xboxdownload_openwrt"
rpc="$root/usr/libexec/rpcd/xboxdownload_openwrt"
mkdir -p "$run" "$root/tmp/lock" "$root/dev"
[ -c "$root/dev/null" ] || mknod "$root/dev/null" c 1 3
[ -c "$root/dev/urandom" ] || mknod "$root/dev/urandom" c 1 9
chmod +x "$data/supervise" "$data/http/cgi-bin/redirect" "$rpc"
# Shorten only the periodic interval in this isolated copy.
sed -i 's/sleep 30 /sleep 1 /' "$data/supervise"

python3 -I tests/passwall.py "$root"
ip link set lo up
ip addr add 192.0.2.1/24 dev lo
ip addr add 192.0.2.9/24 dev lo
chroot "$root" sh -ec '
	. /lib/functions.sh
	. /etc/init.d/xboxdownload_openwrt
	load_settings
	prepare_runtime_directory
	lan_ip=192.0.2.1
	lan_dev=lo
	client=192.0.2.2
	upstream=192.0.2.9
	ipv6_devices=
	printf "%s\n" "assets1.xboxlive.com 192.0.0.8 93.184.216.70" > "$HTTPS_ORIGINS"
	write_dns > "$RUNDIR/dnsmasq.conf"
	write_firewall > "$RUNDIR/rules.nft"
	write_firewall bypass > "$RUNDIR/bypass.nft"
'

wait_value() {
	for attempt in $(seq 1 100); do
		if [ "$(cat "$1" 2>/dev/null || true)" = "$2" ]; then return 0; fi
		sleep 0.2
	done
	printf 'Expected %s in %s\n' "$2" "$1" >&2
	if [ -r "$run/error" ]; then cat "$run/error" >&2; fi
	return 1
}

launch_dns() {
	local host_record="www.microsoft.com,$2"
	chroot "$root" /usr/sbin/dnsmasq -k -C /dev/null --no-resolv --bind-interfaces \
		--listen-address="$1" --local=/com/net/ --address="/ordinary.test/$2" \
		--host-record="$host_record" \
		--host-record=assets1.xboxlive.com,93.184.216.70 --host-record=dlassets.xboxlive.com,93.184.216.71 \
		--pid-file="/tmp/upstream-$1.pid" &
	dns=$!
	children="$children $dns"
	sleep 0.2
}

launch_supervisor() {
	printf '%s\n' "$1" > "$run/instance"
	chroot "$root" "$DATA_PATH/supervise" "$1" 192.0.2.1 redirect 192.0.2.9 '' "${2:-}" &
	supervisor=$!
	children="$children $supervisor"
}

assert_rules_removed() {
	[ ! -e "$run/ready" ]
	rules=$(chroot "$root" nft list tables)
	! printf '%s\n' "$rules" | grep -Fq 'xboxdownload_openwrt'
}

DATA_PATH=/usr/share/xboxdownload_openwrt
launch_dns 192.0.2.1 93.184.216.10
system_dns=$dns
chroot "$root" /usr/sbin/dnsmasq -k -C /dev/null --no-resolv --bind-interfaces \
	--listen-address=192.0.2.9 --local=/com/net/ --server=/ordinary.test/192.0.2.99 \
	--pid-file=/tmp/nxdomain-only.pid &
negative_dns=$!
children="$children $negative_dns"
sleep 0.2
launch_supervisor nxdomain-only
wait_value "$run/ready" nxdomain-only
wait_value "$run/upstream-state" fallback
query() { dig +short +tries=1 +time=2 @127.0.0.1 -p 25353 "$1"; }
[ "$(query fallback.ordinary.test)" = 93.184.216.10 ]
[ "$(query assets1.xboxlive.com)" = 192.0.0.8 ]
kill "$supervisor" "$negative_dns"
wait "$supervisor"
wait "$negative_dns"
echo 'PASS: local NXDOMAIN responses alone cannot keep DNS on the broken upstream'

chroot "$root" /usr/sbin/dnsmasq -k -C /dev/null --no-resolv --bind-interfaces \
	--listen-address=192.0.2.9 --local=/com/net/ \
	--host-record=probe.example.test,93.184.216.20 --address=/ordinary.test/93.184.216.20 \
	--pid-file=/tmp/custom-probe.pid &
custom_dns=$!
children="$children $custom_dns"
sleep 0.2
launch_supervisor custom-probe probe.example.test
wait_value "$run/ready" custom-probe
[ "$(query custom.ordinary.test)" = 93.184.216.20 ]
kill "$supervisor" "$custom_dns"
wait "$supervisor"
wait "$custom_dns"
echo 'PASS: a custom hostname works when the default DNS probe names are blocked'

launch_dns 192.0.2.9 93.184.216.20
preferred_dns=$dns
# A healthy UDP listener alone must not activate interception.
nft -f - <<'EOF'
table inet dns_start_fault {
	chain output {
		type filter hook output priority 0; policy accept;
		ip daddr 192.0.2.1 tcp dport 25353 drop
	}
}
EOF
launch_supervisor bad-tcp
if wait "$supervisor"; then exit 1; fi
wait_value "$run/error" 'Could not start or verify DNS on port 25353'
assert_rules_removed
nft delete table inet dns_start_fault
echo 'PASS: DNS startup rejects a TCP-only failure before activating interception'
cp "$data/domains" "$lab/domains"
sed -i 's/\(assets1.xboxlive.com \)assets1.xboxlive.cn/\1wrong.invalid/' "$data/domains"
launch_supervisor bad-redirect
if wait "$supervisor"; then echo 'Invalid redirect started successfully' >&2; exit 1; fi
wait_value "$run/error" 'Could not verify HTTP 302 redirects'
assert_rules_removed
cp "$lab/domains" "$data/domains"

launch_supervisor healthy-redirect
wait_value "$run/ready" healthy-redirect
wait_value "$run/upstream-state" normal
fallbacks_before=$(cat "$run/stat-dns-fallback" 2>/dev/null || printf 0)
resolver_pid=$(cat "$run/dnsmasq.pid")
[ "$(query first.ordinary.test)" = 93.184.216.20 ]
kill "$preferred_dns"
wait "$preferred_dns"
wait_value "$run/upstream-state" fallback
wait_value "$run/stat-dns-fallback" "$((fallbacks_before + 1))"
[ "$(query second.ordinary.test)" = 93.184.216.10 ]
launch_dns 192.0.2.9 93.184.216.20
preferred_dns=$dns
wait_value "$run/upstream-state" normal
[ "$(cat "$run/stat-dns-fallback")" = "$((fallbacks_before + 1))" ]
[ "$(query third.ordinary.test)" = 93.184.216.20 ]
[ "$(cat "$run/dnsmasq.pid")" = "$resolver_pid" ]
[ "$(query assets1.xboxlive.com)" = 192.0.0.8 ]
echo 'PASS: DNS fails over and switches back while system DNS remains healthy'

kill "$preferred_dns" "$system_dns"
wait "$preferred_dns"
wait "$system_dns"
wait_value "$run/upstream-state" unavailable
[ ! -e "$run/ready" ]
if chroot "$root" nft list chain ip xboxdownload_openwrt select_xbox >/dev/null 2>&1; then
	echo 'Interception remained active even though both upstreams were down' >&2
	exit 1
fi
chroot "$root" nft list chain ip xboxdownload_openwrt restrict_ports >/dev/null
[ "$(query assets1.xboxlive.com)" = 192.0.0.8 ]
[ "$(cat "$run/dnsmasq.pid")" = "$resolver_pid" ]
launch_dns 192.0.2.1 93.184.216.10
wait_value "$run/upstream-state" fallback
wait_value "$run/ready" healthy-redirect
chroot "$root" nft list chain ip xboxdownload_openwrt select_xbox >/dev/null
[ "$(query recovered.ordinary.test)" = 93.184.216.10 ]
[ "$(cat "$run/dnsmasq.pid")" = "$resolver_pid" ]
echo 'PASS: losing both upstreams pauses interception and system DNS recovery restores it'

kill -KILL "$supervisor"
wait "$supervisor" 2>/dev/null || [ "$?" -eq 137 ]
wait_value "$run/error" 'Supervisor exited unexpectedly; system DNS restored'
assert_rules_removed
launch_supervisor healthy-redirect
wait_value "$run/ready" healthy-redirect
wait_value "$run/upstream-state" fallback
[ "$(cat "$run/dnsmasq.pid")" != "$resolver_pid" ]
[ "$(query assets1.xboxlive.com)" = 192.0.0.8 ]
echo 'PASS: a killed supervisor releases interception and the next instance can bind the listeners'

# Keep uhttpd serving its static health file, but break the real redirect.
sed -i 's/"$target" "$REQUEST_URI"$/"$target" "${REQUEST_URI%%\\?*}"/' "$data/http/cgi-bin/redirect"
curl -fsS --noproxy '*' http://192.0.2.1:18080/health.txt | grep -Fxq xboxdownload-openwrt
wait_value "$run/error" 'Could not verify HTTP 302 redirects'
assert_rules_removed
wait "$supervisor" || true
echo 'PASS: incorrect startup redirect and runtime query loss both restore system DNS'

# An empty startup snapshot must still create rules that can accept recovered aliases.
sed -i 's/+ 120/+ 4/g' "$data/supervise"
cp package/root/usr/share/xboxdownload_openwrt/http/cgi-bin/redirect "$data/http/cgi-bin/redirect"
chroot "$root" sh -ec '
	. /lib/functions.sh
	. /etc/init.d/xboxdownload_openwrt
	load_settings
	mode=redirect
	lan_ip=192.0.2.1
	lan_dev=lo
	client=192.0.2.2
	upstream=192.0.2.9
	: > "$HTTPS_ORIGINS"
	write_dns > "$RUNDIR/dnsmasq.conf"
	write_firewall > "$RUNDIR/rules.nft"
	write_firewall bypass > "$RUNDIR/bypass.nft"
'
launch_supervisor empty-origins
wait_value "$run/ready" empty-origins
for attempt in $(seq 1 50); do
	answer=$(query assets1.xboxlive.com)
	[ "$answer" != 192.0.0.8 ] || break
	sleep 0.2
done
[ "$answer" = 192.0.0.8 ]
chroot "$root" nft list set ip xboxdownload_openwrt https_aliases | grep -Fq '192.0.0.8'
chroot "$root" nft list map ip xboxdownload_openwrt https_origins | grep -Fq '192.0.0.8 : 93.184.216.70'
kill "$supervisor"
wait "$supervisor"
echo 'PASS: DNS and both firewall collections recover from an empty startup snapshot'

chroot "$root" sh -ec '
	. /lib/functions.sh
	. /etc/init.d/xboxdownload_openwrt
	load_settings
	mode=dns
	lan_ip=192.0.2.1
	main_ip=93.184.216.80
	legacy_ip=93.184.216.81
	global_ip=
	write_dns > "$RUNDIR/dnsmasq.conf"
'
chroot "$root" /usr/sbin/dnsmasq -k -C /tmp/run/xboxdownload_openwrt/dnsmasq.conf &
dns_only=$!
children="$children $dns_only"
sleep 0.2
[ "$(query assets1.xboxlive.cn)" = 93.184.216.80 ]
[ "$(query dlassets.xboxlive.cn)" = 93.184.216.81 ]
[ "$(query assets1.xboxlive.com)" = 93.184.216.70 ]
[ "$(query dlassets.xboxlive.com)" = 93.184.216.71 ]
kill "$dns_only"
wait "$dns_only"
echo 'PASS: DNS-only mode applies CN nodes to CN hostnames and forwards COM hostnames'

mkdir -p "$root/tmp/run/ubus"
socket=/var/run/ubus/ubus.sock
chroot "$root" /sbin/ubusd -s "$socket" &
bus_pid=$!
children="$children $bus_pid"
for attempt in $(seq 1 25); do
	[ ! -S "$root/tmp/run/ubus/ubus.sock" ] || break
	sleep 0.2
done
ubus_rpc() {
	chroot "$root" ubus -s "$socket" -t 4 "$@"
}
chroot "$root" /sbin/logd -S 64 &
log_pid=$!
children="$children $log_pid"
for attempt in $(seq 1 25); do
	[ "$(ubus_rpc list log 2>/dev/null)" != log ] || break
	sleep 0.2
done
[ "$(ubus_rpc list log)" = log ]
chroot "$root" /sbin/procd -s "$socket" &
procd_pid=$!
children="$children $procd_pid"
for attempt in $(seq 1 25); do
	[ "$(ubus_rpc list service 2>/dev/null)" != service ] || break
	sleep 0.2
done
[ "$(ubus_rpc list service)" = service ]
cat >> "$root/lib/functions/network.sh" <<'EOF'
network_get_ipaddr() { export "$1=192.0.2.1"; }
network_get_device() { export "$1=lo"; }
network_get_subnets() { export "$1=192.0.2.1/24"; }
EOF
chroot "$root" uci batch <<'EOF'
set xboxdownload_openwrt.main.enabled=1
set xboxdownload_openwrt.main.mode=dns
set xboxdownload_openwrt.main.client=192.0.2.2
set xboxdownload_openwrt.main.main_ip=93.184.216.80
commit xboxdownload_openwrt
EOF
run_init() {
	chroot "$root" /etc/init.d/xboxdownload_openwrt "$1"
}
managed_pid() {
	ubus_rpc call service list '{"name":"xboxdownload_openwrt"}' |
		python3 -c 'import json, sys; print(json.load(sys.stdin)["xboxdownload_openwrt"]["instances"]["service"].get("pid", ""))'
}
chmod 0700 "$run"
printf '192.0.2.9\n' > "$run/lan-address"
run_init start
instance=$(cat "$run/instance")
wait_value "$run/ready" "$instance"
[ "$(stat -c %a "$run")" = 711 ]
for attempt in $(seq 1 25); do
	grep -Fq 'SRC-IP-CIDR,192.0.2.2/32' "$run/mihomo/selected.yaml" && break
	sleep 0.2
done
grep -Fq 'SRC-IP-CIDR,192.0.2.2/32),(NETWORK,TCP),(DST-PORT,80),(DOMAIN,assets1.xboxlive.cn)' "$run/mihomo/selected.yaml"
chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call mihomo_status | python3 -c '
import json, sys
status = json.load(sys.stdin)
assert status["count"] > 0 and isinstance(status["instances"], list), status
'
echo 'PASS: active OpenWrt client appears in the local Mihomo provider'
chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call status | python3 -c '
import json, sys
status = json.load(sys.stdin)
assert status["router"] == "192.0.2.1" and status["previous_router"] == "192.0.2.9", status
'
respawns_before=$(cat "$run/stat-respawn" 2>/dev/null || printf 0)
pid=$(managed_pid)
[ "$pid" -gt 1 ]
kill -KILL "$pid"
for attempt in $(seq 1 40); do
	new_pid=$(managed_pid)
	if [ -n "$new_pid" ] && [ "$new_pid" != "$pid" ] && [ -s "$run/ready" ]; then break; fi
	sleep 0.2
done
[ -n "$new_pid" ] && [ "$new_pid" != "$pid" ]
wait_value "$run/ready" "$instance"
[ "$(cat "$run/stat-respawn")" = "$((respawns_before + 1))" ]
[ "$(cat "$run/service-start")" -ge 0 ]
[ "$(query assets1.xboxlive.cn)" = 93.184.216.80 ]
run_init reload
previous=$instance
instance=$(cat "$run/instance")
[ "$instance" != "$previous" ]
wait_value "$run/ready" "$instance"
[ "$(cat "$run/stat-respawn")" = "$((respawns_before + 1))" ]
run_init stop
assert_rules_removed
echo 'PASS: real procd starts, respawns after SIGKILL, reloads, and stops the installed init service'

# Recreate the old layout left on disk by v1.3.3 and enable both custom upstreams.
mv "$run/upstreams" "$lab/previous-upstreams"
chmod 0711 "$run"
printf 'nameserver 192.0.2.99\n' > "$run/upstreams.conf"
chroot "$root" uci batch <<'EOF'
set xboxdownload_openwrt.main.upstream=192.0.2.1
set xboxdownload_openwrt.main.device_routes=192.0.2.2/0/192.0.2.1////////
commit xboxdownload_openwrt
EOF
run_init start
wait_value "$run/ready" "$(cat "$run/instance")"
device_port=$(awk '$2 == "192.0.2.2" { print $1 }' "$run/dns-profiles")
[ -n "$device_port" ]
[ "$(query ordinary.test)" = 93.184.216.10 ]
[ "$(dig +short +tries=1 +time=2 @127.0.0.1 -p "$device_port" ordinary.test)" = 93.184.216.10 ]
python3 - "$root" "$device_port" <<'PY'
import ctypes
import os
from pathlib import Path
import sys

libc = ctypes.CDLL(None, use_errno=True)
os.chroot(sys.argv[1])
os.chdir("/")
os.setgroups([])
os.setgid(65534)
os.setuid(65534)

# dnsmasq with inotify support watches the parent of each resolv-file after dropping privileges.
fd = libc.inotify_init1(0)
assert fd >= 0, os.strerror(ctypes.get_errno())
run = Path("/var/run/xboxdownload_openwrt")
for config in ("dnsmasq.conf", f"dnsmasq.{sys.argv[2]}.conf"):
    resolvers = [line.split("=", 1)[1] for line in (run / config).read_text().splitlines()
                 if line.startswith("resolv-file=")]
    assert len(resolvers) == 1, (config, resolvers)
    path = Path(resolvers[0])
    assert path.read_text() == "nameserver 192.0.2.1\n", path
    assert libc.inotify_add_watch(fd, os.fsencode(path.parent), 0x80) >= 0, (
        path, os.strerror(ctypes.get_errno())
    )
os.close(fd)
PY
run_init stop
assert_rules_removed
chroot "$root" uci batch <<'EOF'
delete xboxdownload_openwrt.main.upstream
delete xboxdownload_openwrt.main.device_routes
commit xboxdownload_openwrt
EOF
echo 'PASS: retained upstream settings produce readable and watchable default and device resolver files'

chroot "$root" nft -f - <<'EOF'
table inet test_dns_redirect {
	chain unrelated {
		type nat hook prerouting priority -150; policy accept;
		iifname "wan-test" udp dport 53 redirect to :53
		iifname != "lo" udp dport 53 redirect to :53
		tcp dport 80 redirect to :8080
	}
	chain dns_entry {
		type nat hook prerouting priority -130; policy accept;
		iifname "l*" jump dns_rules
	}
	chain dns_rules {
		meta l4proto { tcp, udp } th dport 53 redirect to :53
	}
}
EOF
run_init start
wait_value "$run/ready" "$(cat "$run/instance")"
chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call status | python3 -c '
import json, sys
status = json.load(sys.stdin)
assert status.get("dns_nat_conflict") == {"chain": "inet test_dns_redirect / dns_entry", "priority": -130, "plugin_priority": -110}, status
'
for logs in none forward service; do
	printf '{"logs":"%s","check_conflict":0}\n' "$logs" | chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call status | python3 -c '
import json, sys
status = json.load(sys.stdin)
assert status["running"] and "dns_nat_conflict" not in status, status
assert ("log" in status) == (sys.argv[1] == "forward"), status
assert ("service_log" in status) == (sys.argv[1] == "service"), status
' "$logs"
done
echo 'PASS: lightweight status omits conflict checks and reads only the requested log'
chroot "$root" uci set xboxdownload_openwrt.main.dns_nat_priority=-135
chroot "$root" uci commit xboxdownload_openwrt
run_init reload
wait_value "$run/ready" "$(cat "$run/instance")"
chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call status | python3 -c '
import json, sys
assert "dns_nat_conflict" not in json.load(sys.stdin)
'
chroot "$root" nft -y list chain ip xboxdownload_openwrt select_xbox | grep -Fq 'priority -135;'
run_init stop
chroot "$root" uci set xboxdownload_openwrt.main.dns_nat_priority=-10000
chroot "$root" uci commit xboxdownload_openwrt
run_init start || true
grep -Fxq 'Invalid settings: dns_nat_priority' "$run/error"
assert_rules_removed
chroot "$root" uci set xboxdownload_openwrt.main.dns_nat_priority=-110
chroot "$root" uci commit xboxdownload_openwrt
chroot "$root" nft delete table inet test_dns_redirect
echo 'PASS: routing notices use the live DNS NAT priority and the advanced option is validated'

chroot "$root" /usr/sbin/dnsmasq -k -C /dev/null --no-resolv --bind-interfaces \
	--listen-address=127.0.0.1 --port=25354 --host-record=occupied.test,192.0.2.9 &
occupied_dns=$!
children="$children $occupied_dns"
for attempt in $(seq 1 20); do
	if ss -H -ltn 'sport = :25354' | grep -q ':25354'; then break; fi
	sleep 0.2
done
ss -H -ltn 'sport = :25354' | grep -q ':25354'

diagnostic_export() {
	printf '{"scope":"%s"}\n' "$1" | chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call export_diagnostic_log
}

nft_path=$(chroot "$root" sh -c 'command -v nft')
mv "$root$nft_path" "$root$nft_path.real"
cat > "$root$nft_path" <<'EOF'
#!/bin/sh
if [ "$1" = -c ] && [ "${3##*/}" = "$(cat /tmp/rejected-nft-rules)" ]; then
	printf '%s\n' 'Error: nftables fixture rejected the rule' 'Kernel diagnostic: requested feature unavailable' >&2
	exit 1
fi
[ "$1" != -f ] || touch /tmp/nft-rules-applied
exec "$0.real" "$@"
EOF
chmod +x "$root$nft_path"
nft add table ip xbox_test_unrelated
nft add chain ip xbox_test_unrelated sentinel
for rules in rules.nft bypass.nft; do
	printf '%s\n' "$rules" > "$root/tmp/rejected-nft-rules"
	run_init start || true
	grep -Fxq "Invalid nftables rules ($rules)" "$run/error"
	grep -Fxq 'Error: nftables fixture rejected the rule' "$run/error"
	grep -Fxq 'Kernel diagnostic: requested feature unavailable' "$run/error"
	diagnostic_export failed | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["log"].count("Kernel diagnostic: requested feature unavailable") == 1, report'
	test ! -e "$root/tmp/nft-rules-applied"
	assert_rules_removed
	nft list chain ip xbox_test_unrelated sentinel >/dev/null
done
mv "$root$nft_path.real" "$root$nft_path"
nft delete table ip xbox_test_unrelated
echo 'PASS: both nftables prechecks keep kernel errors in startup diagnostics and leave other rules untouched'

chroot "$root" uci batch <<'EOF'
set xboxdownload_openwrt.main.dns_port=25354
commit xboxdownload_openwrt
EOF
run_init start || true
grep -qx 'DNS listener port 25354 is in use' "$run/error"
assert_rules_removed
failed_dns=$(cat "$run/diagnostic-failed")
[ "$failed_dns" = "$(cat "$run/diagnostic-current")" ]
diagnostic_export current | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["error"] == "" and not report["incomplete"], report
log = report["log"]
assert log.index("Starting Xbox download helper") < log.index("DNS listener port 25354 is in use"), log
assert "Service started" not in log, log'

chroot "$root" uci batch <<'EOF'
set xboxdownload_openwrt.main.mode=redirect
set xboxdownload_openwrt.main.dns_port=25353
set xboxdownload_openwrt.main.http_port=25354
set xboxdownload_openwrt.main.device_routes=192.0.2.2/0//93.184.216.82///////
commit xboxdownload_openwrt
EOF
run_init start || true
grep -qx 'HTTP listener port 25354 is in use' "$run/error"
assert_rules_removed
failed_http=$(cat "$run/diagnostic-failed")
[ "$failed_http" != "$failed_dns" ]

chroot "$root" uci batch <<'EOF'
set xboxdownload_openwrt.main.http_port=25355
commit xboxdownload_openwrt
EOF
run_init start
wait_value "$run/ready" "$(cat "$run/instance")"
grep -qx '25356 192.0.2.2 - system system' "$run/dns-profiles"
[ "$(dig +short +tries=1 +time=2 @127.0.0.1 -p 25353 assets1.xboxlive.cn)" = 93.184.216.80 ]
[ "$(dig +tcp +short +tries=1 +time=2 @127.0.0.1 -p 25356 assets1.xboxlive.cn)" = 93.184.216.82 ]
curl -fsS --noproxy '*' http://192.0.2.1:25355/health.txt | grep -Fxq xboxdownload-openwrt
current_run=$(cat "$run/diagnostic-current")
[ "$current_run" = "$(cat "$run/instance")" ]
[ "$failed_http" = "$(cat "$run/diagnostic-failed")" ]
chroot "$root" sh -c '
	index=1
	while [ "$index" -le 40 ]; do
		logger -t xboxdownload_openwrt "run=$1 event=event export sample $index"
		index=$((index + 1))
	done
	logger -t xboxdownload_openwrt "HTTP 302 sample forwarding event"
' sh "$current_run"
diagnostic_export current | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["error"] == "" and not report["incomplete"], report
log = report["log"]
assert len(log.splitlines()) > 40, log
assert log.index("Starting Xbox download helper") < log.index("Service started in redirect mode") < log.index("export sample 1"), log
assert "port 25354 is in use" not in log and "sample forwarding event" not in log, log'
diagnostic_export failed | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["error"] == "" and not report["incomplete"], report
log = report["log"]
assert "HTTP listener port 25354 is in use" in log, log
assert "DNS listener port 25354 is in use" not in log and "export sample" not in log, log'
chroot "$root" uci set xboxdownload_openwrt.main.dns_port=25400
chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call status | python3 -c '
import json, sys
status = json.load(sys.stdin)
assert status["dns_port"] == "25400"
assert status["http_backend"] == "auto" and status["http_backends"]["uhttpd"]
assert status["listeners"] == [
    {"kind": "dns", "port": 25353},
    {"kind": "http", "port": 25355, "backend": "uhttpd"},
    {"kind": "device", "port": 25356, "address": "192.0.2.2"},
]'
chroot "$root" uci revert xboxdownload_openwrt
run_init stop
assert_rules_removed
chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call status | python3 -c '
import json, sys
assert json.load(sys.stdin)["listeners"] == []'
diagnostic_export current | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert "Service stopped and interception removed" in report["log"], report'
partial_run=00000000-0000-4000-8000-000000000001
printf '%s\n' "$partial_run" > "$run/diagnostic-current"
chroot "$root" logger -t xboxdownload_openwrt "run=$partial_run event=event log after the missing startup marker"
diagnostic_export current | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["error"] == "" and report["incomplete"], report
assert "log after the missing startup marker" in report["log"], report'
printf '%s\n' "$current_run" > "$run/diagnostic-current"
echo 'PASS: diagnostic exports select one startup and report when the startup marker is missing'
kill "$occupied_dns"
wait "$occupied_dns"
chroot "$root" uci batch <<'EOF'
set xboxdownload_openwrt.main.mode=dns
delete xboxdownload_openwrt.main.dns_port
delete xboxdownload_openwrt.main.http_port
delete xboxdownload_openwrt.main.device_routes
commit xboxdownload_openwrt
EOF
# No web server is required in DNS-only mode.
mv "$root/usr/sbin/uhttpd" "$lab/uhttpd"
run_init start
wait_value "$run/ready" "$(cat "$run/instance")"
run_init stop
assert_rules_removed
chroot "$root" uci set xboxdownload_openwrt.main.mode=redirect
chroot "$root" uci commit xboxdownload_openwrt
run_init start || true
grep -Fxq 'Missing HTTP backend: auto' "$run/error"
assert_rules_removed

if [ -n "${NGINX_TEST_BINARY:-}" ]; then
	# Run the CI host's nginx in the OpenWrt namespace with its own libc.
	lib="$root/tmp/nginx-test"
	mkdir "$lib"
	cp "$NGINX_TEST_BINARY" "$root/usr/sbin/nginx"
	ldd "$NGINX_TEST_BINARY" | awk '$3 ~ /^\// { print $3 } $1 ~ /^\// { print $1 }' |
		while read -r path; do cp -L "$path" "$lib/"; done
	loader=$(patchelf --print-interpreter "$NGINX_TEST_BINARY")
	patchelf --set-interpreter "/tmp/nginx-test/${loader##*/}" --force-rpath --set-rpath /tmp/nginx-test "$root/usr/sbin/nginx"
	printf 'unrelated system configuration\n' > "$root/tmp/system-nginx.conf"
	mkdir -p "$root/etc/nginx"
	cp "$root/tmp/system-nginx.conf" "$root/etc/nginx/nginx.conf"
	sed '/^install_main$/d' install.sh > "$root/tmp/report-http.sh"
	printf '%s\n' report_http_backends >> "$root/tmp/report-http.sh"
	for backend in auto nginx; do
		if [ "$backend" = nginx ]; then
			cp "$lab/uhttpd" "$root/usr/sbin/uhttpd"
			mkdir -p "$root/opt/custom/sbin"
			mv "$root/usr/sbin/nginx" "$root/opt/custom/sbin/nginx"
			chroot "$root" uci set xboxdownload_openwrt.main.nginx_path=/opt/custom/sbin/nginx
		fi
		chroot "$root" uci set "xboxdownload_openwrt.main.http_backend=$backend"
		chroot "$root" uci commit xboxdownload_openwrt
		chroot "$root" sh /tmp/report-http.sh > "$lab/http-report"
		if [ "$backend" = nginx ]; then
			grep -Fq '当前已指定 nginx' "$lab/http-report"
			grep -Fq '/opt/custom/sbin/nginx' "$lab/http-report"
		else
			grep -Fq '自动模式将使用 nginx' "$lab/http-report"
		fi
		count=$(cat "$run/stat-http" 2>/dev/null || printf 0)
		run_init start
		wait_value "$run/ready" "$(cat "$run/instance")"
		chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call status | python3 -c '
import json, sys
status = json.load(sys.stdin)
assert status["http_backends"] == {"nginx": True, "uhttpd": status["http_backend"] == "nginx"}, status
assert status["nginx_binary"] == (status["nginx_path"] or "/usr/sbin/nginx"), status
assert {"kind": "http", "port": 18080, "backend": "nginx"} in status["listeners"], status'
		curl -fsS --noproxy '*' -H 'Host: assets2.xboxlive.com' -D - -o /dev/null 'http://192.0.2.1:18080/game?sig=%2F' |
			grep -Fiq 'Location: http://assets2.xboxlive.cn/game?sig=%2F'
		wait_value "$run/stat-http" "$((count + 1))"
		run_init stop
		assert_rules_removed
		wait_value "$run/nginx/nginx.pid" ''
		cmp "$root/tmp/system-nginx.conf" "$root/etc/nginx/nginx.conf"
	done
	chroot "$root" uci delete xboxdownload_openwrt.main.nginx_path
	echo 'PASS: nginx alone and explicitly selected with uhttpd use a private supervised instance'
else
	mv "$lab/uhttpd" "$root/usr/sbin/uhttpd"
fi
chroot "$root" uci set xboxdownload_openwrt.main.mode=dns
chroot "$root" uci set xboxdownload_openwrt.main.http_backend=auto
chroot "$root" uci commit xboxdownload_openwrt
kill -KILL "$procd_pid"
wait "$procd_pid" 2>/dev/null || true
echo 'PASS: custom listeners start, report conflicts, and skip reserved ports for device DNS'

# Run the real rpcd configuration logic and UCI, using an init fixture to emulate procd outcomes.
sed -i 's@^INIT=.*@INIT=/tmp/test-init@; s@^\. /lib/functions/network.sh$@. /tmp/test-network@' "$rpc"
cat > "$root/tmp/test-network" <<'EOF'
network_get_ipaddr() { lan_ip=192.0.2.1; }
network_get_device() { lan_dev=lo; }
network_get_subnets() { lan_subnets=192.0.2.1/24; }
EOF
cat > "$root/tmp/test-init" <<'EOF'
#!/bin/sh
set -eu
. /usr/share/xboxdownload_openwrt/common.sh
rm -f "$RUNDIR/ready" "$RUNDIR/error"
instance=$$
if [ "$1" = stop ]; then
	if [ -e /tmp/stop-fails ]; then exit 1; fi
	rm -f "$RUNDIR/instance"
	clear_rules
	exit
fi
case "$(uci -q get xboxdownload_openwrt.main.main_ip)" in
	93.184.216.31)
		printf 'bad-start-%s\n' "$instance" > "$RUNDIR/instance"
		printf 'stale-ready\n' > "$RUNDIR/ready"
		if [ -e /tmp/slow-configure ]; then
			(sleep 11; printf '%s\n' "$HTTP_HEALTH_ERROR" > "$RUNDIR/error") </dev/null >/dev/null 2>&1 &
		elif [ -s /tmp/nft-error ]; then
			cp /tmp/nft-error "$RUNDIR/error"
		else
			printf '%s\n' "$HTTP_HEALTH_ERROR" > "$RUNDIR/error"
		fi
		;;
	*)
		printf 'old-configuration-%s\n' "$instance" > "$RUNDIR/instance"
		if [ -e /tmp/rollback-fails ]; then
			printf 'DNS startup failed\n' > "$RUNDIR/error"
		else
			nft -f - <<'NFT'
destroy table ip xboxdownload_openwrt
table ip xboxdownload_openwrt {
	chain select_xbox { }
}
NFT
			printf 'old-configuration-%s\n' "$instance" > "$RUNDIR/ready"
		fi
		;;
esac
EOF
chmod +x "$root/tmp/test-init"
chroot "$root" uci set xboxdownload_openwrt.main.ipv6_devices=none
chroot "$root" uci set xboxdownload_openwrt.main.enabled=1
chroot "$root" uci set xboxdownload_openwrt.main.client=192.0.2.2
chroot "$root" uci set xboxdownload_openwrt.main.main_ip=93.184.216.30
chroot "$root" uci commit xboxdownload_openwrt

request_configure() {
	printf '{"enabled":%s,"client":"192.0.2.2","main_ip":"93.184.216.31","legacy_ip":"","background":%s}\n' "$1" "${2:-0}" |
		chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call configure
}

configure() {
	request_configure "$1" |
		python3 -c 'import json, sys; print(json.load(sys.stdin)["error"])'
}

assert_old_configuration_ready() {
	case "$(cat "$run/ready")" in old-configuration-*) ;; *) return 1 ;; esac
	cmp -s "$run/ready" "$run/instance"
}

[ "$(configure 1)" = http_redirect ]
assert_old_configuration_ready
cat > "$root/tmp/nft-error" <<'EOF'
Invalid nftables rules (rules.nft)
rules.nft:48:19-38: Error: Could not process rule: No such file or directory
meta nfproto ipv6 fib daddr . iif type local ct zone set 53953
                  ^^^^^^^^^^^^^^^^^^^^
EOF
request_configure 1 | python3 -c '
import json, sys
reply = json.load(sys.stdin)
assert reply["error"] == "nft_fib", reply
assert "No such file or directory" in reply["diagnostic"], reply
assert "                  ^^^^^^^^^^^^^^^^^^^^" in reply["diagnostic"], reply'
assert_old_configuration_ready
sed -i 's/^                  \^/                                            ^/' "$root/tmp/nft-error"
[ "$(configure 1)" = start ]
assert_old_configuration_ready
rm "$root/tmp/nft-error"
echo 'PASS: only errors pointing at the FIB expression trigger the IPv6 DNS hint after rollback'
[ "$(chroot "$root" uci get xboxdownload_openwrt.main.main_ip)" = 93.184.216.30 ]
touch "$root/tmp/stop-fails"
[ "$(configure 0)" = stop ]
assert_old_configuration_ready
rm "$root/tmp/stop-fails"
touch "$root/tmp/rollback-fails"
[ "$(configure 1)" = rollback ]
assert_rules_removed
wait_value "$run/error" 'Could not restore previous settings or service'
touch "$root/tmp/stop-fails"
[ "$(configure 1)" = rollback_rules ]
echo 'PASS: rollback checks readiness, handles stop failures and reports failed recovery'

rm "$root/tmp/stop-fails" "$root/tmp/rollback-fails"
touch "$root/tmp/slow-configure"
chroot "$root" /sbin/rpcd -s "$socket" -t 2 &
rpc_pid=$!
children="$children $rpc_pid"
for attempt in $(seq 1 25); do
	[ "$(ubus_rpc list xboxdownload_openwrt 2>/dev/null)" != xboxdownload_openwrt ] || break
	sleep 0.2
done
[ "$(ubus_rpc list xboxdownload_openwrt)" = xboxdownload_openwrt ]
job=$(ubus_rpc call xboxdownload_openwrt configure '{"enabled":1,"main_ip":"93.184.216.31","background":1}' |
	python3 -c 'import json, sys; print(json.load(sys.stdin)["job"])')
job_status() {
	ubus_rpc call xboxdownload_openwrt configure_status "$(printf '{"job":"%s"}' "$job")" |
		python3 -c 'import json, sys; status=json.load(sys.stdin); print("pending" if status.get("pending") else status["error"])'
}
[ "$(job_status)" = pending ]
[ "$(configure 1)" = busy ]
for attempt in $(seq 1 25); do
	outcome=$(job_status)
	[ "$outcome" = pending ] || break
	sleep 1
done
[ "$outcome" = http_redirect ]
assert_old_configuration_ready
[ "$(chroot "$root" uci -q get xboxdownload_openwrt.main.main_ip)" = 93.184.216.30 ]
rm "$root/tmp/slow-configure"
kill "$rpc_pid" "$bus_pid"
wait "$rpc_pid" || true
wait "$bus_pid" || true
echo 'PASS: a detached apply exceeds the real rpcd timeout, holds its lock and finishes rollback'

printf '%s\n' '{"main_ip":"93.184.216.55","enabled":0}' |
	chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call configure |
	python3 -c 'import json,sys; assert json.load(sys.stdin)["error"] == ""'
printf '%s\n' '{"extra":"{\"log_mode\":\"all\"}"}' |
	chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call configure |
	python3 -c 'import json,sys; assert json.load(sys.stdin)["error"] == ""'
[ "$(chroot "$root" uci -q get xboxdownload_openwrt.main.main_ip)" = 93.184.216.55 ]
[ "$(chroot "$root" uci -q get xboxdownload_openwrt.main.log_mode)" = all ]
[ "$(chroot "$root" uci -q get xboxdownload_openwrt.main.enabled)" = 0 ]
echo 'PASS: a log-only configuration update preserves the selected CDN and service state'
