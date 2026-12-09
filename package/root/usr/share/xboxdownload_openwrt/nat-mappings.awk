function port(value) {
	return value ~ /^[1-9][0-9]*$/ && value <= 65535
}

{
	# Quoted interface names and comments must not be interpreted as rule expressions.
	gsub(/"([^"\\]|\\.)*"/, "\"\"")
	protocol = external = destination = ""
	for (i = 1; i < NF; i++) {
		if (($i == "tcp" || $i == "udp") && $(i+1) == "dport") {
			protocol = toupper($i)
			external = $(i+2)
		}
		if ($i == "dnat") {
			j = i + 1 + ($(i+1) == "ip")
			if ($j == "to") destination = $(j+1)
		}
	}
	if (split(destination, target, ":") == 2 && target[1] == address &&
	    port(external) && port(target[2]) && !seen[protocol, external, target[2]]++) {
		print protocol, external, target[2]
		if (++matches == 33) exit
	}
}
