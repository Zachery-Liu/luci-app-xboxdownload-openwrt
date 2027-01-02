#!/bin/sh
# Run the actual watcher against short-lived local listeners, without a router.
set -eu
lab=$(mktemp -d)
trap 'rm -rf "$lab"' EXIT
data=package/root/usr/share/xboxdownload_openwrt
. "$data/common.sh"
sed -n '/^watch() {/,/^}/p' "$data/supervise" > "$lab/watch.sh"
. "$lab/watch.sh"
# Used by common.sh and the extracted watcher.
# shellcheck disable=SC2034
RUNDIR=$lab
# shellcheck disable=SC2034
DATA=$data
token=00000000-0000-4000-8000-000000000001
lease="$lab/supervisor"
supervisor_pid=$$
kill() {
	case "$1:${2:-}" in
		"-USR1:$supervisor_pid") echo DNS >> "$lab/signals" ;;
		"-USR2:$supervisor_pid") echo HTTP >> "$lab/signals" ;;
		*) command kill "$@" ;;
	esac
}
flock() { :; }
logger() { :; }
current_instance() { return 0; }
touch "$lease.started"
remember_diagnostic_run current "$token"
exec 6>"$lab/stats"

dns_failure() {
	echo 'dnsmasq[100]: 1 192.0.2.5/53000 query[A] error.example from 192.0.2.5' >&2
	echo 'dnsmasq: failed to create listening socket: Address already in use' >&2
	return 2
}
watch USR1 dnsmasq 25354 'device DNS for 192.0.2.5 on port 25354' dns_failure &
wait "$!"
detail=$(diagnostic_detail "$token" listener)
echo "$detail" | grep -Fq 'dnsmasq (device DNS for 192.0.2.5 on port 25354, exit 2)'
echo "$detail" | grep -Fq 'Address already in use'
if echo "$detail" | grep -Fq 'error.example'; then exit 1; fi
grep -Fq 'query[A] error.example' "$lab/stats"

http_failure() {
	echo 'XBOX302 192.0.2.5 example.com -> example.net'
	echo 'nginx: [emerg] bind() failed (13: Permission denied)' >&2
	echo 'Authorization: Bearer private-value' >&2
	return 1
}
watch USR2 nginx 18080 'nginx on port 18080' http_failure >&6 &
wait "$!"
detail=$(diagnostic_detail "$token" listener)
echo "$detail" | grep -Fq 'nginx (nginx on port 18080, exit 1)'
echo "$detail" | grep -Fq 'Permission denied'
if echo "$detail" | grep -Eq 'private-value|XBOX302|dnsmasq'; then exit 1; fi
grep -Fq 'XBOX302 192.0.2.5' "$lab/stats"

watch USR2 uhttpd 18080 'HTTP 302 on port 18080' true &
wait "$!"
detail=$(diagnostic_detail "$token" listener)
echo "$detail" | grep -Fq 'uhttpd (HTTP 302 on port 18080, exit 0)'
echo "$detail" | grep -Fq 'No listener error output'
[ "$(cat "$lab/signals")" = "$(printf 'DNS\nHTTP\nHTTP')" ]
held_stderr() {
	sleep 4 &
	echo 'uhttpd: failed to bind socket' >&2
	return 1
}
start=$(date +%s)
watch USR2 uhttpd 18080 'HTTP 302 on port 18080' held_stderr &
wait "$!"
[ "$(($(date +%s) - start))" -lt 4 ]
detail=$(diagnostic_detail "$token" listener)
echo "$detail" | grep -Fq 'uhttpd: failed to bind socket'
rm "$lease.started"
watch USR1 dnsmasq 25353 'default DNS on port 25353' dns_failure &
wait "$!"
[ "$(diagnostic_detail "$token" listener)" = "$detail" ]
[ ! -e "$lease.25353.stderr" ] && [ ! -e "$lease.25353.error" ]
echo 'PASS: listener exits, isolated query and access logs, redaction and normal shutdown'
