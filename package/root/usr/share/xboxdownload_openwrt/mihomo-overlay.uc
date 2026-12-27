// Work on a private snapshot of the launcher's generated profile. Do not
// round-trip YAML through a serializer (anchors, quoted strings and tags).
'use strict';
const fs = require('fs');
const name = 'XboxDownloadOW';
const op = ARGV[0], dir = ARGV[1], arg = ARGV[2], count = ARGV[3];
function read(file) {
	let data = fs.readfile(dir + '/' + file);
	assert(data != null);
	return data;
}
function write(file, data) {
	assert(fs.writefile(dir + '/' + file, data) == length(data));
}
function scalar(s) {
	s = trim(s);
	if (substr(s, 0, 1) == '"') return json(s);
	if (match(s, /^'[^']*'$/)) return substr(s, 1, length(s)-2);
	assert(!match(s, /[[:cntrl:]]/));
	return s;
}
function credentials(fields) {
	let addr = scalar(fields['external-controller'] ?? '');
	let port = match(addr, /^(127\.0\.0\.1|0\.0\.0\.0|\[::\]|\[::1\]|localhost)?:([1-9][0-9]{0,4})$/);
	assert(port && int(port[2]) <= 65535);
	let secret = scalar(fields.secret ?? '');
	assert(type(secret) == 'string' && !match(secret, /[[:cntrl:]]/));
	write('port', port[2]);
	write('header', secret ? 'Authorization: Bearer ' + secret + '\n' : '');
}
function probe() {
	let f = fs.open(arg, 'r'), fields = {}, line;
	assert(f);
	while ((line = f.read('line')) != null) {
		let m = match(rtrim(line), /^(external-controller|secret): *(.*)$/);
		if (m) fields[m[1]] = trim(replace(m[2], / +#.*$/, ''));
		if ('secret' in fields && 'external-controller' in fields) break;
	}
	f.close();
	credentials(fields);
}
function prepare() {
	let raw = read('base'), lines = split(raw, '\n'), fields = {};
	assert(length(raw) && index(raw, name) < 0 && index(raw, 'xboxdownload_openwrt.yaml') < 0);
	let section, last, indent, provider, rules = [];
	for (let i = 0; i < length(lines); i++) {
		let l = lines[i];
		if (match(l, /^ *(#|$)/)) continue;
		if (l == '---' && !i) continue;
		if (!match(l, /^( |-[ ])/)) {
			let m = match(l, /^([a-zA-Z0-9_.-]+): *(.*)$/);
			assert(m && !(m[1] in fields));
			section = m[1];
			fields[section] = trim(replace(m[2], / +#.*$/, ''));
			if (section == 'rules') assert(!fields[section]);
			if (section == 'rule-providers') {
				assert(!fields[section] || fields[section] == '{}');
				provider = i;
			}
			continue;
		}
		if (section == 'rules') {
			let m = match(l, /^( *)- +(.+)$/);
			assert(m && (indent == null || m[1] == indent));
			indent = m[1];
			last = i;
			push(rules, trim(replace(m[2], / +#.*$/, '')));
		}
		if (section == 'rule-providers' && i > provider && !fields['rule-providers']) {
			let m = match(l, /^( +)[^ ]/);
			assert(m);
			fields['rule-providers'] = m[1];
		}
	}
	assert(length(rules) && match(lc(scalar(rules[-1])), /^(match|final),/));
	assert(lc(scalar(fields.mode ?? 'rule')) == 'rule');
	credentials(fields);
	let pad = fields['rule-providers'];
	if (!pad || pad == '{}') pad = '  ';
	let block = pad + name + ': {type: file, behavior: classical, format: yaml, path: ./xboxdownload_openwrt.yaml}';
	if (provider == null)
		push(lines, 'rule-providers:', block);
	else
		lines[provider] = 'rule-providers:\n' + block;
	lines[last] = indent + '- RULE-SET,' + name + ',DIRECT\n' + lines[last];
	write('overlay', join('\n', lines));
	write('source', sprintf('%J', rules));
}
// A dashboard can load a different profile without changing the launcher's
// file. Never use that stale file as either the candidate or the rollback.
function sameRule(line, live) {
	let parts = map(split(scalar(line), ','), v => trim(v));
	let kind = lc(replace(shift(parts), /-/g, ''));
	if (kind == 'final') kind = 'match';
	if (kind == 'ipcidr6') kind = 'ipcidr';
	assert(kind == lc(live.type));
	if (kind == 'match') {
		assert(length(parts) == 1 && parts[0] == live.proxy);
		return;
	}
	if (kind == 'and' || kind == 'or' || kind == 'not') {
		assert(pop(parts) == live.proxy);
		let payload = replace(join(',', parts), /\),\(/g, kind == 'and' ? ') && (' : ') || (');
		if (kind == 'not') payload = '(!' + substr(payload, 1);
		assert(lc(replace(payload, /-/g, '')) == lc(replace(live.payload, /-/g, '')));
		return;
	}
	assert(length(parts) >= 2 && parts[1] == live.proxy);
	assert(parts[0] == live.payload || (match(kind, /^(domain|geosite|geoip)/) && lc(parts[0]) == lc(live.payload)));

}
function check() {
	let rules = json(read('rules')).rules;
	let providers = json(read('providers')).providers;
	assert(type(rules) == 'array' && type(providers) == 'object');
	let found = name in providers;
	if (found) {
		let r = rules[-2];
		assert(r.type == 'RuleSet' && r.payload == name && r.proxy == 'DIRECT' && !r.extra?.disabled);
		assert(providers[name].ruleCount == int(count));
		splice(rules, length(rules)-2, 1);
	}
	let source = json(read('source'));
	assert(length(rules) == length(source) && rules[-1].type == 'Match');
	if (arg == 'before')
		for (let i = 0; i < length(source); i++) sameRule(source[i], rules[i]);
	let plain = map(rules, r => {
		assert(!r.extra?.disabled && r.payload != name);
		return [r.type, r.payload, r.proxy];
	});
	let snapshot = sprintf('%J', plain);
	if (arg == 'before') {
		write('original', snapshot);
		print(found ? 'on' : 'off');
	} else {
		assert(found == (arg == 'on') && read('original') == snapshot);
	}
}
// A runtime profile under /tmp is read-only input. Require a privileged
// launcher, canonical path, root ownership and no writable intermediate dirs.
function temporary() {
	assert(match(fs.readfile(dir + '/status'), /\nUid:\s+0\s+0\s/));
	assert(fs.realpath(arg) == arg && index(arg, '/tmp/') == 0);
	let path = '';
	for (let part in split(substr(arg, 1), '/')) {
		path += '/' + part;
		let st = fs.lstat(path);
		assert(st.uid == 0 && st.type == (path == arg ? 'file' : 'directory'));
		assert((path == '/tmp' && st.perm.sticky) || (!st.perm.group_write && !st.perm.other_write));
		if (path == arg) assert(st.nlink == 1);
	}
}
if (op == 'temporary') temporary();
else if (op == 'paths') {
	for (let entry in split(fs.readfile(arg), chr(0))) {
		if (index(entry, 'SAFE_PATHS=') != 0) continue;
		assert(!match(entry, /[[:cntrl:]]/));
		print(substr(entry, 11));
		break;
	}
}
else if (op == 'prepare') prepare();
else if (op == 'listener') {
	for (let fd in fs.lsdir(arg))
		if (fs.readlink(arg + '/' + fd) == 'socket:[' + count + ']') exit(0);
	exit(1);
}
else if (op == 'credentials') probe();
else if (op == 'check') check();
else if (op == 'payload') printf('%J', { payload: read(arg) });
else if (op == 'present') assert(json(read('providers')).providers[name]?.ruleCount == int(count));
else if (op == 'mode') assert(lc(json(read('general')).mode) == 'rule');
else die('Invalid operation');
