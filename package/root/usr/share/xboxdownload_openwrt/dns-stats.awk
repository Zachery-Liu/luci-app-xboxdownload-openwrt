# dnsmasq and the private nginx instance write one bounded record at a time.
function store_count(file, value) {
	return system(sprintf("printf '%%s\\n' %.0f > \"%s.tmp\" && mv -f \"%s.tmp\" \"%s\"",
		value, file, file, file)) == 0
}

function save_count() {
	if (total != saved && store_count(path, total)) saved = total
	if (redirects != http_saved && store_count(http_path, redirects)) http_saved = redirects
}

BEGIN {
	saved = total = initial + 0
	http_saved = redirects = http_initial + 0
	http_syslog = "logger -t xboxdownload_openwrt"
	syslog = "logger -p local5.info -t dnsmasq"
}

/^END dns stats$/ { exit }
!NF { save_count(); next }

$1 == "XBOX302" {
	redirects++
	if (mode != "off" && NF == 5) {
		print "HTTP 302 " $2 " " $3 " -> " $5 | http_syslog
		fflush(http_syslog)
	}
	next
}

{
	# Foreground dnsmasq uses a process tag followed by a query serial and client.
	sub(/^([A-Z][a-z][a-z] +[0-9]+ [0-9:]+ )?dnsmasq\[[0-9]+\]: /, "")
	if ($1 ~ /^[0-9]+$/) {
		if ($2 ~ /\// && $3 ~ /^query\[[^]]+\]$/ && $5 == "from") {
			address = tolower($6)
			sub(/%.*/, "", address)
			if (address != lan4 && address != lan6 && address != "::1" && address !~ /^127\./) total++
		}
		if (mode != "all") next
	}
	print | syslog
	fflush(syslog)
}

END { save_count() }
