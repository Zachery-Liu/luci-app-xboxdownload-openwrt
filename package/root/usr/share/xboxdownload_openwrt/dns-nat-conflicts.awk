# Inspect explicit port-53 NAT rules, including rules in chains reached by a jump.
# Match conditions such as address sets are not evaluated, so report a possible conflict.
function inspect_rule(rule, version, jump_target) {
	if (version == 4 && rule ~ /(^|[[:space:]])(meta nfproto (ipv6|10)|ip6 (saddr|daddr))( |$)/) return
	if (version == 6 && rule ~ /(^|[[:space:]])(meta nfproto (ipv4|2)|ip (saddr|daddr))( |$)/) return
	if (rule ~ /(^|[[:space:]])dport (53( |$)|\{ ([^}]*, )?53([ ,]|$))/ &&
		rule ~ /(^|[[:space:]])(redirect|dnat)( |$)/) dns_rule[chain_key, version] = 1
	if (match(rule, /(^|[[:space:]])(jump|goto) [^ ]+/)) {
		jump_target = substr(rule, RSTART, RLENGTH)
		sub(/^[[:space:]]*(jump|goto) /, "", jump_target)
		jumps[chain_key, version] = jumps[chain_key, version] " " jump_target
	}
}

function reaches_dns(table, key, version, base, targets, count, i) {
	if (seen[key, version, base]++) return 0
	if (dns_rule[key, version]) return 1
	count = split(jumps[key, version], targets, " ")
	for (i = 1; i <= count; i++)
		if (reaches_dns(table, table SUBSEP targets[i], version, base)) return 1
	return 0
}

$1 == "table" {
	family = $2
	table = $2 SUBSEP $3
	table_name = $2 " " $3
	plugin = ($3 == "xboxdownload_openwrt" || $3 == "xboxdownload_openwrt_ipv6")
	chain_key = ""
	next
}
$1 == "chain" {
	chain = $2
	chain_key = table SUBSEP chain
	next
}
$1 == "}" { chain_key = ""; next }
!chain_key || family !~ /^(ip|ip6|inet)$/ { next }
$1 == "type" && $2 == "nat" && $4 == "prerouting" && $5 == "priority" {
	priority = $6
	sub(/;$/, "", priority)
	if (priority !~ /^-?[0-9]+$/) next
	if (plugin) {
		if (family == "ip" && chain == "select_xbox") own[4] = priority + 0
		if (family == "inet" && chain == "select_xbox_ipv6_dns") own[6] = priority + 0
	} else {
		base = ++bases
		base_key[base] = chain_key
		base_table[base] = table
		base_label[base] = table_name " / " chain
		base_family[base] = family
		base_priority[base] = priority + 0
	}
	next
}
!plugin {
	rule = $0
	sub(/ comment ".*$/, "", rule)
	if (match(rule, /(^|[[:space:]])iifname (!= )?"[^"]+"/)) {
		interface = substr(rule, RSTART, RLENGTH)
		negated = interface ~ /iifname != /
		sub(/^[[:space:]]*iifname (!= )?"/, "", interface)
		sub(/"$/, "", interface)
		matches = (interface == lan)
		if (sub(/[*]$/, "", interface)) matches = (index(lan, interface) == 1)
		if (matches == negated) next
	}
	if (family != "ip6") inspect_rule(rule, 4)
	if (family != "ip") inspect_rule(rule, 6)
}

END {
	for (base = 1; base <= bases; base++) {
		priority = base_priority[base]
		if (selected && priority >= base_priority[selected]) continue
		for (version = 4; version <= 6; version += 2) {
			if (!(version in own) || priority > own[version]) continue
			if (version == 4 && base_family[base] == "ip6") continue
			if (version == 6 && base_family[base] == "ip") continue
			if (reaches_dns(base_table[base], base_key[base], version, base)) {
				selected = base
				own_priority = own[version]
				break
			}
		}
	}
	if (selected) printf "%s\t%d\t%d\n", base_label[selected], base_priority[selected], own_priority
}
