# Sourced by rpcd. Probe the primary Xbox IPv4 download path from the router.
download_lookup() {
	LC_ALL=C /bin/busybox nslookup -timeout=1 -retry=1 "-type=$1" "$2." "$3" 2>/dev/null
}

download_dns_a() {
	download_lookup A "$1" "$2" | awk '/^Name:/ { answer=1 } answer && /^Address: / { print $2 }'
}

download_dns_srv() {
	download_lookup SRV "$1" "$2" | awk '
		$2 == "service" && $3 == "=" && $6 ~ /^[0-9]+$/ {
			sub(/\.$/, "", $7)
			if ($7 ~ /^[A-Za-z0-9.-]+$/) {
				print tolower($7) ":" $6
				if (++count == 8) exit
			}
		}'
}

download_probe_redirect() {
	local metrics location
	metrics=$(curl -q -g -4 -s --noproxy '*' --connect-timeout 2 --max-time 2 \
		--max-filesize 1024 --head --connect-to "$source_host:80:$lan_ip:$http_port" \
		-o /dev/null -w '%{http_code}|%{redirect_url}' "http://$source_host$sample_path")
	redirect_exit=$?
	redirect_code=${metrics%%|*}
	location=${metrics#*|}
	case "$redirect_exit:$redirect_code" in
		0:302)
			if [ "$location" = "http://$cdn_host$sample_path" ]; then
				redirect_state=ok
			else
				redirect_state=location
			fi
			;;
		0:*) redirect_state=http ;;
		*) redirect_state=connect ;;
	esac
}

download_probe_cdn() {
	local metrics range
	metrics=$(curl -q -g -4 -s --noproxy '*' --connect-timeout 2 --max-time 4 \
		-A '' --range 0-1023 --max-filesize 1024 \
		--resolve "$cdn_host:80:$cdn_ip" -o /dev/null \
		-w '%{http_code}|%{size_download}|%header{content-range}' "http://$cdn_host$sample_path")
	cdn_exit=$?
	IFS='|' read -r cdn_code cdn_bytes range <<-EOF
	$metrics
	EOF
	case "$cdn_code:$cdn_exit:$cdn_bytes:$range" in
		"206:0:1024:bytes 0-1023/"*) cdn_state=ok ;;
		206:*) cdn_state=range ;;
		200:0:*|200:63:*) cdn_state=range ;;
		000:*|:*) cdn_state=connect ;;
		*) cdn_state=http ;;
	esac
}

download_avoided() {
	local avoided=''
	if [ -r "$RUNDIR/uu-avoided" ]; then read -r avoided < "$RUNDIR/uu-avoided"; fi
	case ",$avoided," in *",$1,"*) return 0 ;; esac
	# UU may have just started, before the supervisor's next refresh.
	[ "$avoid_uu" = 1 ] && [ "$(uu_devices "$1")" = "$1" ]
}

download_diagnostics() (
	local active sample_version=$1 type address instance clients lan_ip port resolver route alias
	# lan_network populates the LAN context used by the address helpers.
	# shellcheck disable=SC2034
	local lan_dev lan_subnets
	local client paused_devices mode global_ip dns_port http_port avoid_uu
	local sample sample_path srv_file srv_host target srv_port expected received
	local checked=0 matched=0 missing=''
	local source_host cdn_host dns_ip answer path_mode=direct
	local dns_state=no_a redirect_state=skipped cdn_state=skipped
	local redirect_exit=0 redirect_code='' cdn_exit=0 cdn_code='' cdn_ip='' cdn_bytes=''
	json_get_type type address && [ "$type" = string ] || { result invalid; return; }
	json_get_var address address
	client_ipv4 "$address" || { result invalid; return; }
	instance=$(cat "$RUNDIR/instance" 2>/dev/null)
	load_settings
	clients=$(normalize_clients "$client") || { result inactive; return; }
	case ",$clients," in *",$address,"*) ;; *) result inactive; return ;; esac
	paused_devices=$(normalize_paused_devices "$paused_devices") || { result inactive; return; }
	case ",$paused_devices," in *",$address,"*) result paused; return ;; esac
	download_avoided "$address" && { result avoided; return; }
	lan_network && service_ready "$instance" || { result inactive; return; }
	command exec 7>"$RUNDIR/download-diagnostics.lock" || { result inactive; return; }
	flock -xn 7 || { result busy; return; }

	port=$(awk -v ip="$address" '$2 == ip { print $1; exit }' "$DNS_PROFILES" 2>/dev/null)
	port=${port:-$dns_port}
	valid_listener_port "$port" || { result inactive; return; }
	resolver="$lan_ip:$port"
	route=$(device_route "$address")
	[ -z "$route" ] || read_device_route "$route"

	sample=$(static_sample main default) || { result rules; return; }
	sample_path="/${sample#*/}"
	# Keep the selected sample paired with its signed CDN host. Prefer the
	# primary Xbox entry when multiple source domains share the same CDN.
	cdn_host=${sample%%/*}
	source_host=$(awk -v target="$cdn_host" '
		$2 == target && $1 ~ /[.]xboxlive[.]com$/ {
			if (!entry || $1 == "assets1.xboxlive.com") entry=$1
		}
		END { print entry }
	' "$RULE_DATA/domains")
	[ -n "$source_host" ] || { result rules; return; }
	if [ "$mode" = redirect ] && [ -z "$global_ip" ]; then
		path_mode=redirect
		alias=$(awk -v host="$source_host" '$2 == host { print $1; exit }' "$RUNDIR/redirect-hosts.$port" 2>/dev/null)
		valid_listener_port "$http_port" || { result inactive; return; }
	else
		cdn_host=$source_host
	fi

	dns_ip=$(download_dns_a "$source_host" "$resolver" | while read -r answer; do
		if ipv4 "$answer"; then printf '%s\n' "$answer"; break; fi
	done)
	if [ "$mode" = redirect ] || [ -n "$global_ip" ]; then
		srv_file="$RULE_DATA/srv"
		[ -f "$srv_file" ] || srv_file="$DATA/srv"
		while read -r srv_host target srv_port; do
			checked=$((checked + 1))
			expected="$target:$srv_port"
			received=$(download_dns_srv "$srv_host" "$resolver")
			if printf '%s\n' "$received" | grep -Fxq "$expected"; then
				matched=$((matched + 1))
			else
				missing="${missing:+$missing, }$srv_host"
			fi
		done < "$srv_file"
	fi
	download_avoided "$address" && { result avoided; return; }
	if [ -n "$dns_ip" ]; then
		case "$path_mode" in
			redirect)
				if [ "$dns_ip" = "$alias" ]; then
					dns_state=ok
					download_probe_redirect
					if [ "$redirect_state" = ok ]; then
						cdn_ip=$(https_origin "$cdn_host" "$resolver")
						if [ -n "$cdn_ip" ]; then
							download_avoided "$address" && { result avoided; return; }
							download_probe_cdn
						else
							cdn_state=no_a
						fi
					fi
				else
					dns_state='alias'
				fi
				;;
			direct)
				if [ -n "$global_ip" ] && [ "$dns_ip" != "$global_ip" ]; then
					dns_state=node
				elif public_ipv4 "$dns_ip"; then
					dns_state=ok
					cdn_ip=$dns_ip
					download_probe_cdn
				else
					dns_state=public_ip
				fi
				;;
		esac
	fi
	download_avoided "$address" && { result avoided; return; }
	service_ready "$instance" && rule_selection && [ "$active" = "$sample_version" ] || { result interrupted; return; }

	json_init
	json_add_string mode "$path_mode"
	[ "$sample_version" = 0 ] || json_add_string version_label "$(rule_version_label "$sample_version")"
	json_add_object dns
	json_add_string state "$dns_state"
	json_add_int port "$port"
	json_add_string host "$source_host"
	json_add_string ip "$dns_ip"
	json_add_string alias "$alias"
	json_add_int checked "$checked"
	json_add_int matched "$matched"
	json_add_string missing "$missing"
	json_close_object
	json_add_object redirect
	json_add_string state "$redirect_state"
	json_add_string code "$redirect_code"
	json_add_int exit "$redirect_exit"
	[ "$path_mode" != redirect ] || json_add_int port "$http_port"
	[ "$redirect_state" != ok ] || json_add_string location "$cdn_host"
	json_close_object
	json_add_object cdn
	json_add_string state "$cdn_state"
	json_add_string host "$cdn_host"
	json_add_string ip "$cdn_ip"
	json_add_string code "$cdn_code"
	json_add_int exit "$cdn_exit"
	json_add_string bytes "$cdn_bytes"
	json_close_object
	json_dump
)
