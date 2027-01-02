#!/bin/sh
set -eu

stage=${1:?Usage: sh package/stage.sh /path/to/destination apk|ipk}
format=${2:?Specify apk or ipk}
case "$format" in
	apk|ipk) ;;
	*) printf 'Unsupported package format: %s\n' "$format" >&2; exit 1 ;;
esac
project=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
name=luci-app-xboxdownload-openwrt

mkdir -p "$stage/lib/upgrade/keep.d"
cp -R "$project/package/root/." "$stage/"

# LuCI's resource version tracks LuCI itself. Give plugin assets fresh URLs when their content changes.
resources="$stage/www/luci-static/resources"
assets=xboxdownload_openwrt
cp "$project/docs/assets/logo.svg" "$resources/$assets/logo.svg"
asset_hash=$(cd "$resources" && sha256sum "view/$assets.js" "$assets"/*.js "$assets/style.css" "$assets/logo.svg" | sha256sum)
asset_path="${assets}_$(printf '%s' "$asset_hash" | cut -c1-12)"
sed -e "s/'require $assets\./'require $asset_path./" -e "s|'$assets/|'$asset_path/|" \
	"$resources/view/$assets.js" > "$resources/view/$asset_path.js"
rm "$resources/view/$assets.js"
mv "$resources/$assets" "$resources/$asset_path"
menu="$stage/usr/share/luci/menu.d/luci-app-$assets.json"
sed "s/\"path\": \"$assets\"/\"path\": \"$asset_path\"/" "$menu" > "$menu.new"
mv "$menu.new" "$menu"

data="$stage/usr/share/$assets"
# The notice runs on the private HTTP listener and cannot fetch LuCI resources.
sed "/<!-- project-logo -->/r $project/docs/assets/logo.svg" "$project/package/root/usr/share/$assets/notice.html" > "$data/notice.html"
mkdir -p "$data/release-keys"
cp "$project/package/xboxdownload-openwrt-release.pem" "$data/release-keys/"
if [ "$format" = ipk ]; then
	printf '%s\n' ipk > "$data/package-format"
fi
find "$stage" -type d -exec chmod 0755 {} +
find "$stage" -type f -exec chmod 0644 {} +
chmod 0755 "$stage/etc/init.d/xboxdownload_openwrt" "$stage/usr/libexec/rpcd/xboxdownload_openwrt" \
	"$data/http/cgi-bin/redirect" "$data/supervise" "$data/update"

printf '%s\n' /etc/config/xboxdownload_openwrt /etc/xboxdownload_openwrt/ > "$stage/lib/upgrade/keep.d/$name"
