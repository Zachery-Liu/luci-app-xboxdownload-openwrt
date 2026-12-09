# Sourced by the read-only NAT diagnostic RPC.
nat_address_kind() {
	case "$1" in
		10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|192.168.*) printf private ;;
		100.6[4-9].*|100.[78][0-9].*|100.9[0-9].*|100.1[01][0-9].*|100.12[0-7].*) printf shared ;;
		*) if public_ipv4 "$1"; then printf public; else printf special; fi ;;
	esac
}

nat_route_status() {
	local route device source gateway kind=unavailable lan_device=''
	# Look up the router's own route without sending traffic to the lookup address.
	route=$(ip -4 route get 1.1.1.1 2>/dev/null) || route=''
	IFS='|' read -r device source gateway <<-EOF
		$(printf '%s\n' "$route" | awk 'NR == 1 {
			for (i = 1; i < NF; i++) {
				if ($i == "dev" || $i == "src" || $i == "via") {
					field[$i] = $(i+1)
					i++
				}
			}
			printf "%s|%s|%s", field["dev"], field["src"], field["via"]
		}')
	EOF
	[ -z "$device" ] || network_get_device lan_device lan || :
	if [ -n "$device" ] && ipv4 "$source"; then
		kind=$(nat_address_kind "$source")
	fi
	json_add_object route
	json_add_string kind "$kind"
	if [ "$kind" != unavailable ]; then
		json_add_string device "$device"
		json_add_string address "$source"
		ipv4 "$gateway" && json_add_string gateway "$gateway"
		if [ "$device" = "$lan_device" ]; then json_add_boolean via_lan 1; fi
	fi
	json_close_object
}

nat_mapping_status() {
	local rules proto external internal count=0 truncated=0
	if ! rules=$(LC_ALL=C nft -nn list chain inet fw4 upnp_prerouting 2>/dev/null); then
		json_add_boolean mappings_available 0
		return
	fi
	json_add_boolean mappings_available 1
	json_add_array mappings
	while read -r proto external internal; do
		[ -n "$proto" ] || continue
		if [ "$count" = 32 ]; then truncated=1; break; fi
		count=$((count + 1))
		json_add_object
		json_add_string protocol "$proto"
		json_add_int external "$external"
		json_add_int internal "$internal"
		json_close_object
	done <<-EOF
		$(printf '%s\n' "$rules" | LC_ALL=C awk -v address="$1" -f "$DATA/nat-mappings.awk")
	EOF
	json_close_array
	json_add_boolean mappings_truncated "$truncated"
}

nat_diagnostics() {
	local address selected client=''
	json_get_var address address
	client_ipv4 "$address" || { result invalid; return; }
	load_settings
	selected=$(normalize_clients "$client") || { result invalid; return; }
	case ",$selected," in *",$address,"*) ;; *) result inactive; return ;; esac
	json_init
	nat_route_status
	nat_mapping_status "$address"
	json_dump
}
