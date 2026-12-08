#!/bin/sh
set -eu

separator() {
	printf '%s\n' '============================================================'
}

step() {
	stage=$2
	printf '\n[%s] %s\n' "$1" "$stage"
}

status_label() {
	if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && [ -z "${NO_COLOR:-}" ]; then
		printf '\033[%sm%s\033[0m' "$1" "$2"
	else
		printf '%s' "$2"
	fi
}

passed() {
	printf '  '
	status_label 32 '[通过]'
	printf ' %s\n' "$*"
}

fail() {
	{
		printf '\n'
		status_label 31 "[安装失败 · $stage]"
		printf '\n%s\n' "$*"
		separator
	} >&2
	exit 1
}

download() (
	ulimit -f 4096
	if [ "$downloader" = curl ]; then
		meter=--no-progress-meter
		timeout=15
		case "$1" in *.apk|*.ipk) meter=--progress-meter; timeout=90 ;; esac
		curl -q --fail "$meter" --show-error --location --max-redirs 5 \
			--proto '=https' --proto-redir '=https' --connect-timeout 8 \
			--max-time "$timeout" --output "$1" "$2"
	else
		uclient-fetch --timeout=30 -O "$1" "$2"
	fi
)

hash_matches() {
	local actual
	actual=$(sha256sum < "$1") && [ "${actual%% *}" = "$2" ]
}

ipk_version() {
	LC_ALL=C opkg status "$name" 2>/dev/null | awk -v state="$1" '
		/^Version: / { version=$2 }
		/^Status: / && $NF == state { print version; exit }
	'
}

installed_version() {
	if [ "$manager" = opkg ]; then
		ipk_version installed
	else
		LC_ALL=C apk query --from installed --fields version "$name" 2>/dev/null | sed -n 's/^Version: //p'
	fi
}

newer_is_installed() {
	[ -n "$current" ] || return 1
	if [ "$manager" = opkg ]; then
		opkg compare-versions "$current" '>>' "$version"
	else
		[ "$(apk version -t "$current" "$version")" = '>' ]
	fi
}

detect_manager() {
	manager=
	if command -v apk >/dev/null 2>&1 && [ -s /lib/apk/db/installed ]; then
		manager=apk
	fi
	if command -v opkg >/dev/null 2>&1 && [ -s /usr/lib/opkg/status ]; then
		[ -z "$manager" ] || fail "发现两套包管理器的已安装记录，请到 $project_url/releases 手动下载适用的安装包。"
		manager=opkg
	fi
	[ -n "$manager" ] || fail "无法确定路由器使用的包管理器，请到 $project_url/releases 查看安装说明。"
}

verify_apk() {
	if ! signature=$(apk --keys-dir "$work/keys" verify "$artifact" 2>&1); then
		printf '%s\n' "$signature" >&2
		fail 'APK 签名验证失败。'
	fi
	info=$(LC_ALL=C apk --keys-dir "$work/keys" adbdump "$artifact") || fail '无法读取 APK 信息。'
	fields=$(printf '%s\n' "$info" | awk '
		/^info:$/ { inside=1; next }
		/^[^ ]/ { inside=0 }
		inside && /^  name: / { name=$2 }
		inside && /^  version: / { version=$2 }
		inside && /^  arch: / { arch=$2 }
		END { print name, version, arch }
	')
	[ "$fields" = "$name $version noarch" ] || fail 'APK 的包名、版本或架构与发布信息不一致。'
}

verify_ipk() {
	if ! command -v openssl >/dev/null 2>&1; then
		printf '%s\n' '  正在从路由器软件源安装验签工具 openssl-util'
		opkg update && opkg install openssl-util || fail '无法从路由器软件源安装 IPK 验签工具。'
		feeds_ready=1
	fi
	openssl dgst -sha256 -verify "$work/keys/$key" -signature "$work/ipk.sig" "$artifact" ||
		fail 'IPK 签名验证失败。'
	info=$(tar -xzOf "$artifact" ./control.tar.gz | tar -xzOf - ./control) || fail '无法读取 IPK 信息。'
	fields=$(printf '%s\n' "$info" | awk '
		/^Package: / { name=$2 }
		/^Version: / { version=$2 }
		/^Architecture: / { arch=$2 }
		END { print name, version, arch }
	')
	[ "$fields" = "$name $version all" ] || fail 'IPK 的包名、版本或架构与发布信息不一致。'
}

ipk_dependencies_installed() {
	local dependencies packages
	dependencies=$(printf '%s\n' "$info" | sed -n 's/^Depends: //p')
	# configure does not resolve dependencies. This IPK declares plain package names.
	packages=$(LC_ALL=C opkg status) || return 1
	printf '%s\n' "$packages" | awk -v dependencies="$dependencies" '
		BEGIN {
			RS = ""; FS = "\n"
			count = split(dependencies, required, / *, */)
		}
		/(^|\n)Status: [^\n]* installed(\n|$)/ {
			for (i = 1; i <= NF; i++) {
				if ($i ~ /^Package: /) available[substr($i, 10)] = 1
				if ($i !~ /^Provides: /) continue
				total = split(substr($i, 11), providers, / *, */)
				for (j = 1; j <= total; j++) {
					sub(/ .*/, "", providers[j])
					available[providers[j]] = 1
				}
			}
		}
		END {
			if (!count) exit 1
			for (i = 1; i <= count; i++) {
				if (required[i] ~ /^[a-zA-Z0-9.+_-]+$/ && (required[i] in available)) continue
				print "未确认已安装的依赖：" required[i]
				missing = 1
			}
			exit missing
		}
	'
}

ipk_can_configure() {
	tar -xzOf "$artifact" ./control.tar.gz | tar -xzOf - ./postinst > "$work/ipk-postinst" || return 1
	if ! cmp -s "$work/ipk-postinst" "/usr/lib/opkg/info/$name.postinst"; then
		printf '%s\n' '已解包的后置脚本与验签通过的 IPK 不一致。' >&2
		return 1
	fi
	ipk_dependencies_installed
}

install_ipk() {
	local pending
	pending=$(ipk_version unpacked)
	# opkg install can configure an already unpacked version without resolving its dependencies.
	if [ "$pending" != "$version" ]; then
		[ "$feeds_ready" = 1 ] || opkg update || fail '无法更新 opkg 软件源。'
		if opkg install "$artifact" && [ "$(ipk_version installed)" = "$version" ]; then
			ipk_dependencies_installed >&2 || fail '无法确认 IPK 依赖已安装，请先解决上方报错。'
			return 0
		fi
		pending=$(ipk_version unpacked)
		[ -n "$pending" ] || fail 'IPK 安装失败，请查看上方的 opkg 输出。'
	fi
	[ "$pending" = "$version" ] && ipk_can_configure >&2 ||
		fail "IPK 安装失败，版本 $pending 仍处于 unpacked。请先解决上方报错，再重新运行安装脚本。"
	printf '%s\n' "  版本 $version 已解包，正在重新配置"
	opkg configure "$name" && [ "$(ipk_version installed)" = "$version" ] ||
		fail 'IPK 重新配置失败，请查看上方的 opkg 输出。'
}

install_apk() {
	mkdir -p "$keys_dir" || fail '无法创建系统公钥目录。'
	if [ -e "$trusted_key" ] || [ -L "$trusted_key" ]; then
		hash_matches "$trusted_key" "$key_hash" || fail "现有公钥内容不同，请检查 $trusted_key。"
	else
		key_tmp=$(mktemp "$keys_dir/.xboxdownload-key.XXXXXX") || fail '无法写入项目公钥。'
		cp "$work/keys/$key" "$key_tmp" && chmod 0644 "$key_tmp" && mv -f "$key_tmp" "$trusted_key" ||
			fail '无法导入项目公钥。'
	fi
	if ! command -v flock >/dev/null 2>&1; then
		printf '%s\n' '  未找到 flock，正在从系统软件源安装'
		apk --wait 15 --update-cache add flock && command -v flock >/dev/null 2>&1 ||
			fail '无法从系统软件源安装可用的 flock，请查看上方的 apk 输出。'
	fi
	apk --wait 15 add "$artifact" || fail 'APK 安装失败，请查看上方的 apk 输出。'
}

install_main() {
	name=luci-app-xboxdownload-openwrt
	repo=Zachery-Liu/$name
	project_url="https://github.com/$repo"
	key=xboxdownload-openwrt-release.pem
	key_hash=254bc5e11df38adc01e958a0616b08609f56000cf226ead656f4b9cbc353ae40
	keys_dir=/etc/apk/keys
	trusted_key="$keys_dir/$key"

	separator
	printf '%s\n' 'Xbox 下载助手（OpenWrt）安装程序' '作者  Zachery Liu' "项目地址  $project_url"
	separator

	step 1/5 '检查安装环境'
	[ "$(id -u)" = 0 ] || fail '请在路由器上使用 root 执行。'
	passed '运行权限 root'
	[ -r /etc/openwrt_release ] && command -v jsonfilter >/dev/null 2>&1 || fail '请使用支持的 OpenWrt 固件。'
	detect_manager
	case "$manager" in
		apk) format=APK; prefix="$name-"; suffix=.apk; file_pattern="^$name-[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+\.apk$" ;;
		opkg) format=IPK; prefix="${name}_"; suffix=_all.ipk; file_pattern="^${name}_[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+_all\.ipk$" ;;
	esac
	passed "OpenWrt，包管理器 $manager"
	if command -v curl >/dev/null 2>&1; then
		downloader=curl
	elif command -v uclient-fetch >/dev/null 2>&1; then
		downloader=uclient-fetch
	else
		fail '需要 curl 或 uclient-fetch。'
	fi
	passed "下载工具 $downloader"

	umask 077
	work=$(mktemp -d /tmp/xboxdownload-install.XXXXXX) || fail '无法创建临时目录。'
	key_tmp=
	trap 'rm -rf "$work"; [ -z "$key_tmp" ] || rm -f "$key_tmp"' EXIT
	trap 'exit 1' HUP INT TERM
	mkdir "$work/keys" || fail '无法创建公钥临时目录。'
	passed '临时目录可写'

	step 2/5 '查询 GitHub 正式版本'
	metadata="$work/release.json"
	if download "$metadata" "$project_url/releases/latest/download/install-manifest.json" 2>/dev/null; then
		[ "$(jsonfilter -i "$metadata" -e '@.schema')" = 1 ] || fail '无法读取安装清单版本。'
		passed '已读取 Release 安装清单'
	else
		# Older releases do not include an installation manifest.
		download "$metadata" "https://api.github.com/repos/$repo/releases/latest" ||
			fail "无法获取 GitHub 发布信息，请前往 $project_url/releases 查看安装说明。"
	fi
	assets=$(jsonfilter -i "$metadata" -e '@.assets[@.state="uploaded"].name') ||
		fail '无法读取发布附件。'
	printf '%s\n' "$assets" | grep -Fxq "$key" ||
		fail '当前正式版本尚未提供签名安装包，请查看项目 Releases。'
	file=$(printf '%s\n' "$assets" | LC_ALL=C grep -E "$file_pattern") ||
		fail "当前正式版本没有 $format 安装包，请查看 $project_url/releases。"
	case "$file" in *[!A-Za-z0-9._-]*) fail '发布中存在多个安装包。' ;; esac
	if [ "$manager" = opkg ]; then
		printf '%s\n' "$assets" | grep -Fxq "$file.sig" || fail '当前 IPK 缺少项目签名。'
	fi
	version=${file#"$prefix"}
	version=${version%"$suffix"}
	tag=$(jsonfilter -i "$metadata" -e '@.tag_name') || fail '无法读取发布标签。'
	[ "$tag" = "v${version%-r*}" ] || [ "$tag" = "v$version" ] ||
		fail '发布标签与安装包版本不一致。'
	digest=$(jsonfilter -i "$metadata" -e "@.assets[@.name=\"$file\"].digest") ||
		fail '无法读取安装包校验值。'
	checksum=${digest#sha256:}
	case "$checksum" in ''|*[!0-9a-f]*) fail '安装包校验值有误。' ;; esac
	[ "${#checksum}" = 64 ] && [ "$digest" = "sha256:$checksum" ] ||
		fail '安装包校验值有误。'
	passed "发布标签 $tag 与安装包版本匹配"

	current=$(installed_version)
	if newer_is_installed; then
		printf '已安装较新的版本 %s。\n' "$current"
		separator
		return
	fi

	step 3/5 "下载并校验发布文件 $version"
	base="$project_url/releases/download/$tag"
	artifact="$work/$file"
	if ! download "$work/keys/$key" "$base/$key"; then
		printf '%s\n' '  [提示] Release 公钥下载失败，尝试 jsDelivr。'
		download "$work/keys/$key" "https://cdn.jsdelivr.net/gh/$repo@main/package/$key" ||
			fail '公钥下载失败。'
	fi
	hash_matches "$work/keys/$key" "$key_hash" || fail '项目公钥的 SHA-256 不匹配。'
	passed '项目公钥 SHA-256'
	printf '  正在下载 %s\n' "$file"
	download "$artifact" "$base/$file" || fail "$format 下载失败。"
	hash_matches "$artifact" "$checksum" || fail "$format 的 SHA-256 校验失败。"
	passed "$format 文件 SHA-256"

	step 4/5 '验证签名和软件包信息'
	feeds_ready=0
	if [ "$manager" = opkg ]; then
		download "$work/ipk.sig" "$base/$file.sig" || fail 'IPK 签名下载失败。'
		verify_ipk
	else
		verify_apk
	fi
	passed "$format 项目签名"
	passed '包名、版本和架构匹配'

	step 5/5 "安装 $format"
	if [ "$manager" = opkg ]; then
		install_ipk
	else
		install_apk
	fi
	[ "$(installed_version)" = "$version" ] || fail '无法确认已安装的版本。'
	passed "已核对安装版本 $version"

	printf '\n'
	separator
	printf '%s\n' "安装完成  $version" 'LuCI 入口  服务 → Xbox 下载助手' "使用文档  $project_url/wiki"
	[ "$manager" != opkg ] || printf '%s\n' '建议优先使用新版 OpenWrt。'
	separator
}

install_main
