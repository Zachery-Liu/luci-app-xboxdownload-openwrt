# Consume dnsmasq's log stream without retaining query details unless requested.
function save_count() {
	if (total == saved) return
	if (system(sprintf("printf '%%s\\n' %.0f > \"%s.tmp\" && mv -f \"%s.tmp\" \"%s\"",
		total, path, path, path)) == 0)
		saved = total
}

BEGIN {
	saved = total = initial + 0
	syslog = "logger -p local5.info -t dnsmasq"
}

/^END dns stats$/ { exit }
!NF { save_count(); next }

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
