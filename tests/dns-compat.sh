#!/bin/sh
# Exercise the installed query functions without a router or a live DNS server.
set -eu
lab=$(mktemp -d)
trap 'rm -rf "$lab"' EXIT
data=package/root/usr/share/xboxdownload_openwrt
sed 's|/bin/busybox nslookup|mock_nslookup|g' "$data/dns-compat.sh" > "$lab/dns-compat.sh"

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
		*'failed.test '*)
			echo "nslookup: invalid number 'imeout=1'" >&2
			return 1 ;;
		*'SRV '*)
			echo 'srv.test service = 0 0 80 assets1.xboxlive.cn.' ;;
		*)
			printf 'Server: 192.0.2.1\nAddress: 192.0.2.1#53\nName: test\nAddress: %s\n' "$answer" ;;
	esac
}

for firmware in standard lede; do
	(
		. "$data/common.sh"
		. "$lab/dns-compat.sh"
		. "$data/dns-health.sh"
		: > "$lab/queries"
		lan_ip=192.0.2.1
		answer=$lan_ip
		nslookup_style=
		detect_nslookup
		[ "$nslookup_style" = "$firmware" ]
		dns_probe "$lan_ip:25353" "$lan_ip"
		dns_probe '[fe80::1%br-lan]:25354' "$lan_ip"
		answer=192.0.2.2
		if dns_probe "$lan_ip:25353" "$lan_ip"; then exit 1; fi
		[ "$(dns_lookup_a test. 2001:db8::1)" = "$answer" ]
		[ "$(dns_lookup_srv srv.test. "$lan_ip:25355")" = assets1.xboxlive.cn:80 ]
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

# Exercise both listener paths with a failing TCP transport and a working UDP record.
. "$data/common.sh"
. "$lab/dns-compat.sh"
. "$data/dns-health.sh"
. "$data/dns-profiles.sh"
# Used by the address validator in common.sh.
# shellcheck disable=SC2034
DATA=$data
dns_probe_stage=''
profile_error=''
forwarding_host=''
lan_ip=192.0.2.1
answer=$lan_ip
local_dns6='[fe80::1%br-lan]:25353'
nslookup_style=standard
dns_tcp_probe() {
	printf '%s %s\n' "$1" "$2" >> "$lab/tcp"
	[ "$1" != "$blocked" ]
}
blocked=$lan_ip
if probe_dns_listeners "$lan_ip" 25353 "$local_dns6"; then exit 1; fi
[ "$dns_probe_stage" = 'IPv4 TCP' ]
blocked='fe80::1%br-lan'
if check_dns_profile 25354 192.0.2.2 dns system; then exit 1; fi
[ "$profile_error" = 'local IPv6 TCP probe failed' ]
grep -Fxq 'fe80::1%br-lan 25354' "$lab/tcp"
blocked=''
probe_dns_listeners "$lan_ip" 25353 "$local_dns6"
probe_dns_listeners "$lan_ip" 25353 ''
if public_dns_answer test. "$lan_ip"; then exit 1; fi
answer=93.184.216.20
HEALTH_HOST=failed.test
dns_probe_detail=''
if dns_probe "$lan_ip:25353" "$lan_ip"; then exit 1; fi
case "$dns_probe_detail" in
	*"exit 1"*"invalid number 'imeout=1'"*) ;;
	*) exit 1 ;;
esac
# Read by forwarding_ready in dns-health.sh.
# shellcheck disable=SC2034
probe_domain=custom.test
forwarding_ready "$lan_ip"
[ "$forwarding_host" = custom.test. ]
[ "$(https_origin test "$lan_ip")" = "$answer" ]
echo 'PASS: listener checks, device failure stages and public DNS answers'
