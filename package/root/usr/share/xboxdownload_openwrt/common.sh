RUNDIR=/var/run/xboxdownload_openwrt
DATA=/usr/share/xboxdownload_openwrt
UPDATE_HISTORY=/etc/xboxdownload_openwrt
DNS_PORT=25353
HTTP_PORT=18080
# Keep device DNS ahead of the -105 prerouting chain used by some firmware builds.
DNS_NAT_PRIORITY=-110
HTTP_ADDRESS=192.0.0.8
DNS_ZONE=53953
# Consumed by the init script when generating nftables rules.
# shellcheck disable=SC2034
HTTP_ZONE=53980
HEALTH_HOST=xboxdownload-openwrt.invalid
HTTP_HEALTH_ERROR='Could not verify HTTP 302 redirects'
RULE_CLEANUP_ERROR='Could not remove interception rules'
SERVICE_LOCK=/var/lock/xboxdownload_openwrt_lifecycle.flock
# Consumed by supervise and rpcd respectively.
# shellcheck disable=SC2034
LISTENER_LOCK=/var/lock/xboxdownload_openwrt_listeners.flock
# shellcheck disable=SC2034
CONFIG_LOCK=/var/lock/xboxdownload_openwrt_config.flock
# shellcheck disable=SC2034
UPGRADE_LOCK=/var/lock/xboxdownload_openwrt_upgrade.flock
SERVICE_START_TIMEOUT=25
UPSTREAM_DIR="$RUNDIR/upstreams"
UPSTREAM_FILE="$UPSTREAM_DIR/default.conf"
UPSTREAM_STATE="$RUNDIR/upstream-state"
# Shared by the init script and supervisor.
# shellcheck disable=SC2034
HTTPS_ORIGINS="$RUNDIR/https-origins"
# shellcheck disable=SC2034
DNS_PROFILES="$RUNDIR/dns-profiles"
NODE_KEYS="main_ip legacy_ip global_ip app_ip ps_ip ns_ip ea_ip battle_ip main2_ip legacy2_ip"
LEGACY_IPV6_KEYS="ipv6_dns ipv6_block ipv6_block_ip ipv6_block_mac"
EXTRA_KEYS="upstream probe_domain global_ip app_ip ps_ip ns_ip ea_ip battle_ip mode deployment alias_start filter_aaaa dns_port http_port http_backend nginx_path log_mode log_path ipv6_devices device_routes paused_devices avoid_uu main2_ip legacy2_ip"
SETTINGS_KEYS="enabled client main_ip legacy_ip $EXTRA_KEYS"

rule_version_label() {
	TZ=CST-8 date -d "@$1" '+v%Y.%m.%d-%H%M%S'
}

rule_selection() {
	active=0 previous=0 high=0
	if [ -s "$UPDATE_HISTORY/rules/selection" ]; then
		read -r active previous high < "$UPDATE_HISTORY/rules/selection" || return 1
		case "$active$previous$high" in *[!0-9]*) active=0 previous=0 high=0; return 1 ;; esac
	fi
}

rule_generation() {
	local dir="$UPDATE_HISTORY/rules/v$1" header version extra
	[ -s "$dir/domains" ] && [ -s "$dir/samples" ] && [ -s "$dir/cdn-hosts" ] || return 1
	[ -s "$dir/rules.txt" ] && read -r header version extra 2>/dev/null < "$dir/rules.txt" || return 1
	[ "$version" = "$1" ] && [ -z "$extra" ] || return 1
	case "$header" in
		xbox-rules-v1) ;;
		xbox-rules-v2|xbox-rules-v3) [ -s "$dir/srv" ] && [ -f "$dir/blocked" ] || return 1 ;;
		*) return 1 ;;
	esac
	[ "$header" != xbox-rules-v3 ] || [ -s "$dir/accelerators" ] || return 1
	rule_schema=$header
}

# Keep the stored selection for recovery and the anti-rollback version check.
# rule_schema and rule_version are consumed by rpcd, diagnostics and subscription.sh.
# shellcheck disable=SC2034
select_rule_data() {
	RULE_DATA=$DATA
	rule_schema=
	rule_version=0
	rule_selection || return 1
	if [ "$active" != 0 ] && rule_generation "$active"; then
		RULE_DATA="$UPDATE_HISTORY/rules/v$active"
		rule_version=$active
	fi
}

select_rule_data || :

diagnostic_log() {
	if [ -n "$1" ]; then
		logger -t xboxdownload_openwrt "run=$1 event=$2 $3"
	else
		logger -t xboxdownload_openwrt "$3"
	fi
}

# Keep complete lines and the first cause, even when logread has rotated.
diagnostic_text() {
	LC_ALL=C awk '
		{
			gsub(/[\001-\010\013-\037\177]/, "")
			if (tolower($0) ~ /(authorization|cookie|password|passwd|secret|token|api[_-]?key|https?:\/\/[^ \/]+@)/)
				$0 = "[redacted]"
			gsub(/\?[^[:space:]]+/, "?[redacted]")
			if (bytes + length($0) + 1 > 6144) {
				print "[output truncated]"
				exit
			}
			print
			bytes += length($0) + 1
		}'
}

diagnostic_detail() {
	local path="$RUNDIR/diagnostic-${2:-detail}-$1"
	case "$1" in ''|*[!a-f0-9-]*) return 0 ;; esac
	[ "${#1}" -eq 36 ] && [ -s "$path" ] || return 0
	cat "$path"
}

diagnostic_report() {
	diagnostic_detail "$1"
	diagnostic_detail "$1" listener
}

record_diagnostic_detail() (
	local id=$1 temp kind=${3:-detail} path="$RUNDIR/diagnostic-${3:-detail}-$1"
	trap - EXIT
	case "$id" in ''|*[!a-f0-9-]*) return 0 ;; esac
	[ "${#id}" -eq 36 ] && [ -n "$2" ] || return 0
	flock -x 5 || return 1
	[ "$id" = "$(cat "$RUNDIR/diagnostic-current" 2>/dev/null)" ] || return 0
	# A respawn keeps the same startup ID. Retain the latest listener exit separately.
	[ "$kind" = listener ] || [ ! -s "$path" ] || return 0
	temp=$(mktemp "$RUNDIR/.diagnostic.XXXXXX") || return 1
	trap 'rm -f "$temp"' EXIT
	printf '%s\n' "$2" | diagnostic_text > "$temp" && mv -f "$temp" "$path"
) 5>"$RUNDIR/diagnostic.lock"

remember_diagnostic_run() (
	local scope=$1 id=$2 temp current failed file
	trap - EXIT
	flock -x 5 || return 1
	if [ "$scope" = failed ] && [ "$id" != "$(cat "$RUNDIR/diagnostic-current" 2>/dev/null)" ]; then
		return 0
	fi
	temp=$(mktemp "$RUNDIR/diagnostic-$scope.XXXXXX") || return 1
	if printf '%s\n' "$id" > "$temp" && mv -f "$temp" "$RUNDIR/diagnostic-$scope"; then
		current=$(cat "$RUNDIR/diagnostic-current" 2>/dev/null) || current=''
		failed=$(cat "$RUNDIR/diagnostic-failed" 2>/dev/null) || failed=''
		for file in "$RUNDIR"/diagnostic-detail-* "$RUNDIR"/diagnostic-listener-*; do
			[ -f "$file" ] || continue
			case "${file##*/}" in
				"diagnostic-detail-$current"|"diagnostic-detail-$failed"|"diagnostic-listener-$current"|"diagnostic-listener-$failed") continue ;;
			esac
			rm -f "$file"
		done
		return 0
	fi
	rm -f "$temp"
	return 1
) 5>"$RUNDIR/diagnostic.lock"

log_failed_start() {
	diagnostic_log "$1" failed "$2"
	[ -z "$1" ] || remember_diagnostic_run failed "$1" || :
}

router_uptime() {
	local uptime _rest
	read -r uptime _rest < /proc/uptime && printf '%s\n' "${uptime%%.*}"
}

read_stat() {
	local value
	value=$(cat "$RUNDIR/stat-$1" 2>/dev/null)
	case "$value" in ''|*[!0-9]*) value=0 ;; esac
	printf '%s\n' "$value"
}

increment_stat() (
	trap - EXIT
	flock -x 5 || exit 1
	value=$(read_stat "$1")
	printf '%s\n' "$((value + 1))" > "$RUNDIR/stat-$1.tmp" &&
		mv -f "$RUNDIR/stat-$1.tmp" "$RUNDIR/stat-$1"
) 5>"$RUNDIR/stat-$1.lock"

record_update_time() (
	umask 077
	mkdir -p "$UPDATE_HISTORY" || exit 1
	temp=$(mktemp "$UPDATE_HISTORY/.time.XXXXXX") || exit 1
	trap 'rm -f "$temp"' EXIT
	date +%s > "$temp" && mv -f "$temp" "$UPDATE_HISTORY/$1"
)

write_upstream() {
	local temp file=${2:-$UPSTREAM_FILE}
	temp=$(mktemp "$RUNDIR/upstream.XXXXXX") || return 1
	if printf 'nameserver %s\n' "$1" > "$temp" && chmod 0644 "$temp" && mv -f "$temp" "$file"; then
		return 0
	fi
	rm -f "$temp"
	return 1
}

address_check() {
	printf '%s\n' "$2" | LC_ALL=C awk -v check="$1" -v subnets="${lan_subnets:-}" -f "$DATA/addresses.awk"
}

ipv4() { address_check ipv4 "$1"; }
client_ipv4() { address_check unicast4 "$1"; }
public_ipv4() { address_check public4 "$1"; }

alias_pool() {
	LC_ALL=C awk -v check=pool -v first="${alias_start:-}" -v subnets="$lan_subnets" -v lan="$lan_ip" \
		-v clients="$client" -f "$DATA/addresses.awk" "$RULE_DATA/domains"
}

resolve_https_origins() (
	local previous=$1 resolver=$2 fallback=${3:-} work host alias old file
	work=$(mktemp -d "$RUNDIR/origins.XXXXXX") || exit 1
	trap 'rm -rf "$work"' EXIT
	local pool=/dev/null
	[ "${deployment:-gateway}" != aliases ] || pool="$RUNDIR/lan-pool"
	awk -v first="$HTTP_ADDRESS" -v pool="$pool" '
		FILENAME == ARGV[1] { old[$1] = $3; next }
		{
			ip = (FNR == 1 ? first : "198.19.83." FNR)
			if (pool != "/dev/null" && (getline ip < pool) != 1) exit 1
			print $1, ip, old[$1]
		}
	' "$previous" "$RULE_DATA/domains" > "$work/candidates" || exit 1
	detect_nslookup
	while read -r host alias old; do
		(
			origin=$(https_origin "$host" "$resolver")
			if [ -z "$origin" ] && [ -n "$fallback" ] && [ "$fallback" != "$resolver" ]; then
				origin=$(https_origin "$host" "$fallback")
			fi
			origin=${origin:-$old}
			[ -z "$origin" ] || printf '%s %s %s\n' "$host" "$alias" "$origin" > "$work/$alias"
		) &
	done < "$work/candidates"
	wait
	for file in "$work"/[0-9]*; do
		[ ! -f "$file" ] || cat "$file" || exit 1
	done
)

https_origin() {
	# An empty result lets the caller try its alternate resolver or cached origin.
	dns_public_ipv4 "$1." "$2" || :
}

write_https_elements() {
	local host alias origin
	while read -r host alias origin; do
		printf 'add element ip xboxdownload_openwrt https_aliases { %s }\n' "$alias"
		printf 'add element ip xboxdownload_openwrt https_origins { %s : %s }\n' "$alias" "$origin"
	done < "$1"
}

write_redirect_dns() (
	local port=$1 origins=$2 work
	work=$(mktemp -d "$RUNDIR/redirect-dns.XXXXXX") || exit 1
	trap 'rm -rf "$work"' EXIT
	awk -v hosts="$work/hosts" -v servers="$work/servers" '
		FILENAME == ARGV[1] { eligible[$1] = 1; next }
		$1 in eligible { print $2, $1 > hosts; print "server=/" $1 "/" > servers }
	' "$RUNDIR/redirect-domains.$port" "$origins" &&
		touch "$work/hosts" "$work/servers" &&
		chmod 0644 "$work/hosts" "$work/servers" &&
		mv -f "$work/hosts" "$RUNDIR/redirect-hosts.$port" &&
		mv -f "$work/servers" "$RUNDIR/redirect-servers.$port"
)

node_ip() {
	case "$1" in ''|*[!0-9a-fA-F.:]*) return 1 ;; esac
	address_check nodes "$1"
}

client_mac() {
	[ "$1" != 00:00:00:00:00:00 ] &&
		printf '%s\n' "$1" | LC_ALL=C grep -Eq '^[0-9a-fA-F][02468aAcCeE](:[0-9a-fA-F]{2}){5}$' &&
		[ "${#1}" = 17 ]
}

normalize_clients() {
	local addresses address chosen= count=0
	case "$1" in *[!0-9.,[:space:]]*) return 1 ;; esac
	addresses=$(printf '%s' "$1" | tr ',\t\r\n' '    ')
	for address in $addresses; do
		client_ipv4 "$address" || return 1
		case ",$chosen," in *",$address,"*) continue ;; esac
		count=$((count + 1))
		[ "$count" -le 8 ] || return 1
		chosen="${chosen:+$chosen,}$address"
	done
	printf '%s' "$chosen"
}

# Older signed generations have no accelerator records. Keep their built-in profile.
load_uu_profile() {
	local file="$RULE_DATA/accelerators" id
	[ -f "$file" ] || file="$DATA/accelerators"
	while read -r id uu_process uu_prefix uu_suffixes; do
		[ "$id" != uu ] || return 0
	done < "$file"
	return 1
}

uu_running() {
	load_uu_profile && pidof "$uu_process" >/dev/null 2>&1
}

# Only device tables indicate acceleration. The MAIN tables also exist at idle.
# Never pass a table name through to nft. Return canonical IPv4 addresses only.
uu_devices() {
	local tables
	load_uu_profile || return 1
	tables=$(nft list tables 2>/dev/null) || return 1
	case "$tables" in *"$uu_prefix"*) ;; *) return 0 ;; esac
	printf '%s\n' "$tables" | awk -v clients="${1:-}" -v prefix="$uu_prefix" -v suffixes="$uu_suffixes" '
		$1 == "table" && ($2 == "ip" || $2 == "ip6") && NF == 3 {
			if (index($3,prefix)!=1) next
			tail=substr($3,length(prefix)+1)
			pos=index(tail,"_")
			if (!pos || !index("," suffixes ",", "," substr(tail,pos) ",")) next
			ip=substr(tail,1,pos-1)
			if (split(ip,a,"[.]") != 4) next
			for (i=1;i<=4;i++) if (a[i] !~ /^(0|[1-9][0-9]*)$/ || length(a[i])>3 || a[i]>255) next
			if (clients && !index("," clients ",", "," ip ",")) next
			if (!seen[ip]++) { printf "%s%s", sep, ip; sep="," }
		}'
}

clients_without() {
	local address remaining=
	for address in $(printf '%s\n' "$1" | tr ',' ' '); do
		case ",$2," in *",$address,"*) continue ;; esac
		remaining="${remaining:+$remaining,}$address"
	done
	printf '%s' "$remaining"
}

normalize_paused_devices() {
	local paused
	paused=$(normalize_clients "$1") || return 1
	[ -z "$(clients_without "$paused" "$client")" ] || return 1
	printf '%s' "$paused"
}

all_devices_paused() {
	local saved paused
	saved=$(normalize_clients "$(uci -q get xboxdownload_openwrt.main.client)") || return 1
	paused=$(normalize_clients "$(uci -q get xboxdownload_openwrt.main.paused_devices)") || return 1
	[ -n "$saved" ] && [ -n "$paused" ] &&
		[ -z "$(clients_without "$saved" "$paused")" ] && [ -z "$(clients_without "$paused" "$saved")" ]
}

exclude_paused_devices() {
	[ -n "$paused_devices" ] || return 0
	client=$(clients_without "$client" "$paused_devices")
	ipv6_devices=$(printf '%s\n' "$ipv6_devices" | tr ',' '\n' | awk -F/ -v paused=",$paused_devices," '
		NF && !index(paused, "," $1 ",") { printf "%s%s", separator, $0; separator="," }')
}

legacy_ipv6_devices() {
	local mode=system ip addresses rows= matched=0
	case "$ipv6_dns:$ipv6_block" in
		1:0) mode=dns ;;
		0:1) mode=block ;;
		0:0) ;;
		*) return 1 ;;
	esac
	addresses=$(normalize_clients "$client") || return 1
	for ip in $(printf '%s' "$addresses" | tr ',' ' '); do
		if [ "$ip" = "$ipv6_block_ip" ] && [ "$mode" != system ]; then
			rows="${rows:+$rows,}$ip/$ipv6_block_mac/$mode"
			matched=1
		else
			rows="${rows:+$rows,}$ip//system"
		fi
	done
	if [ "$matched" = 0 ] && [ "$mode" != system ] && [ -n "$ipv6_block_ip$ipv6_block_mac" ]; then
		rows="${rows:+$rows,}$ipv6_block_ip/$ipv6_block_mac/$mode"
	fi
	printf '%s' "$rows"
}

normalize_ipv6_devices() {
	local row ip rest mac policy rows= seen_ips= seen_macs=
	case "$1" in
		*[!0-9A-Za-z.:/,]*|,*|*,|*,,*) printf ipv6_device; return 1 ;;
	esac
	[ "${#1}" -le 400 ] || { printf ipv6_device; return 1; }
	for row in $(printf '%s' "$1" | tr ',' ' '); do
		case "$row" in */*/*) ;; *) printf ipv6_device; return 1 ;; esac
		ip=${row%%/*}
		rest=${row#*/}
		mac=${rest%%/*}
		policy=${rest#*/}
		case ",$client," in *",$ip,"*) ;; *) printf ipv6_device; return 1 ;; esac
		[ -n "$ip" ] || { printf ipv6_device; return 1; }
		case ",$seen_ips," in *",$ip,"*) printf ipv6_device; return 1 ;; esac
		case "$policy" in dns|block|system) ;; *) printf ipv6_device; return 1 ;; esac
		if [ -n "$mac" ] || [ "$policy" != system ]; then
			client_mac "$mac" || { printf ipv6_device; return 1; }
			mac=$(printf '%s' "$mac" | tr 'a-f' 'A-F')
			case ",$seen_macs," in *",$mac,"*) printf ipv6_mac_duplicate; return 1 ;; esac
			seen_macs="${seen_macs:+$seen_macs,}$mac"
		fi
		seen_ips="${seen_ips:+$seen_ips,}$ip"
		rows="${rows:+$rows,}$ip/$mac/$policy"
	done
	printf '%s' "$rows"
}

ipv6_policy_macs() {
	printf '%s\n' "$ipv6_devices" | tr ',' '\n' | awk -F/ -v policy="$1" '
		$3 == policy { printf "%s%s", separator, $2; separator=", " }'
}

device_policy() {
	printf '%s\n' "$ipv6_devices" | tr ',' '\n' | awk -F/ -v ip="$1" '$1 == ip { print $3; exit }'
}

device_route() {
	printf '%s\n' "$device_routes" | tr ',' '\n' | awk -F/ -v ip="$1" '$1 == ip { print; exit }'
}

read_device_route() {
	local _route_ip
	# The caller reads these settings by key when validating or writing dnsmasq records.
	# shellcheck disable=SC2034
	IFS=/ read -r _route_ip filter_aaaa upstream main_ip legacy_ip global_ip app_ip ps_ip ns_ip ea_ip battle_ip main2_ip legacy2_ip <<-EOF
	$1
	EOF
}

valid_upstream() {
	case "$1" in
		'') return 0 ;;
		*:*) address_check global6 "$1" ;;
		*) client_ipv4 "$1" ;;
	esac
}

node_family_supported() {
	case "$1:$2" in main_ip:*:*|main2_ip:*:*|legacy_ip:*:*|legacy2_ip:*:*) return 1 ;; esac
}

validate_device_routes() (
	local ipv6_devices=$1 row address key value policy seen=
	case "$device_routes" in *[!0-9a-fA-F.:/,]*|,*|*,|*,,*) printf device_routes; exit 1 ;; esac
	[ "${#device_routes}" -le 4096 ] || { printf device_routes; exit 1; }
	for row in $(printf '%s\n' "$device_routes" | tr ',' ' '); do
		case "$(printf '%s\n' "$row" | awk -F/ '{ print NF }')" in
			11|13) ;;
			*) printf device_routes; exit 1 ;;
		esac
		address=${row%%/*}
		[ -n "$address" ] || { printf device_routes; exit 1; }
		case ",$client," in *",$address,"*) ;; *) printf device_routes; exit 1 ;; esac
		case ",$seen," in *",$address,"*) printf device_routes; exit 1 ;; esac
		seen="${seen:+$seen,}$address"
		read_device_route "$row"
		case "$filter_aaaa" in 0|1) ;; *) printf device_routes; exit 1 ;; esac
		valid_upstream "$upstream" || { printf upstream; exit 1; }
		policy=$(device_policy "$address")
		[ "$policy:$filter_aaaa" != dns:1 ] || { printf ipv6_filter; exit 1; }
		for key in $NODE_KEYS; do
			eval "value=\${$key}"
			[ -n "$value" ] || continue
			node_ip "$value" || { printf cdn; exit 1; }
			node_family_supported "$key" "$value" || { printf cdn_family; exit 1; }
			case "$value:$policy:$filter_aaaa" in
				*:*:block:*) printf ipv6_cdn; exit 1 ;;
				*:*:*:1) printf ipv6; exit 1 ;;
			esac
		done
	done
)

load_settings() {
	local key default
	config_load xboxdownload_openwrt
	config_get dns_nat_priority main dns_nat_priority "$DNS_NAT_PRIORITY"
	legacy_ipv6_config=0
	device_routes=
	for key in $SETTINGS_KEYS $LEGACY_IPV6_KEYS; do
		default=
		case "$key" in
			enabled|filter_aaaa|log_path|ipv6_dns|ipv6_block) default=0 ;;
			avoid_uu) default=1 ;;
			mode) default=redirect ;;
			deployment) default=gateway ;;
			dns_port) default=$DNS_PORT ;;
			http_port) default=$HTTP_PORT ;;
			http_backend) default=auto ;;
			log_mode) default=http ;;
			ipv6_devices) default=legacy ;;
		esac
		config_get "$key" main "$key" "$default"
	done
	# Retire the experimental relay without breaking its saved configurations.
	[ "$http_backend" != nginx-game ] || http_backend=nginx
	# Both missing options and the old "none" sentinel mean no secondary override.
	[ "${main2_ip:-}" != none ] || main2_ip=
	[ "${legacy2_ip:-}" != none ] || legacy2_ip=
	case "$ipv6_devices" in
		none) ipv6_devices= ;;
		legacy)
			legacy_ipv6_config=1
			ipv6_devices=$(legacy_ipv6_devices) || ipv6_devices=invalid
			;;
	esac
}

valid_listener_port() {
	case "$1" in
		[1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9])
			[ "$1" -ge 1024 ] && [ "$1" -le 65535 ] ;;
		*) return 1 ;;
	esac
}

valid_dns_nat_priority() {
	printf '%s\n' "$1" | LC_ALL=C awk '
		NR != 1 || $0 !~ /^(0|-?[1-9][0-9]*)$/ || ($0 + 0) < -199 || ($0 + 0) > 2147483647 { invalid=1 }
		END { exit (NR != 1 || invalid) }'
}

validate_settings() {
	local key value normalized saved
	case "$mode" in redirect|dns) ;; *) printf invalid; return 1 ;; esac
	case "${deployment:-gateway}" in gateway|shared|aliases) ;; *) printf deployment; return 1 ;; esac
	[ -z "${alias_start:-}" ] || client_ipv4 "$alias_start" || { printf alias_start; return 1; }
	case "${http_backend-auto}" in auto|uhttpd|nginx) ;; *) printf http_backend; return 1 ;; esac
	[ -z "${nginx_path:-}" ] || valid_nginx_path "$nginx_path" || { printf nginx_path; return 1; }
	case "$log_mode" in off|http|all) ;; *) printf invalid; return 1 ;; esac
	valid_listener_port "${dns_port-$DNS_PORT}" || { printf dns_port; return 1; }
	valid_listener_port "${http_port-$HTTP_PORT}" || { printf http_port; return 1; }
	if [ "$mode" = redirect ] && [ "${dns_port-$DNS_PORT}" = "${http_port-$HTTP_PORT}" ]; then
		printf listener_ports
		return 1
	fi
	case "${avoid_uu-1}" in 0|1) ;; *) printf invalid; return 1 ;; esac
	case "$enabled:$filter_aaaa:$log_path" in
		[01]:[01]:[01]) ;; *) printf invalid; return 1 ;;
	esac
	client=$(normalize_clients "$client") || { printf client; return 1; }
	[ "$enabled" = 0 ] || [ -n "$client" ] || { printf client; return 1; }
	if [ "$mode:${deployment:-gateway}" = redirect:aliases ] &&
		! alias_pool >/dev/null; then
		# A LAN renumbering must not prevent stopping the existing service.
		if [ "$enabled" = 1 ] || [ "${1:-}" = all ] ||
			[ "$(uci -q get xboxdownload_openwrt.main.alias_start)" != "$alias_start" ] ||
			[ "$(uci -q get xboxdownload_openwrt.main.deployment)" != aliases ]; then
			printf alias_start
			return 1
		fi
	fi
	normalize_paused_devices "$paused_devices" >/dev/null || { printf paused_devices; return 1; }
	validate_client_subnets "${1:-}" || return 1
	normalized=$(normalize_ipv6_devices "$ipv6_devices") || { printf '%s' "$normalized"; return 1; }
	valid_upstream "$upstream" || { printf upstream; return 1; }
	if [ -n "$probe_domain" ]; then
		local domain=${probe_domain%.}
		[ "${#domain}" -le 253 ] && printf '%s\n' "$domain" | LC_ALL=C awk -F. '
			NR != 1 || NF < 2 || $NF !~ /[A-Za-z]/ { bad = 1 }
			{ for (i = 1; i <= NF; i++) if (length($i) > 63 || $i !~ /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$/) bad = 1 }
			END { exit (NR != 1 || bad) }' || { printf probe_domain; return 1; }
	fi
	for key in $NODE_KEYS; do
		eval "value=\${$key}"
		[ -z "$value" ] && continue
		if ! node_family_supported "$key" "$value"; then
			# Preserve old settings during upgrade and stop. The resolver uses ordinary DNS for them.
			config_get saved main "$key" ''
			[ "$value" = "$saved" ] || { printf cdn_family; return 1; }
			continue
		fi
		saved=
		[ "$enabled" != 0 ] || config_get saved main "$key" ''
		if ! node_ip "$value"; then
			# Preserve an old address while disabled so the user can replace it or stop safely.
			[ "$value" = "$saved" ] && { ipv4 "$value" || address_check global6 "$value"; } ||
				{ printf cdn; return 1; }
		fi
		case "$value:$filter_aaaa" in *:*:1) printf ipv6; return 1 ;; esac
	done
	validate_device_routes "$normalized"
}

validate_client_subnets() {
	local saved checked=$client address
	if [ "$enabled" = 0 ] && [ "${1:-}" != all ]; then
		# An offline or renumbered LAN must still allow stopping and removing saved devices.
		config_get saved main client ''
		saved=$(normalize_clients "$saved")
		checked=
		for address in $(printf '%s' "$client" | tr ',' ' '); do
			case ",$saved," in *",$address,"*) continue ;; esac
			checked="${checked:+$checked,}$address"
		done
	fi
	[ -z "$checked" ] || validate_lan_addresses "$(printf '%s' "$checked" | tr ',' '\n')"
}

validate_lan_addresses() {
	address_check lan "$1" && return 0
	case "$?" in 2) printf lan_subnet ;; *) printf client_subnet ;; esac
	return 1
}

lan_network() {
	lan_subnets=
	network_get_subnets lan_subnets lan || lan_subnets=
	network_get_ipaddr lan_ip lan && network_get_device lan_dev lan &&
		ipv4 "$lan_ip" && [ -n "$lan_dev" ] &&
		case "$lan_dev" in *[!a-zA-Z0-9_.:-]*) false ;; *) true ;; esac
}

refresh_mihomo() {
	local core
	. "$DATA/mihomo.sh"
	publish_mihomo "${1:-}" || {
		diagnostic_log "${token:-}" event 'Could not update local Mihomo rules'
		publish_mihomo || return 0
	}
	for core in openclash nikki manual; do
		mirror_mihomo "$core" || diagnostic_log "${token:-}" event "Could not refresh $core provider"
	done
	return 0
}

with_service_lock() (
	trap - EXIT
	flock -x 8 && "$@"
) 8>"$SERVICE_LOCK"

service_ready() {
	[ -n "$1" ] && [ "$(cat "$RUNDIR/instance" 2>/dev/null)" = "$1" ] &&
		[ "$(cat "$RUNDIR/ready" 2>/dev/null)" = "$1" ] &&
		nft list chain ip xboxdownload_openwrt select_xbox >/dev/null 2>&1
}

service_stopped() {
	local rules
	[ ! -e "$RUNDIR/instance" ] && [ ! -e "$RUNDIR/ready" ] || return 1
	[ ! -e "$RUNDIR/owned-aliases" ] && [ ! -e "$RUNDIR/owned-ips" ] || return 1
	rules=$(nft list tables 2>/dev/null) || return 1
	! printf '%s\n' "$rules" | grep -Eq '^table (ip xboxdownload_openwrt|inet xboxdownload_openwrt_ipv6)$'
}

configured_service_ready() {
	if all_devices_paused; then service_stopped; else service_ready "$(cat "$RUNDIR/instance" 2>/dev/null)"; fi
}

restart_and_wait() {
	local init=$1 previous instance attempt=0
	if all_devices_paused; then
		"$init" stop && service_stopped
		return
	fi
	previous=$(cat "$RUNDIR/instance" 2>/dev/null)
	"$init" restart || return 1
	instance=$(cat "$RUNDIR/instance" 2>/dev/null)
	[ -n "$instance" ] && [ "$instance" != "$previous" ] || return 1
	while :; do
		service_ready "$instance" && return 0
		[ ! -s "$RUNDIR/error" ] && [ "$attempt" -lt "$SERVICE_START_TIMEOUT" ] || return 1
		[ "$(cat "$RUNDIR/instance" 2>/dev/null)" = "$instance" ] || return 1
		attempt=$((attempt + 1))
		sleep 1
	done
}

# Never delete an address solely because its IP falls in the configured range.
release_aliases() {
	local file="$RUNDIR/owned-aliases" list="$RUNDIR/owned-ips" dev label ip addresses detail
	[ -e "$file" ] || [ -e "$list" ] || return 0
	if [ ! -s "$file" ] || [ ! -s "$list" ]; then
		record_diagnostic_detail "${token:-}" 'LAN alias cleanup failed: owned-aliases or owned-ips is missing or empty. Input guards retained.' || :
		return 1
	fi
	read -r dev label < "$file" || return 1
	[ -n "$dev" ] && [ "$label" = "$dev:xb" ] || return 1
	addresses=$(ip -4 addr show) || return 1
	if [ -n "$addresses" ]; then
		while read -r ip; do
			if printf '%s\n' "$addresses" | awk -v ip="$ip/32" -v label="$label" \
				'$1 == "inet" && $2 == ip && $NF == label { ok=1 } END { exit !ok }'; then
				if ! detail=$(ip -4 addr del "$ip/32" dev "$dev" label "$label" 2>&1); then
					record_diagnostic_detail "${token:-}" "ip: failed to remove $ip/32 from $dev
$detail" || :
					return 1
				fi
			fi
		done < "$list" || return 1
	fi
	# A truncated list can omit an address still protected by the input guard.
	addresses=$(ip -4 addr show) || return 1
	if ! printf '%s\n' "$addresses" | awk -v label="$label" '$1 == "inet" && $NF == label { exit 1 }'; then
		record_diagnostic_detail "${token:-}" "LAN alias cleanup failed: addresses with label $label remain. Input guards retained." || :
		return 1
	fi
	rm -f "$file" "$list"
}

apply_nft_batch() {
	local detail rc
	detail=$(nft -f - 2>&1) && return 0
	rc=$?
	record_diagnostic_detail "${token:-}" "nftables ($1, exit $rc)
${detail:-No output}" || :
	return "$rc"
}

# If the generated bypass cannot be loaded, remove only interception hooks.
# Keep the live input guards, including the original pool of reserved addresses.
disable_interception() {
	local chains commands bypass="$RUNDIR/bypass.nft"
	# With incomplete ownership records, retain the original pool from the kernel.
	if [ -e "$RUNDIR/owned-aliases" ] || [ -e "$RUNDIR/owned-ips" ]; then
		[ -s "$RUNDIR/owned-aliases" ] && [ -s "$RUNDIR/owned-ips" ] || bypass=''
	fi
	if [ -s "$bypass" ] && nft -f "$bypass"; then
		return 0
	fi
	diagnostic_log "${token:-}" event 'Using live firewall guards to remove active interception chains'
	chains=$(nft list chains) || return 1
	commands=$(printf '%s\n' "$chains" | awk '
		$1 == "table" { table = $2 " " $3 }
		$1 == "chain" && table == "ip xboxdownload_openwrt" &&
			$2 ~ /^(request_zone|reply_zone|select_xbox|select_xbox_http|shared_input|side_return)$/ { remove() }
		$1 == "chain" && table == "inet xboxdownload_openwrt_ipv6" &&
			$2 ~ /^(dns6_request_zone|dns6_reply_zone|select_xbox_ipv6_dns|restrict_xbox_ipv6_dns|restrict_xbox_ipv6_forward)$/ { remove() }
		function remove() {
			print "flush chain", table, $2
			print "delete chain", table, $2
		}
	') || return 1
	[ -z "$commands" ] || printf '%s\n' "$commands" | apply_nft_batch 'remove interception chains'
}

clear_rules() {
	# Stop interception first, keeping the input guard until every alias is gone.
	if [ -e "$RUNDIR/owned-aliases" ] || [ -e "$RUNDIR/owned-ips" ]; then
		disable_interception || return 1
	fi
	refresh_mihomo
	release_aliases || return 1
	apply_nft_batch 'remove firewall tables' <<-'EOF'
		# The add/delete pair is atomic and also works on kernels without nft destroy.
		add table ip xboxdownload_openwrt
		delete table ip xboxdownload_openwrt
		add table inet xboxdownload_openwrt_ipv6
		delete table inet xboxdownload_openwrt_ipv6
	EOF
}
