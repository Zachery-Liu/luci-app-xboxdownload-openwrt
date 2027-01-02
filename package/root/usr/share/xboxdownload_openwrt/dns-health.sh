# Listener and forwarding checks. The supervisor provides read_tcp_response.
dns_probe() {
	local reply answers rc=0
	dns_probe_detail=''
	reply=$(dns_lookup A "$HEALTH_HOST" "$1" 2>&1) || rc=$?
	answers=$(printf '%s\n' "$reply" | dns_a_records)
	if printf '%s\n' "$answers" | grep -Fxq "$2"; then return 0; fi
	# Set by detect_nslookup in dns-compat.sh.
	# shellcheck disable=SC2154
	dns_probe_detail="BusyBox nslookup ($nslookup_style, $1, exit $rc)
Expected A record: $2
Received A records: ${answers:-none}
${reply:-No DNS response}"
	return 1
}

# The supervisor and device workers report the first failed transport.
# shellcheck disable=SC2034
probe_dns_listeners() {
	local lan_ip=$1 port=$2 server6=$3 address6=${3%\]:*}
	dns_probe_detail=''
	dns_probe_stage='IPv4 UDP'
	dns_probe "$lan_ip:$port" "$lan_ip" || return 1
	if [ -n "$server6" ]; then
		dns_probe_stage='IPv6 UDP'
		dns_probe "$server6" "$lan_ip" || return 1
	fi
	dns_probe_stage='IPv4 TCP'
	dns_probe_detail="DNS TCP $lan_ip:$port, expected A record: $lan_ip"
	dns_tcp_probe "$lan_ip" "$port" "$lan_ip" || return 1
	[ -n "$server6" ] || return 0
	dns_probe_stage='IPv6 TCP'
	dns_probe_detail="DNS TCP $server6, expected A record: $lan_ip"
	dns_tcp_probe "${address6#\[}" "$port" "$lan_ip"
}

# Send a length-prefixed A query for the local health record over TCP.
dns_tcp_probe() {
	local label=${HEALTH_HOST%%.*} suffix=${HEALTH_HOST#*.}
	# Header (12), encoded name (two extra bytes), type and class (4).
	local query_size=$((18 + ${#HEALTH_HOST}))
	{
		printf '\000%b\130\104\001\000\000\001\000\000\000\000\000\000' \
			"$(printf '\\0%03o' "$query_size")"
		printf '%b%s%b%s\000\000\001\000\001' \
			"$(printf '\\0%03o' "${#label}")" "$label" "$(printf '\\0%03o' "${#suffix}")" "$suffix"
		sleep 1
	} | read_tcp_response "$1" "$2" 3<&0 | hexdump -v -e '1/1 "%u\n"' |
		awk -v ip="$3" -v question_end="$((query_size + 2))" '
			{ b[NR] = $1 }
			END {
				if (NR != 2 + 256*b[1] + b[2] || b[3] != 88 || b[4] != 68 ||
				    b[5] < 128 || b[6] % 16 != 0 || b[7] != 0 || b[8] != 1 ||
				    b[9] != 0 || b[10] != 1) exit 1
				# Skip the answer name, either a sequence of labels or a compression pointer.
				p = question_end + 1
				while (p <= NR && b[p] > 0 && b[p] <= 63) p += b[p] + 1
				p += b[p] >= 192 ? 2 : 1
				if (p + 13 > NR || b[p] != 0 || b[p+1] != 1 || b[p+2] != 0 ||
				    b[p+3] != 1 || b[p+8] != 0 || b[p+9] != 4) exit 1
				exit (sprintf("%d.%d.%d.%d", b[p+10], b[p+11], b[p+12], b[p+13]) != ip)
			}'
}

public_dns_answer() {
	dns_public_ipv4 "$1" "$2" >/dev/null
}

forwarding_ready() {
	local host resolver=$1
	# Try the configured domain first, then independent DNS zones.
	set -- www.baidu.com. www.microsoft.com. www.cloudflare.com.
	[ -z "$probe_domain" ] || set -- "${probe_domain%.}." "$@"
	for host in "$@"; do
		if public_dns_answer "$host" "$resolver"; then
			# Used by the supervisor to check the same domain through the plugin.
			# shellcheck disable=SC2034
			forwarding_host=$host
			return 0
		fi
	done
	return 1
}
