#!/bin/sh
set -eu

: "${OPENWRT_ROOTFS:?Set OPENWRT_ROOTFS to the OpenWrt rootfs archive}"
: "${APK_TOOL:?Set APK_TOOL to the host OpenWrt apk executable}"
: "${LEGACY_APK:?Set LEGACY_APK to the published Xbox Download Helper 1.3.2 APK}"
if [ "${1:-}" != isolated ]; then
	exec unshare -n -m -p -f --kill-child sh "$0" isolated
fi

lab=$(mktemp -d)
root="$lab/root"
cleanup() {
	if mountpoint -q "$root/proc"; then
		umount -l "$root/proc" || return 1
	fi
	rm -rf "$lab"
}
trap cleanup EXIT
source="$lab/source"
name=luci-app-xboxdownload-openwrt
version=1.3.3-r0
filename="$name-$version.apk"
mkdir -p "$root" "$lab/empty" "$source/docs/assets"
tar -xzf "$OPENWRT_ROOTFS" -C "$root"
mount -t proc proc "$root/proc"
mkdir -p "$root/tmp/run/ubus" "$root/tmp/lock"
[ -c "$root/dev/null" ] || mknod "$root/dev/null" c 1 3
[ -c "$root/dev/urandom" ] || mknod "$root/dev/urandom" c 1 9
chroot "$root" /sbin/ubusd &
for attempt in $(seq 1 25); do
	[ ! -S "$root/tmp/run/ubus/ubus.sock" ] || break
	sleep 0.2
done
router_ubus() {
	chroot "$root" ubus -t 5 "$@"
}
chroot "$root" /sbin/procd &
router_ubus wait_for service
chroot "$root" /sbin/logd -S 64 &
router_ubus wait_for log
chroot "$root" /etc/init.d/rpcd start
router_ubus wait_for session
ubus_path=$(chroot "$root" sh -c 'command -v ubus')
mv "$root$ubus_path" "$root$ubus_path.real"
cat > "$root$ubus_path" <<'EOF'
#!/bin/sh
case "$*" in
	'-t 1 -v list xboxdownload_openwrt')
		if [ -e /tmp/ubus-status-once ]; then
			rm /tmp/ubus-status-once
			exit 7
		fi
		;;
	'-t 1 list service'|'-t 1 wait_for service'|'-t 1 list')
		[ ! -e /tmp/ubus-probe-down ] || exit 1
		if [ -e /tmp/ubus-probe-once ]; then
			rm /tmp/ubus-probe-once
			exit 1
		fi
		;;
esac
exec "$0.real" "$@"
EOF
chmod +x "$root$ubus_path"
# Exercise the updater already installed on 1.3.2 devices.
cp -R package "$source/"
cp docs/assets/logo.svg "$source/docs/assets/"
mkdir "$lab/release-keys"
cp package/xboxdownload-openwrt-release.pem "$lab/release-keys/"
"$APK_TOOL" --keys-dir "$lab/release-keys" verify "$LEGACY_APK"
cp "$LEGACY_APK" "$root/tmp/installed.apk"
"$APK_TOOL" mkpkg --info name:curl --info version:999-r0 --info arch:noarch \
	--files "$lab/empty" --output "$root/tmp/curl-fixture.apk"
touch "$root/tmp/ubus-probe-once" "$root/tmp/ubus-status-once"
chroot "$root" apk add --no-network --allow-untrusted /tmp/curl-fixture.apk /tmp/installed.apk
chroot "$root" sh -c 'command -v flock' >/dev/null
if chroot "$root" apk --repositories-file /dev/null info -e flock; then
	echo 'The legacy fixture already has the flock package installed' >&2
	exit 1
fi
[ ! -e "$root/tmp/ubus-probe-once" ]
[ ! -e "$root/tmp/ubus-status-once" ]
router_ubus call xboxdownload_openwrt status '{}' >/dev/null
echo 'PASS: live installation registers RPC after a temporary ubus probe failure'

chroot "$root" uci set xboxdownload_openwrt.main.log_mode=all
chroot "$root" uci commit xboxdownload_openwrt

fixture_key="$source/package/xboxdownload-openwrt-release.pem"
openssl genpkey -algorithm RSA -out "$lab/key.pem" -pkeyopt rsa_keygen_bits:2048 2>"$lab/openssl.log"
openssl pkey -in "$lab/key.pem" -pubout -out "$fixture_key"
data=/usr/share/xboxdownload_openwrt
cp "$fixture_key" "$root$data/release-keys/"
sh "$source/package/build.sh" "$APK_TOOL" "$version"
unsigned="$source/dist/$filename"
cp "$unsigned" "$lab/$filename"
APK_SIGNING_KEY=$(cat "$lab/key.pem") sh "$source/package/sign-release.sh" "$APK_TOOL" "$lab/$filename"

# Keep GitHub release metadata and APK responses local. Exercise the real RPC worker, parser, and apk.
cat > "$root/usr/bin/curl" <<'EOF'
#!/bin/sh
while [ "$#" -gt 2 ]; do
	case "$1" in
		--output|-O) output=$2 ;;
		--progress-meter|--no-progress-meter) printf '%s\n' "$1" >> /tmp/download-meter ;;
	esac
	shift
done
[ "$1" = "$output" ] || exit 1
case "$2" in
	https://api.github.com/repos/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/latest)
		if [ -f /tmp/github-api-403 ]; then
			touch /tmp/github-api-requested
			echo 'HTTP 403: API rate limit exceeded' >&2
			exit 22
		fi
		cp /tmp/release.json "$output" ;;
	https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/latest/download/install-manifest.json)
		[ -f /tmp/install-manifest.json ] || exit 22
		cp /tmp/install-manifest.json "$output" ;;
	https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/download/v*/luci-app-xboxdownload-openwrt-*.apk)
		cp /tmp/remote.apk "$output" ;;
	https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/download/v*/xboxdownload-openwrt-release.pem)
		[ ! -f /tmp/key-source-unavailable ] || exit 28
		cp /tmp/remote.pem "$output" ;;
	https://cdn.jsdelivr.net/gh/Zachery-Liu/luci-app-xboxdownload-openwrt@main/package/xboxdownload-openwrt-release.pem)
		cp /tmp/remote.pem "$output" ;;
	*) exit 1 ;;
esac
EOF
chmod +x "$root/usr/bin/curl"

rpc() {
	router_ubus call xboxdownload_openwrt "$@"
}

release() {
	cp "$1" "$root/tmp/remote.apk"
	size=$(wc -c < "$1")
	printf '{"tag_name":"v%s","body":"## 更新内容\\n- 修复示例","draft":false,"prerelease":false,"assets":[{"name":"%s","size":%s,"digest":"sha256:%s","state":"uploaded"},{"name":"%s_%s_all.ipk","state":"uploaded"},{"name":"xboxdownload-openwrt-release.pem","state":"uploaded"}]}\n' \
		"${version%-r*}" "$filename" "$size" "$2" "$name" "$version" > "$root/tmp/release.json"
}

verify_phase() {
	expected=$1
	for attempt in $(seq 1 30); do
		if response=$(rpc update_status 2>/dev/null) &&
			printf '%s\n' "$response" | grep -Eq "\"phase\": *\"$expected\""; then return; fi
		[ "$attempt" != 30 ] || break
		sleep 1
	done
	printf 'Expected %s, got %s\n' "$expected" "$response" >&2
	exit 1
}

start() {
	rpc update_start "$(printf '{"version":"%s"}' "$version")" | grep -Eq '"error": *""'
}

mkdir -p "$root/lib/apk/meta"
printf '{}\n' > "$root/lib/apk/meta/xboxdownload.json"
rpc update_status | grep -Eq '"istore_managed": *true'
rpc update_check | grep -Eq '"error": *"istore"'
rpc update_start "$(printf '{"version":"%s"}' "$version")" | grep -Eq '"error": *"istore"'
rm "$root/lib/apk/meta/xboxdownload.json"

release "$unsigned" "$(printf '%064d' 0)"
check_response=$(rpc update_check)
printf '%s\n' "$check_response" | grep -Eq '"current": *"1\.3\.2-r0"'
printf '%s\n' "$check_response" | grep -Eq '"available": *true'
printf '%s\n' "$check_response" | grep -Fq '## 更新内容\n- 修复示例'
printf '%s\n' "$check_response" | grep -Eq '"checked_at": *"[1-9][0-9]*"'
rpc update_status | grep -Eq '"installed_at": *"[1-9][0-9]*"'
mv "$root/tmp/release.json" "$root/tmp/release-fixture.json"
printf '1\n' > "$root/etc/xboxdownload_openwrt/checked-at"
check_response=$(rpc update_check)
printf '%s\n' "$check_response" | grep -Eq '"error": *"network"'
printf '%s\n' "$check_response" | grep -Eq '"checked_at": *"[1-9][0-9]+"'
mv "$root/tmp/release-fixture.json" "$root/tmp/release.json"
start
verify_phase failed
printf '%s\n' "$response" | grep -Eq '"error": *"integrity"'
release "$unsigned" "$(sha256sum "$unsigned" | cut -d ' ' -f1)"
start
verify_phase failed
printf '%s\n' "$response" | grep -Eq '"error": *"signature"'
printf '%s\n' "$response" | grep -Eq '"log": *".*signature'
release "$lab/$filename" "$(sha256sum "$lab/$filename" | cut -d ' ' -f1)"
# A reload that returns success without re-registering the plugin must trigger a restart.
sed -i '/^reload_service() {/a\	[ ! -e /tmp/ignore-rpcd-reload ] || return 0' "$root/etc/init.d/rpcd"
touch "$root/tmp/ignore-rpcd-reload" "$root/tmp/ubus-probe-once" "$root/tmp/ubus-status-once"
previous_rpc=$(router_ubus -v list xboxdownload_openwrt | head -n 1)
start
verify_phase 'done'
rm "$root/tmp/ignore-rpcd-reload"
[ ! -e "$root/tmp/ubus-probe-once" ]
[ ! -e "$root/tmp/ubus-status-once" ]
[ "$(router_ubus -v list xboxdownload_openwrt | head -n 1)" != "$previous_rpc" ]
rpc status | grep -Eq '"stats":'
printf '%s\n' "$response" | grep -Eq '"current": *"1\.3\.3-r0"'
printf '%s\n' "$response" | grep -Fq 'Upgrading luci-app-xboxdownload-openwrt'
printf '%s\n' "$response" | grep -Fq 'RPC registration did not refresh. Restarting rpcd.'
[ "$(chroot "$root" uci get xboxdownload_openwrt.main.log_mode)" = all ]
rpc update_check | grep -Eq '"available": *false'
if chroot "$root" apk --repositories-file /dev/null info -e flock; then
	echo 'The legacy upgrade installed a separate flock package' >&2
	exit 1
fi
[ "$(chroot "$root" readlink -f /usr/bin/flock)" = /bin/busybox ]
echo 'PASS: the published 1.3.2 updater upgrades through LuCI RPC with BusyBox flock alone'
echo 'PASS: online update rejects bad hashes and unsigned APKs, installs a signed newer version and retains UCI settings'

# A successful but ineffective reload must also be recovered during removal.
touch "$root/tmp/ignore-rpcd-reload" "$root/tmp/ubus-probe-once"
if ! removal=$(chroot "$root" apk --repositories-file /dev/null --no-network del "$name" 2>&1); then
	printf '%s\n' "$removal" >&2
	exit 1
fi
printf '%s\n' "$removal" | grep -Fq 'RPC cleanup did not finish after reload. Restarting rpcd.'
rm "$root/tmp/ignore-rpcd-reload"
[ ! -e "$root/tmp/ubus-probe-once" ]
objects=$(router_ubus list)
printf '%s\n' "$objects" | grep -Fxq session
! printf '%s\n' "$objects" | grep -Fxq xboxdownload_openwrt
[ ! -e "$root/usr/libexec/rpcd/xboxdownload_openwrt" ]
echo 'PASS: uninstall clears the RPC registration when reload does not take effect'

# Simulate a 24.10 sysupgrade backup restored onto 25.12 without the old IPK files.
cp package/root/etc/config/xboxdownload_openwrt "$root/etc/config/"
chroot "$root" uci set xboxdownload_openwrt.main.log_mode=all
chroot "$root" uci set xboxdownload_openwrt.main.main_ip=93.184.216.70
chroot "$root" uci commit xboxdownload_openwrt
test ! -e "$root/usr/lib/opkg/status"

# Exercise fresh installation through the stock download tool entry point.
for file in "$root"/etc/apk/repositories.d/*.list "$root/etc/apk/repositories"; do
	[ ! -f "$file" ] || : > "$file"
done
mv -f "$root/usr/bin/curl" "$root/bin/uclient-fetch"
fixture_hash=$(sha256sum "$fixture_key" | cut -d ' ' -f1)
production_hash=$(sha256sum package/xboxdownload-openwrt-release.pem | cut -d ' ' -f1)
grep -Fxq "	key_hash=$production_hash" install.sh
sed "s/$production_hash/$fixture_hash/" install.sh > "$root/tmp/install.sh"
trusted_key="$root/etc/apk/keys/xboxdownload-openwrt-release.pem"
cp package/xboxdownload-openwrt-release.pem "$root/tmp/remote.pem"
if chroot "$root" sh /tmp/install.sh > "$lab/install.log" 2>&1; then
	echo 'The installer accepted a different key' >&2
	exit 1
fi
grep -Fq '项目公钥的 SHA-256 不匹配' "$lab/install.log"
grep -Fxq "[安装失败 · 下载并校验发布文件 $version]" "$lab/install.log"
[ ! -e "$trusted_key" ]
cp "$fixture_key" "$root/tmp/remote.pem"
release "$unsigned" "$(sha256sum "$unsigned" | cut -d ' ' -f1)"
if chroot "$root" sh /tmp/install.sh > "$lab/install.log" 2>&1; then
	echo 'The installer accepted an unsigned package' >&2
	exit 1
fi
grep -Fq 'APK 签名验证失败' "$lab/install.log"
[ ! -e "$trusted_key" ]
release "$lab/$filename" "$(sha256sum "$lab/$filename" | cut -d ' ' -f1)"
fixture_ipk="$lab/${name}_${version}_all.ipk"
printf '%s\n' 'Other package format' > "$fixture_ipk"
openssl dgst -sha256 -sign "$lab/key.pem" -out "$fixture_ipk.sig" "$fixture_ipk"
python3 package/release-manifest.py "v${version%-r*}" "$lab/$filename" "$fixture_ipk" "$fixture_key" > "$root/tmp/install-manifest.json"
touch "$root/tmp/github-api-403"
if chroot "$root" /bin/uclient-fetch -O /tmp/api.json \
	https://api.github.com/repos/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/latest > "$lab/api.log" 2>&1; then
	echo 'The API fixture did not return HTTP 403' >&2
	exit 1
fi
grep -Fq 'HTTP 403' "$lab/api.log"
rm "$root/tmp/github-api-requested"
mv "$root/usr/sbin/uhttpd" "$lab/uhttpd"
printf 'n\n' | chroot "$root" sh /tmp/install.sh > "$lab/install.log"
grep -Fq '已跳过安装 uhttpd' "$lab/install.log"
grep -Fq '暂时无法使用 HTTP 302' "$lab/install.log"
grep -Fq '节点加速（仅 DNS）' "$lab/install.log"
[ ! -e "$root/usr/sbin/uhttpd" ]
[ ! -e "$root/usr/sbin/nginx" ]
[ "$(chroot "$root" uci get xboxdownload_openwrt.main.mode)" = redirect ]
mv "$lab/uhttpd" "$root/usr/sbin/uhttpd"
grep -Fq '已读取 Release 安装清单' "$lab/install.log"
test ! -e "$root/tmp/github-api-requested"
grep -Fxq '  [通过] 下载工具 uclient-fetch' "$lab/install.log"
grep -Fxq "安装完成  $version" "$lab/install.log"
[ "$(chroot "$root" uci get xboxdownload_openwrt.main.log_mode)" = all ]
[ "$(chroot "$root" uci get xboxdownload_openwrt.main.main_ip)" = 93.184.216.70 ]
echo 'PASS: first installation on 25.12 selects APK and preserves the restored 24.10 configuration'
echo 'PASS: signed APK first install uses the fixed Release manifest when the GitHub API returns HTTP 403'
cp "$root/bin/uclient-fetch" "$root/usr/bin/curl"
touch "$root/tmp/key-source-unavailable"
chroot "$root" sh /tmp/install.sh > "$lab/install.log"
cat "$lab/install.log"
grep -Fxq '  [通过] 下载工具 curl' "$lab/install.log"
grep -Fxq '  [提示] Release 公钥下载失败，尝试 jsDelivr。' "$lab/install.log"
printf '%s\n' --no-progress-meter --no-progress-meter --no-progress-meter --progress-meter > "$lab/expected-meter"
cmp "$lab/expected-meter" "$root/tmp/download-meter"
grep -Fxq '  [通过] APK 项目签名' "$lab/install.log"
grep -Fxq '[5/5] 安装 APK' "$lab/install.log"
grep -Fq '自动模式将使用 uhttpd' "$lab/install.log"
grep -Fxq "安装完成  $version" "$lab/install.log"
cmp "$trusted_key" "$fixture_key"
rpc update_status | grep -Eq '"current": *"1\.3\.3-r0"'
echo 'PASS: first-install script checks the pinned key and installs a verified APK without curl or an existing project key'
rm "$root/tmp/github-api-403"

# A separate signing key models the router's trusted system repository.
mkdir -p "$lab/flock/usr/bin" "$root/tmp/feed"
ln -s ../../bin/busybox "$lab/flock/usr/bin/flock"
openssl genpkey -algorithm RSA -out "$lab/feed-key.pem" -pkeyopt rsa_keygen_bits:2048 2>>"$lab/openssl.log"
openssl pkey -in "$lab/feed-key.pem" -pubout -out "$root/etc/apk/keys/test-feed.pem"
"$APK_TOOL" mkpkg --info name:flock --info version:999-r0 --info arch:noarch \
	--info replaces:busybox --sign-key "$lab/feed-key.pem" --files "$lab/flock" \
	--output "$root/tmp/feed/flock-999-r0.apk"
"$APK_TOOL" mkndx --keys-dir "$root/etc/apk/keys" --sign-key "$lab/feed-key.pem" --output "$root/tmp/feed/packages.adb" \
	"$root/tmp/feed/flock-999-r0.apk"
feed_list="$root/etc/apk/repositories.d/test-flock.list"
printf '%s\n' 'file:///tmp/feed/packages.adb' > "$feed_list"

chroot "$root" apk --repositories-file /dev/null --no-network del "$name"
rm "$root/usr/bin/flock"
chroot "$root" sh /tmp/install.sh > "$lab/install.log" 2>&1 || { cat "$lab/install.log"; exit 1; }
grep -Fq '未找到 flock，正在从系统软件源安装' "$lab/install.log"
grep -Fxq "安装完成  $version" "$lab/install.log"
chroot "$root" apk --repositories-file /dev/null info -e flock
echo 'PASS: the installer obtains flock from the system repository when the command is missing'

chroot "$root" apk --repositories-file /dev/null --no-network del flock
rm -f "$root/usr/bin/flock"
version=1.3.4-r0
filename="$name-$version.apk"
sh "$source/package/build.sh" "$APK_TOOL" "$version"
APK_SIGNING_KEY=$(cat "$lab/key.pem") sh "$source/package/sign-release.sh" "$APK_TOOL" "$source/dist/$filename"
release "$source/dist/$filename" "$(sha256sum "$source/dist/$filename" | cut -d ' ' -f1)"
(
	flock -n -x 8
	rpc update_start "$(printf '{"version":"%s"}' "$version")" | grep -Eq '"error": *"busy"'
) 8>"$root/tmp/lock/xboxdownload_openwrt_upgrade.flock"
printf '%s\n' 'file:///tmp/unavailable-feed/packages.adb' > "$feed_list"
start
verify_phase failed
printf '%s\n' "$response" | grep -Eq '"error": *"install"'
printf '%s\n' "$response" | grep -Fq '无法从系统软件源安装可用的 flock。'
printf '%s\n' "$response" | grep -Eq '"current": *"1\.3\.3-r0"'
printf '%s\n' 'file:///tmp/feed/packages.adb' > "$feed_list"
start
verify_phase 'done'
printf '%s\n' "$response" | grep -Eq '"current": *"1\.3\.4-r0"'
chroot "$root" apk --repositories-file /dev/null info -e flock
echo 'PASS: with no flock command, the updater keeps its lock, reports a feed failure and retries successfully'

cp package/post-install package/post-deinstall "$root/tmp/"
touch "$root/tmp/ubus-probe-down"
for hook in post-install post-deinstall; do
	if chroot "$root" sh "/tmp/$hook" > "$lab/hook.log" 2>&1; then
		echo "$hook treated a persistent ubus error as an offline rootfs" >&2
		exit 1
	fi
	grep -Fq 'Could not reach procd over ubus' "$lab/hook.log"
done
echo 'PASS: package hooks report when ubus stays unavailable on a running system'
