#!/bin/sh
# Manage one named PassWall shunt rule. Never reload the proxy, select a
# different node, write global domain lists or commit other UCI changes.
. /usr/share/xboxdownload_openwrt/common.sh
. /usr/share/xboxdownload_openwrt/mihomo.sh
config=/etc/config/passwall
utils=/usr/lib/lua/luci/passwall
id=XboxDownloadOW
revision=
provider=$RUNDIR/mihomo/xbox.yaml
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
get() { pw get "passwall.$1"; }
clean_config() {
	local changes
	changes=$(uci -q changes passwall) && [ -z "$changes" ] &&
		[ ! -e /var/run/uci/passwall ] && [ ! -L "$config" ] &&
		cmp -s "$config" "$work/original"
}
valid_name() {
	case "$1" in ''|*[!A-Za-z0-9_]*) return 1 ;; esac
	[ "${#1}" -le 64 ]
}

# Only the global TCP shunt is eligible. Older PassWall uses tcp_node.
inspect_node() {
	local selected old type util
	selected=$(get '@global[0].node')
	old=$(get '@global[0].tcp_node')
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

# The fingerprint is for detecting subsequent edits, not for authentication.
fingerprint() {
	pw show "passwall.$id" > "$work/section" || return 1
	sed "/^passwall[.]${id}[.]xbox_digest=/d" "$work/section" | sha256sum | cut -d ' ' -f1
}

check_owner() {
	local previous links
	links=$(grep -E "^passwall[.][^.]+[.]$id=" "$work/show")
	if ! get "$id" >/dev/null; then
		[ -z "$links" ] || reply conflict
		return 0
	fi
	previous=$(get "$id.xbox_node")
	[ "${#previous}" -gt 0 ] && [ -n "$(get "$id.xbox_digest")" ] || reply conflict
	valid_name "$previous" && [ "$(get "$id")" = shunt_rules ] &&
		[ "$links" = "passwall.$previous.$id='_direct'" ] &&
		[ "$(get "$id.xbox_digest")" = "$(fingerprint)" ] || reply conflict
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
		pw delete "passwall.$1.$id" && pw delete "passwall.$id" || return 1
	fi
	pw -N export passwall > "$2" || return 1
	rm -f "$work/delta/passwall"
}

build_candidate() {
	local digest expected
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
	' "$work/original" > "$work/passwall" || return 1
	if [ -n "$node" ]; then
		expected=$(printf '%s\n' "$domains" | awk '{for(i=1;i<=NF;i++){gsub(/[.]/,"[.]",$i); print "regexp:^" $i "$"}}') || return 1
		[ -n "$expected" ] || return 1
		{
			printf "config shunt_rules '%s'\n" "$id"
			printf "\toption xbox_node '%s'\n" "$node"
			printf "\toption remarks 'XboxDownload OpenWrt'\n"
			[ -z "$group" ] || printf "\toption group '%s'\n" "$group"
			printf "\toption inbound 'tproxy'\n\toption network 'tcp'\n\toption port '80'\n"
			printf "\toption source '%s'\n" "$sources"
			printf "\toption domain_list '%s'\n" "$expected"
		} >> "$work/passwall" || return 1
		[ "$(get "$node.$id")" = _direct ] && [ "$(get "$id.source")" = "$sources" ] &&
			[ "$(get "$id.network")" = tcp ] && [ "$(get "$id.port")" = 80 ] &&
			[ "$(get "$id.inbound")" = tproxy ] && [ "$(get "$id.domain_list")" = "$expected" ] || return 1
		digest=$(fingerprint) && [ "${#digest}" = 64 ] || return 1
		printf "\toption xbox_digest '%s'\n" "$digest" >> "$work/passwall" || return 1
		[ "$(fingerprint)" = "$(get "$id.xbox_digest")" ] || return 1
	fi
	without_owned "$node" "$work/after" && cmp -s "$work/before" "$work/after"
}

case "$1" in status|apply|remove) ;; *) reply invalid ;; esac
[ -f "$config" ] || reply missing
exec 8>"$SERVICE_LOCK"
flock -n -x 8 || reply busy
work=$(mktemp -d /tmp/xbox-passwall.XXXXXX) || reply failed
trap 'rm -rf "$work"; [ -z "$candidate" ] || rm -f "$candidate"' EXIT
mkdir "$work/delta" && cp "$config" "$work/original" && cp "$config" "$work/passwall" || reply failed
clean_config || reply busy
pw show passwall > "$work/show" || reply failed
revision=$(sha256sum "$work/original" | cut -d ' ' -f1)
if [ -s "$provider" ]; then
	revision=$(printf '%s %s' "$revision" "$(sha256sum "$provider")" | sha256sum | cut -d ' ' -f1)
fi
[ "${#revision}" = 64 ] || reply failed
if [ "$1" != status ] && [ "$revision" != "${2:-}" ]; then reply stale; fi
check_owner
if [ "$1" = remove ]; then
	[ "$managed" = 1 ] || reply conflict
else
	inspect_node || reply unsupported
	[ -z "$owner" ] || [ "$node" = "$owner" ] || reply changed
	targets || reply inactive
	# Core DNS can derive domain-only DNS routes from shunt rules.
	if grep -Eq "[.](dns_mode|smartdns_dns_mode)='(xray|sing-box)'" "$work/show"; then reply dns; fi
	[ "$1" != status ] || reply ''
fi
build_candidate || reply failed
clean_config || reply busy
if ! cmp -s "$work/passwall" "$config"; then
	candidate=$(mktemp "${config%/*}/.xbox-passwall.XXXXXX") || reply failed
	cp -p "$config" "$candidate" && cat "$work/passwall" > "$candidate" &&
		cmp -s "$candidate" "$work/passwall" && clean_config &&
		mv -f "$candidate" "$config" || reply failed
fi
reply ''
