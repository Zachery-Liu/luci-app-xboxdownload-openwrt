# dnsmasq writes query records and diagnostics on the same stream.
# The other listeners send only stderr here, independently of HTTP access logs.
function save(line) {
	if (truncated) return
	if (bytes + length(line) + 1 > 4096) {
		print "[output truncated]" > output
		truncated = 1
	} else {
		print line > output
		bytes += length(line) + 1
	}
	fflush(output)
}

{
	if (component == "dnsmasq") {
		print
		fflush()
		line = $0
		sub(/^([A-Z][a-z][a-z] +[0-9]+ [0-9:]+ )?dnsmasq(\[[0-9]+\])?: /, "", line)
		# Never retain client queries, answers or ordinary startup messages.
		if (line ~ /^[0-9]+ / || line ~ /^query\[/) next
		if (tolower(line) !~ /(fail|error|cannot|can't|unable|denied|in use|not found|no such|invalid|bad option|fatal|refused)/) next
	} else if ($0 ~ /^XBOX302 / || !NF) {
		next
	}
	save($0)
}
