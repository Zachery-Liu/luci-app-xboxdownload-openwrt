# Only report an explicit verdict for a packet marked by this diagnostic.
$1 == "trace" && $2 == "id" {
	id = $3
	if ($4 == "inet" && $5 == trace_table && $6 == "observe_request" && $7 == "rule" && /meta nftrace set 1/) {
		if (id in tracked) next
		if (++slot > 256) slot = 1
		delete tracked[recent[slot]]
		recent[slot] = id
		tracked[id] = 1
		seen = 1
		next
	}
	if (!(id in tracked)) next
	if ($4 == "inet" && $5 == trace_table && $6 == "observe_listener" && $7 == "rule") reached = 1
	if ($4 == "inet" && $5 == trace_table && $6 == "observe_system" && $7 == "rule") system_dns = 1
	if (!blocked && ((($7 == "rule" || ($7 == "unknown" && $8 == "rule" && $9 == "handle")) &&
	    /\(verdict drop\)[[:space:]]*$/) ||
	    ($7 == "policy" && $8 == "drop"))) {
		blocked = 1
		# Include the matched rule or chain policy and any handle printed by nft.
		detail = substr($0, index($0, $4 " " $5 " " $6 " "), 1500)
	}
}

END {
	print (blocked ? "blocked" : reached ? "reached" : system_dns ? "system" : seen ? "seen" : "no_queries")
	print detail
}
