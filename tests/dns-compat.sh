#!/bin/sh
# Exercise the installed query functions without a router or a live DNS server.
set -eu
lab=$(mktemp -d)
trap 'rm -rf "$lab"' EXIT
data=package/root/usr/share/xboxdownload_openwrt
sed 's|/bin/busybox nslookup|mock_nslookup|g' "$data/common.sh" > "$lab/common.sh"

mock_nslookup() {
	printf '%s\n' "$*" >> "$lab/queries"
	case "$*" in
		'-timeout=1 -retry=1 -type=A')
			if [ "$firmware" = lede ]; then
				echo "nslookup: invalid number 'imeout=1'" >&2
			else
				echo 'Usage: nslookup HOST [DNS_SERVER]' >&2
			fi
			return 1 ;;
		*'missing.test.'*) return 1 ;;
		*'SRV '*)
			echo 'srv.test service = 0 0 80 assets1.xboxlive.cn.' ;;
		*)
			printf 'Server: 192.0.2.1\nAddress: 192.0.2.1#53\nName: test\nAddress: %s\n' "$answer" ;;
	esac
}

for firmware in standard lede; do
	(
		. "$lab/common.sh"
		. "$data/download-diagnostics.sh"
		: > "$lab/queries"
		lan_ip=192.0.2.1
		answer=$lan_ip
		nslookup_style=
		detect_nslookup
		[ "$nslookup_style" = "$firmware" ]
		dns_probe "$lan_ip:25353"
		dns_probe '[fe80::1%br-lan]:25354'
		answer=192.0.2.2
		if dns_probe "$lan_ip:25353"; then exit 1; fi
		[ "$(dns_lookup_a test. 2001:db8::1)" = "$answer" ]
		[ "$(download_dns_srv srv.test "$lan_ip:25355")" = assets1.xboxlive.cn:80 ]
		[ -z "$(dns_lookup_a missing.test. "$lan_ip")" ]
		[ "$(wc -l < "$lab/queries")" -eq 7 ]
		[ "$(grep -Fxc -- '-timeout=1 -retry=1 -type=A' "$lab/queries")" -eq 1 ]
		if [ "$firmware" = lede ]; then
			grep -Fxq -- "-t 1 -r 1 -q A -p 25353 $HEALTH_HOST $lan_ip" "$lab/queries"
			grep -Fxq -- "-t 1 -r 1 -q A -p 25354 $HEALTH_HOST fe80::1%br-lan" "$lab/queries"
			grep -Fxq -- '-t 1 -r 1 -q A -p 53 test. 2001:db8::1' "$lab/queries"
			grep -Fxq -- "-t 1 -r 1 -q SRV -p 25355 srv.test. $lan_ip" "$lab/queries"
		else
			grep -Fxq -- "-timeout=1 -retry=1 -type=A $HEALTH_HOST [fe80::1%br-lan]:25354" "$lab/queries"
			grep -Fxq -- "-timeout=1 -retry=1 -type=SRV srv.test. $lan_ip:25355" "$lab/queries"
		fi
	)
done
echo 'PASS: BusyBox and LEDE DNS options, custom ports, IPv6, SRV and failed queries'
