#!/bin/sh
set -eu

: "${OPENWRT_ROOTFS:?Set OPENWRT_ROOTFS to the OpenWrt 24.10 rootfs archive}"
: "${IPK_TOOL:?Set IPK_TOOL to OpenWrt ipkg-build}"
[ "${3:-}" = isolated ] || exec unshare -n -m -p -f --kill-child sh "$0" "$1" "$2" isolated

lab=$(mktemp -d)
root="$lab/root"
trap 'umount "$root/proc" 2>/dev/null || true; rm -rf "$lab"' EXIT
name=luci-app-xboxdownload-openwrt
key=xboxdownload-openwrt-release.pem
asset=${2##*/}
version=${asset#"${name}_"}
version=${version%_all.ipk}
mkdir "$root"
tar -xzf "$OPENWRT_ROOTFS" -C "$root"
mount -t proc proc "$root/proc"
mkdir -p "$root/dev" "$root/tmp/run" "$root/tmp/lock" "$root/tmp/feed"
[ -c "$root/dev/null" ] || mknod "$root/dev/null" c 1 3
[ -c "$root/dev/urandom" ] || mknod "$root/dev/urandom" c 1 9

# Keep GitHub responses offline while using the real opkg installer and OpenSSL verifier.
cat > "$root/bin/uclient-fetch" <<'FETCH'
#!/bin/sh
while [ "$#" -gt 0 ]; do
	case "$1" in
		-O|--output) output=$2; shift ;;
		https://api.github.com/repos/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/latest)
			if [ -f /tmp/github-api-403 ]; then
				touch /tmp/github-api-requested
				echo 'HTTP 403: API rate limit exceeded' >&2
				exit 22
			fi
			exec cp /tmp/release.json "$output" ;;
		https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/latest/download/install-manifest.json)
			exec cp /tmp/install-manifest.json "$output" ;;
		https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/download/*)
			case "$1" in
				*.pem) source=/tmp/xboxdownload-openwrt-release.pem ;;
				*-compat_*.ipk.sig) source=/tmp/compat.sig ;;
				*-compat_*.ipk) source=/tmp/compat.ipk ;;
				*.ipk.sig) source=/tmp/remote.sig ;;
				*.ipk) source=/tmp/remote.ipk ;;
				*) exit 1 ;;
			esac
			exec cp "$source" "$output" ;;
	esac
	shift
done
exit 1
FETCH
chmod 0755 "$root/bin/uclient-fetch"

fixture_control() {
	mkdir -p "$lab/$1/CONTROL" "$lab/$1/usr/bin"
	cat > "$lab/$1/CONTROL/control" <<CONTROL
Package: $1
Version: 999-r0
Architecture: all
Installed-Size: 0
Description: Offline test dependency
CONTROL
}

fixture_control curl
cp "$root/bin/uclient-fetch" "$lab/curl/usr/bin/curl"
fixture_control flock
fixture_control openssl-util
fixture_control firewall
printf '%s\n' 'Provides: uci-firewall' 'Conflicts: firewall4' >> "$lab/firewall/CONTROL/control"
mkdir -p "$lab/firewall/etc/init.d"
printf '%s\n' 'Legacy firewall fixture' > "$lab/firewall/etc/init.d/firewall"
# The isolated OpenWrt root uses musl. Bundle the runner's OpenSSL with its own loader.
host_openssl=$(command -v openssl)
runtime="$lab/openssl-util/usr/lib/test-openssl"
mkdir -p "$runtime"
cp "$host_openssl" "$runtime/openssl"
ldd "$host_openssl" | awk '/=> \/[^ ]+/ { print $3 } /^[[:space:]]*\// { print $1 }' |
	while read -r library; do cp -L "$library" "$runtime/"; done
loader=$(basename "$(find "$runtime" -name 'ld-linux*.so.*' -print -quit)")
cat > "$lab/openssl-util/usr/bin/openssl" <<OPENSSL
#!/bin/sh
exec /usr/lib/test-openssl/$loader --library-path /usr/lib/test-openssl /usr/lib/test-openssl/openssl "\$@"
OPENSSL
chmod 0755 "$lab/openssl-util/usr/bin/openssl"

# The rootfs supplies the BusyBox flock applet. Its fixture supplies the package metadata.
# A signed local feed lets real opkg resolve the dependencies offline.
feed="$root/tmp/feed"
for package in curl flock openssl-util firewall; do "$IPK_TOOL" "$lab/$package" "$feed"; done
for file in "$feed"/*.ipk; do
	tar -xzOf "$file" ./control.tar.gz | tar -xzOf - ./control
	printf 'Filename: %s\nSize: %s\nSHA256sum: %s\n\n' "${file##*/}" \
		"$(wc -c < "$file")" "$(sha256sum < "$file" | cut -d ' ' -f 1)"
done > "$feed/Packages"
gzip -c "$feed/Packages" > "$feed/Packages.gz"
chroot "$root" usign -G -p /tmp/feed.pub -s /tmp/feed.key
chroot "$root" usign -S -m /tmp/feed/Packages -s /tmp/feed.key -x /tmp/feed/Packages.sig
fingerprint=$(chroot "$root" usign -F -p /tmp/feed.pub)
mkdir -p "$root/etc/opkg/keys"
cp "$root/tmp/feed.pub" "$root/etc/opkg/keys/$fingerprint"
for file in "$root"/etc/opkg/*.conf; do [ ! -f "$file" ] || : > "$file"; done
printf 'src/gz xbox_test file:///tmp/feed\n' > "$root/etc/opkg/customfeeds.conf"

# The bootstrap and installed updater use a test key in this isolated root.
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$lab/private.pem" 2>/dev/null
openssl pkey -in "$lab/private.pem" -pubout -out "$root/tmp/$key"
production_hash=$(sha256sum "package/$key" | cut -d ' ' -f 1)
fixture_hash=$(sha256sum "$root/tmp/$key" | cut -d ' ' -f 1)
sed "s/$production_hash/$fixture_hash/" install.sh > "$root/tmp/install.sh"

release() {
	local file=$1 selected=$2 target=$3 signature=${4:-signed} hash size ipk_data
	cp "$file" "$root/tmp/remote.ipk"
	openssl dgst -sha256 -sign "$lab/private.pem" -out "$root/tmp/remote.sig" "$file"
	hash=$(sha256sum < "$file" | cut -d ' ' -f 1)
	size=$(wc -c < "$file")
	ipk_data=
	if [ "$signature" != none ]; then
		ipk_data=$(printf ',{"name":"%s","state":"uploaded","size":%s,"digest":"sha256:%s"}' "$selected" "$size" "$hash")
	fi
	if [ "$signature" = signed ]; then
		ipk_data="$ipk_data$(printf ',{"name":"%s.sig","state":"uploaded"}' "$selected")"
	fi
	printf '{"tag_name":"v%s","draft":false,"prerelease":false,"body":"Release notes","assets":[{"name":"%s-%s.apk","state":"uploaded"},{"name":"%s","state":"uploaded"}%s]}\n' \
		"$target" "$name" "$target" "$key" "$ipk_data" > "$root/tmp/release.json"
}

rpc() {
	chroot "$root" /usr/libexec/rpcd/xboxdownload_openwrt call "$1"
}

field() {
	chroot "$root" jsonfilter -s "$reply" -e "@.$1"
}

wait_phase() {
	local expected=$1
	for _attempt in $(seq 1 50); do
		reply=$(rpc update_status </dev/null)
		[ "$(field phase)" = "$expected" ] && return
		sleep 0.2
	done
	printf 'Expected %s, got %s\n' "$expected" "$reply" >&2
	return 1
}

release "$1" "${name}_0.0.0-r0_all.ipk" 0.0.0-r0
fixture_apk="$lab/$name-0.0.0-r0.apk"
fixture_ipk="$lab/${name}_0.0.0-r0_all.ipk"
printf '%s\n' 'Other package format' > "$fixture_apk"
cp "$1" "$fixture_ipk"
cp "$root/tmp/remote.sig" "$fixture_ipk.sig"
python3 package/release-manifest.py v0.0.0-r0 "$fixture_apk" "$fixture_ipk" "$root/tmp/$key" > "$root/tmp/install-manifest.json"
touch "$root/tmp/github-api-403"
if chroot "$root" /bin/uclient-fetch -O /tmp/api.json \
	https://api.github.com/repos/Zachery-Liu/luci-app-xboxdownload-openwrt/releases/latest > "$lab/api.log" 2>&1; then
	echo 'The API fixture did not return HTTP 403' >&2
	exit 1
fi
grep -Fq 'HTTP 403' "$lab/api.log"
rm "$root/tmp/github-api-requested"
cp "$root/tmp/remote.sig" "$lab/valid.sig"
printf '%s\n' invalid > "$root/tmp/remote.sig"
if chroot "$root" sh /tmp/install.sh > "$lab/bootstrap.log" 2>&1; then
	echo 'Bootstrap accepted an invalid IPK signature' >&2
	exit 1
fi
grep -Fq 'IPK 签名验证失败' "$lab/bootstrap.log" || { cat "$lab/bootstrap.log"; exit 1; }
test ! -e "$root/usr/libexec/rpcd/xboxdownload_openwrt"
test ! -e "$root/usr/bin/curl"

cp "$lab/valid.sig" "$root/tmp/remote.sig"
chroot "$root" sh /tmp/install.sh > "$lab/bootstrap.log" 2>&1 || { cat "$lab/bootstrap.log"; exit 1; }
grep -Fq '安装完成  0.0.0-r0' "$lab/bootstrap.log"
grep -Fq '自动模式将使用 uhttpd' "$lab/bootstrap.log"
grep -Fq '已读取 Release 安装清单' "$lab/bootstrap.log"
test ! -e "$root/usr/lib/lua/luci/controller/xboxdownload_openwrt.lua"
test ! -e "$root/tmp/github-api-requested"
rm "$root/tmp/github-api-403"
echo 'PASS: signed IPK first install uses the fixed Release manifest when the GitHub API returns HTTP 403'
test -x "$root/usr/bin/curl"
test -x "$root/usr/bin/openssl"
chroot "$root" opkg status flock | grep -Eq '^Status: .* installed$'
test ! -e "$root/etc/apk/keys/$key"
[ "$(stat -c '%u:%g %a' "$root/etc/config/xboxdownload_openwrt")" = '0:0 644' ]
grep -Eq '^[1-9][0-9]+$' "$root/etc/xboxdownload_openwrt/installed-at"
[ -L "$root/etc/rc.d/S95xboxdownload_openwrt" ]
cp "$root/tmp/$key" "$root/usr/share/xboxdownload_openwrt/release-keys/$key"
chroot "$root" uci set xboxdownload_openwrt.main.log_mode=all
chroot "$root" uci commit xboxdownload_openwrt

python3 - "$root" "$name" <<'PY'
import fcntl
import json
from pathlib import Path
import subprocess
import sys

root, name = sys.argv[1:]
with (Path(root) / "tmp/lock/opkg.lock").open("a") as lock:
    fcntl.lockf(lock, fcntl.LOCK_EX)
    opkg = subprocess.run(["chroot", root, "opkg", "status", name], capture_output=True, timeout=3)
    assert opkg.returncode != 0, opkg.stdout
    command = ["chroot", root, "/usr/libexec/rpcd/xboxdownload_openwrt", "call", "update_status"]
    status = json.loads(subprocess.check_output(command, stdin=subprocess.DEVNULL, timeout=3))
    assert status["current"] == "0.0.0-r0", status
PY
echo 'PASS: IPK update status can be read while opkg holds its database lock'

release "$2" "$asset" "$version" unsigned
reply=$(rpc update_check </dev/null)
[ "$(field error)" = no_ipk_signature ]
release "$2" "$asset" "$version"
reply=$(rpc update_check </dev/null)
[ "$(field current)" = 0.0.0-r0 ]
[ "$(field package_format)" = ipk ]
[ "$(field available)" = true ]
[ "$(field latest)" = "$version" ]
[ "$(field asset)" = "$asset" ]
cp "$root/tmp/remote.sig" "$lab/valid.sig"
printf '%s\n' invalid > "$root/tmp/remote.sig"
reply=$(printf '{"version":"%s"}\n' "$version" | rpc update_start)
[ -z "$(field error)" ]
wait_phase failed
[ "$(field error)" = signature ]
[ "$(field current)" = 0.0.0-r0 ]

cp "$lab/valid.sig" "$root/tmp/remote.sig"
reply=$(printf '{"version":"%s"}\n' "$version" | rpc update_start)
[ -z "$(field error)" ]
wait_phase 'done'
[ "$(field current)" = "$version" ]
[ "$(chroot "$root" uci get xboxdownload_openwrt.main.log_mode)" = all ]
test -s "$root/etc/xboxdownload_openwrt/installed-at"
test -s "$root/etc/xboxdownload_openwrt/checked-at"
reply=$(rpc update_check </dev/null)
[ "$(field available)" = false ]
release "$2" "$asset" "$version" none
reply=$(rpc update_check </dev/null)
[ "$(field error)" = no_ipk ]

chroot "$root" nft add table ip xboxdownload_openwrt
chroot "$root" nft add table inet xboxdownload_openwrt_ipv6
chroot "$root" opkg remove "$name"
test ! -e "$root/usr/libexec/rpcd/xboxdownload_openwrt"
test ! -e "$root/etc/xboxdownload_openwrt/installed-at"
rules=$(chroot "$root" nft list tables)
if printf '%s\n' "$rules" | grep -Fq xboxdownload_openwrt; then
	echo 'IPK removal left Xbox Download firewall rules behind' >&2
	exit 1
fi
echo 'PASS: OpenWrt 24.10 verifies first install and upgrade, installs dependencies, preserves settings, and removes firewall rules'

# Model the legacy firewall conflict in the isolated root while keeping the real nftables provider.
chroot "$root" opkg --force-depends remove firewall4
chroot "$root" opkg install firewall
chroot "$root" opkg status firewall | grep -Eq '^Status: .* installed$'
chroot "$root" opkg status nftables-json | grep -Eq '^Status: .* installed$'
chroot "$root" nft --version
config="$root/etc/config/xboxdownload_openwrt"
cp "$config" "$lab/saved-config"
printf '%s\n' 'invalid uci statement' > "$config"
release "$2" "$asset" "$version"
rm "$root/tmp/install-manifest.json"
if chroot "$root" sh /tmp/install.sh > "$lab/recovery.log" 2>&1; then
	echo 'A broken configuration was accepted during IPK installation' >&2
	exit 1
fi
grep -Fq 'Could not read the main section of the Xbox Download UCI configuration.' "$lab/recovery.log"
chroot "$root" opkg status "$name" | grep -Eq '^Status: .* unpacked$'

# A signed, partially configured package must not be configured while a dependency is absent.
cp "$lab/saved-config" "$config"
chroot "$root" opkg --force-depends remove flock
mv "$feed/flock_999-r0_all.ipk" "$lab/flock_999-r0_all.ipk"
chroot "$root" sh -c 'command -v flock' >/dev/null
if chroot "$root" sh /tmp/install.sh > "$lab/recovery.log" 2>&1; then
	cat "$lab/recovery.log" >&2
	echo 'An IPK with a missing dependency was accepted' >&2
	exit 1
fi
grep -Fq '仍处于 unpacked' "$lab/recovery.log"
grep -Fq '未确认已安装的依赖：flock' "$lab/recovery.log"
chroot "$root" opkg status "$name" | grep -Eq '^Status: .* unpacked$'
if grep -Eq '正在重新配置|安装完成' "$lab/recovery.log"; then
	echo 'The installer retried configuration before the dependency was installed' >&2
	exit 1
fi
# Installing flock also retries pending packages. Keep the plugin unpacked until the bootstrap retry.
printf '%s\n' 'invalid uci statement' > "$config"
mv "$lab/flock_999-r0_all.ipk" "$feed/flock_999-r0_all.ipk"
chroot "$root" opkg install flock > "$lab/flock.log" 2>&1 ||
	grep -Fq 'Could not read the main section of the Xbox Download UCI configuration.' "$lab/flock.log"
chroot "$root" opkg status flock | grep -Eq '^Status: .* installed$'
chroot "$root" opkg status "$name" | grep -Eq '^Status: .* unpacked$'
cp "$lab/saved-config" "$config"
cat >> "$root/lib/functions/network.sh" <<'EOF'
network_get_ipaddr() { export "$1=192.0.2.1"; }
network_get_device() { export "$1=lo"; }
network_get_subnets() { export "$1=192.0.2.1/24"; }
EOF
chroot "$root" uci batch <<'EOF'
set xboxdownload_openwrt.main.enabled=1
set xboxdownload_openwrt.main.client=
commit xboxdownload_openwrt
EOF
chroot "$root" sh /tmp/install.sh > "$lab/recovery.log" 2>&1 || { cat "$lab/recovery.log"; exit 1; }
grep -Fq "版本 $version 已解包，正在重新配置" "$lab/recovery.log"
grep -Fq 'Invalid settings: client. Correct the selected device addresses in LuCI.' "$lab/recovery.log"
grep -Fq "安装完成  $version" "$lab/recovery.log"
chroot "$root" opkg status "$name" | grep -Eq '^Status: .* installed$'
reply=$(rpc status </dev/null)
[ "$(field running)" = false ]
[ "$(field error)" = 'Invalid settings: client' ]
if chroot "$root" opkg status firewall4 | grep -Eq '^Status: .* installed$'; then
	echo 'The IPK brought firewall4 back into the legacy firewall fixture' >&2
	exit 1
fi
grep -Fxq 'Legacy firewall fixture' "$root/etc/init.d/firewall"
chroot "$root" opkg remove "$name"
echo 'PASS: IPK recovery waits for dependencies and leaves invalid devices editable in LuCI without replacing the legacy firewall'

# Model a Lua dispatcher with a residual menu.d directory (Flippy). Only
# firmware missing the native browser modules needs the extra package.
compat="$(dirname "$2")/$name-compat_${version}_all.ipk"
test -s "$compat"
mkdir -p "$root/usr/lib/lua/luci"
touch "$root/usr/lib/lua/luci/dispatcher.lua"
mv "$root/www/luci-static/resources/luci.js" "$lab/luci.js"
cp "$compat" "$root/tmp/compat.ipk"
openssl dgst -sha256 -sign "$lab/private.pem" -out "$lab/compat.sig" "$compat"
cp "$2" "$lab/$asset"
cp "$root/tmp/remote.sig" "$lab/$asset.sig"
cp "$compat" "$lab/${compat##*/}"
cp "$lab/compat.sig" "$lab/${compat##*/}.sig"
printf '%s\n' 'Other package format' > "$lab/$name-$version.apk"
python3 package/release-manifest.py "v$version" "$lab/$name-$version.apk" \
	"$lab/$asset" "$root/tmp/$key" --compat "$lab/${compat##*/}" > "$root/tmp/install-manifest.json"
printf '%s\n' invalid > "$root/tmp/compat.sig"
if chroot "$root" sh /tmp/install.sh > "$lab/compat.log" 2>&1; then
	echo 'Accepted a bad Lua compatibility signature' >&2
	exit 1
fi
grep -Fq 'IPK 签名验证失败' "$lab/compat.log"
test ! -e "$root/usr/libexec/rpcd/xboxdownload_openwrt"
cp "$lab/compat.sig" "$root/tmp/compat.sig"
cp "$lab/saved-config" "$config"
touch "$root/tmp/luci-indexcache"
chroot "$root" sh /tmp/install.sh > "$lab/compat.log" 2>&1 || { cat "$lab/compat.log"; exit 1; }
grep -Fq '已安装旧版 LuCI 兼容包' "$lab/compat.log"
test ! -e "$root/tmp/luci-indexcache"
test ! -e "$root/www/luci-static/resources/luci.js"
test -s "$root/www/luci-static/xboxdownload-compat/luci.js"
grep -Fq 'prefers-color-scheme: dark' "$root/www/luci-static/xboxdownload-compat/cascade.css"
test -s "$root/usr/lib/lua/luci/controller/xboxdownload_openwrt.lua"
chroot "$root" opkg remove "$name-compat"
test ! -e "$root/www/luci-static/xboxdownload-compat/luci.js"
test -x "$root/usr/libexec/rpcd/xboxdownload_openwrt"
chroot "$root" opkg remove "$name"
echo 'PASS: legacy Lua installation verifies both IPKs and keeps private modules isolated'

# Simulate a previous installation. A corrupt companion must block the main
# upgrade too, and a retry must replace both packages with the same version.
fixture_control "$name-compat"
sed -i 's/^Version: .*/Version: 0.0.0-r0/' "$lab/$name-compat/CONTROL/control"
"$IPK_TOOL" "$lab/$name-compat" "$root/tmp"
cp "$1" "$root/tmp/previous.ipk"
chroot "$root" opkg install /tmp/previous.ipk "/tmp/$name-compat_0.0.0-r0_all.ipk"
cp "$root/tmp/$key" "$root/usr/share/xboxdownload_openwrt/release-keys/$key"
python3 - "$root/tmp" <<'PY'
import json
from pathlib import Path
import sys
directory = Path(sys.argv[1])
release = json.loads((directory / 'install-manifest.json').read_text())
release.update(draft=False, prerelease=False, body='Legacy LuCI upgrade')
(directory / 'release.json').write_text(json.dumps(release))
PY
printf '%s\n' invalid > "$root/tmp/compat.sig"
reply=$(printf '{"version":"%s"}\n' "$version" | rpc update_start)
[ -z "$(field error)" ]
wait_phase failed
[ "$(field error)" = signature ]
[ "$(field current)" = 0.0.0-r0 ]
cp "$lab/compat.sig" "$root/tmp/compat.sig"
reply=$(printf '{"version":"%s"}\n' "$version" | rpc update_start)
[ -z "$(field error)" ]
wait_phase 'done'
[ "$(field current)" = "$version" ]
chroot "$root" opkg status "$name-compat" | grep -Fxq "Version: $version"
test -s "$root/usr/lib/lua/luci/controller/xboxdownload_openwrt.lua"
echo 'PASS: Lua upgrades verify both packages before installing either and update both on retry'
