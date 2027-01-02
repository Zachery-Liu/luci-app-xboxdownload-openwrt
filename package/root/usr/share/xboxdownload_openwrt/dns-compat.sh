# BusyBox option detection, DNS queries and answer parsing.
# Omit the host so the option parser runs without sending a DNS request.
# LEDE interprets -timeout=1 as -t with the invalid argument "imeout=1".
detect_nslookup() {
	local usage
	[ -z "${nslookup_style:-}" ] || return 0
	usage=$(LC_ALL=C /bin/busybox nslookup -timeout=1 -retry=1 -type=A 2>&1) || :
	case "$usage" in
		*imeout=1*) nslookup_style=lede ;;
		*) nslookup_style=standard ;;
	esac
}

dns_lookup() {
	local server=$3 port=53
	detect_nslookup
	if [ "$nslookup_style" = lede ]; then
		case "$server" in
			\[*\]:*) port=${server##*:}; server=${server%\]:*}; server=${server#\[} ;;
			*:*:*) ;; # IPv6 without an explicit port
			*:*) port=${server##*:}; server=${server%:*} ;;
		esac
		LC_ALL=C /bin/busybox nslookup -t 1 -r 1 -q "$1" -p "$port" "$2" "$server"
	else
		LC_ALL=C /bin/busybox nslookup -timeout=1 -retry=1 "-type=$1" "$2" "$server"
	fi
}

dns_a_records() {
	awk '/^Name:/ { answer=1 } answer && /^Address: / { print $2 }'
}

dns_lookup_a() {
	dns_lookup A "$1" "$2" 2>/dev/null | dns_a_records
}

dns_lookup_srv() {
	dns_lookup SRV "$1" "$2" 2>/dev/null | awk '
		$2 == "service" && $3 == "=" && $6 ~ /^[0-9]+$/ {
			sub(/\.$/, "", $7)
			if ($7 ~ /^[A-Za-z0-9.-]+$/) {
				print tolower($7) ":" $6
				if (++count == 8) exit
			}
		}'
}

dns_public_ipv4() {
	dns_lookup_a "$1" "$2" |
		{
			while read -r address; do
				if public_ipv4 "$address"; then printf '%s\n' "$address"; exit 0; fi
			done
			exit 1
		}
}
