#!/bin/sh
# Signed channel. This file is invoked via sh by rpcd and cron.
. /lib/functions.sh
. /usr/share/xboxdownload_openwrt/common.sh

active=0 previous=0 high=0
store=$UPDATE_HISTORY/rules
init=/etc/init.d/xboxdownload_openwrt
channel=https://raw.githubusercontent.com/Zachery-Liu/luci-app-xboxdownload-openwrt/rules-v2
crontab=/etc/crontabs/root
line="17 4 * * * /bin/sh $DATA/subscription.sh daily # xboxdownload-rules"
umask 077

schedule() (
	mkdir -p /etc/crontabs || exit 1
	tmp=$(mktemp /etc/crontabs/.xbox.XXXXXX) || exit 1
	trap 'rm -f "$tmp"' EXIT
	if [ -f "$crontab" ]; then
		awk -v line="$line" '$0 != line' "$crontab" > "$tmp" || exit 1
	fi
	if [ "$1" = on ]; then
		command -v openssl >/dev/null || exit 2
		/etc/init.d/cron running >/dev/null 2>&1 || exit 3
		echo "$line" >> "$tmp" || exit 1
	fi
	mv -f "$tmp" "$crontab" && /etc/init.d/cron reload >/dev/null 2>&1
)

download_rule() {
	curl -q -fsS --proto '=https' --connect-timeout 6 --max-time 18 --max-filesize "$2" \
		-o "$work/$1" "$channel/$1" && [ -s "$work/$1" ] && [ "$(wc -c < "$work/$1")" -le "$2" ]
}

verify_rule() {
	openssl dgst -sha256 -verify "$DATA/release-keys/xboxdownload-openwrt-release.pem" \
		-signature "$1/rules.sig" "$1/rules.txt" >/dev/null 2>&1
}

save_selection() {
	printf '%s %s %s\n' "$1" "$2" "$3" > "$store/selection.new" &&
		mv -f "$store/selection.new" "$store/selection"
}

activate() {
	local next=$1 highest=$2
	[ "$next" != "$active" ] || return 0
	save_selection "$next" "$active" "$highest" || return 1
	if [ -s "$RUNDIR/instance" ] && ! restart_and_wait "$init"; then
		save_selection "$active" "$previous" "$high" || return 1
		restart_and_wait "$init" || return 7
		return 6
	fi
	rm -f "$RUNDIR/app-sample-v2"
	# Keep only the current and previous verified generations.
	for dir in "$store"/v[0-9]*; do
		[ -d "$dir" ] || continue
		case "${dir##*/}" in "v$next"|"v$active") continue ;; esac
		rm -rf "$dir"
	done
}

same_payload() {
	local name a b
	for name in rules.txt rules.sig domains cdn-hosts samples direct version srv blocked; do
		if [ ! -e "$work/$name" ] && [ ! -e "$1/$name" ]; then continue; fi
		a=$(sha256sum "$work/$name") && b=$(sha256sum "$1/$name") || return 1
		[ "${a%% *}" = "${b%% *}" ] || return 1
	done
}

sync_rules() {
	local version
	command -v openssl >/dev/null || return 2
	work=$(mktemp -d "$RUNDIR/fetch.XXXXXX") || return 1
	trap 'rm -rf "$work"' EXIT
	download_rule rules.txt 65536 || return 4
	download_rule rules.sig 1024 || return 4
	verify_rule "$work" || return 5
	LC_ALL=C awk -v out="$work" -f "$DATA/rules.awk" "$work/rules.txt" || return 5
	read -r version < "$work/version" || return 5
	[ "$version" -ge "$high" ] || return 8
	if [ "$active" = "$version" ] && same_payload "$store/v$version"; then return 0; fi
	[ "$version" != "$active" ] || return 5
	if [ -d "$store/v$version" ]; then
		same_payload "$store/v$version" || return 5
	else
		staged=$(mktemp -d "$store/.new.XXXXXX") || return 1
		cp "$work"/* "$staged/" && mv "$staged" "$store/v$version" || { rm -rf "$staged"; return 1; }
	fi
	activate "$version" "$version"
}

transaction() (
	flock -n -s 8 && flock -n -x 6 || exit 9
	mkdir -p "$store" || exit 1
	rule_selection
	case "$1" in
		on|off) schedule "$1" ;;
		sync|daily) sync_rules ;;
		builtin) activate 0 "$high" ;;
		rollback)
			if [ "$previous" != 0 ]; then
				verify_rule "$store/v$previous" || exit 5
			fi
			activate "$previous" "$high" ;;
		*) exit 1 ;;
	esac
) 8>"$UPGRADE_LOCK" 6>"$CONFIG_LOCK"

report() {
	local auto=0 code=0 busy=0
	rule_selection
	grep -Fqx "$line" "$crontab" 2>/dev/null && auto=1
	if [ -f "$RUNDIR/subscription-result" ]; then read -r code < "$RUNDIR/subscription-result"; fi
	(flock -n -x 7) 7>"$RUNDIR/subscription.lock" || busy=1
	case "$code" in ''|*[!0-9]*) code=1 ;; esac
	printf '{"version":"%s","previous":"%s","auto":%s,"busy":%s,"code":%s}\n' "$active" "$previous" "$auto" "$busy" "$code"
}

execute() {
	local rc=0
	transaction "$1" || rc=$?
	echo "$rc" > "$RUNDIR/subscription-result"
	[ "$rc" = 0 ] || logger -t xboxdownload_openwrt "Rule update failed ($rc)"
	return "$rc"
}

mkdir -p "$RUNDIR" && chmod 0711 "$RUNDIR" || exit 1
case "$1" in
	status) report ;;
	daily)
		grep -Fqx "$line" "$crontab" 2>/dev/null || exit 0
		exec 7>"$RUNDIR/subscription.lock"
		flock -n -x 7 && execute daily ;;
	start)
		exec 7>"$RUNDIR/subscription.lock"
		if flock -n -x 7; then
			execute "$2" </dev/null >/dev/null 2>&1 &
		fi
		exec 7>&-
		report ;;
esac
