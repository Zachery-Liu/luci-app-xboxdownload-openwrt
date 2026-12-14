#!/bin/sh
# Exercise only the installer prompt. No package manager or router files are needed.
set -eu
lab=$(mktemp -d)
trap 'rm -rf "$lab"' EXIT
sed -e '/^install_main$/d' -e 's|/usr/share/xboxdownload_openwrt/http-backend.sh|./http-backend.sh|g' \
	-e 's|/proc/net/|./net/|g' -e 's|/etc/|./etc/|g' \
	-e 's|/usr/sbin/uhttpd|./uhttpd|g' install.sh > "$lab/install.sh"
sed 's|/usr/sbin/uhttpd|./uhttpd|g' package/root/usr/share/xboxdownload_openwrt/http-backend.sh > "$lab/http-backend.sh"
(
	cd "$lab"
	cat >> http-backend.sh <<'HELPER'
resolve_nginx() { [ -x ./nginx ] && printf ./nginx; }
HELPER
	. ./install.sh
	pidof() { return 1; }
	mkdir -p net etc/init.d etc/config
	printf '%s\n' 'sl local_address rem_address st' '0: 0100007F:0050 00000000:0000 01' > net/tcp
	[ -z "$(web_listener_ports)" ]
	printf '%s\n' '1: 0100007F:0050 00000000:0000 0A' >> net/tcp
	[ "$(web_listener_ports)" = 80 ]
	printf '%s\n' 'sl local_address remote_address st' '0: 00000000000000000000000000000000:01BB 0:0 0A' > net/tcp6
	[ "$(web_listener_ports)" = '80、443' ]
	mode_fixture=redirect
	preference_fixture=auto
	feeds_ready=0
	manager=apk
	uci() {
		case "$3" in
			xboxdownload_openwrt.main.mode) printf '%s' "$mode_fixture" ;;
			xboxdownload_openwrt.main.http_backend) printf '%s' "$preference_fixture" ;;
			*) return 1 ;;
		esac
	}
	install_fixture() {
		printf '%s\n' "$*" >> calls
		[ "${failure:-}" != command ] || return 1
		[ "${failure:-}" != missing ] || return 0
		ln -s /bin/sh uhttpd
		printf '%s\n' '#!/bin/sh' 'echo "$1" >> actions' > etc/init.d/uhttpd
		chmod +x etc/init.d/uhttpd
	}
	apk() { install_fixture apk "$@"; }
	opkg() {
		if [ "$1" = update ]; then printf '%s\n' 'opkg update' >> calls; else install_fixture opkg "$@"; fi
	}
	check_report() {
		: > calls
		printf '%b' "$1" | report_http_backends > report
		grep -Fq "$2" report || { cat report; exit 1; }
		[ "$(cat calls)" = "${3:-}" ] || { cat calls; exit 1; }
	}
	check_report 'n\n' '已跳过安装 uhttpd'
	grep -Fq 'TCP 80、443 已被占用' report
	[ ! -e actions ]
	rm net/tcp
	check_report '' '未收到选择'
	grep -Fq '无法确认 TCP' report
	printf '%s\n' 'sl local_address rem_address st' > net/tcp
	[ "$(web_listener_ports)" = 443 ]
	rm net/tcp6
	check_report 'invalid\nN\n' '已跳过安装 uhttpd'
	grep -Fq '请按回车' report
	apk_call='apk --wait 15 --update-cache add uhttpd'
	failure='command'
	check_report 'Y\n' '未能安装或验证 uhttpd' "$apk_call"
	failure=missing
	check_report 'y\n' '未能安装或验证 uhttpd' "$apk_call"
	failure=
	mode_fixture=dns
	check_report '\n' '无需 HTTP 后端'
	mode_fixture=redirect
	check_report '\n' '已安装 uhttpd' "$apk_call"
	[ "$(cat actions)" = "$(printf 'stop\ndisable')" ]
	rm actions
	check_report '\n' '自动模式将使用 uhttpd'
	[ ! -e actions ]
	rm uhttpd etc/init.d/uhttpd
	printf '%s\n' '#!/bin/sh' 'echo "nginx version: nginx/1.28.3" >&2' > nginx
	chmod +x nginx
	check_report '\n' '自动模式将使用 nginx'
	printf '%s\n' 'echo "configure arguments: --without-http_rewrite_module" >&2' >> nginx
	manager=opkg
	check_report '\n' '已安装 uhttpd' 'opkg update
opkg install uhttpd'
	grep -Fq '缺少 HTTP rewrite 模块' report
	[ "$(cat actions)" = "$(printf 'stop\ndisable')" ]
	rm uhttpd etc/init.d/uhttpd actions
	touch etc/config/uhttpd
	feeds_ready=1
	preference_fixture=nginx
	check_report 'yes\n' '当前仍指定 nginx' 'opkg install uhttpd'
	grep -Fq '已有 uhttpd 服务或配置' report
	[ ! -e actions ]
)
echo 'PASS: optional uhttpd installation, skipped prompts, failures and existing backend preferences'
