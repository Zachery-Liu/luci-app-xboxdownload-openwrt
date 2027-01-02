#!/bin/sh
# Run as root on Linux: OPENWRT_ROOTFS=/path/to/rootfs.tar.gz sh tests/dns-trace.sh
set -eu

: "${OPENWRT_ROOTFS:?Set OPENWRT_ROOTFS to the OpenWrt rootfs archive}"
if [ "${1:-}" != isolated ]; then
	exec unshare -n -m -p -f --mount-proc --kill-child sh "$0" isolated
fi

lab=$(mktemp -d)
root="$lab/root"
trap 'umount "$root/proc" 2>/dev/null || true; rm -rf "$lab"' EXIT
mkdir "$root"
tar -xzf "$OPENWRT_ROOTFS" -C "$root"
mount -t proc proc "$root/proc"
cp -R package/root/. "$root/"
data="$root/usr/share/xboxdownload_openwrt"
rpc=/usr/libexec/rpcd/xboxdownload_openwrt
chmod +x "$root$rpc"
mkdir -p "$root/dev" "$root/tmp/run/xboxdownload_openwrt"
[ -c "$root/dev/null" ] || mknod "$root/dev/null" c 1 3
[ -c "$root/dev/urandom" ] || mknod "$root/dev/urandom" c 1 9
printf '%s\n' test-instance > "$root/tmp/run/xboxdownload_openwrt/instance"
cp "$root/tmp/run/xboxdownload_openwrt/instance" "$root/tmp/run/xboxdownload_openwrt/ready"
# Run the actual diagnostic with a shorter capture window in the isolated copy.
sed -i 's/"$seconds" -lt 40/"$seconds" -lt 3/; s/"$seconds" = 40/"$seconds" = 3/' "$data/dns-trace.sh"

unshare -n sleep 120 &
peer=$!
while [ "$(readlink "/proc/$peer/ns/net")" = "$(readlink /proc/self/ns/net)" ]; do sleep 0.1; done
ip link add xb-router type veth peer name xb-client netns "$peer"
ip link set lo up
ip link set xb-router up
ip addr add 192.0.2.1/24 dev xb-router
ip -6 addr add fd00:1::1/64 dev xb-router nodad
nsenter -t "$peer" -n ip link set xb-client address 02:00:00:00:00:02 up
nsenter -t "$peer" -n ip addr add 192.0.2.2/24 dev xb-client
nsenter -t "$peer" -n ip addr add 192.0.2.3/24 dev xb-client
nsenter -t "$peer" -n ip -6 addr add fd00:1::2/64 dev xb-client nodad

cat >> "$root/lib/functions/network.sh" <<'EOF'
network_get_ipaddr() { export "$1=192.0.2.1"; }
network_get_device() { export "$1=xb-router"; }
network_get_subnets() { export "$1=192.0.2.1/24"; }
EOF
chroot "$root" uci batch <<'EOF'
set xboxdownload_openwrt.main.enabled=1
set xboxdownload_openwrt.main.mode=dns
set xboxdownload_openwrt.main.client=192.0.2.2
set xboxdownload_openwrt.main.dns_port=25353
set xboxdownload_openwrt.main.ipv6_devices=192.0.2.2/02:00:00:00:00:02/dns
commit xboxdownload_openwrt
EOF
chroot "$root" sh -ec '
	. /lib/functions.sh
	. /etc/init.d/xboxdownload_openwrt
	load_settings
	lan_network
	DNS_PORT=$dns_port
	printf "25355 192.0.2.2 02:00:00:00:00:02 dns inherit\n" > "$DNS_PROFILES"
	write_firewall | nft -f -
'

call() { printf '%s\n' "$2" | chroot "$root" "$rpc" call "$1"; }
start() { call dns_trace_start "{\"address\":\"$1\"}"; }
status() { call dns_trace_status "{\"job\":\"$job\"}"; }
wait_phase() {
	local attempt=0
	# Allow for the 3s capture and up to five serial 1s DNS timeouts on busy runners.
	until report=$(status) && printf '%s\n' "$report" | grep -Eq "\"phase\"[[:space:]]*:[[:space:]]*\"($1)\""; do
		attempt=$((attempt + 1))
		[ "$attempt" -lt 150 ] || { printf 'Expected %s, got %s\n' "$1" "$report" >&2; return 1; }
		sleep 0.1
	done
}
start_trace() {
	job=$(start 192.0.2.2 | python3 -c 'import json, sys; print(json.load(sys.stdin)["job"])')
	wait_phase running
}
query() { nsenter -t "$peer" -n dig +short +tries=1 +time=1 "$@" test.invalid >/dev/null || :; }
firewall() { chroot "$root" nft "$@"; }
assert_clean() {
	local attempt=0
	until chroot "$root" flock -xn /var/run/xboxdownload_openwrt/dns-trace/lock true; do
		attempt=$((attempt + 1))
		[ "$attempt" -lt 30 ] || return 1
		sleep 0.1
	done
	! firewall list tables | grep -q 'table inet xboxdownload_dns_trace$'
}

start 192.0.2.3 | grep -q inactive
firewall -f - <<'EOF'
table inet xbox_other_trace {
	chain prerouting {
		type filter hook prerouting priority -309; policy accept;
		ip saddr 192.0.2.3 udp dport 53 meta nftrace set 1 drop
	}
}
EOF
start_trace
start 192.0.2.2 | grep -q busy
query -b 192.0.2.3 @192.0.2.1
wait_phase no_queries
assert_clean
firewall delete table inet xbox_other_trace

start_trace
query -b 192.0.2.2 @192.0.2.1
wait_phase reached
assert_clean

# Independent resolver instances make the comparison deterministic without internet access.
chroot "$root" /usr/sbin/dnsmasq --user=root --no-resolv --no-hosts --bind-interfaces \
	--listen-address=192.0.2.1 --port=53 --host-record=www.microsoft.com,8.8.4.4 --pid-file=/tmp/system-dns.pid
chroot "$root" /usr/sbin/dnsmasq --user=root --no-resolv --no-hosts --bind-interfaces \
	--listen-address=192.0.2.1 --port=25355 --host-record=xboxdownload-openwrt.invalid,192.0.2.1 --pid-file=/tmp/plugin-dns.pid
firewall list table ip xboxdownload_openwrt > "$lab/takeover.nft"
firewall flush chain ip xboxdownload_openwrt select_xbox
start_trace
query -b 192.0.2.2 @192.0.2.1
wait_phase system
printf '%s\n' "$report" | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["port"] == 25355 and report["listener"] == "ok", report
assert report["plugin_host"] == "" and report["system_host"] == "www.microsoft.com", report'
assert_clean
firewall delete table ip xboxdownload_openwrt
firewall -f - < "$lab/takeover.nft"
kill "$(cat "$root/tmp/plugin-dns.pid")" "$(cat "$root/tmp/system-dns.pid")"
echo 'PASS: DNS tracing identifies the system DNS port and compares actual local resolver responses'

firewall -f - <<'EOF'
table inet xbox_test_firewall {
	chain input {
		type filter hook input priority filter; policy accept;
		ip saddr 192.0.2.2 udp dport 25355 drop comment "Xbox DNS test drop"
		ip6 saddr fd00:1::2 tcp dport 25355 reject with tcp reset comment "Xbox DNS test reject"
	}
}
EOF
start_trace
query -b 192.0.2.2 @192.0.2.1
wait_phase blocked
printf '%s\n' "$report" | grep -q 'xbox_test_firewall input rule.*Xbox DNS test drop.*handle'
assert_clean

start_trace
query +tcp @fd00:1::1
wait_phase blocked
printf '%s\n' "$report" | grep -q 'xbox_test_firewall input rule.*Xbox DNS test reject.*handle'
assert_clean

firewall -f - <<'EOF'
table inet xbox_test_policy {
	chain input {
		type filter hook input priority 1; policy drop;
		ip saddr != 192.0.2.2 accept
	}
}
EOF
firewall delete table inet xbox_test_firewall
start_trace
query -b 192.0.2.2 @192.0.2.1
wait_phase blocked
printf '%s\n' "$report" | grep -q 'xbox_test_policy input policy drop'
assert_clean

start_trace
rm "$root/tmp/run/xboxdownload_openwrt/ready"
wait_phase interrupted
assert_clean
echo 'PASS: DNS tracing isolates the selected device, identifies IPv4/IPv6 firewall rules and policies, and cleans up'

call nat_diagnostics '{"address":"192.0.2.3"}' | grep -q inactive
call nat_diagnostics '{"address":"192.0.2.2"}' | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["route"]["kind"] == "unavailable" and not report["mappings_available"], report'

ip addr add 100.72.18.24/32 dev xb-router
ip route add default via 192.0.2.2 dev xb-router src 100.72.18.24
firewall -f - <<'EOF'
table inet fw4 {
	chain dstnat {
		type nat hook prerouting priority dstnat; policy accept;
		jump upnp_prerouting
	}
	chain upnp_prerouting {
		iifname "xb-router" udp dport 3074 dnat ip to 192.0.2.2:3074
		iifname "xb-router" tcp dport 41000 dnat ip to 192.0.2.2:41001
		iifname "xb-router" tcp dport 50000 dnat ip to 192.0.2.3:50000
		counter comment "udp dport 40000 dnat ip to 192.0.2.2:40000"
	}
}
EOF
call nat_diagnostics '{"address":"192.0.2.2"}' | python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["route"] == {"kind": "shared", "device": "xb-router", "address": "100.72.18.24",
                            "gateway": "192.0.2.2", "via_lan": True}, report
assert report["mappings_available"] and not report["mappings_truncated"], report
assert report["mappings"] == [{"protocol": "UDP", "external": 3074, "internal": 3074},
                              {"protocol": "TCP", "external": 41000, "internal": 41001}], report'

while read -r address kind; do
	[ "$address" = 192.0.2.1 ] || ip addr add "$address/32" dev xb-router
	ip route replace default via 192.0.2.2 dev xb-router src "$address"
	call nat_diagnostics '{"address":"192.0.2.2"}' | python3 -c '
import json, sys
route = json.load(sys.stdin)["route"]
assert (route["address"], route["kind"]) == tuple(sys.argv[1:]), route' "$address" "$kind"
done <<'EOF'
100.64.0.0 shared
100.127.255.254 shared
100.128.0.1 public
172.31.0.1 private
172.32.0.1 public
192.0.2.1 special
EOF
echo 'PASS: NAT diagnostics classify IPv4 routes and isolate mappings to the requested device'

# Exercise the installed RPC and real BusyBox DNS replies without internet access.
# Substitute only curl, checking both the requested sample and the pinned IP.
run="$root/tmp/run/xboxdownload_openwrt"
cp "$run/instance" "$run/ready"
printf '192.0.0.8 assets1.xboxlive.com\n' > "$run/redirect-hosts.25355"
chroot "$root" uci set xboxdownload_openwrt.main.mode=redirect
chroot "$root" uci commit xboxdownload_openwrt
rules="$root/etc/xboxdownload_openwrt/rules"
mkdir -p "$rules/v100"
echo '100 0 100' > "$rules/selection"
echo 'xbox-rules-v3 100' > "$rules/v100/rules.txt"
cp "$data/domains" "$data/cdn-hosts" "$rules/v100/"
: > "$rules/v100/blocked"
echo 'main-default assets1.xboxlive.cn/remote.bin' > "$rules/v100/samples"
echo 'uu uuplugin CUSTOM_ _nat' > "$rules/v100/accelerators"
sed 's/assets1.xboxlive.cn 80/assets2.xboxlive.cn 81/' "$data/srv" > "$rules/v100/srv"
awk '{print "srv-host=" $1 "," $2 "," $3 ",0,0"}' "$rules/v100/srv" > "$root/tmp/srv.conf"
chroot "$root" /usr/sbin/dnsmasq --conf-file=/tmp/srv.conf --user=root --no-resolv --no-hosts --bind-interfaces \
	--listen-address=192.0.2.1 --port=25355 --host-record=assets1.xboxlive.com,192.0.0.8 \
	--host-record=assets1.xboxlive.cn,8.8.4.4 --pid-file=/tmp/download-dns.pid
cat > "$root/usr/bin/curl" <<'EOF_CURL'
#!/bin/sh
echo "$*" >> /tmp/probes
case "$*" in
	*"--head --connect-to assets1.xboxlive.com:80:192.0.2.1:18080 "*"http://assets1.xboxlive.com/remote.bin")
		echo "302|http://assets1.xboxlive.cn/$(cat /tmp/location)" ;;
	*"--range 0-1023 --max-filesize 1024 --resolve assets1.xboxlive.cn:80:8.8.4.4 "*"http://assets1.xboxlive.cn/remote.bin")
		echo '206|1024|bytes 0-1023/4096' ;;
	*"--resolve assets1.xboxlive.com:80:8.8.4.4 "*"http://assets1.xboxlive.com/legacy.bin")
		echo '206|1024|bytes 1-1024/4096' ;;
	*) exit 1 ;;
esac
EOF_CURL
chmod +x "$root/usr/bin/curl"
download() { call download_diagnostics '{"address":"192.0.2.2"}'; }
call download_diagnostics '{"address":"192.0.2.3"}' | grep -q inactive
echo '192.0.2.2' > "$run/uu-avoided"
download | grep -q avoided
echo '192.0.2.3' > "$run/uu-avoided"
firewall -f - <<'EOF_NFT'
add table ip CUSTOM_192.0.2.2_nat
EOF_NFT
download | grep -q avoided
[ ! -e "$root/tmp/probes" ]
chroot "$root" uci set xboxdownload_openwrt.main.avoid_uu=0
chroot "$root" uci commit xboxdownload_openwrt
echo remote.bin > "$root/tmp/location"
download | python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r.get("version_label") == "v1970.01.01-080140", r
assert r["dns"]["port"] == 25355 and r["dns"]["matched"] == r["dns"]["checked"] == 4, r
assert r["redirect"]["state"] == r["cdn"]["state"] == "ok", r'
# A new UU table for a different client must not affect this device.
firewall delete table ip CUSTOM_192.0.2.2_nat
firewall add table ip CUSTOM_192.0.2.3_nat
chroot "$root" uci set xboxdownload_openwrt.main.avoid_uu=1
chroot "$root" uci commit xboxdownload_openwrt
echo wrong.bin > "$root/tmp/location"
download | python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["redirect"]["state"] == "location" and r["cdn"]["state"] == "skipped", r'
chroot "$root" uci set xboxdownload_openwrt.main.mode=dns
chroot "$root" uci commit xboxdownload_openwrt
download | python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["dns"]["checked"] == 0 and r["dns"]["state"] == "public_ip", r
assert r["redirect"]["state"] == r["cdn"]["state"] == "skipped", r'
chroot "$root" uci set xboxdownload_openwrt.main.paused_devices=192.0.2.2
chroot "$root" uci commit xboxdownload_openwrt
download | grep -q paused
[ "$(wc -l < "$root/tmp/probes")" -eq 3 ]
# Give the custom route a separate resolver to avoid reusing the old DNS answer.
printf '25356 192.0.2.2 02:00:00:00:00:02 dns custom\n' > "$run/dns-profiles"
chroot "$root" uci delete xboxdownload_openwrt.main.paused_devices
chroot "$root" uci set xboxdownload_openwrt.main.device_routes=192.0.2.2/0////8.8.4.4///////
chroot "$root" uci commit xboxdownload_openwrt
echo 'xbox-rules-v1 100' > "$rules/v100/rules.txt"
echo 'main-default /legacy.bin' > "$rules/v100/samples"
mv "$rules/v100/srv" "$rules/v100/unused"
awk '{print "srv-host=" $1 "," $2 "," $3 ",0,0"}' "$data/srv" > "$root/tmp/srv.conf"
chroot "$root" /usr/sbin/dnsmasq --conf-file=/tmp/srv.conf --user=root --no-resolv --no-hosts --bind-interfaces \
	--listen-address=192.0.2.1 --port=25356 --host-record=assets1.xboxlive.com,8.8.4.4 --pid-file=/tmp/download-direct.pid
download | python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["dns"]["port"] == 25356 and r["dns"]["matched"] == 4 and r["redirect"]["state"] == "skipped", r
assert r["cdn"]["state"] == "range", r'
echo 'PASS: download diagnostics use active samples, device DNS, SRV targets and UU exclusions'
