// PassWall's init script may return success even when it skips a restart.
// Identify its global TCP process, then verify the socket and loaded routes.
'use strict';
const fs = require('fs');
const engine = ARGV[0], work = ARGV[1], service = ARGV[2], phase = ARGV[3];
const xray = engine == 'xray';
assert(service == 'passwall' || service == 'passwall2');
const root = '/tmp/etc/' + service + '/';
let pid, file;
for (let p in fs.lsdir('/proc')) {
	if (!match(p, /^[0-9]+$/)) continue;
	let args = split(fs.readfile('/proc/' + p + '/cmdline') || '', chr(0));
	if (args[0] != root + 'bin/' + engine) continue;
	for (let path in args) {
		if (service == 'passwall2') {
			if (path != root + 'acl/acl_default.json') continue;
		} else if (path != root + 'acl/default/global.json' &&
		    !match(path, /^\/tmp\/etc\/passwall\/(acl\/default\/)?TCP(_UDP)?(_DNS)?\.json$/)) continue;
		assert(!pid);
		pid = p;
		file = path;
	}
}
assert(pid && fs.realpath(file) == file);
let cfg = json(fs.readfile(file));
let port;
for (let ib in cfg.inbounds) {
	if (ib.tag == 'tcp_redir' || ib.tag == 'redirect_tcp' || ib.tag == 'tproxy' || ib.tag == 'tproxy_tcp')
		port = int(ib.port || ib.listen_port);
}
assert(port > 0);
let listeners = {};
for (let proto in ['tcp', 'tcp6']) {
	for (let row in split(fs.readfile('/proc/net/' + proto) || '', '\n')) {
		let cols = split(trim(row), /[[:space:]]+/);
		if (cols[3] == '0A' && substr(cols[1], -4) == sprintf('%04X', port))
			listeners['socket:[' + cols[9] + ']'] = true;
	}
}
let listening = false;
for (let fd in fs.lsdir('/proc/' + pid + '/fd'))
	if (listeners[fs.readlink('/proc/' + pid + '/fd/' + fd)]) listening = true;
assert(listening);

function same(a, b) {
	if (type(a) != type(b)) return false;
	if (type(a) == 'array') {
		if (length(a) != length(b)) return false;
		for (let i = 0; i < length(a); i++) if (!same(a[i], b[i])) return false;
		return true;
	}
	if (type(a) != 'object') return a == b;
	if (length(keys(a)) != length(keys(b))) return false;
	for (let k in a) if (!(k in b) || !same(a[k], b[k])) return false;
	return true;
}

let rules = xray ? cfg.routing.rules : cfg.route.rules;
assert(type(rules) == 'array');
let source = ARGV[4], patterns = ARGV[5], digest = ARGV[6];
let tag;
if (digest && !xray) {
	assert(match(digest, /^[0-9a-f]{64}$/));
	let name = 'xbox_' + service + '_' + digest;
	let path = '/etc/xboxdownload_openwrt/' + name + '.json';
	tag = 'rs_' + name;
	let sets = filter(cfg.route.rule_set, s => s.tag == tag);
	assert(length(sets) == 1 && sets[0].path == path && sets[0].type == 'local' && sets[0].format == 'source');
	assert(fs.realpath(path) == path && index(sprintf('%J', cfg.dns), tag) < 0);
}
if (source) {
	let hosts = split(patterns, '\n');
	if (!xray) hosts = map(hosts, h => substr(h, 7));
	let found = -1;
	for (let i = 0; i < length(rules); i++) {
		let r = rules[i];
		if (digest && xray) {
			// Allow removal after an external engine switch.
			if (r.ruleTag != 'XboxDownload OpenWrt IP' || !same(r.ip, ['0.0.0.0/32'])) continue;
		} else if (tag) {
			if (!same(r.rule_set, [tag])) continue;
			assert(!r.invert && r.action == 'route' && same(r.ip_cidr, ['0.0.0.0/32']));
		} else if (!same(xray ? r.domains : r.domain_regex, hosts)) continue;
		if (!same(xray ? r.source : r.source_ip_cidr, split(source, ' '))) continue;
		if (xray) {
			assert(r.network == 'tcp' && r.port == '80' && r.outboundTag == 'direct');
			assert(index(r.inboundTag, 'tcp_redir') >= 0);
		} else {
			assert(same(r.network, ['tcp']) && same(r.port, [80]) && r.outbound == 'direct');
			assert(index(r.inbound, 'redirect_tcp') >= 0 || index(r.inbound, 'tproxy') >= 0 ||
				index(r.inbound, 'tproxy_tcp') >= 0);
		}
		assert(found == -1);
		found = i;
	}
	assert(found >= 0);
	splice(rules, found, 1);
	// Xray's built-in resolver can add a companion route for this shunt.
	if (xray) rules = filter(rules, r =>
		!same(r, { inboundTag: ['dns-in-XboxDownloadOW'], outboundTag: 'direct' }));
}
let snapshot = work + '/runtime';
if (phase == 'before') {
	assert(fs.writefile(snapshot, sprintf('%J', {pid, rules})));
} else {
	let old = json(fs.readfile(snapshot));
	assert(phase == 'restore' || pid != old.pid);
	assert(same(rules, old.rules));
}
print(pid);
