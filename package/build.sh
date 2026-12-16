#!/bin/sh
set -eu

# Use the host apk binary from OpenWrt 25.12 or ipkg-build from OpenWrt 24.10.
format=apk
case "${1:-}" in
	--ipk) format=ipk; shift ;;
	--compat-ipk) format=compat; shift ;;
esac
tool=${1:?Usage: sh package/build.sh [--ipk|--compat-ipk] /path/to/packaging/tool [version[-rN]]}
if [ "$(id -ru)" -ne 0 ]; then
	echo 'Run the build as root in a Linux build environment. The OpenWrt host tool may ignore fakeroot.' >&2
	exit 1
fi
project=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
name=luci-app-xboxdownload-openwrt
default_version=$(cat "$project/package/VERSION")
version=${2:-$default_version}
case "$version" in
	*-r*) ;;
	"${default_version%-r*}") version=$default_version ;;
	*) version="$version-r0" ;;
esac
case "$version" in *[!0-9.r-]*) version= ;; esac
if ! printf '%s\n' "$version" | LC_ALL=C grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)-r(0|[1-9][0-9]*)$'; then
	echo 'Package version must use X.Y.Z or X.Y.Z-rN.' >&2
	exit 1
fi
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

mkdir -p "$project/dist"
if [ "$format" = compat ]; then
	sh "$project/package/compat/stage.sh" "$stage" "$version"
	mkdir "$stage/CONTROL"
	cat > "$stage/CONTROL/control" <<EOF
Package: $name-compat
Version: $version
Architecture: all
License: AGPL-3.0-only Apache-2.0 BSD-3-Clause MIT
Depends: $name, luci-base, rpcd
Installed-Size: 0
Description: Legacy Lua LuCI bridge and private browser modules for Xbox Download Helper
EOF
	for hook in postinst postrm; do
		cp "$project/package/compat/refresh" "$stage/CONTROL/$hook"
		chmod 0755 "$stage/CONTROL/$hook"
	done
	"$tool" "$stage" "$project/dist"
	exit
fi
sh "$project/package/stage.sh" "$stage" "$format"
if [ "$format" = ipk ]; then
	control="$stage/CONTROL"
	mkdir "$control"
	cat > "$control/control" <<EOF
Package: $name
Version: $version
Architecture: all
Depends: luci-base, dnsmasq, nftables, curl, ca-bundle, uclient-fetch, flock, openssl-util
Installed-Size: 0
Description: Lightweight Xbox Live CDN redirects and speed tests
EOF
	printf '%s\n' /etc/config/xboxdownload_openwrt > "$control/conffiles"
	cp "$project/package/pre-upgrade" "$control/preinst"
	cp "$project/package/post-install" "$control/postinst"
	for hook in prerm postrm; do
		case "$hook" in prerm) script=pre-deinstall ;; postrm) script=post-deinstall ;; esac
		{
			printf '%s\n' '#!/bin/sh' '[ "${1:-}" = remove ] || exit 0'
			tail -n +2 "$project/package/$script"
		} > "$control/$hook"
	done
	chmod 0755 "$control/preinst" "$control/postinst" "$control/prerm" "$control/postrm"
	"$tool" "$stage" "$project/dist"
	exit
fi

mkdir -p "$stage/lib/apk/packages"
metadata="$stage/lib/apk/packages/$name"
printf '%s\n' /etc/config/xboxdownload_openwrt > "$metadata.conffiles"
printf '/etc/config/xboxdownload_openwrt %s\n' "$(sha256sum "$stage/etc/config/xboxdownload_openwrt" | cut -d ' ' -f 1)" > "$metadata.conffiles_static"
(cd "$stage" && find etc usr www lib/upgrade -type f -printf '/%p\n' | LC_ALL=C sort) > "$metadata.list"

"$tool" mkpkg \
	--info "name:$name" --info "version:$version" --info arch:noarch \
	--info 'description:Lightweight Xbox Live CDN redirects and speed tests' \
	--info 'depends:luci-base dnsmasq nftables curl ca-bundle uclient-fetch' \
	--script "post-install:$project/package/post-install" \
	--script "pre-upgrade:$project/package/pre-upgrade" \
	--script "post-upgrade:$project/package/post-install" \
	--script "pre-deinstall:$project/package/pre-deinstall" \
	--script "post-deinstall:$project/package/post-deinstall" \
	--files "$stage" --output "$project/dist/$name-$version.apk"

wc -c "$project/dist/$name-$version.apk"
