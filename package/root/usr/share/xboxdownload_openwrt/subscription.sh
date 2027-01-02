#!/bin/sh
# Signed channel. This file is invoked via sh by rpcd and cron.
. /lib/functions.sh
. /usr/share/xboxdownload_openwrt/common.sh

active=0 previous=0 high=0
store=$UPDATE_HISTORY/rules
init=/etc/init.d/xboxdownload_openwrt
channel=https://raw.githubusercontent.com/Zachery-Liu/luci-app-xboxdownload-openwrt/rules-v3
crontab=/etc/crontabs/root
job="/bin/sh $DATA/subscription.sh daily # xboxdownload-rules"
line="0 4 * * * $job"
legacy="17 4 * * * $job"
umask 077

schedule() (
	mkdir -p /etc/crontabs || exit 1
	tmp=$(mktemp /etc/crontabs/.xbox.XXXXXX) || exit 1
	trap 'rm -f "$tmp"' EXIT
	if [ -f "$crontab" ]; then
		awk -v line="$line" -v legacy="$legacy" '$0 != line && $0 != legacy' "$crontab" > "$tmp" || exit 1
	fi
	if [ "$1" = on ]; then
		command -v openssl >/dev/null || exit 2
		/etc/init.d/cron running >/dev/null 2>&1 || exit 3
	fi
	if [ "$1" != off ]; then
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
	# Record successful activation, not the upstream publication or a no-op check.
	record_update_time rules/updated-at || logger -t xboxdownload_openwrt 'Could not record rule update time'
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
	for name in rules.txt rules.sig domains cdn-hosts samples direct version srv blocked accelerators; do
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
				rule_generation "$previous" && verify_rule "$store/v$previous" || exit 5
			fi
			activate "$previous" "$high" ;;
		*) exit 1 ;;
	esac
) 8>"$UPGRADE_LOCK" 6>"$CONFIG_LOCK"

report() {
	local now hour clock day auto=0 code=0 busy=0 damaged=0 version_label='' last='' next='' stamp minute=00
	select_rule_data
	if grep -Fqx "$line" "$crontab" 2>/dev/null; then
		auto=1
	elif grep -Fqx "$legacy" "$crontab" 2>/dev/null; then
		auto=1
		minute=17
	fi
	# select_rule_data sets the effective version in common.sh.
	# shellcheck disable=SC2154
	if [ "$active" != "$rule_version" ]; then
		damaged=1
	elif [ "$active" != 0 ]; then
		version_label=$(rule_version_label "$active")
	fi
	if [ -r "$store/updated-at" ]; then
		read -r stamp < "$store/updated-at"
		case "$stamp" in ''|*[!0-9]*) ;; *) last=$(date -d "@$stamp" '+%Y-%m-%d %H:%M') ;; esac
	fi
	if [ "$auto" = 1 ]; then
		# Pick tomorrow at noon in router time, including across DST changes.
		read -r now hour clock day <<EOF
$(date '+%s %H %H%M %Y-%m-%d')
EOF
		if [ "$clock" -lt "04$minute" ]; then
			next=$day
		else
			next=$(date -d "@$((now + (36 - ${hour#0}) * 3600))" '+%Y-%m-%d')
		fi
		next="$next 04:$minute"
	fi
	if [ -f "$RUNDIR/subscription-result" ]; then read -r code < "$RUNDIR/subscription-result"; fi
	(flock -n -x 7) 7>"$RUNDIR/subscription.lock" || busy=1
	case "$code" in ''|*[!0-9]*) code=1 ;; esac
	[ "${1:-}" != rejected ] || code=10
	printf '{"version":"%s","previous":"%s","auto":%s,"busy":%s,"code":%s,"damaged":%s,"version_label":"%s","last_update":"%s","next_check":"%s"}\n' "$active" "$previous" "$auto" "$busy" "$code" "$damaged" "$version_label" "$last" "$next"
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
	migrate)
		grep -Fqx "$legacy" "$crontab" 2>/dev/null || exit 0
		schedule migrate ;;
	daily)
		grep -Fqx "$line" "$crontab" 2>/dev/null || grep -Fqx "$legacy" "$crontab" 2>/dev/null || exit 0
		exec 7>"$RUNDIR/subscription.lock"
		flock -n -x 7 && execute daily ;;
	start)
		exec 7>"$RUNDIR/subscription.lock"
		if flock -n -x 7; then
			execute "$2" </dev/null >/dev/null 2>&1 &
		else
			exec 7>&-
			report rejected
			exit 0
		fi
		exec 7>&-
		report ;;
esac
