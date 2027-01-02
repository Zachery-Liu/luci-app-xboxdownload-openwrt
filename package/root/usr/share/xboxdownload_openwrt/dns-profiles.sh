# Per-device DNS checks. The supervisor holds the service lock only for reloads.
# The supervisor supplies lan_ip, local_dns6, active_upstream and token.
# The health checks set dns_probe_stage and forwarding_host in each worker.
# shellcheck disable=SC2154
last_profile_errors=

reload_profile() {
	local port=$1 target=$2 pid
	current_instance || return 1
	pid=$(cat "$RUNDIR/dnsmasq.$port.pid" 2>/dev/null) || return 1
	write_upstream "$target" "$UPSTREAM_DIR/$port.conf" && kill -HUP "$pid" 2>/dev/null
}

update_profile_upstream() {
	local port=$1 address=$2 preferred=$3 candidate target='' previous
	profile_error='no working upstream for ordinary-domain queries'
	# Try the custom, system and active resolvers in order, skipping duplicates.
	set -- "$preferred"
	[ "$lan_ip" = "$preferred" ] || set -- "$@" "$lan_ip"
	if [ "$active_upstream" != "$lan_ip" ] && [ "$active_upstream" != "$preferred" ]; then
		set -- "$@" "$active_upstream"
	fi
	for candidate in "$@"; do
		if forwarding_ready "$candidate"; then target=$candidate; break; fi
	done
	[ -n "$target" ] || return 1
	previous=$(cat "$UPSTREAM_DIR/$port.conf" 2>/dev/null) || previous=
	[ "$previous" != "nameserver $target" ] || return 0
	profile_error='could not reload the upstream resolver'
	with_service_lock reload_profile "$port" "$target" || return 1
	if [ "$target" = "$lan_ip" ]; then
		increment_stat dns-fallback || diagnostic_log "$token" event 'Could not record DNS fallback'
		diagnostic_log "$token" event "Device DNS for $address on port $port fell back to system DNS"
	elif [ "$target" = "$preferred" ] && [ "$previous" = "nameserver $lan_ip" ]; then
		diagnostic_log "$token" event "Device DNS for $address on port $port restored its custom upstream"
	fi
	sleep 1
}

check_dns_profile() {
	local port=$1 address=$2 policy=$3 preferred=$4 server="127.0.0.1:$1" server6=''
	if [ "$policy" = dns ]; then server6=${local_dns6%:*}:$port; fi
	if ! probe_dns_listeners "$lan_ip" "$port" "$server6"; then
		profile_error="local $dns_probe_stage probe failed"
		return 1
	fi
	dns_probe_detail=''
	case "$preferred" in
		inherit|system)
			profile_error='IPv4 ordinary-domain forwarding probe failed'
			forwarding_ready "$server" || return 1
			;;
		*)
			update_profile_upstream "$port" "$address" "$preferred" || return 1
			profile_error='IPv4 ordinary-domain forwarding probe failed'
			public_dns_answer "$forwarding_host" "$server" || return 1
			;;
	esac
	profile_error='IPv6 ordinary-domain forwarding probe failed'
	[ -z "$server6" ] || public_dns_answer "$forwarding_host" "$server6"
}

probe_dns_profiles() {
	local port address _mac policy preferred workers='' worker failed=0 profile_error
	[ -s "$DNS_PROFILES" ] || return 0
	while read -r port address _mac policy preferred; do
		(
			check_dns_profile "$port" "$address" "$policy" "$preferred" >/dev/null && exit 0
			printf 'Device DNS for %s on port %s: %s\n' "$address" "$port" "$profile_error"
			[ -z "${dns_probe_detail:-}" ] || printf '%s\n' "$dns_probe_detail"
			exit 1
		) &
		workers="$workers $!"
	done < "$DNS_PROFILES"
	for worker in $workers; do
		wait "$worker" || failed=1
	done
	[ "$failed" = 0 ]
}

check_dns_profiles() {
	local errors message
	if errors=$(probe_dns_profiles 9>&-); then
		last_profile_errors=
		return 0
	fi
	record_diagnostic_detail "$token" "$errors" || :
	errors=$(printf '%s\n' "$errors" | awk '/^Device DNS for /' | LC_ALL=C sort)
	if [ "$errors" != "$last_profile_errors" ]; then
		while IFS= read -r message; do
			diagnostic_log "$token" event "$message"
		done <<-EOF
			$errors
		EOF
		last_profile_errors=$errors
	fi
	return 1
}
