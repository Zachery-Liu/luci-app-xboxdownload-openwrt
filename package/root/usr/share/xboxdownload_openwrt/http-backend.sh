# The path is also accepted from LuCI and imported settings. Never accept arguments.
valid_nginx_path() {
	[ "${#1}" -le 255 ] || return 1
	case "$1" in
		*[!a-zA-Z0-9_./+-]*|*//*|*/../*|*/./*) return 1 ;;
		/usr/*/nginx|/opt/*/nginx|/usr/nginx|/opt/nginx|/sbin/nginx|/bin/nginx) return 0 ;;
		*) return 1 ;;
	esac
}

# The master runs as root. Check the resolved file and every parent directory,
# including when /opt or an executable is a symlink. OpenWrt need not have stat.
trusted_nginx() {
	local parent=$1
	while [ "${parent%/*}" ]; do
		parent=${parent%/*}
		set -- "$@" "$parent"
	done
	LC_ALL=C ls -ldn "$@" 2>/dev/null | awk -v count="$#" '
		$1 !~ /^[-d]/ || $3 != "0" || substr($1,6,1) == "w" || substr($1,9,1) == "w" { bad=1 }
		END { exit (bad || NR != count) }'
}

resolve_nginx() {
	local path binary
	if [ -n "$1" ]; then
		valid_nginx_path "$1" || return 1
	else
		set -- /usr/sbin/nginx /usr/local/nginx/sbin/nginx /usr/local/sbin/nginx /usr/bin/nginx \
			/opt/sbin/nginx /opt/nginx/sbin/nginx /opt/bin/nginx /sbin/nginx /bin/nginx
	fi
	for path do
		[ -f "$path" ] && [ -x "$path" ] || continue
		binary=$(readlink -f "$path" 2>/dev/null) || continue
		valid_nginx_path "$binary" && trusted_nginx "$binary" || continue
		# Do not run a shell wrapper, even for the version probe.
		[ "$(dd if="$binary" bs=4 count=1 2>/dev/null)" = "$(printf '\177ELF')" ] || continue
		printf '%s' "$binary"
		return 0
	done
	return 1
}

# Both listeners run in the foreground under supervise. Never reload the LuCI server.
select_http_backend() {
	local mode=$1 preference=$2 nginx_binary=$3 uhttpd=${4:-/usr/sbin/uhttpd}
	if [ "$mode" = dns ]; then
		printf none
	elif [ "$preference" != nginx ] && [ "$preference" != nginx-game ] && [ -x "$uhttpd" ]; then
		printf uhttpd
	elif [ "$preference" != uhttpd ] && [ -n "$nginx_binary" ]; then
		printf nginx
	else
		return 1
	fi
}

# Check the binary itself, not the modules enabled in the system nginx.conf.
nginx_build_flags() {
	local flags
	flags=$("$1" -V 2>&1) || { printf 'nginx could not start'; return 1; }
	if ! printf '%s\n' "$flags" | grep -Eq '^nginx version: nginx/[0-9]+\.[0-9]+\.[0-9]+([ .-]|$)'; then
		printf 'nginx version not recognized'
		return 1
	fi
	case " $flags " in
		*" --without-http "*|*" --without-http_rewrite_module "*|*" --without-pcre "*)
			printf 'nginx HTTP rewrite module unavailable'
			return 1 ;;
	esac
	printf '%s' "$flags"
}

write_nginx_config() {
	local ip=$1 port=$2 domains=$3 flags=$4 log_mode=$5 log_path=$6 module
	cat <<'NGINX'
daemon off;
user nobody nogroup;
worker_processes 1;
pid nginx.pid;
lock_file nginx.lock;
error_log stderr crit;
events { worker_connections 64; }
http {
    access_log off;
    client_body_temp_path body;
    client_header_timeout 5s;
    send_timeout 5s;
    keepalive_timeout 5s;
    server_names_hash_bucket_size 128;
NGINX
	# OpenWrt may compile out upstream modules or give them absolute system paths.
	for module in proxy fastcgi uwsgi scgi; do
		case "$flags" in *"--without-http_${module}_module"*) continue ;; esac
		printf '    %s_temp_path %s;\n' "$module" "$module"
	done
	# Use nginx's native virtual hosts. OpenWrt can omit the HTTP map module.
	# The default server never redirects unlisted hosts or records their requests.
	case "$log_mode:$log_path" in
		off:*) printf '%s\n' "    log_format xbox 'XBOX302';" ;;
		*:1) printf '%s\n' "    log_format xbox 'XBOX302 \$remote_addr \$host -> \$target\$log_path';" ;;
		*) printf '%s\n' "    log_format xbox 'XBOX302 \$remote_addr \$host -> \$target';" ;;
	esac
	cat <<NGINX
    server {
        listen $ip:$port default_server;
        return 404;
    }
NGINX
	if [ -n "${7:-}" ]; then
		cat <<NGINX
    server {
        listen $ip:$port;
        server_name $ip;
        location / {
            root "$7";
            default_type text/html;
            add_header Cache-Control no-store;
            if (\$request_method !~ ^(GET|HEAD)$) {
                add_header Allow "GET, HEAD" always;
                return 405;
            }
            rewrite ^ /notice.html break;
        }
    }
NGINX
	fi
	awk -v listen="$ip:$port" '
		NF != 2 || $1 !~ /^[a-z0-9.-]+$/ || $2 !~ /^[a-z0-9.-]+$/ || seen[$1]++ { bad = 1; exit }
		{ names[$2] = names[$2] " " $1 }
		END {
			if (bad || !NR) exit 1
			for (target in names) {
				print "    server {"
				print "        listen " listen ";"
				print "        server_name" names[target] ";"
				print "        set $target " target ";"
				print "        include redirect.conf;"
				print "    }"
			}
			print "}"
		}
	' "$domains"
}

# Generate only literal, validated endpoints. No client header can select an
# arbitrary upstream. Use the same secondary fallback as write_dns().
game_endpoints() (
	local address=$1 route host node
	route=$(device_route "$address")
	[ -z "$route" ] || read_device_route "$route"
	for host in assets1 assets2 dlassets dlassets2; do
		case "$host" in
			assets1) node=${main_ip:-} ;;
			assets2) node=${main2_ip:-${main_ip:-}} ;;
			dlassets) node=${legacy_ip:-} ;;
			dlassets2) node=${legacy2_ip:-${legacy_ip:-}} ;;
		esac
		[ -n "$node" ] && public_ipv4 "$node" || continue
		printf '    if ($game_key = "%s:%s.xboxlive.cn") { set $game_node %s; }\n' "$address" "$host" "$node"
	done
)

write_game_match() {
	local address
	cat <<'NGINX'
    set $game_node "";
    set $game_key "$remote_addr:$target";
NGINX
	for address in $(printf '%s\n' "${client:-}" | tr ',' ' '); do
		client_ipv4 "$address" || return 1
		game_endpoints "$address" || return 1
	done
	# Match the raw path before the query. The filename must repeat the
	# four-part version from the directory. Reject encoded paths and suffixes.
	cat <<'NGINX'
    set $game_request "$game_node:$request_uri";
    error_page 418 = @game;
    if ($game_request ~* "^[0-9.]+:/[0-9]+/(?:[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}/){2}([0-9]+[.][0-9]+[.][0-9]+[.][0-9]+)[.][0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}/[a-z0-9.-]+_\1_[a-z0-9_-]+[.](?:msixvc|xvc)(?:[?].*)?$") { return 418; }
NGINX
}

write_game_proxy() {
	cat <<'NGINX'
location @game {
    proxy_pass http://$game_node$request_uri;
    proxy_set_header Host $target;
    proxy_pass_request_headers off;
    proxy_pass_request_body off;
    proxy_set_header Content-Length "";
    proxy_set_header Range $http_range;
    proxy_set_header If-Range $http_if_range;
    proxy_set_header If-Match $http_if_match;
    proxy_set_header If-None-Match $http_if_none_match;
    proxy_set_header If-Modified-Since $http_if_modified_since;
    proxy_set_header User-Agent $http_user_agent;
    proxy_ignore_headers X-Accel-Redirect X-Accel-Buffering;
    proxy_buffering off;
    proxy_max_temp_file_size 0;
    proxy_connect_timeout 5s;
    proxy_redirect off;
}
NGINX
}

write_nginx_redirect() {
	cat <<'NGINX'
location / {
    set $record 0;
    if ($request_method !~ ^(GET|HEAD)$) {
        add_header Allow "GET, HEAD" always;
        return 405;
    }
    if ($request_uri !~ ^/) { return 400; }
NGINX
	if [ "${http_backend:-}" = nginx-game ]; then write_game_match || return 1; fi
	# Never send query parameters to the stats pipe, even when logging paths.
	if [ "$2" != off ] && [ "$3" = 1 ]; then
		cat <<'NGINX'
    if ($request_uri ~ "^(?<raw_path>[^?]{1,160})") { set $log_path $raw_path; }
NGINX
	fi
	cat <<NGINX
    set \$record 1;
    set \$probe "\$remote_addr:\$request_uri";
    if (\$probe = "$1:/__xboxdownload_openwrt_health?probe=302&path=%2F") { set \$record 0; }
    access_log /proc/self/fd/1 xbox if=\$record;
    add_header Cache-Control no-store;
    return 302 http://\$target\$request_uri;
}
NGINX
	if [ "${http_backend:-}" = nginx-game ]; then write_game_proxy; fi
}

# Use exactly the same prefix and switches for the preflight and watched process.
exec_nginx() {
	local dir=$1 binary=$2
	shift 2
	# -e was added in nginx 1.19.5. Probe the executable to cover vendor backports.
	if "$binary" -e stderr -v >/dev/null 2>&1; then set -- -e stderr "$@"; fi
	exec "$binary" -p "$dir/" -c nginx.conf "$@"
}

prepare_nginx() (
	local dir=$1 binary=$2 flags
	shift 2
	mkdir -p "$dir/logs" && chmod 0700 "$dir" || exit 1
	flags=$(nginx_build_flags "$binary") || { printf '%s\n' "$flags" >&2; exit 1; }
	write_nginx_config "$1" "$2" "$3" "$flags" "$4" "$5" "${6:-}" > "$dir/nginx.conf" &&
		write_nginx_redirect "$1" "$4" "$5" > "$dir/redirect.conf" &&
		exec_nginx "$dir" "$binary" -t -q >/dev/null
)
