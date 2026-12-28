# Sourced by rpcd for the on-demand DNS takeover diagnostic.
DNS_TRACE_DIR="$RUNDIR/dns-trace"
DNS_TRACE_TABLE=xboxdownload_dns_trace

dns_trace_state() {
	printf '%s\n' "$trace_job" "$1" "${2:-}" "${port:-}" "${listener:-}" "${plugin_host:-}" "${system_host:-}" > "$DNS_TRACE_DIR/state.tmp" &&
		mv -f "$DNS_TRACE_DIR/state.tmp" "$DNS_TRACE_DIR/state"
}

dns_trace_start() (
	local address active_clients instance trace_job client='' paused_devices=''
	umask 077
	json_get_var address address
	client_ipv4 "$address" || { result invalid; return; }
	instance=$(cat "$RUNDIR/instance" 2>/dev/null)
	load_settings
	active_clients=$(normalize_clients "$client") || { result invalid; return; }
	case ",$active_clients," in *",$address,"*) ;; *) result inactive; return ;; esac
	case ",$(normalize_paused_devices "$paused_devices")," in *",$address,"*) result inactive; return ;; esac
	service_ready "$instance" || { result inactive; return; }
	case ",$(cat "$RUNDIR/uu-avoided" 2>/dev/null)," in *",$address,"*) result inactive; return ;; esac
	mkdir -p "$DNS_TRACE_DIR" || { result trace_failed; return; }
	command exec 7>"$DNS_TRACE_DIR/lock" || { result trace_failed; return; }
	flock -xn 7 || { result busy; return; }
	trace_job=$(cat /proc/sys/kernel/random/uuid) && dns_trace_state starting || { result trace_failed; return; }
	# The worker inherits the lock and can finish if the browser is closed.
	"$0" dns_trace_worker "$trace_job" "$address" "$instance" </dev/null >/dev/null 2>&1 &
	json_init
	json_add_string job "$trace_job"
	json_dump
)

dns_trace_read_state() {
	IFS= read -r job && IFS= read -r phase && IFS= read -r detail &&
		IFS= read -r port && IFS= read -r listener && IFS= read -r plugin_host && IFS= read -r system_host
}

dns_trace_status() {
	local requested job phase detail port listener plugin_host system_host
	json_get_var requested job
	dns_trace_read_state 2>/dev/null < "$DNS_TRACE_DIR/state" || { result job_lost; return; }
	[ "$requested" = "$job" ] || { result job_lost; return; }
	case "$phase" in
		starting|running|probing)
			# A killed worker may leave a pending result. Check again after acquiring its lock.
			if (flock -xn 7) 7>"$DNS_TRACE_DIR/lock"; then
			dns_trace_read_state 2>/dev/null < "$DNS_TRACE_DIR/state" || { result job_lost; return; }
				[ "$requested" = "$job" ] || { result job_lost; return; }
				case "$phase" in starting|running|probing) phase=trace_failed ;; esac
			fi
			;;
	esac
	json_init
	json_add_string phase "$phase"
	[ -z "$detail" ] || json_add_string rule "$detail"
	if [ -n "$listener" ]; then
		json_add_int port "$port"
		json_add_string listener "$listener"
		json_add_string plugin_host "$plugin_host"
		json_add_string system_host "$system_host"
	fi
	json_dump
}

dns_trace_rules() {
	local address=$1 lan_dev=$2 lan_ip=$3 port=$4 mac=$5 policy=$6
	local mac_match='' ipv6_rule=''
	[ -z "$mac" ] || mac_match="ether saddr $mac "
	if [ "$policy" = dns ]; then
		ipv6_rule="iifname \"$lan_dev\" $mac_match meta nfproto ipv6 fib daddr . iif type local meta l4proto { tcp, udp } th dport @probe_ports limit rate 30/second meta nftrace set 1"
	fi
	cat <<-EOF
		add table inet $DNS_TRACE_TABLE
		delete table inet $DNS_TRACE_TABLE
		table inet $DNS_TRACE_TABLE {
			set probe_ports { type inet_service; flags timeout; }
			chain observe_request {
				type filter hook prerouting priority -310; policy accept;
				iifname "$lan_dev" ip saddr $address $mac_match ip daddr $lan_ip meta l4proto { tcp, udp } th dport @probe_ports limit rate 30/second meta nftrace set 1
				$ipv6_rule
			}
			chain observe_listener {
				type filter hook input priority 2147483646; policy accept;
				ct zone $DNS_ZONE ct status dnat meta l4proto { tcp, udp } th dport $port counter
			}
			chain observe_system {
				type filter hook input priority 2147483646; policy accept;
				meta l4proto { tcp, udp } th dport 53 counter
			}
		}
	EOF
}

dns_trace_resolver_probe() {
	local host
	for host in www.microsoft.com www.cloudflare.com; do
		if [ -n "$(https_origin "$host" "$1")" ]; then printf '%s\n' "$host"; return; fi
	done
}

dns_trace_cleanup() {
	[ -z "$installed" ] || nft -f - 7>&- 2>/dev/null <<-EOF
		add table inet $DNS_TRACE_TABLE
		delete table inet $DNS_TRACE_TABLE
	EOF
	[ -z "$watchdog" ] || kill "$watchdog" 2>/dev/null
	[ -z "$monitor" ] || kill "$monitor" 2>/dev/null
	[ -z "$parser" ] || kill "$parser" 2>/dev/null
	[ -z "$monitor" ] || wait "$monitor" 2>/dev/null
	[ -z "$parser" ] || wait "$parser" 2>/dev/null
	rm -f "$DNS_TRACE_DIR/events" "$DNS_TRACE_DIR/finding"
}

dns_trace_worker() (
	local trace_job=$1 address=$2 instance=$3 port row mac policy phase detail
	local monitor='' parser='' watchdog='' installed='' seconds=0
	local lan_dev='' lan_ip='' ipv6_devices='' dns_port=''
	local listener='' plugin_host='' system_host=''
	trap dns_trace_cleanup EXIT
	trap 'exit 1' HUP INT TERM
	load_settings
	lan_network && service_ready "$instance" || { dns_trace_state inactive; return; }
	port=$(awk -v address="$address" '$2 == address { print $1; exit }' "$DNS_PROFILES" 2>/dev/null)
	port=${port:-${dns_port:-$DNS_PORT}}
	valid_listener_port "$port" || { dns_trace_state trace_failed; return; }
	row=$(normalize_ipv6_devices "$ipv6_devices" | tr ',' '\n' | awk -F/ -v address="$address" '$1 == address { print; exit }')
	policy=${row##*/}
	mac=${row#*/}
	mac=${mac%%/*}
	if [ -n "$mac" ] && ! client_mac "$mac"; then dns_trace_state trace_failed; return; fi

	rm -f "$DNS_TRACE_DIR/events" && mkfifo "$DNS_TRACE_DIR/events" || { dns_trace_state trace_failed; return; }
	# Load the dormant rules first so the monitor can resolve their handles from its initial cache.
	dns_trace_rules "$address" "$lan_dev" "$lan_ip" "$port" "$mac" "$policy" |
		nft -f - 7>&- || { dns_trace_state trace_failed; return; }
	installed=1
	LC_ALL=C awk -v trace_table="$DNS_TRACE_TABLE" -f "$DATA/dns-trace.awk" 7>&- \
		< "$DNS_TRACE_DIR/events" > "$DNS_TRACE_DIR/finding" &
	parser=$!
	LC_ALL=C nft -a -nn monitor trace 7>&- > "$DNS_TRACE_DIR/events" 2>/dev/null &
	monitor=$!
	# The trace set also expires in the kernel if the worker is killed.
	(trap - EXIT; sleep 44; kill "$monitor" 2>/dev/null) 7>&- &
	watchdog=$!
	sleep 1
	if ! kill -0 "$monitor" 2>/dev/null ||
		! nft add element inet "$DNS_TRACE_TABLE" probe_ports '{ 53 timeout 45s }' 7>&-; then
		dns_trace_state trace_failed
		return
	fi
	dns_trace_state running || return
	while [ "$seconds" -lt 40 ] && kill -0 "$monitor" 2>/dev/null; do
		[ "$instance" = "$(cat "$RUNDIR/ready" 2>/dev/null)" ] || { dns_trace_state interrupted; return; }
		sleep 1
		seconds=$((seconds + 1))
	done
	[ "$seconds" = 40 ] || { dns_trace_state trace_failed; return; }
	kill "$monitor" 2>/dev/null
	wait "$monitor" 2>/dev/null
	monitor=
	wait "$parser" || { parser=; dns_trace_state trace_failed; return; }
	parser=
	{
		IFS= read -r phase && IFS= read -r detail
	} < "$DNS_TRACE_DIR/finding" || { dns_trace_state trace_failed; return; }
	[ "$instance" = "$(cat "$RUNDIR/ready" 2>/dev/null)" ] || { dns_trace_state interrupted; return; }
	# These are router-side IPv4 probes. The trace above reports actual client traffic.
	dns_trace_state probing || return
	listener=failed
	if /bin/busybox nslookup -timeout=1 -retry=1 -type=A "$HEALTH_HOST" "$lan_ip:$port" 2>/dev/null |
		awk -v ip="$lan_ip" '/^Name:/ { answer=1 }
			answer && /^Address: / && $2 == ip { found=1 }
			END { exit !found }'; then listener=ok; fi
	plugin_host=$(dns_trace_resolver_probe "$lan_ip:$port")
	system_host=$(dns_trace_resolver_probe "$lan_ip:53")
	[ "$instance" = "$(cat "$RUNDIR/ready" 2>/dev/null)" ] || { listener=''; dns_trace_state interrupted; return; }
	dns_trace_state "$phase" "$detail"
)
