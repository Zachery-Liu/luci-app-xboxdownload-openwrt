'use strict';
'require baseclass';
'require form';
'require rpc';
'require ui';

const getHints = rpc.declare({ object: 'luci-rpc', method: 'getHostHints', expect: { '': {} }, reject: true });
const getLan = rpc.declare({ object: 'network.interface.lan', method: 'status', expect: { '': {} }, reject: true });
const startDnsTrace = rpc.declare({ object: 'xboxdownload_openwrt', method: 'dns_trace_start', params: ['address'], reject: true });
const getDnsTrace = rpc.declare({ object: 'xboxdownload_openwrt', method: 'dns_trace_status', params: ['job'], reject: true });
const getNatDiagnostics = rpc.declare({ object: 'xboxdownload_openwrt', method: 'nat_diagnostics', params: ['address'], reject: true });
const getDownloadDiagnostics = rpc.declare({ object: 'xboxdownload_openwrt', method: 'download_diagnostics', params: ['address'], reject: true, nobatch: true });

const dnsTraceMessages = {
	starting: '正在准备诊断…',
	running: '请现在在 Xbox 上测试网络连接。诊断约 40 秒后结束。',
	probing: '请求追踪结束，正在比较插件 DNS 和系统 DNS…',
	blocked: '已确认防火墙拦截了此设备发往路由器的 DNS 请求。命中的规则或默认策略如下。',
	reached: '已观察到接管后的 DNS 请求通过入站防火墙。',
	system: '观察到 Xbox 的 DNS 请求通过防火墙抵达路由器的 53 端口。请核对当前接管规则和其他 DNS 重定向设置。',
	seen: '收到 Xbox 发往路由器的 DNS 请求，尚未确认它到达哪个 DNS 端口。',
	no_queries: '本次未观察到设备发往路由器的 DNS 请求。请核对 Xbox 的 DNS 地址，再重新测试网络连接。',
	inactive: '请先保存并应用设备配置，再启动这台设备的加速。',
	interrupted: 'DNS 接管状态发生变化，请在服务恢复后重新诊断。',
	busy: '已有 DNS 接管诊断正在运行，请稍后再试。',
	job_lost: '本次诊断结果已失效，请重新诊断。',
	trace_failed: '无法完成 nftables 包追踪，请检查路由器是否支持此功能。'
};

async function diagnoseDns(address) {
	const pendingPhases = ['starting', 'running', 'probing'];
	const status = E('p', { role: 'status' }, [dnsTraceMessages.starting]);
	const rule = E('pre', { hidden: true, style: 'white-space: pre-wrap; overflow-wrap: anywhere' });
	const probes = E('section', { hidden: true });
	let closed = false;
	const close = button('关闭', 'neutral');
	close.addEventListener('click', () => {
		closed = true;
		dialog.removeAttribute('aria-labelledby');
		ui.hideModal();
	});
	const dialog = ui.showModal('DNS 接管诊断 · ' + address, [status, rule, probes, E('div', { class: 'right' }, [close])], 'xb-dns-modal');
	dialog.firstElementChild.id = 'xb-dns-trace-title';
	dialog.setAttribute('aria-labelledby', 'xb-dns-trace-title');
	try {
		let result = await startDnsTrace(address);
		if (result.job) {
			const job = result.job;
			const deadline = Date.now() + 55000;
			do {
				result = await getDnsTrace(job);
				if (closed) return;
				if (!pendingPhases.includes(result.phase)) break;
				status.textContent = dnsTraceMessages[result.phase];
				await new Promise(resolve => setTimeout(resolve, 1000));
			} while (!closed && Date.now() < deadline);
		}
		if (closed) return;
		const phase = result.phase || result.error;
		status.textContent = pendingPhases.includes(phase) ? '诊断等待超时，请稍后重试。' :
			dnsTraceMessages[phase] || dnsTraceMessages.trace_failed;
		if (phase === 'blocked' && result.rule) {
			rule.textContent = result.rule;
			rule.hidden = false;
		}
		if (result.listener) {
			const testResult = host => host ? `成功（${host}）` : '测试域名未返回公网 IPv4';
			probes.replaceChildren(E('h5', {}, '路由器本机 DNS 探测（IPv4）'), E('dl', { class: 'xb-diagnostic-facts' }, [
				E('dt', {}, `插件监听 ${result.port}`), E('dd', {}, result.listener === 'ok' ? '本地探测有应答' : '未收到预期的本地应答'),
				E('dt', {}, '插件 DNS 解析'), E('dd', {}, [testResult(result.plugin_host)]),
				E('dt', {}, '系统 DNS 解析'), E('dd', {}, [testResult(result.system_host)])
			]));
			if (!result.plugin_host && result.system_host)
				probes.append(E('p', {}, '系统 DNS 探测成功，建议检查这台设备使用的自定义上游或默认线路。'));
			else if (!result.plugin_host && !result.system_host)
				probes.append(E('p', {}, '两路探测均未成功，可先检查路由器的上游 DNS。'));
			probes.hidden = false;
		}
	} catch (_) {
		if (!closed) status.textContent = '无法读取 DNS 接管诊断结果，请重试。';
	}
}

const natRouteSummary = {
	lan: ['出口经 LAN', '路由器的出口走 LAN，可能是旁路由。请到 Xbox 实际使用的主路由查看 WAN。'],
	private: ['私有 IPv4', '出口使用私有 IPv4，若经此接口上网，可能还经过上游路由器的 NAT。'],
	shared: ['共享 IPv4', '出口使用共享 IPv4 地址段（100.64.0.0/10），存在运营商级 NAT（CGNAT）的迹象。'],
	public: ['公网 IPv4', '出口使用公网 IPv4。端口能否从公网访问，仍需实测。'],
	special: ['特殊用途 IPv4', '出口使用特殊用途 IPv4，仅凭此地址无法判断上游 NAT。'],
	unavailable: ['出口待确认', '未能确定路由器的 IPv4 出口。']
};

const natWiki = 'https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/' + encodeURIComponent('NAT-连接排查');
const xboxNatHelp = 'https://support.xbox.com/help/hardware-network/connect-network/xbox-one-nat-error';

function natTroubleshooting(route, mappingsAvailable, hasMappings) {
	if (route.via_lan)
		return '先在 Xbox 的网络设置里核对默认网关，再登录对应的主路由检查 WAN IPv4 和 UPnP。';
	switch (route.kind) {
	case 'shared':
		return '先在实际拨号的路由器上确认 WAN 地址。如果仍是 100.64.0.0/10，可向运营商确认是否使用 CGNAT，以及能否提供公网 IPv4。';
	case 'private':
		return '先查看上一级光猫或路由器是否也在做 NAT。若确认是双重 NAT，可参考 Xbox 双重 NAT 指南，核对哪台设备应负责路由。';
	case 'public':
		if (!mappingsAvailable)
			return '先登录 Xbox 默认网关对应的路由器，查看 UPnP 服务状态和映射列表。';
		if (!hasMappings)
			return '先检查主路由上的 UPnP 服务是否在运行，以及 Xbox 所在 LAN 是否允许申请映射。重新测试 NAT 后再看映射列表。';
		return '在 Xbox 的高级网络设置里核对备用端口选择，确认主路由上映射的目标 IP 和内网端口与主机一致，然后重新测试 NAT。';
	default:
		return '先核对 Xbox 的默认网关，并在对应路由器上确认 IPv4 WAN 已连接。';
	}
}

function renderNatDetails(data, address) {
	const route = data.route || {};
	const [label, description] = natRouteSummary[route.via_lan ? 'lan' : route.kind] || natRouteSummary.unavailable;
	const fields = [];
	if (route.address) {
		fields.push(E('dt', {}, '源地址'), E('dd', {}, E('code', {}, [route.address])),
			E('dt', {}, '出口接口'), E('dd', {}, E('code', {}, [route.device])));
		if (route.gateway) fields.push(E('dt', {}, '下一跳'), E('dd', {}, E('code', {}, [route.gateway])));
	}
	const mappings = data.mappings || [];
	const mappingText = data.mappings_available ? '当前未发现指向此设备的 IPv4 自动端口映射。' :
		'当前无法读取系统的 UPnP 映射链。旁路由或使用自定义防火墙时，可在主路由上查看。';
	return [
		E('section', { class: 'xb-nat-overview' }, [E('strong', {}, label), E('p', {}, [description])]),
		E('div', { class: 'xb-nat-grid' }, [
			E('section', { class: 'xb-nat-panel' }, [E('h5', {}, 'IPv4 出口'),
				fields.length ? E('dl', { class: 'xb-diagnostic-facts' }, fields) : E('p', {}, '暂无可显示的路由信息。')]),
			E('section', { class: 'xb-nat-panel' }, [E('h5', {}, '自动端口映射'),
				mappings.length ? E('table', { class: 'xb-nat-mappings', 'aria-label': '自动端口映射' }, [
					E('thead', {}, E('tr', {}, ['协议', '外网端口', '目标地址'].map(title => E('th', { scope: 'col' }, title)))),
					E('tbody', {}, mappings.map(({ protocol, external, internal }) => E('tr', {}, [
						E('td', {}, E('span', { class: 'xb-nat-protocol' }, [protocol])),
						E('td', {}, E('code', {}, [String(external)])),
						E('td', {}, E('code', {}, [address + ':' + internal]))
					])))
				]) : E('p', {}, [mappingText]),
				...(data.mappings_truncated ? [E('p', {}, '仅显示前 32 条映射。')] : [])])
		]),
		E('section', { class: 'xb-nat-panel' }, [E('h5', {}, '连接检查步骤'), E('ol', { class: 'xb-nat-steps' }, [
			E('li', {}, [E('strong', {}, '在 Xbox 上测试 NAT 类型'), E('p', {}, '设置 → 常规 → 网络设置 → 测试 NAT 类型')]),
			E('li', {}, [E('strong', {}, '联机或派对语音遇到问题时'),
				E('p', {}, [natTroubleshooting(route, data.mappings_available, mappings.length > 0)])])
		])])
	];
}

function diagnoseNat(address) {
	const status = E('p', { role: 'status', class: 'xb-nat-status' });
	const details = E('div', { class: 'xb-nat-details', hidden: true });
	const refresh = button('重新检查', 'action');
	const close = button('关闭', 'neutral');
	const help = E('a', { href: xboxNatHelp, target: '_blank', rel: 'noopener noreferrer' }, 'Xbox NAT 帮助');
	const docs = E('a', { href: natWiki, target: '_blank', rel: 'noopener noreferrer' }, 'NAT 连接排查（Wiki）');
	let closed = false;
	const dialog = ui.showModal('NAT 连接排查 · ' + address, [status, details,
		E('div', { class: 'xb-nat-footer' }, [E('div', { class: 'xb-diagnostic-links' }, [docs, help]),
			E('div', { class: 'xb-nat-actions' }, [refresh, E('div', { class: 'right' }, [close])])])], 'xb-nat-modal');
	dialog.firstElementChild.id = 'xb-nat-diagnostics-title';
	dialog.setAttribute('aria-labelledby', 'xb-nat-diagnostics-title');
	close.addEventListener('click', () => {
		closed = true;
		dialog.removeAttribute('aria-labelledby');
		ui.hideModal();
	});
	async function load() {
		refresh.disabled = true;
		details.hidden = true;
		status.textContent = '正在读取路由和端口映射…';
		help.href = xboxNatHelp;
		help.textContent = 'Xbox NAT 帮助';
		try {
			const data = await getNatDiagnostics(address);
			if (closed) return;
			if (data.error === 'inactive') {
				status.textContent = '请先保存并应用此设备的配置。';
				return;
			}
			if (data.error) throw new Error(data.error);
			const route = data.route || {};
			if (!route.via_lan && route.kind === 'private') {
				help.href = 'https://support.xbox.com/help/hardware-network/connect-network/double-nat-detected';
				help.textContent = 'Xbox 双重 NAT 指南';
			} else if (!route.via_lan && route.kind === 'public' && data.mappings_available && !data.mappings?.length) {
				help.href = 'https://support.xbox.com/help/hardware-network/connect-network/upnp-not-successful';
				help.textContent = 'Xbox UPnP 排查指南';
			}
			details.replaceChildren(...renderNatDetails(data, address));
			details.hidden = false;
			status.textContent = '';
		} catch (_) {
			if (!closed) status.textContent = '无法读取 NAT 连接信息，请重试。';
		} finally {
			refresh.disabled = false;
		}
	}
	refresh.addEventListener('click', load);
	load();
}

function renderDownloadReport(data, summary, details) {
	const { dns, redirect, cdn } = data;
	const dnsIssue = {
		no_a: '未收到 IPv4 地址，请检查插件 DNS 和上游解析。',
		alias: '解析结果与接管地址不符，请检查 DNS 接管状态。',
		node: '解析结果与指定的 Xbox com 节点不符。',
		public_ip: '未解析到公网 IPv4，已停止请求。'
	}[dns.state];
	const redirectIssue = {
		location: '跳转域名或路径与当前规则不符，已停止请求。',
		http: '未收到 HTTP 302，请检查跳转服务。',
		connect: '无法连接跳转服务，请检查监听端口。'
	}[redirect.state];
	const cdnIssue = {
		range: '未完整收到指定的 1 KiB，请在测速页换样本复核。',
		no_a: 'CDN 未解析到公网 IPv4，请检查上游 DNS 和节点设置。',
		connect: '无法连接 CDN，请检查出口和节点。',
		http: ['403', '404'].includes(cdn.code) ? '样本被拒绝或已失效，请检查规则更新或换样本测速。' :
			'CDN 响应异常，请在测速页换样本复核。'
	}[cdn.state];
	const issue = dnsIssue || redirectIssue || cdnIssue;
	summary.textContent = issue || (dns.missing ? '样本下载成功，部分 SRV 记录与规则不符。' : 'Xbox 主下载样本检查通过');
	summary.classList.toggle('error', !!issue);
	const response = step => step.code && step.code !== '000' ? 'HTTP ' + step.code : '无响应';
	const rows = [
		['规则版本', data.version_label || '内置规则'],
		['DNS 端口', String(dns.port)],
		['入口解析', dns.host + ' → ' + (dns.ip || '无应答')],
		...(dnsIssue && dns.alias ? [['预期地址', dns.alias]] : []),
		...(dns.checked ? [['SRV 记录', dns.matched + ' / ' + dns.checked + ' 条匹配']] : []),
		...(dns.missing ? [['未匹配', dns.missing]] : []),
		['HTTP 跳转', data.mode === 'direct' ? '仅 DNS 直连，无需跳转' : redirect.state === 'skipped' ? '已跳过' :
			response(redirect) + (redirect.location ? ' → ' + redirect.location : '')],
		...(cdn.ip ? [['CDN 节点', cdn.host + ' → ' + cdn.ip]] : []),
		['分段下载', cdn.state === 'skipped' ? '已跳过' : cdn.state === 'no_a' ? '无公网 IPv4' :
			response(cdn) + (cdn.state === 'ok' ? ' · 已收到 1 KiB' : '')]
	];
	details.replaceChildren(E('dl', { class: 'xb-diagnostic-facts' },
		rows.flatMap(([name, value]) => [E('dt', {}, [name]), E('dd', {}, [value])])),
		E('p', {}, '路由器按已应用的配置测试 IPv4 样本。实际下载速度请在主机上查看。'));
}

function diagnoseDownload(address) {
	const summary = E('p', { class: 'alert-message', role: 'status' });
	const details = E('div');
	const retry = button('重新诊断', 'action');
	const close = button('关闭', 'neutral');
	const dialog = ui.showModal('下载链路诊断 · ' + address, [
		summary, details,
		E('div', { class: 'right' }, [close, ' ', retry])
	], 'xb-download-modal');
	dialog.firstElementChild.id = 'xb-download-title';
	dialog.setAttribute('aria-labelledby', 'xb-download-title');
	close.addEventListener('click', () => {
		dialog.removeAttribute('aria-labelledby');
		ui.hideModal();
	});

	async function load() {
		retry.disabled = true;
		summary.textContent = '正在检查下载链路…';
		summary.classList.remove('error');
		details.replaceChildren();
		try {
			const data = await getDownloadDiagnostics(address);
			if (data.error) {
				const errors = {
					avoided: '下载助手正在避让 UU，已跳过此设备。停止 UU 加速后可重试。',
					paused: '此设备已暂停加速，恢复加速后可重新诊断。',
					busy: '已有下载链路诊断正在运行，请稍后重试。',
					inactive: '请先保存并应用此设备配置，确认加速服务正在运行。',
					rules: '无法读取下载样本，请检查规则更新。',
					interrupted: '诊断期间服务或规则发生变化，请重新诊断。'
				};
				summary.textContent = errors[data.error] || '无法运行下载链路诊断，请重试。';
			} else {
				renderDownloadReport(data, summary, details);
			}
		} catch (_) {
			summary.textContent = '无法读取下载链路诊断结果，请重试。';
		} finally {
			retry.disabled = false;
		}
	}
	retry.addEventListener('click', load);
	load();
}

function ipNumber(address) {
	const octets = typeof address === 'string' && address.split('.');
	if (!octets || octets.length !== 4 ||
	    !octets.every(value => /^(0|[1-9]\d{0,2})$/.test(value) && Number(value) <= 255))
		return null;
	return octets.reduce((sum, value) => sum * 256 + Number(value), 0);
}

function lanDevices(hints, lan) {
	const interfaces = Array.isArray(lan['ipv4-address']) ? lan['ipv4-address'] : [];
	const routerIPs = new Set(interfaces.map(item => item.address));
	const subnets = interfaces.map(item => ({
		base: ipNumber(item.address), bits: item.mask == null || item.mask === '' ? NaN : Number(item.mask)
	}))
		.filter(item => item.base != null && Number.isInteger(item.bits) && item.bits >= 0 && item.bits <= 32)
		.map(item => {
			const size = 2 ** (32 - item.bits);
			return { first: Math.floor(item.base / size) * size, size: size };
		});
	const devices = new Map();
	Object.entries(hints).forEach(function([mac, hint]) {
		if (!hint || !/^(?:[\da-f]{2}:){5}[\da-f]{2}$/i.test(mac))
			return;
		const ips = Array.isArray(hint.ipaddrs) ? hint.ipaddrs : hint.ipv4;
		const ipv6 = Array.isArray(hint.ip6addrs) ? hint.ip6addrs : hint.ipv6;
		const hardware = mac.toUpperCase();
		if (!Array.isArray(ips))
			return;
		for (const ip of ips) {
			const number = ipNumber(ip);
			if (number == null || number >= 224 * 2 ** 24 || /^(0|127|169\.254)\./.test(ip) ||
			    routerIPs.has(ip) ||
			    !subnets.some(({ first, size }) => number >= first && number < first + size &&
			        (size <= 2 || (number !== first && number !== first + size - 1))))
				continue;
			const previous = devices.get(ip);
			if (previous) {
				if (previous.mac !== hardware) previous.ambiguous = true;
				continue;
			}
			const name = typeof hint.name === 'string' ? hint.name.trim() : '';
			devices.set(ip, {
				name: name || '未命名设备', mac: hardware, number: number,
				ipv6: Array.isArray(ipv6) ? ipv6.filter(value => typeof value === 'string' && value.includes(':')) : []
			});
		}
	});
	return devices;
}

function logRows(log) {
	return (log || '').split('\n').map(line => line.split('\t')).filter(row => row.length === 4);
}

function latestRedirects(log) {
	const hits = new Map();
	for (const [time, type, ip, detail] of logRows(log)) {
		if (type !== 'HTTP 302' || !detail || hits.has(ip))
			continue;
		const domains = /^([a-z0-9.-]+) -> ([a-z0-9.-]+)(?:\/|$)/i.exec(detail);
		if (domains)
			hits.set(ip, time + ' · ' + domains[1] + ' → ' + domains[2]);
	}
	return hits;
}

const maxDevices = 8;
const modes = {
	system: '使用系统设置',
	dns: '保留 IPv6，接管 DNS',
	block: '关闭公网 IPv6'
};

function profiles(value) {
	const entries = new Map();
	for (const row of (value || '').split(',')) {
		const [ip, mac, mode] = row.split('/');
		if (ip && Object.hasOwn(modes, mode))
			entries.set(ip, { mode, mac: mac.toUpperCase() });
	}
	return entries;
}

function selectedDevices(settings, routeKeys) {
	const saved = profiles(settings.ipv6_devices);
	const paused = new Set((settings.paused_devices || '').split(/[\s,]+/));
	const entries = new Map((settings.client || '').split(/[\s,，]+/).filter(Boolean)
		.map(ip => [ip, { mode: 'system', mac: '', ...saved.get(ip), paused: paused.has(ip) }]));
	for (const row of (settings.device_routes || '').split(',')) {
		const [ip, ...values] = row.split('/');
		if (values.length === routeKeys.length - 2)
			values.push('', '');
		if (entries.has(ip) && values.length === routeKeys.length)
			entries.get(ip).route = Object.fromEntries(routeKeys.map((key, index) => [key, values[index]]));
	}
	return entries;
}

function button(label, style, description) {
	return E('button', {
		type: 'button', class: 'cbi-button cbi-button-' + style, 'aria-label': description
	}, [label]);
}

function clientAddressError(code) {
	if (code === 'client_subnet') return '请输入路由器 LAN 子网内可用的设备 IPv4 地址。';
	if (code === 'client') return '请输入有效的设备 IPv4 地址。';
	return '无法校验 LAN IPv4 子网，请检查 LAN 状态后重试。';
}

function nodePlaceholder(key) {
	if (key === 'main2_ip') return '留空沿用 assets1 的 IP';
	if (key === 'legacy2_ip') return '留空沿用 dlassets 的 IP';
	return '自动解析';
}

return baseclass.extend({
	logRows,
	nodePlaceholder,
	render: async function(initial, validateAddresses, nodeLabels, deviceNameHelp, getForwardLog) {
		const secondaryKeys = ['main2_ip', 'legacy2_ip'];
		const routeKeys = ['filter_aaaa', 'upstream', ...Object.keys(nodeLabels).filter(key => !secondaryKeys.includes(key)), ...secondaryKeys];
		let entries = selectedDevices(initial, routeKeys);
		const table = new ui.Table(['设备', 'IPv4', 'MAC 地址', 'IPv6 策略', '操作'], { sortable: false });
		const tableNode = table.render();
		tableNode.setAttribute('aria-label', '加速设备');
		const add = button('新增设备', 'add');
		const refreshList = button('刷新设备', 'action');
		const count = E('span', { class: 'xb-muted' });
		const discoveryNotice = E('p', { class: 'xb-muted', role: 'status', hidden: true });
		const map = new form.JSONMap({ devices: {} });
		const section = map.section(form.NamedSection, 'devices', 'devices', '加速设备');
		section.option(form.DummyValue, '_table').render = () => E([
			E('div', { class: 'xb-device-table', tabindex: 0, role: 'region', 'aria-label': '设备列表' }, [tableNode]),
			discoveryNotice,
			E('div', { class: 'cbi-page-actions' }, [count, ' ', refreshList, ' ', add])
		]);
		const element = await map.render();
		element.id = 'cbi-xboxdownload-devices';
		let discovered = new Map();
		let started = false;
		let pendingDiscovery = null;
		let discoveryError = '';
		let state = initial;
		const writable = L.hasViewPermission() !== false;

		function movedAddresses(ip, mac) {
			if (!mac || discoveryError || discovered.get(ip)?.mac === mac) return [];
			return addressesForMac(mac).map(([address]) => address);
		}

		function addressesForMac(mac) {
			return Array.from(discovered).filter(([, host]) => host.mac === mac);
		}

		function targetAvailable(target) {
			return !entries.has(target) && !discovered.get(target)?.ambiguous;
		}

		function addressCell(ip, profile, matches) {
			const target = matches[0];
			let notice;
			if (matches.length > 1) notice = '发现多个候选地址，请编辑设备确认';
			else if (target) notice = '发现新地址 ' + target;
			else if (profile.mac && discovered.has(ip) && discovered.get(ip).mac !== profile.mac)
				notice = 'MAC 不匹配，已跳过 IPv4 接管';
			if (!notice) return ip;
			const cell = E('div', {}, [ip, E('small', { class: 'xb-node' }, [notice])]);
			if (matches.length === 1 && writable && targetAvailable(target)) {
				const move = button('使用新地址', 'action', '使用新地址 ' + target);
				move.addEventListener('click', () => confirmMove(ip, target, profile));
				cell.append(move);
			} else if (matches.length === 1) {
				if (entries.has(target)) cell.append(E('small', { class: 'xb-node' }, '该地址已在设备列表中'));
				else if (discovered.get(target)?.ambiguous)
					cell.append(E('small', { class: 'xb-node' }, '路由器记录了多个 MAC，请确认设备'));
			}
			return cell;
		}

		function draw() {
			count.textContent = entries.size + ' / ' + maxDevices + ' 台';
			add.disabled = entries.size >= maxDevices;
			const avoided = new Set((state.uu_avoided || '').split(','));
			const savedPauses = new Set((state.paused_devices || '').split(/[\s,]+/));
			const savedDevices = new Set((state.client || '').split(/[\s,]+/));
			const rows = Array.from(entries, ([ip, profile]) => {
				const device = discovered.get(ip);
				const matches = movedAddresses(ip, profile.mac);
				const name = (matches.length === 1 && !discovered.get(matches[0]).ambiguous ? discovered.get(matches[0]) : device)?.name;
				const edit = button('编辑', 'edit', '编辑设备 ' + ip);
				const pauseLabel = profile.paused ? '继续加速' : '暂停加速';
				const pause = button(pauseLabel, 'action', pauseLabel + ' ' + ip);
				pause.hidden = !writable;
				pause.addEventListener('click', () => {
					profile.paused = !profile.paused;
					draw();
				});
				const remove = button('移除', 'remove', '移除设备 ' + ip);
				const diagnose = button('DNS 接管诊断', 'action', 'DNS 接管诊断 ' + ip);
				diagnose.hidden = !writable || !state.running || !savedDevices.has(ip) || savedPauses.has(ip) || avoided.has(ip);
				diagnose.addEventListener('click', () => diagnoseDns(ip));
				const download = button('下载链路诊断', 'action', '下载链路诊断 ' + ip);
				download.hidden = !writable || !savedDevices.has(ip);
				download.addEventListener('click', () => diagnoseDownload(ip));
				const nat = button('NAT 连接排查', 'action', 'NAT 连接排查 ' + ip);
				nat.hidden = !savedDevices.has(ip);
				nat.addEventListener('click', () => diagnoseNat(ip));
				edit.addEventListener('click', () => openEditor(ip));
				remove.addEventListener('click', () => {
					entries.delete(ip);
					draw();
				});
				const policy = profile.route ? E('div', {}, [modes[profile.mode], E('small', { class: 'xb-node' }, ['自定义线路'])]) : modes[profile.mode];
				const savedPause = savedPauses.has(ip);
				const pauseStatus = profile.paused === savedPause ? savedPause ? '已暂停加速' : avoided.has(ip) ? '已避让 UU' : '' :
					profile.paused ? '暂停待应用' : '继续加速待应用';
				const label = name || '未命名设备';
				return [pauseStatus ? E('div', {}, [label, E('small', { class: 'xb-node' }, [pauseStatus])]) : label,
					addressCell(ip, profile, matches), profile.mac || device?.mac || '—', policy,
					E('div', {}, [
						E('div', { class: 'xb-row' }, [edit, pause, remove]),
						...(nat.hidden ? [] : [E('div', { class: 'xb-row' }, [diagnose, download, nat])])
					])];
			});
			table.update(rows, '尚未添加设备。').querySelectorAll('th[data-sortable-row]')
				.forEach(th => th.removeAttribute('data-sortable-row'));
			element.dispatchEvent(new CustomEvent('xbox-devices-changed'));
		}

		function refreshDevices() {
			if (!pendingDiscovery) {
				started = true;
				discoveryError = '';
				refreshList.disabled = true;
				discoveryNotice.hidden = true;
				pendingDiscovery = Promise.all([getHints(), getLan()]).then(([hints, lan]) => {
					discovered = lanDevices(hints, lan);
				}).catch(() => {
					discoveryError = '读取局域网设备失败，可刷新或手动填写。';
				}).finally(() => {
					pendingDiscovery = null;
					refreshList.disabled = false;
					discoveryNotice.textContent = discoveryError;
					discoveryNotice.hidden = !discoveryError;
					draw();
				});
			}
			return pendingDiscovery;
		}

		async function remapBackup(settings) {
			const addresses = Array.from(new Set(settings.client.split(/[\s,]+/).filter(Boolean)));
			const saved = profiles(settings.ipv6_devices);
			const [checks] = await Promise.all([
				Promise.all(addresses.map(ip => validateAddresses('client', ip).catch(() => null))), refreshDevices()
			]);
			if (discoveryError) throw new Error(discoveryError);
			const mapped = new Map();
			const changes = [];
			for (const [index, ip] of addresses.entries()) {
				const code = checks[index]?.error;
				if (code !== '' && code !== 'client_subnet') throw new Error(clientAddressError(code));
				const mac = saved.get(ip)?.mac;
				const current = discovered.get(ip);
				const candidates = mac ? addressesForMac(mac) : [];
				if (code === '' && (!mac || (current?.mac === mac && !current.ambiguous) || (!current && !candidates.length))) {
					mapped.set(ip, ip);
					continue;
				}
				if (!mac) throw new Error('备份中的设备 ' + ip + ' 缺少 MAC 地址，无法自动匹配。');
				if (!candidates.length) throw new Error('未找到备份中的设备 ' + ip + '。请让设备连接当前 LAN 后重新匹配。');
				if (candidates.length !== 1 || candidates[0][1].ambiguous)
					throw new Error('备份中的设备 ' + ip + ' 有多个可能的地址，请核对 LAN 后重新匹配。');
				const [target, host] = candidates[0];
				mapped.set(ip, target);
				changes.push({ ip, target, name: host.name });
			}
			const targets = Array.from(mapped.values());
			if (new Set(targets).size !== targets.length) throw new Error('多台设备匹配到了同一个 IP，请核对 LAN 后重新匹配。');
			const remapRows = value => value.split(',').map(row => {
				const separator = row.indexOf('/');
				const target = separator < 0 ? null : mapped.get(row.slice(0, separator));
				return target ? target + row.slice(separator) : row;
			}).join(',');
			return { settings: { ...settings, client: targets.join(','),
				paused_devices: (settings.paused_devices || '').split(/[\s,]+/).map(ip => mapped.get(ip) || ip).join(','),
				ipv6_devices: remapRows(settings.ipv6_devices), device_routes: remapRows(settings.device_routes) }, changes };
		}

		function confirmMove(original, target, profile) {
			const status = E('p', { class: 'xb-error', role: 'alert' });
			const cancel = button('取消', 'neutral');
			const confirm = button('确认使用新地址', 'positive');
			function available() {
				const addresses = movedAddresses(original, profile.mac);
				return entries.get(original) === profile && addresses.length === 1 && addresses[0] === target && targetAvailable(target);
			}
			const active = () => status.isConnected && document.body.classList.contains('modal-overlay-active');
			cancel.addEventListener('click', () => ui.hideModal());
			confirm.addEventListener('click', async () => {
				confirm.disabled = true;
				status.textContent = '';
				try {
					await refreshDevices();
					if (!active()) return;
					if (discoveryError) throw new Error('无法重新核对设备地址，请稍后重试。');
					if (!available()) throw new Error('设备地址记录已变化，请刷新列表后重新确认。');
					const validation = await validateAddresses('client', target).catch(() => null);
					if (!active()) return;
					if (validation?.error !== '') throw new Error(clientAddressError(validation?.error));
					if (!available()) throw new Error('设备地址记录已变化，请刷新列表后重新确认。');
					entries = new Map(Array.from(entries, ([ip, entry]) => [ip === original ? target : ip, entry]));
					ui.hideModal();
					draw();
					ui.addNotification(null, E('p', {}, '新地址已载入草稿，请「保存并应用」。'), 'info');
				} catch (error) {
					if (active()) status.textContent = error.message;
				} finally {
					confirm.disabled = false;
				}
			});
			ui.showModal('更新设备地址', [
				E('p', {}, ['IPv4 地址由 ', original, ' 改为 ', target, '。']),
				E('p', {}, ['设备 MAC：', profile.mac]),
				E('p', {}, '保留这台设备的自定义线路和 IPv6 策略。保存并应用后生效。'),
				status, E('div', { class: 'right' }, [cancel, ' ', confirm])
			], 'cbi-modal', 'xb-device-modal').setAttribute('aria-label', '更新设备地址');
		}

		async function openEditor(originalIP) {
			const editing = originalIP != null;
			if (!editing && entries.size >= maxDevices) return;
			const profile = entries.get(originalIP) || { mode: 'dns', mac: '' };
			const known = discovered.get(originalIP);
			const map = new form.JSONMap({ device: {
				ipv4: originalIP || '', ipv6: '未发现', mode: profile.mode, mac: profile.mac || known?.mac || '',
				routing: profile.route ? 'custom' : 'shared', filter_aaaa: '0', ...profile.route
			} });
			const section = map.section(form.NamedSection, 'device', 'device');
			const pickerOption = section.option(form.ListValue, 'host', '局域网设备');
			pickerOption.value('', '选择局域网设备');
			const addressOption = section.option(form.Value, 'ipv4', 'IPv4 地址',
				'IPv4 加速按此地址识别设备。建议在路由器的 DHCP 设置中为该设备保留此地址。');
			addressOption.placeholder = '例如 192.168.1.156';
			const address6Option = section.option(form.Value, 'ipv6', 'IPv6 地址');
			const modeOption = section.option(form.ListValue, 'mode', 'IPv6 策略');
			for (const [value, label] of Object.entries(modes)) modeOption.value(value, label);
			const macOption = section.option(form.Value, 'mac', 'MAC 地址');
			macOption.placeholder = 'AA:BB:CC:DD:EE:FF';
			const routingOption = section.option(form.ListValue, 'routing', '下载线路');
			routingOption.value('shared', '使用服务页设置');
			routingOption.value('custom', '自定义');
			const filterOption = section.option(form.ListValue, 'filter_aaaa', '过滤 AAAA 应答');
			filterOption.value('0', '关闭');
			filterOption.value('1', '开启');
			filterOption.depends({ routing: 'custom', mode: 'system' });
			filterOption.depends({ routing: 'custom', mode: 'block' });
			const routeOptions = Object.entries({ upstream: '上游 DNS', ...nodeLabels }).map(([key, label]) => {
				const value = section.option(form.Value, key, label);
				value.placeholder = key === 'upstream' ? '使用路由器现有 DNS' : nodePlaceholder(key);
				value.depends('routing', 'custom');
				return [key, value];
			});

			const body = await map.render();
			body.classList.add('xb-device-editor');
			const control = (option, selector) => option.getUIElement('device').node.querySelector(selector);
			const picker = control(pickerOption, 'select');
			const address = control(addressOption, 'input');
			const address6 = control(address6Option, 'input');
			const mode = control(modeOption, 'select');
			const mac = control(macOption, 'input');
			const routing = control(routingOption, 'select');
			const filter = control(filterOption, 'select');
			const routeInputs = routeOptions.map(([key, option]) => [key, control(option, 'input')]);
			function routeSettings() {
				if (routing.value !== 'custom') return null;
				return { filter_aaaa: mode.value === 'dns' ? '0' : filter.value,
					...Object.fromEntries(routeInputs.map(([key, input]) => [key, input.value.trim()])) };
			}
			address.autocomplete = 'off';
			address6.readOnly = true;
			mac.autocomplete = 'off';
			mac.maxLength = 17;
			const refresh = button('刷新设备', 'action');
			const pickerField = picker.closest('.cbi-value-field');
			pickerField.classList.add('xb-device-picker');
			pickerField.append(deviceNameHelp(), refresh);
			const status = E('p', { class: 'xb-muted', role: 'status' });
			const note = E('p', { class: 'xb-muted', hidden: true });
			const error = E('p', { class: 'xb-error', role: 'alert' });
			const cancel = button('取消', 'neutral');
			const confirm = button(editing ? '确定' : '添加', 'positive');
			cancel.classList.add('btn');
			confirm.classList.add('btn');
			body.append(status, note, error);

			function drawChoices() {
				const choices = Array.from(discovered, ([ip, device]) => ({ ip, ...device }))
					.filter(device => device.ip === originalIP || !entries.has(device.ip))
					.sort((a, b) => a.number - b.number);
				const placeholder = pendingDiscovery ? '正在读取设备…' :
					choices.length ? '选择局域网设备' : '暂无可选设备';
				picker.replaceChildren(E('option', { value: '' }, [placeholder]),
					...choices.map(device => E('option', { value: device.ip }, [
						device.name + ' · ' + device.ip
					])));
				picker.value = choices.some(device => device.ip === address.value.trim()) ? address.value.trim() : '';
				picker.disabled = !!pendingDiscovery || choices.length === 0;
				refresh.disabled = !!pendingDiscovery;
				status.textContent = discoveryError;
			}

			let redirects = new Map();
			function updateNote() {
				const ip = address.value.trim(), device = discovered.get(ip);
				const reports = [];
				const typedMac = mac.value.trim().replace(/-/g, ':').toUpperCase();
				if (device && typedMac && typedMac !== device.mac)
					reports.push('路由器记录的 MAC 为 ' + device.mac + '，请确认设备。');
				const ipv6 = device?.ipv6.find(value => /^[23][0-9a-f]{3}:/i.test(value)) || device?.ipv6[0];
				address6.value = ipv6 || '未发现';
				if ((state.uu_avoided || '').split(',').includes(ip)) {
					reports.push('已避让 UU');
				} else if (state.running && (state.client || '').split(',').includes(ip) &&
				    !(state.paused_devices || '').split(/[\s,]+/).includes(ip)) {
					reports.push('IPv4 加速已启用');
					const currentMode = profiles(state.ipv6_devices).get(ip)?.mode;
					if (currentMode === 'dns' && state.ipv6_dns_active)
						reports.push('IPv6 DNS 接管已启用');
					if (currentMode === 'block' && state.ipv6_block_active)
						reports.push('公网 IPv6 限制已启用');
					if (state.http_running && state.log_mode !== 'off') {
						const hit = redirects.get(ip);
						if (hit) reports.push('最近 302 ' + hit);
					}
				}
				note.textContent = reports.join(' · ');
				note.hidden = !reports.length;
			}

			function loadChoices() {
				const loaded = refreshDevices();
				drawChoices();
				return loaded.then(() => { drawChoices(); updateNote(); });
			}

			picker.addEventListener('change', function() {
				address.value = picker.value;
				mac.value = discovered.get(picker.value)?.mac || '';
				error.textContent = '';
				updateNote();
			});
			address.addEventListener('input', function() {
				// A changed address needs its own MAC instead of the previous device's.
				if (address.value.trim() !== picker.value) {
					mac.value = discovered.get(address.value.trim())?.mac || '';
					drawChoices();
				}
				error.textContent = '';
				updateNote();
			});
			mode.addEventListener('change', function() { error.textContent = ''; updateNote(); });
			mac.addEventListener('input', function() { error.textContent = ''; updateNote(); });
			refresh.addEventListener('click', loadChoices);
			cancel.addEventListener('click', () => ui.hideModal());
			confirm.addEventListener('click', async function() {
				const ip = address.value.trim();
				const value = mac.value.trim().replace(/-/g, ':').toUpperCase();
				const policy = mode.value;
				const route = routeSettings();
				if (route && ['main_ip', 'main2_ip', 'legacy_ip', 'legacy2_ip'].some(key => route[key].includes(':'))) {
					error.textContent = 'Xbox cn1、cn2 线路请填写公网 IPv4 节点。';
					return;
				}
				if (route && Object.values(route).some(value => !/^[0-9a-f:.]*$/i.test(value))) {
					error.textContent = '请检查自定义线路里的 DNS 和 CDN IP 地址。';
					return;
				}
				if (ipNumber(ip) == null) {
					error.textContent = '请输入有效的设备 IPv4 地址，且与路由器地址不同。';
					address.focus();
					return;
				}
				if (ip !== originalIP && entries.has(ip)) {
					error.textContent = '此 IPv4 地址已添加。';
					address.focus();
					return;
				}
				if ((value || policy !== 'system') && (!/^[0-9A-F][02468ACE](?::[0-9A-F]{2}){5}$/.test(value) ||
				    value === '00:00:00:00:00:00')) {
					error.textContent = '当前 IPv6 策略需要有效的设备 MAC 地址。';
					mac.focus();
					return;
				}
				if (value && Array.from(entries).some(([otherIP, other]) =>
					otherIP !== originalIP && other.mac === value)) {
					error.textContent = '该 MAC 地址已用于另一台设备。';
					mac.focus();
					return;
				}
				if (ip !== originalIP) {
					confirm.disabled = true;
					let validation;
					try {
						validation = await validateAddresses('client', ip);
					} catch (failure) {
						validation = {};
					} finally {
						confirm.disabled = false;
					}
					if (!body.isConnected || !document.body.classList.contains('modal-overlay-active') ||
					    ip !== address.value.trim() || policy !== mode.value ||
					    JSON.stringify(route) !== JSON.stringify(routeSettings()) ||
					    value !== mac.value.trim().replace(/-/g, ':').toUpperCase())
						return;
					if (validation?.error !== '') {
						error.textContent = clientAddressError(validation?.error);
						address.focus();
						return;
					}
				}
				if (editing && originalIP !== ip) entries.delete(originalIP);
				entries.set(ip, { mode: policy, mac: value, route, paused: !!profile.paused });
				ui.hideModal();
				draw();
			});
			const title = editing ? '编辑设备' : '新增设备';
			const dialog = ui.showModal(title, [
				body,
				E('div', { class: 'button-row' }, [cancel, ' ', confirm])
			], 'cbi-modal', 'xb-device-modal');
			dialog.setAttribute('role', 'dialog');
			dialog.setAttribute('aria-label', title);
			drawChoices();
			updateNote();
			if (editing && state.http_running && state.log_mode !== 'off') {
				getForwardLog().then(log => {
					redirects = latestRedirects(log);
					updateNote();
				}).catch(() => {});
			}
			if (!started) loadChoices();
			else if (pendingDiscovery) pendingDiscovery.then(() => { drawChoices(); updateNote(); });
		}

		add.addEventListener('click', () => openEditor());
		refreshList.addEventListener('click', refreshDevices);
		draw();
		return {
			element,
			openEditor,
			selected: function() {
				return Array.from(entries.keys()).filter(ip => ipNumber(ip) != null)
					.map(ip => ({ ip, device: discovered.get(ip), paused: entries.get(ip).paused }));
			},
			discoveredName: function(ip) {
				const device = discovered.get(ip);
				const mac = profiles(state.ipv6_devices).get(ip)?.mac;
				if (!device || device.ambiguous || (mac && mac !== device.mac) || device.name === '未命名设备') return '';
				return device.name;
			},
			addressChanges: function() {
				return Array.from(entries).flatMap(([ip, profile]) => {
					const matches = movedAddresses(ip, profile.mac);
					const next = discovered.get(matches[0]);
					return matches.length === 1 && !next.ambiguous ? [{ ip, nextIP: matches[0], name: next.name }] : [];
				});
			},
			values: function() {
				return {
					client: Array.from(entries.keys()).join(','),
					paused_devices: Array.from(entries).filter(([, profile]) => profile.paused).map(([ip]) => ip).join(','),
					ipv6_devices: Array.from(entries, ([ip, { mode, mac }]) =>
						[ip, mac, mode].join('/')).join(','),
					device_routes: Array.from(entries).filter(([, profile]) => profile.route)
						.map(([ip, { route }]) => {
							// Preserve explicit overrides even if they match today's primary IPs.
							const keys = route.main2_ip || route.legacy2_ip ? routeKeys : routeKeys.slice(0, -2);
							return [ip, ...keys.map(key => route[key])].join('/');
						}).join(',')
				};
			},
			update: function(data) {
				const changed = data.running !== state.running || data.client !== state.client ||
					data.paused_devices !== state.paused_devices || data.uu_avoided !== state.uu_avoided;
				state = data;
				if (changed) draw();
			},
			remapBackup,
			restoreDraft: function(settings) {
				entries = selectedDevices(settings, routeKeys);
				draw();
			},
			refresh: refreshDevices
		};
	}
});
