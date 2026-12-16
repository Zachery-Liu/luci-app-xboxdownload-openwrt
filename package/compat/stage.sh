#!/bin/sh
set -eu
dest=${1:?Specify the package root}
version=${2:?Specify the package version}
src=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
lua="$dest/usr/lib/lua/luci"
view="$lua/view/xboxdownload_openwrt"
static="$dest/www/luci-static/xboxdownload-compat"
licenses="$dest/usr/share/xboxdownload-compat"
mkdir -p "$lua/controller" "$view" "$static" "$licenses"
cp "$src/controller.lua" "$lua/controller/xboxdownload_openwrt.lua"
cp "$src/shell.htm" "$view/"
sed "s/@VERSION@/$version/g" "$src/frame.htm" > "$view/frame.htm"
cp "$src/vendor/"* "$static/"
cp "$src/LICENSE" "$src/NOTICE" "$licenses/"
find "$dest" -type d -exec chmod 0755 {} +
find "$dest" -type f -exec chmod 0644 {} +
