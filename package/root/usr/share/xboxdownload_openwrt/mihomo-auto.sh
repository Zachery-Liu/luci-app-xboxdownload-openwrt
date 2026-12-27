# Only allow the controller listener owned by the selected launcher process.
# Neither API addresses nor filesystem paths come from the LuCI request.
mh_listener() {
	local inode
	inode=$(awk -v port="$(printf '%04X' "$port")" '
		$4 == "0A" && $2 ~ ("^(00000000|0100007F|00000000000000000000000000000000):" port "$") { print $10 }
	' /proc/net/tcp /proc/net/tcp6 2>/dev/null)
	case "$inode" in ''|*[!0-9]*) return 1 ;; esac
	mh_uc listener "$proc/fd" "$inode"
}

mh_api() {
	local route=$1
	shift
	curl -q -fs --noproxy '*' --connect-timeout 2 --max-time 18 --max-filesize 16777216 \
		-H "@$work/header" "$@" "http://127.0.0.1:$port/$route"
}

mh_uc() {
	ucode "$DATA/mihomo-overlay.uc" "$1" "$work" "${2:-}" "${3:-}"
}

mh_verify() {
	mh_api providers/rules -o "$work/providers" && mh_api rules -o "$work/rules" &&
		mh_uc check "$1" "$2"
}

mh_load() {
	mh_listener && cmp -s "$profile" "$work/base" &&
		mh_uc payload "$1" > "$work/request" &&
		mh_api configs -X PUT -H 'Content-Type: application/json' --data-binary "@$work/request" -o /dev/null
}

mh_restore() {
	# A concurrent edit belongs to its author, never replace it from our backup.
	if [ "$changed" = 1 ]; then
		cmp -s "$file" "$work/staged" || return 1
		if [ "$state" = absent ]; then
			rm -f "$file" || return 1
		else
			mv -f "$backup" "$file" || return 1
		fi
	fi
	if [ "$loading" = 1 ]; then
		mh_load "$previous" && mh_verify "$before" "$oldcount" || return 1
	fi
}

mh_finish() {
	local rc=$?
	trap - EXIT INT TERM
	if [ "$rc" != 0 ]; then
		if ! mh_restore; then
			rc=12
		elif [ "$loading" = 1 ]; then
			rc=11
		fi
	fi
	[ -z "$backup" ] || rm -f "$backup"
	rm -rf "$work"
	exit "$rc"
}

# The launcher keeps its original profile. PUT /configs loads a memory-only
# overlay. Replaying the original payload removes the integration.
mh_transaction() (
	local core=$1 action=$2 home file state flag ready pair proc profile bin port work
	local oldcount=0 count before previous=base changed=0 loading=0 backup='' target
	umask 077
	case "$core" in openclash) bin=/etc/openclash/clash ;; nikki) bin=/usr/bin/mihomo ;; *) exit 1 ;; esac
	home=$(mihomo_home "$core") || exit 1
	file="$home/xboxdownload_openwrt.yaml"
	flag="$UPDATE_HISTORY/mihomo-$core"
	ready="$RUNDIR/mihomo/$core.ready"
	state=$(mihomo_file_state "$file")
	case "$state" in
		on|off) valid_mihomo_provider "$file" "$state" || exit 10 ;;
		absent) ;;
		*) exit 10 ;;
	esac
	case "$action" in
		off)
			# Earlier versions only mirrored the file for a manual rule.
			if [ ! -f "$flag" ]; then mirror_mihomo "$core" off; exit $?; fi
			target=base ;;
		on|check)
			[ "$action" != check ] || [ -f "$flag" ] || exit 0
			target=overlay ;;
		*) exit 1 ;;
	esac
	pair=$(mihomo_instances "$core")
	if [ -z "$pair" ] && [ "$action" = off ]; then
		# No live core retains the in-memory overlay.
		[ "$state" = absent ] || mirror_mihomo "$core" off || exit 1
		rm -f "$flag" "$ready"
		exit $?
	fi
	[ -n "$pair" ] && [ "$(printf '%s\n' "$pair" | wc -l)" -eq 1 ] || exit 13
	proc=${pair%%|*}
	profile=${pair#*|}
	case "$profile" in
		"$home/"*.yaml|"$home/"*.yml) [ "${profile%/*}" = "$home" ] || exit 13 ;;
		/tmp/*.yaml|/tmp/*.yml) ucode "$DATA/mihomo-overlay.uc" temporary "$proc" "$profile" || exit 13 ;;
		*) exit 13 ;;
	esac
	[ -f "$profile" ] && [ ! -L "$profile" ] &&
		[ "$(readlink -f "$bin")" = "$(readlink "$proc/exe")" ] || exit 13
	mkdir -p "$RUNDIR/mihomo" "$UPDATE_HISTORY" || exit 1
	work=$(mktemp -d "$RUNDIR/mihomo/.txn.XXXXXX") || exit 1
	trap mh_finish EXIT
	trap 'exit 1' INT TERM
	# Skip copying and parsing large profiles during routine health checks.
	if [ "$action" = check ] && [ "$state" = on ] && [ -f "$ready" ]; then
		oldcount=$(awk 'END { print NR-2 }' "$file")
		port=$(cat "$ready")
		case "$port" in
			''|*[!0-9]*) ;;
			*)
				if mh_listener && mh_uc credentials "$profile" &&
					[ "$(cat "$work/port")" = "$port" ] &&
					mh_api providers/rules -o "$work/providers" && mh_uc present '' "$oldcount"; then
					exit 0
				fi ;;
		esac
	fi
	cp "$profile" "$work/base" && mh_uc prepare || exit 10
	port=$(cat "$work/port")
	mh_listener && mh_api configs -o "$work/general" && mh_uc mode || exit 13
	if [ "$state" = on ]; then oldcount=$(awk 'END { print NR-2 }' "$file"); fi
	before=$(mh_verify before "$oldcount") || exit 10
	if [ "$before" = on ]; then
		[ -f "$flag" ] && [ "$state" = on ] || exit 10
		previous=overlay
	fi
	if [ "$target" = overlay ]; then
		[ -s "$RUNDIR/mihomo/selected.yaml" ] || exit 10
		count=$(awk 'END { print NR-1 }' "$RUNDIR/mihomo/selected.yaml")
		action=on
	else
		count=0
	fi
	if [ "$previous" != "$target" ]; then
		# Match the launcher's file policy, notably OpenClash's external UI.
		# Never source the environment or add the profile directory to SAFE_PATHS.
		SAFE_PATHS=$(mh_uc paths "$proc/environ") || exit 13
		export SAFE_PATHS
		"$bin" -t -d "$home" -f "$work/base" >/dev/null 2>&1 &&
			"$bin" -t -d "$home" -f "$work/overlay" >/dev/null 2>&1 || exit 10
	fi
	mh_listener && cmp -s "$profile" "$work/base" || exit 10
	if [ "$state" != absent ]; then
		backup=$(mktemp "$home/.xbox-backup.XXXXXX") && cp -p "$file" "$backup" || exit 1
		valid_mihomo_provider "$backup" "$state" || exit 10
	fi
	mirror_mihomo "$core" "$action" || exit 1
	changed=1
	cp "$file" "$work/staged" || exit 1
	if [ "$previous" != "$target" ]; then
		loading=1
		mh_load "$target" || exit 1
	fi
	mh_verify "$action" "$count" && cmp -s "$profile" "$work/base" || exit 1
	if [ "$action" = on ]; then
		touch "$flag" || exit 1
		printf '%s\n' "$port" > "$ready" || :
	else
		rm -f "$flag" || exit 1
		rm -f "$ready" || :
	fi
	exit 0
)

mh_reconcile() {
	local core
	for core in openclash nikki; do
		[ -f "$UPDATE_HISTORY/mihomo-$core" ] || continue
		if ! with_service_lock mh_transaction "$core" check >/dev/null 2>&1; then
			rm -f "$RUNDIR/mihomo/$core.ready"
		fi
	done
}
