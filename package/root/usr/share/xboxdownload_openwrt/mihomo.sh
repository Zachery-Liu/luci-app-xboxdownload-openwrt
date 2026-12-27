# mihomo -t does not parse external provider contents. Accept only the exact
# subset we emit, including a single inert rule when interception is paused.
valid_mihomo_provider() {
	LC_ALL=C awk -v state="${2:-}" '
		function reject() { bad=1; exit 1 }
		state && NR==1 { if ($0 != "# xboxdownload_openwrt v1 " state) reject(); next }
		!header { if ($0 != "payload:") reject(); header=1; next }
		$0 == "  - \"AND,((NETWORK,TCP),(NETWORK,UDP))\"" { idle++; next }
		{
			if (++count > 48 || seen[$0]++ || length($0)>180) reject()
			if (!sub(/^  - "AND,[(][(]SRC-IP-CIDR,/, "")) reject()
			if (!sub(/[)][)]"$/, "")) reject()
			if (split($0, parts, "/32[)],[(]NETWORK,TCP[)],[(]DST-PORT,80[)],[(]DOMAIN,") != 2) reject()
			if (parts[2] !~ /^(assets[12]|dlassets2?|d[12])[.]xboxlive[.]cn$/) reject()
			if (split(parts[1], ip, "[.]") != 4) reject()
			for (j=1; j<=4; j++)
				if (ip[j] !~ /^(0|[1-9][0-9]*)$/ || length(ip[j]) > 3 || ip[j] > 255) reject()
			if (!clients[parts[1]]++ && ++devices > 8) reject()
			if (!targets[parts[2]]++) hosts++
		}
		END {
			if (bad || !header || (count ? idle || count != devices * hosts || state=="off" : idle != 1)) exit 1
		}' "$1"
}

# The private snapshot is shared by opt-in integrations. No launcher reads it directly.
publish_mihomo() (
	local dir="$RUNDIR/mihomo" tmp
	mkdir -p "$dir" && chmod 0755 "$dir" || exit 1
	tmp=$(mktemp "$dir/.rules.XXXXXX") || exit 1
	trap 'rm -f "$tmp"' EXIT
	# An empty provider can leave the previous rules cached. Emit a valid
	# impossible condition while stopped, paused or waiting for DNS.
	printf 'payload:\n' > "$tmp" || exit 1
	if [ -n "${1:-}" ]; then
		LC_ALL=C awk -v clients="$1" '
			BEGIN {
				n = split(clients, ips, ",")
				if (!n || n > 8) exit 1
				for (i = 1; i <= n; i++) {
					if (split(ips[i], octets, "[.]") != 4) exit 1
					for (j = 1; j <= 4; j++)
						if (octets[j] !~ /^(0|[1-9][0-9]*)$/ || length(octets[j]) > 3 || octets[j] > 255) exit 1
				}
			}
			NF == 2 && $2 ~ /^(assets[12]|dlassets2?|d[12])[.]xboxlive[.]cn$/ && !seen[$2]++ {
				for (i = 1; i <= n; i++)
					printf "  - \"AND,((SRC-IP-CIDR,%s/32),(NETWORK,TCP),(DST-PORT,80),(DOMAIN,%s))\"\n", ips[i], $2
				count++
			}
			END { if (!count) exit 1 }
		' "$RULE_DATA/domains" >> "$tmp" || exit 1
	else
		printf '%s\n' '  - "AND,((NETWORK,TCP),(NETWORK,UDP))"' >> "$tmp" || exit 1
	fi
	valid_mihomo_provider "$tmp" || exit 1
	if cmp -s "$tmp" "$dir/selected.yaml"; then exit 0; fi
	chmod 0644 "$tmp" && mv -f "$tmp" "$dir/selected.yaml"
)

# Mirroring is opt-in. Only update files bearing our ownership header in
# known core homes. Never use a process argument or RPC path as a destination.
mihomo_home() {
	case "$1" in
		openclash) printf /etc/openclash ;;
		nikki) printf /etc/nikki/run ;;
		*) return 1 ;;
	esac
}

mihomo_file_state() {
	local first
	if [ -L "$1" ]; then printf conflict
	elif [ ! -e "$1" ]; then printf absent
	elif [ -f "$1" ] && read -r first < "$1"; then
		case "$first" in
			'# xboxdownload_openwrt v1 on') printf on ;;
			'# xboxdownload_openwrt v1 off') printf off ;;
			*) printf conflict ;;
		esac
	else printf conflict
	fi
}

# Keep the private device snapshot separate from the opt-in public provider.
manual_mihomo() (
	local dir="$RUNDIR/mihomo" flag="$UPDATE_HISTORY/mihomo-local" tmp
	mkdir -p "$dir" || exit 1
	tmp=$(mktemp "$dir/.manual.XXXXXX") || exit 1
	trap 'rm -f "$tmp"' EXIT
	if [ "$1" = on ] || { [ "$1" = refresh ] && [ -f "$flag" ]; }; then
		cat "$dir/selected.yaml" > "$tmp" || exit 1
	else
		printf '%s\n' 'payload:' '  - "AND,((NETWORK,TCP),(NETWORK,UDP))"' > "$tmp" || exit 1
	fi
	valid_mihomo_provider "$tmp" && chmod 0644 "$tmp" || exit 1
	if ! cmp -s "$tmp" "$dir/xbox.yaml"; then mv -f "$tmp" "$dir/xbox.yaml" || exit 1; fi
	case "$1" in
		on) mkdir -p "$UPDATE_HISTORY" && touch "$flag" ;;
		off) rm -f "$flag" ;;
	esac
)

mirror_mihomo() (
	if [ "$1" = manual ]; then manual_mihomo "$2"; exit $?; fi
	local home file tmp state action=${2:-refresh}
	home=$(mihomo_home "$1") || exit 1
	file="$home/xboxdownload_openwrt.yaml"
	state=$(mihomo_file_state "$file")
	if [ "$action" = refresh ]; then
		[ "$state" = on ] || exit 0
		action=on
	fi
	[ "$state" != conflict ] && [ -d "$home" ] || exit 1
	tmp=$(mktemp "$home/.xboxdownload.XXXXXX") || exit 1
	trap 'rm -f "$tmp"' EXIT
	printf '# xboxdownload_openwrt v1 %s\n' "$action" > "$tmp" || exit 1
	if [ "$action" = on ]; then
		cat "$RUNDIR/mihomo/selected.yaml" >> "$tmp" || exit 1
	else
		printf '%s\n' 'payload:' '  - "AND,((NETWORK,TCP),(NETWORK,UDP))"' >> "$tmp" || exit 1
	fi
	valid_mihomo_provider "$tmp" "$action" || exit 1
	chmod 0644 "$tmp" || exit 1
	if [ "$state" = absent ]; then
		ln "$tmp" "$file" || exit 1
	elif ! cmp -s "$tmp" "$file"; then
		[ "$(mihomo_file_state "$file")" = "$state" ] && valid_mihomo_provider "$file" "$state" &&
			mv -f "$tmp" "$file" || exit 1
	fi
)

# Read only core path arguments. Do not expose command lines, URLs or secrets.
mihomo_instances() {
	local proc comm binary cwd args home file name
	for proc in /proc/[0-9]*; do
		{ IFS= read -r comm < "$proc/comm"; } 2>/dev/null || continue
		case "$comm" in *mihomo*|*clash*|*Clash*) ;; *) continue ;; esac
		binary=$(readlink "$proc/exe" 2>/dev/null) || continue
		case "${binary##*/}" in *mihomo*|clash|clash_meta*|clash-meta*|Clash.Meta*) ;; *) continue ;; esac
		cwd=$(readlink "$proc/cwd" 2>/dev/null) || continue
		args=$(tr '\000' '\n' < "$proc/cmdline" 2>/dev/null | awk -v cwd="$cwd" '
			function absolute(p) { return substr(p,1,1)=="/" ? p : cwd "/" p }
			/^--/ { sub(/^--/, "-") }
			/^-config(=|$)/ { inline=1; next }
			prev=="-d" { home=absolute($0); prev=""; next }
			prev=="-f" { file=absolute($0); prev=""; next }
			/^-d=/ { home=absolute(substr($0,4)) }
			/^-f=/ { file=absolute(substr($0,4)) }
			{ prev=$0 }
			END {
				sub(/\/+$/, "", home)
				if (inline || file==cwd "/-") file=""
				else if (!file && home) file=home "/config.yaml"
				if (home !~ /[[:cntrl:]]/ && file !~ /[[:cntrl:]]/) print home "|" file
			}')
		home=${args%%|*}
		file=${args#*|}
		case "$home" in
			/etc/openclash) name=openclash ;;
			/etc/nikki/run) name=nikki ;;
			*) name=mihomo ;;
		esac
		if [ -n "${1:-}" ]; then
			[ "$name" != "$1" ] || printf '%s|%s\n' "$proc" "$file"
			continue
		fi
		json_add_object ""
		json_add_string name "$name"
		json_add_string home "$home"
		json_add_string config "$file"
		if [ "$name" != mihomo ]; then
			json_add_string state "$(mihomo_file_state "$home/xboxdownload_openwrt.yaml")"
		fi
		json_close_object
	done
}

mihomo_status() {
	local count=0 core home
	json_init
	[ ! -f "$RUNDIR/mihomo/selected.yaml" ] || count=$(awk '/SRC-IP-CIDR/ {n++} END {print n+0}' "$RUNDIR/mihomo/selected.yaml")
	json_add_int count "$count"
	json_add_object synced
	for core in openclash nikki; do
		home=$(mihomo_home "$core")
		if [ -f "$UPDATE_HISTORY/mihomo-$core" ]; then
			json_add_string "$core" on
		else
			json_add_string "$core" "$(mihomo_file_state "$home/xboxdownload_openwrt.yaml")"
		fi
	done
	if [ -f "$UPDATE_HISTORY/mihomo-local" ]; then json_add_string manual on; else json_add_string manual off; fi
	json_close_object
	json_add_object automatic
	for core in openclash nikki; do
		if [ -f "$UPDATE_HISTORY/mihomo-$core" ]; then
			if [ -f "$RUNDIR/mihomo/$core.ready" ]; then json_add_string "$core" active
			else json_add_string "$core" pending; fi
		fi
	done
	json_close_object
	json_add_array instances
	mihomo_instances ''
	json_close_array
	json_dump
}
