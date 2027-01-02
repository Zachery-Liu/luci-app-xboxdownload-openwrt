#!/bin/sh
# Isolated LAN. The console, a second client and the simulated upstream share
# one namespace. The default gateway is deliberately not the OpenWrt IP.
set -eu
: "${OPENWRT_ROOTFS:?Set OPENWRT_ROOTFS}"
if [ "${1:-}" != isolated ]; then
	exec unshare -n -m -p -f --mount-proc --kill-child sh "$0" isolated
fi
lab=$(mktemp -d)
root="$lab/root"
run="$root/tmp/run/xboxdownload_openwrt"
mkdir "$root"
trap 'if [ -s "$run/error" ]; then cat "$run/error"; fi; umount "$root/proc" || true; rm -rf "$lab"' EXIT
tar -xzf "$OPENWRT_ROOTFS" -C "$root"
sh package/stage.sh "$lab/plugin" apk
cp -R "$lab/plugin/." "$root/"
mount -t proc proc "$root/proc"
mkdir -p "$root/tmp/lock" "$root/tmp/ui" "$root/dev"
[ -c "$root/dev/null" ] || mknod "$root/dev/null" c 1 3
[ -c "$root/dev/urandom" ] || mknod "$root/dev/urandom" c 1 9
ip link set lo up
unshare -n sh -c 'touch "$1"; exec sleep 120' sh "$lab/peer" &
peer=$!
while [ ! -e "$lab/peer" ]; do sleep .1; done
remote() { nsenter -t "$peer" -n "$@"; }
ip link add lan type veth peer name client
ip link set client netns "$peer"
ip link set lan up
ip addr add 192.168.10.2/24 dev lan
remote ip link set client up
remote ip link set lo up
for id in 50 51 1; do remote ip addr add "192.168.10.$id/24" dev client; done
remote ip addr add 93.184.216.50/32 dev lo
remote ip route add default via 192.168.10.254
ip route add default via 192.168.10.1
sysctl -qw net.ipv4.ip_forward=1
echo ADMIN > "$root/tmp/ui/index.html"
chroot "$root" uhttpd -f -p 0.0.0.0:80 -p 0.0.0.0:443 -h /tmp/ui &
chroot "$root" dnsmasq -k -C /dev/null --no-resolv --bind-interfaces --listen-address=192.168.10.2 \
	--address=/#/93.184.216.50 --pid-file=/tmp/normal.pid &
cat > "$root/tmp/start" <<'SH'
set -e
. /lib/functions.sh
. /etc/init.d/xboxdownload_openwrt
load_settings
prepare_runtime_directory
client=192.168.10.50
enabled=1
lan_dev=lan
lan_ip=192.168.10.2
lan_subnets=192.168.10.2/24
backend=uhttpd
battle_ip=93.184.216.90
deployment=$1
if [ "$deployment" = aliases ]; then
	for alias_start in 192.168.10.2 192.168.10.45 192.168.10.239 192.168.11.5; do
		[ "$(validate_settings)" = alias_start ]
	done
fi
alias_start=$2
validate_settings
prepare_https_origins
prepare_listener_configs
write_firewall > "$RUNDIR/rules.nft"
write_firewall bypass > "$RUNDIR/bypass.nft"
check_nft_rules rules.nft
check_nft_rules bypass.nft
echo trial > "$RUNDIR/instance"
exec "$DATA/supervise" trial "$lan_ip" redirect '' '' '' 1 http 25353 18080 uhttpd '' "$deployment" "$lan_dev"
SH
start() {
	chroot "$root" sh /tmp/start "$1" "192.168.10.$2" &
	pid=$!
	for _ in $(seq 1 60); do
		[ ! -s "$run/ready" ] || return 0
		kill -0 "$pid" 2>/dev/null || break
		sleep .2
	done
	return 1
}
# An upgrade must preserve the old behavior when no deployment was saved.
sed -i '/option deployment/d' "$root/etc/config/xboxdownload_openwrt"
chroot "$root" sh -ec '. /lib/functions.sh; . /etc/init.d/xboxdownload_openwrt; load_settings; [ "$deployment" = gateway ]'
sleep .3
start gateway 220
[ "$(remote dig +short @192.168.10.2 assets1.xboxlive.com A)" = 192.0.0.8 ]
[ "$(remote dig +short @192.168.10.2 assets2.xboxlive.com A)" = 198.19.83.2 ]
[ ! -e "$run/notice.html" ] && [ ! -e "$run/owned-aliases" ]
kill "$pid"
wait "$pid"
echo 'PASS: legacy settings default to gateway mode with original DNS mappings'
start shared 220
remote python3 - <<'PY'
from http.client import HTTPConnection
import subprocess, socket
def fetch(ip, host, status):
    conn = HTTPConnection("192.168.10.2", 80, source_address=("192.168.10."+ip,0), timeout=3)
    conn.request("GET", "/cgi-bin/luci/?x=123" if ip=="50" else "/", headers={"Host":host})
    response = conn.getresponse()
    assert response.status == status, (host,response.status,response.read())
    body = response.read().decode()
    conn.close()
    return response,body
r,body = fetch("50","192.168.10.2",200)
assert "已应用加速的设备" in body and "192.168.10.2" in body and "Series S" in body
assert r.getheader("Cache-Control") == "no-store"
fetch("50","unexpected.test",404)
assert fetch("51","192.168.10.2",200)[1].strip()=="ADMIN"
with socket.socket() as s:
    s.settimeout(2)
    assert s.connect_ex(("192.168.10.2",443)) != 0
with socket.create_connection(("192.168.10.2",443),timeout=2,source_address=("192.168.10.51",0)):
    pass
for row in open("package/root/usr/share/xboxdownload_openwrt/domains"):
    source,dest = row.split()
    assert subprocess.check_output(["dig","+short","@192.168.10.2",source,"A"],text=True).strip()=="192.168.10.2"
    r,_ = fetch("50",source,302)
    assert r.getheader("Location")=="http://"+dest+"/cgi-bin/luci/?x=123"
PY
[ "$(remote dig +short -b 192.168.10.51 @192.168.10.2 assets1.xboxlive.com A)" = 93.184.216.50 ]
[ "$(cat "$run/stat-http")" = 17 ]
kill "$pid"
wait "$pid"
echo 'PASS: shared IP notice, all 17 redirects, normal DNS for other devices and accurate counters'
start aliases 51 && exit 1
wait "$pid" || true
grep -qx 'Could not reserve LAN addresses' "$run/error"
[ ! -e "$run/owned-aliases" ]
echo 'PASS: conflicts with the router, clients, broadcast and another live host are rejected'
start aliases 220
[ "$(ip -o -4 addr show dev lan | grep -c 'lan:xb')" = 17 ]
[ "$(remote dig +short @192.168.10.2 assets1.xboxlive.com A)" = 192.168.10.220 ]
[ "$(remote dig +short @192.168.10.2 blizzard.gcdn.cloudn.co.kr A)" = 192.168.10.236 ]
remote python3 - <<'PY'
import socket
from http.client import HTTPConnection
for ip,host,status in [("192.168.10.2","192.168.10.2",200),("192.168.10.220","assets1.xboxlive.com",302)]:
    c=HTTPConnection(ip,80,timeout=3)
    c.request("GET","/",headers={"Host":host})
    r=c.getresponse()
    assert r.status==status
    if status==200: assert r.read().strip()==b"ADMIN"
    c.close()
with socket.socket() as s:
    s.settimeout(.4)
    s.bind(("192.168.10.51",0))
    assert s.connect_ex(("192.168.10.220",80)) != 0
for kind in [socket.SOCK_STREAM,socket.SOCK_DGRAM]:
    with socket.socket(type=kind) as server, socket.socket(type=kind) as client:
        for s in [server,client]: s.settimeout(3)
        server.bind(("93.184.216.50",443))
        if kind==socket.SOCK_STREAM: server.listen()
        client.connect(("192.168.10.220",443))
        client.send(b"probe")
        if kind==socket.SOCK_STREAM:
            conn,addr=server.accept()
            assert conn.recv(5)==b"probe"
            conn.sendall(b"reply")
            conn.close()
        else:
            data,addr=server.recvfrom(128)
            assert data==b"probe"
            server.sendto(b"reply",addr)
        assert addr[0]=="192.168.10.2",addr
        assert client.recv(5)==b"reply"
PY
# Corrupt the generated bypass and the ownership list independently. The live
# input guard must survive, and DNS must return to the system listener.
chroot "$root" sh -ec '
	. /usr/share/xboxdownload_openwrt/common.sh
	cd "$RUNDIR"
	cp bypass.nft saved-bypass
	cp owned-ips saved-ips
	for fault in missing-bypass invalid-bypass missing-list empty-list; do
		nft -f rules.nft
		case "$fault" in
			missing-bypass) rm bypass.nft ;;
			invalid-bypass) echo "invalid nftables input" > bypass.nft ;;
			missing-list) rm owned-ips ;;
			empty-list) : > owned-ips ;;
		esac
		if [ -s owned-ips ]; then
			disable_interception
		elif clear_rules; then
			exit 1
		fi
		[ -s owned-aliases ]
		nft list chain ip xboxdownload_openwrt restrict_ports | grep -q "192.168.10.220"
		if nft list chain ip xboxdownload_openwrt select_xbox 2>/dev/null; then exit 1; fi
		cp saved-bypass bypass.nft
		cp saved-ips owned-ips
	done
	nft -f rules.nft
'
# Simulate a failed address deletion while the active rules still exist.
chroot "$root" sh -ec '
	. /usr/share/xboxdownload_openwrt/common.sh
	ip() {
		if [ "$3" = del ]; then return 1; fi
		command ip "$@"
	}
	if clear_rules; then exit 1; fi
	[ -s "$RUNDIR/owned-aliases" ]
	nft list chain ip xboxdownload_openwrt restrict_ports | grep -q "192.168.10.220"
	if nft list chain ip xboxdownload_openwrt select_xbox 2>/dev/null; then exit 1; fi
'
[ "$(remote dig +short @192.168.10.2 assets1.xboxlive.com A)" = 93.184.216.50 ]
# An address manually reassigned to another owner must survive cleanup.
ip addr del 192.168.10.236/32 dev lan
ip addr add 192.168.10.236/32 dev lan label lan:other
kill -KILL "$pid"
wait "$pid" 2>/dev/null || true
for _ in $(seq 1 40); do
	[ -e "$run/owned-aliases" ] || break
	sleep .2
done
[ ! -e "$run/owned-aliases" ]
[ "$(ip -o -4 addr show dev lan | wc -l)" = 2 ]
ip -o -4 addr show dev lan | grep -q 'lan:other'
: > "$run/error"
echo 'PASS: 17 distinct aliases, management IP, LAN hairpin TCP/UDP 443 and cleanup after supervisor loss'
