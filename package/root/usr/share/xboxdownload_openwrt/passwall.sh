#!/bin/sh
# Manage one named PassWall shunt rule. Never select a
# different node, write global domain lists or commit other UCI changes.
. /usr/share/xboxdownload_openwrt/common.sh
. /usr/share/xboxdownload_openwrt/mihomo.sh
service=${3:-passwall}
case "$service" in passwall|passwall2) ;; *) exit 1 ;; esac
config=/etc/config/$service
utils=/usr/lib/lua/luci/$service
id=XboxDownloadOW
prefix=$UPDATE_HISTORY/xbox_$service
old_set=
new_set=
staged=
revision=
provider=$RUNDIR/mihomo/selected.yaml
managed=0
engine=
node=
owner=
sources=
domains=
group=
work=
candidate=
umask 077

reply() {
	printf '{"error":"%s","managed":%s,"engine":"%s","node":"%s","sources":"%s","domains":"%s","revision":"%s"}\n' \
		"$1" "$managed" "$engine" "$node" "$sources" "$domains" "$revision"
	exit 0
}

# All UCI operations, even deletes for the comparison, use private copies.
pw() { uci -q -c "$work" -P "$work/delta" "$@"; }
get() { pw get "$service.$1"; }
clean_config() {
	local changes
	changes=$(uci -q changes "$service") && [ -z "$changes" ] &&
		[ ! -e "/var/run/uci/$service" ] && [ ! -L "$config" ] &&
		cmp -s "$config" "${1:-$work/original}"
}
valid_name() {
	case "$1" in ''|*[!A-Za-z0-9_]*) return 1 ;; esac
	[ "${#1}" -le 64 ]
}

# Only the global TCP shunt is eligible. Older PassWall uses tcp_node.
inspect_node() {
	local selected old type util
	selected=$(get '@global[0].node')
	old=
	[ "$service" != passwall ] || old=$(get '@global[0].tcp_node')
	[ -z "$old" ] || [ -z "$selected" ] || [ "$old" = "$selected" ] || return 1
	selected=${selected:-$old}
	valid_name "$selected" && [ "$(get "$selected")" = nodes ] &&
		[ "$(get "$selected.protocol")" = _shunt ] || return 1
	type=$(get "$selected.type" | tr 'A-Z' 'a-z')
	case "$type" in xray|sing-box) ;; *) return 1 ;; esac
	node=$selected
	engine=$type
	group=$(get "$node.shunt_group")
	case "$group" in *[!a-zA-Z0-9_-]*) return 1 ;; esac
	util="$utils/util_$engine.lua"
	# Refuse generators that could silently drop a match condition.
	grep -Fq 'e.source' "$util" 2>/dev/null && grep -Fq 'tproxy' "$util" || return 1
	case "$engine" in
		xray) grep -Fq 'source = source' "$util" && grep -Fq 'e["network"]' "$util" &&
			grep -Fq 'e["port"]' "$util" ;;
		sing-box) grep -Fq 'rule.source_ip_cidr' "$util" && grep -Fq 'rule.network' "$util" &&
			grep -Fq 'rule.port' "$util" && grep -Fq 'regexp:' "$util" ;;
	esac
}

supports_local_set() {
	# Some older generators accept rule sets only in domain_list, which also
	# feeds DNS. Require the local JSON reader and the ip_list path itself.
	local util="$utils/util_sing-box.lua"
	grep -Fq 'rs_' "$util" && grep -Fq 'format = "source"' "$util" &&
		awk '
			/if e[.]ip_list then/ { ip=1 }
			ip && /parse_rule_set[(]w, true[)]/ { parsed=1 }
			ip && /rule[.]rule_set = #rule_set/ { if (parsed) ok=1; ip=parsed=0 }
			END { exit !ok }
		' "$util"
}

# The fingerprint is for detecting subsequent edits, not for authentication.
fingerprint() {
	pw show "$service.$id" > "$work/section" || return 1
	sed "/^${service}[.]${id}[.]xbox_digest=/d" "$work/section" | sha256sum | cut -d ' ' -f1
}

# Keep referenced files across service stops, upgrades and reboots. Publish
# each version before switching UCI so the previous config stays usable.
valid_set() {
	[ "${#1}" = 64 ] || return 1
	case "$1" in *[!0-9a-f]*) return 1 ;; esac
	[ ! -L "$UPDATE_HISTORY" ] && [ ! -L "${prefix}_$1.json" ] &&
		[ -f "${prefix}_$1.json" ] && [ "$(sha256sum "${prefix}_$1.json" | cut -d ' ' -f1)" = "$1" ]
}

prepare_set() {
	# targets() accepts only the complete device x domain matrix and checks
	# each domain against the Xbox allowlist before serializing it.
	printf '%s\n' "$domains" | awk '{
		printf "{\"version\":3,\"rules\":[{\"domain\":["
		for(i=1;i<=NF;i++) printf "%s\"%s\"", (i==1 ? "" : ","), $i
		print "]}]}"
	}' > "$work/set" || return 1
	new_set=$(sha256sum "$work/set" | cut -d ' ' -f1)
	[ "${#new_set}" = 64 ] && [ ! -L "$UPDATE_HISTORY" ] || return 1
	if [ -e "${prefix}_$new_set.json" ] || [ -L "${prefix}_$new_set.json" ]; then
		valid_set "$new_set" && cmp -s "$work/set" "${prefix}_$new_set.json"
		return
	fi
	mkdir -p "$UPDATE_HISTORY" || return 1
	staged=$(mktemp "$UPDATE_HISTORY/.sing-box.XXXXXX") || return 1
	cat "$work/set" > "$staged" && cmp -s "$work/set" "$staged" &&
		ln "$staged" "${prefix}_$new_set.json" && valid_set "$new_set"
}

discard_set() {
	# Never remove changed files or a version still referenced by UCI.
	[ -n "$1" ] && valid_set "$1" &&
		[ -f "$config" ] && [ ! -L "$config" ] || return 0
	grep -Fq "${prefix}_$1.json" "$config"
	[ "$?" != 1 ] || rm -f "${prefix}_$1.json"
}

# Xray ignores rule-set: entries. Keep an explicit non-routable IPv4
# destination so changing a node to Xray cannot produce a port-only rule.
set_reference() {
	printf 'rule-set:local:%s_%s.json\n0.0.0.0/32' "$prefix" "$1"
}

check_owner() {
	local previous links
	links=$(grep -E "^${service}[.][^.]+[.]$id=" "$work/show")
	if ! get "$id" >/dev/null; then
		[ -z "$links" ] || reply conflict
		return 0
	fi
	previous=$(get "$id.xbox_node")
	[ "${#previous}" -gt 0 ] && [ -n "$(get "$id.xbox_digest")" ] || reply conflict
	valid_name "$previous" && [ "$(get "$id")" = shunt_rules ] &&
		[ "$links" = "$service.$previous.$id='_direct'" ] &&
		[ "$(get "$id.xbox_digest")" = "$(fingerprint)" ] || reply conflict
	old_set=$(get "$id.xbox_rules")
	if [ -n "$old_set" ]; then
		valid_set "$old_set" && [ "$(get "$id.ip_list")" = "$(set_reference "$old_set")" ] || reply conflict
	fi
	owner=$previous
	managed=1
}

# Reuse the signed-domain and active-device snapshot. Anchored expressions
# keep PassWall's dnsmasq/ChinaDNS/SmartDNS helpers from adding global sets.
targets() {
	local snapshot="$work/provider"
	cp "$provider" "$snapshot" 2>/dev/null && valid_mihomo_provider "$snapshot" || return 1
	sources=$(awk -F, '/SRC-IP-CIDR/ && !seen[$3]++ {sub(/[)]$/, "", $3); printf "%s%s",sep,$3; sep=" "}' "$snapshot")
	domains=$(awk -F, '/SRC-IP-CIDR/ {sub(/[)][)]"$/, "", $9); if(!seen[$9]++) {printf "%s%s",sep,$9; sep=" "}}' "$snapshot")
	[ -n "$sources" ] && [ -n "$domains" ]
}

# Use the UCI parser to compare every original section/option and its order
# with the candidate after removing just our two additions.
without_owned() {
	if [ -n "$1" ]; then
		pw delete "$service.$1.$id" && pw delete "$service.$id" || return 1
	fi
	pw -N export "$service" > "$2" || return 1
	rm -f "$work/delta/$service"
}

build_candidate() {
	local digest expected field=domain_list
	without_owned "$owner" "$work/before" || return 1
	# Preserve comments, blank lines and formatting outside our own section.
	awk -v owner="$owner" -v node="$node" -v id="$id" '
		$1=="config" {
			name=$3; gsub(/["\047]/, "", name)
			skip=(owner!="" && $2=="shunt_rules" && name==id)
			current=name
			if (!skip && node!="" && $2=="nodes" && name==node) {
				print
				print "\toption " id " \047_direct\047"
				added++
				next
			}
		}
		skip { next }
		owner!="" && current==owner && $1=="option" && $2==id { next }
		{ print }
		END { if (node!="" && added!=1) exit 1 }
	' "$work/original" > "$work/$service" || return 1
	if [ -n "$node" ]; then
		if [ "$engine" = sing-box ]; then
			field=ip_list
			prepare_set || return 1
			expected=$(set_reference "$new_set")
		else
			expected=$(printf '%s\n' "$domains" | awk '{for(i=1;i<=NF;i++){gsub(/[.]/,"[.]",$i); print "regexp:^" $i "$"}}') || return 1
		fi
		[ -n "$expected" ] || return 1
		{
			printf "config shunt_rules '%s'\n" "$id"
			printf "\toption xbox_node '%s'\n" "$node"
			printf "\toption remarks 'XboxDownload OpenWrt'\n"
			[ -z "$group" ] || printf "\toption group '%s'\n" "$group"
			printf "\toption inbound 'tproxy'\n\toption network 'tcp'\n\toption port '80'\n"
			printf "\toption source '%s'\n" "$sources"
			printf "\toption %s '%s'\n" "$field" "$expected"
			[ -z "$new_set" ] || printf "\toption xbox_rules '%s'\n" "$new_set"
		} >> "$work/$service" || return 1
		[ "$(get "$node.$id")" = _direct ] && [ "$(get "$id.source")" = "$sources" ] &&
			[ "$(get "$id.network")" = tcp ] && [ "$(get "$id.port")" = 80 ] &&
			[ "$(get "$id.inbound")" = tproxy ] && [ "$(get "$id.$field")" = "$expected" ] || return 1
		digest=$(fingerprint) && [ "${#digest}" = 64 ] || return 1
		printf "\toption xbox_digest '%s'\n" "$digest" >> "$work/$service" || return 1
		[ "$(fingerprint)" = "$(get "$id.xbox_digest")" ] || return 1
	fi
	without_owned "$node" "$work/after" && cmp -s "$work/before" "$work/after"
}

runtime() {
	[ -z "$4" ] || valid_set "$4" || return 1
	ucode "$DATA/passwall-runtime.uc" "$engine" "$work" "$service" "$@" 2>/dev/null
}

restart_checked() {
	local pid attempt=0
	# PassWall launches long-lived children. Never let them inherit our locks.
	"/etc/init.d/$service" restart 6>&- 8>&- </dev/null >/dev/null 2>&1 || return 1
	while [ "$attempt" -lt 6 ]; do
		pid=$(runtime "$@") && [ -n "$pid" ] && {
			sleep 1
			[ "$(runtime "$@")" = "$pid" ] && return 0
		}
		attempt=$((attempt + 1))
		sleep 1
	done
	return 1
}

replace_config() {
	local from=$1 to=$2
	candidate=$(mktemp "${config%/*}/.xbox-passwall.XXXXXX") || return 1
	cp -p "$config" "$candidate" && cat "$to" > "$candidate" &&
		cmp -s "$candidate" "$to" && clean_config "$from" &&
		mv -f "$candidate" "$config"
}

restore_config() {
	replace_config "$work/$service" "$work/original" &&
		restart_checked restore "$old_sources" "$old_patterns" "$old_set" &&
		cmp -s "$config" "$work/original"
}

case "$1" in status|apply|remove) ;; *) reply invalid ;; esac
[ -f "$config" ] || reply missing
exec 8>"$SERVICE_LOCK"
flock -n -x 8 || reply busy
work=$(mktemp -d /tmp/xbox-passwall.XXXXXX) || reply failed
cleanup() {
	if [ -n "$staged" ]; then
		[ ! "$staged" -ef "${prefix}_$new_set.json" ] || discard_set "$new_set"
		rm -f "$staged"
	fi
	rm -rf "$work"
	[ -z "$candidate" ] || rm -f "$candidate"
}
trap cleanup EXIT
mkdir "$work/delta" && cp "$config" "$work/original" && cp "$config" "$work/$service" || reply failed
pw show "$service" > "$work/show" || reply malformed
clean_config || reply busy
revision=$(sha256sum "$work/original" | cut -d ' ' -f1)
if [ -s "$provider" ]; then
	revision=$(printf '%s %s' "$revision" "$(sha256sum "$provider")" | sha256sum | cut -d ' ' -f1)
fi
[ "${#revision}" = 64 ] || reply failed
if [ "$1" != status ] && [ "$revision" != "${2:-}" ]; then reply stale; fi
check_owner
old_sources=$(get "$id.source")
old_patterns=$(get "$id.domain_list")
enabled=$(get '@global[0].enabled')
if [ "$1" = remove ]; then
	[ "$managed" = 1 ] || reply conflict
	if [ "$enabled" = 1 ]; then
		inspect_node && [ "$node" = "$owner" ] || reply changed
		node=
	fi
else
	inspect_node || reply unsupported
	[ -z "$old_set" ] || [ "$engine" = sing-box ] || reply changed
	[ -z "$owner" ] || [ "$node" = "$owner" ] || reply changed
	targets || reply inactive
	# Core DNS can derive domain-only DNS routes from shunt rules.
	if [ "$engine" = sing-box ]; then
		# Older generators can drop an unknown rule-set, broadening the rule.
		supports_local_set || reply ruleset
	elif grep -Eq "[.](dns_mode|smartdns_dns_mode)='(xray|sing-box)'" "$work/show"; then reply dns; fi
	[ "$1" != status ] || reply ''
fi
if [ "$enabled" = 1 ]; then
	[ -x "/etc/init.d/$service" ] && runtime before "$old_sources" "$old_patterns" "$old_set" >/dev/null || reply stopped
elif [ "$1" = apply ]; then
	reply stopped
fi
build_candidate || reply failed
clean_config || reply busy
cmp -s "$config" "$work/$service" && reply ''
new_patterns=$(get "$id.domain_list")
replace_config "$work/original" "$work/$service" || reply failed
if [ "$enabled" = 1 ]; then
	trap 'trap - INT TERM HUP; restore_config && reply restored; reply rollback' INT TERM HUP
	if ! restart_checked after "$sources" "$new_patterns" "$new_set" || ! cmp -s "$config" "$work/$service"; then
		trap - INT TERM HUP
		restore_config && reply restored
		reply rollback
	fi
	trap - INT TERM HUP
fi
[ "$old_set" = "$new_set" ] || discard_set "$old_set"
reply ''
