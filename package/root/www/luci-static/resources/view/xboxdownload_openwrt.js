'use strict';
'require view';
'require form';
'require rpc';
'require ui';
'require poll';
'require session';
'require xboxdownload_openwrt.speed as speedTest';
'require xboxdownload_openwrt.devices as devicePicker';
'require xboxdownload_openwrt.about as aboutPage';
'require xboxdownload_openwrt.rules as rulePanel';
'require xboxdownload_openwrt.proxy as proxyPanel';
'require xboxdownload_openwrt.backup as backupPanel';

const getStatus = rpc.declare({
	object: 'xboxdownload_openwrt', method: 'status', params: ['logs', 'check_conflict'], reject: true
});
const configure = rpc.declare({
	object: 'xboxdownload_openwrt', method: 'configure',
	params: ['client', 'main_ip', 'legacy_ip', 'enabled', 'extra', 'background'], reject: true
});
const configureStatus = rpc.declare({
	object: 'xboxdownload_openwrt', method: 'configure_status', params: ['job'], reject: true
});
const validateAddresses = rpc.declare({
	object: 'xboxdownload_openwrt', method: 'validate_addresses', params: ['kind', 'addresses'], reject: true
});
const validateBackup = rpc.declare({
	object: 'xboxdownload_openwrt', method: 'validate_backup', params: ['settings'], reject: true
});
const clearLogs = rpc.declare({ object: 'xboxdownload_openwrt', method: 'clear_logs', reject: true });
const exportDiagnosticLog = rpc.declare({
	object: 'xboxdownload_openwrt', method: 'export_diagnostic_log', params: ['scope'], reject: true
});
const extraKeys = ['upstream', 'probe_domain', 'main2_ip', 'legacy2_ip', 'global_ip', 'app_ip', 'ps_ip', 'ns_ip', 'ea_ip', 'battle_ip',
	'mode', 'deployment', 'alias_start', 'filter_aaaa', 'dns_port', 'http_port', 'http_backend', 'nginx_path', 'log_mode', 'log_path', 'ipv6_devices', 'device_routes', 'paused_devices', 'avoid_uu'];
const pendingKey = 'xboxdownload-openwrt.pending-settings';
const serviceLogLimitKey = 'xboxdownload-openwrt.service-log-limit';
const viewPath = 'admin/services/xboxdownload_openwrt';
const deploymentLabels = { gateway: '主路由', shared: '旁路由（精简模式）', aliases: '旁路由（完整模式）' };
const settingDefaults = { avoid_uu: '1', deployment: 'gateway', mode: 'redirect', filter_aaaa: '0', dns_port: '25353', http_port: '18080', http_backend: 'auto', log_mode: 'http', log_path: '0' };
const modeLabels = { redirect: '跳转加速（DNS + HTTP 302）', dns: '节点加速（仅 DNS）' };
const dnsPauseNotices = {
	unavailable: '上游 DNS 探测失败，已撤下加速接管。设备使用系统 DNS，探测恢复后自动继续。',
	dns_unavailable: '本地 DNS 服务探测失败，已撤下加速接管。设备使用系统 DNS，探测恢复后自动继续。'
};

function dnsPaused(state) {
	return state.enabled && !state.running && Object.hasOwn(dnsPauseNotices, state.upstream_state);
}

const fibNotice = 'IPv6 DNS 接管规则校验失败。请检查固件是否已安装 kmod-nft-fib，或在「设备」页将「保留 IPv6，接管 DNS」改为「使用系统设置」。';
const errors = {
	client: '请输入 1–8 个局域网设备 IPv4 地址，并确保它们和路由器地址不同。',
	client_subnet: '设备 IPv4 必须是路由器 LAN 子网内可用的主机地址。',
	lan_subnet: '无法读取路由器的 LAN IPv4 子网，请检查 LAN 状态。',
	cdn: 'CDN 节点必须是公网 IPv4 或 IPv6 地址。',
	cdn_family: 'Xbox cn1、cn2 线路请填写公网 IPv4 节点。',
	upstream: '上游 DNS 必须是有效 IP 地址。',
	probe_domain: '请输入有效的探测域名，例如 dns.example.com。',
	dns_port: 'DNS 起始端口必须是 1024–65535 的整数。',
	http_port: 'HTTP 302 监听端口必须是 1024–65535 的整数。',
	listener_ports: 'DNS 起始端口和 HTTP 302 监听端口必须不同。',
	ipv6: '已配置 IPv6 CDN 节点，请先关闭 AAAA 过滤。',
	ipv6_device: '请检查加速设备的 IPv4 与 IPv6 策略。接管 DNS 或关闭公网 IPv6 时，需要填写设备的 MAC 地址。',
	ipv6_mac_duplicate: '同一个 MAC 地址只能配置一次 IPv6 策略，请检查加速设备列表。',
	ipv6_reload: '设备配置已升级，请刷新页面后再保存。',
	ipv6_filter: '保留 IPv6 的设备需要关闭其自定义线路的 AAAA 过滤。',
	ipv6_cdn: '关闭公网 IPv6 的设备只能在自定义线路中填写 IPv4 节点。',
	device_routes: '请检查设备的自定义线路，并确认设备仍在已选列表中。',
	paused_devices: '暂停的设备必须在已选设备列表中。请刷新后重新核对。',
	lan: '路由器的 lan 接口没有可用的 IPv4 地址。',
	lan_ipv6: 'LAN 暂无可用的 IPv6 链路本地地址，已恢复原设置。',
	nft_fib: '已恢复原设置。' + fibNotice,
	dns_upstream: '无法验证普通域名的 DNS 转发，已恢复原设置。',
	dns_profile: '独立 DNS 探测失败，已恢复原设置。请查看「插件日志」。',
	deployment: '请选择有效的部署模式。',
	alias_start: '请预留同一 LAN 网段内的 17 个连续地址，避开路由器和加速设备的地址。',
	alias_busy: '无法绑定 17 个独立 IP。请检查地址占用、LAN 接口和 IPv4 转发设置。',
	http_backend: '请选择自动、uhttpd 或 nginx。',
	missing_uhttpd: '未安装 uhttpd。请先安装，或将 HTTP 后端改为「自动」。',
	missing_nginx: '未找到 nginx。请安装带 HTTP rewrite 模块的 nginx、指定程序路径，或将 HTTP 后端改为「自动」。',
	nginx_path: '请检查 nginx 程序路径。请选择可执行的 ELF 二进制文件，文件和上级目录须归 root 所有，且组和其他用户不能写入。',
	'nginx version not recognized': '无法从程序的 -V 输出识别 nginx 版本。请检查 nginx 程序路径。',
	missing_auto: `请安装 uhttpd 或带 HTTP rewrite 模块的 nginx。已有 nginx 可手动指定程序路径。也可在「设置 → 默认线路」选择「${modeLabels.dns}」。`,
	'nginx HTTP rewrite module unavailable': '当前 nginx 缺少 HTTP rewrite 模块，无法执行 302 跳转。请换用包含该模块的 nginx，或选择 uhttpd。',
	'nginx could not start': '无法运行 nginx，请检查程序及其依赖库。',
	nginx_config: 'nginx 独立配置检查失败。请查看「插件日志」中的具体原因。',
	http_redirect: 'HTTP 302 跳转检查失败，已恢复原设置。',
	start: '服务启动失败，已恢复原设置。请查看系统日志。',
	stop: '无法确认服务已停止，已恢复原设置。',
	rollback: '无法恢复旧设置或服务。已撤下接管规则，请查看系统日志。',
	rollback_rules: '无法恢复旧设置或服务，也无法确认接管规则已撤下。请查看系统日志。',
	job_lost: '无法确认配置操作结果。请刷新服务状态后再试。',
	save: '保存设置失败。',
	busy: '配置正在更新，请稍后再试。'
};
const serviceErrors = {
	nft_fib: fibNotice,
	'LAN IPv4 unavailable': 'LAN 暂无 IPv4 地址。',
	'Invalid settings: lan_subnet': errors.lan_subnet,
	'Invalid settings: deployment': errors.deployment,
	'Invalid settings: alias_start': errors.alias_start,
	'Could not reserve LAN addresses': errors.alias_busy,
	'Invalid settings: client': errors.client,
	'Invalid settings: client_subnet': errors.client_subnet,
	'Invalid settings: cdn': errors.cdn,
	'Invalid settings: dns_nat_priority': 'UCI 中的 DNS 接管优先级无效。请填写大于 -200 的整数，或删除该选项以使用默认值。',
	'Could not prepare the runtime directory': '无法设置运行目录权限，请查看插件日志。',
	'LAN IPv6 unavailable': 'LAN 暂无可用的 IPv6 链路本地地址。',
	'Could not set DNS upstream': '无法加载 DNS 上游配置，设备使用系统 DNS。',
	'Could not forward ordinary DNS queries': '无法验证普通域名的 DNS 转发，加速启动失败，设备使用系统 DNS。',
	'Could not verify device DNS profiles': '独立 DNS 探测失败，请查看「插件日志」。',
	'Could not verify HTTP 302 redirects': 'HTTP 302 跳转检查失败，已撤下加速接管规则。',
	'Could not remove interception rules': '无法撤下接管规则，请查看系统日志。',
	'Could not restore previous settings or service': '无法恢复旧设置或服务，已撤下接管规则。',
	'Could not restore previous settings or verify rule removal': '无法恢复旧设置或服务，也无法确认接管规则已撤下。',
	'A download service stopped; system DNS restored': '加速监听已退出，设备已恢复使用系统 DNS。',
	'Supervisor exited unexpectedly; system DNS restored': '监督进程异常退出，已撤下接管规则。',
	'Could not activate nftables rules': '无法启用转发规则，设备继续使用系统 DNS。'
};

const backendErrors = {
	'Missing HTTP backend: auto': errors.missing_auto,
	'Missing HTTP backend: uhttpd': errors.missing_uhttpd,
	'Missing HTTP backend: nginx': errors.missing_nginx,
	'Invalid settings: nginx_path': errors.nginx_path,
	'nginx version not recognized': errors['nginx version not recognized'],
	'nginx HTTP rewrite module unavailable': errors['nginx HTTP rewrite module unavailable'],
	'nginx could not start': errors['nginx could not start'],
	'nginx configuration test failed': errors.nginx_config
};

function httpBackendNotice(data) {
	if (data.mode === 'dns' || data.running) return '';
	const { uhttpd, nginx } = data.http_backends || {};
	if (data.nginx_path && nginx === false && (data.http_backend === 'nginx' ||
		(data.http_backend !== 'uhttpd' && uhttpd === false))) return errors.nginx_path;
	if (uhttpd === false && nginx === false) return errors.missing_auto;
	if (data.http_backend === 'uhttpd' && uhttpd === false) return errors.missing_uhttpd;
	if (data.http_backend === 'nginx' && nginx === false) return errors.missing_nginx;
	// A newly installed backend can resolve an earlier startup error without a restart.
	if (data.http_backends && data.error?.startsWith('Missing HTTP backend: ')) return '';
	return backendErrors[data.error] || '';
}

function listenerError(message) {
	const inUse = /^(DNS|HTTP) listener port (\d+) is in use$/.exec(message);
	if (inUse) return `${inUse[1]} 监听端口 ${inUse[2]} 已被占用。`;
	const failed = /^Could not start or verify (DNS|HTTP) on port (\d+)$/.exec(message);
	if (failed) return `无法验证 ${failed[1]} 监听（${failed[2]}）。`;
	if (message === 'No free device DNS listener port') return 'DNS 起始端口之后没有足够的空闲端口。';
	return '';
}

function notify(message, style = 'error') {
	ui.addNotification(null, E('p', {}, [message]), style);
}

function downloadText(filename, text) {
	const url = URL.createObjectURL(new Blob([text], { type: 'text/plain;charset=utf-8' }));
	const link = E('a', { href: url, download: filename, hidden: true });
	document.body.append(link);
	link.click();
	link.remove();
	setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function diagnosticSummary(detail) {
	if (detail.includes("invalid number 'imeout=1'"))
		return 'BusyBox 将 -timeout=1 解析成了短参数 -t，无法把 imeout=1 转换为数字。';
	if (detail.includes('owned-aliases or owned-ips is missing or empty'))
		return '旁路由地址归属记录或地址清单缺失，已保留地址隔离。';
	if (detail.includes('addresses with label') && detail.includes('Input guards retained.'))
		return '网卡上仍有插件绑定的独立地址，已保留地址隔离。';
	const lines = detail.split('\n').filter(line => line.trim());
	const listener = /^(dnsmasq|nginx|uhttpd) \((.+), exit (\d+)\)$/m.exec(detail);
	if (listener) {
		const [, component, endpoint, status] = listener;
		const port = /port (\d+)/.exec(endpoint)?.[1];
		const device = /device DNS for (\S+)/.exec(endpoint)?.[1];
		const location = [device, port && `端口 ${port}`].filter(Boolean).join('，');
		const header = `${component} 监听进程退出（${location}，退出码 ${status}）。`;
		if (/address already in use/i.test(detail)) return header + '端口已被占用。';
		if (/permission denied/i.test(detail)) return header + '权限不足。';
		if (/cannot assign requested address/i.test(detail)) return header + '监听地址不可用。';
		const cause = lines[lines.indexOf(listener[0]) + 1];
		return header + (cause && cause !== 'No listener error output' ? cause : '进程未输出具体原因。');
	}
	const cause = lines.find(line => /(?:error|failed|invalid|bad option|cannot|denied|no such|timed out|emerg|nslookup:)/i.test(line));
	if (cause) return cause.trim();
	const expected = /^Expected A record: (.+)$/m.exec(detail);
	const actual = /^Received A records: (.+)$/m.exec(detail);
	if (expected && actual) {
		if (detail.includes('No DNS response')) return 'DNS 查询没有返回任何输出。';
		if (actual[1] === 'none') return `DNS 未返回 A 记录，预期地址为 ${expected[1]}。`;
		return `DNS 返回了 ${actual[1]}，预期地址为 ${expected[1]}。`;
	}
	return (lines[0] || '').trim();
}

function diagnosticButton(reply, message) {
	const detail = reply.diagnostic || reply.rollback_diagnostic;
	const button = E('button', { type: 'button', class: 'cbi-button' }, ['查看错误详情']);
	button.addEventListener('click', () => {
		const text = [message, reply.diagnostic, reply.rollback_diagnostic &&
			'恢复原设置时的错误\n' + reply.rollback_diagnostic].filter(Boolean).join('\n\n');
		const output = E('pre', { class: 'xb-error-detail' });
		output.textContent = text;
		const copy = E('button', { type: 'button', class: 'cbi-button' }, ['复制详情']);
		copy.addEventListener('click', async () => {
			try {
				await navigator.clipboard.writeText(text);
				copy.textContent = '已复制';
			} catch (error) {
				const selection = window.getSelection();
				selection.selectAllChildren(output);
				copy.textContent = '已选中，请手动复制';
			}
		});
		const save = E('button', { type: 'button', class: 'cbi-button' }, ['导出详情']);
		save.addEventListener('click', () => downloadText('xboxdownload-error.txt', text + '\n'));
		const close = E('button', { type: 'button', class: 'cbi-button' }, ['关闭']);
		close.addEventListener('click', () => ui.hideModal());
		ui.showModal('错误详情', [output, E('div', { class: 'xb-row' }, [copy, save, close])]);
	});
	return E('div', {}, [E('p', {}, [diagnosticSummary(detail)]), button]);
}

function showReadonlyValues(container, values) {
	for (const [index, value] of values.entries()) {
		const row = container.children[index] || container.appendChild(E('div', { class: 'xb-overview-value' }));
		if (row.textContent !== value) row.textContent = value;
	}
	while (container.children.length > values.length)
		container.lastElementChild.remove();
}

function settingsSection(name, title, initial) {
	const map = new form.JSONMap({ [name]: { ...initial } });
	return map.section(form.NamedSection, name, name, title);
}

async function renderSettings(section) {
	const node = await section.map.render();
	node.id = 'cbi-xboxdownload-' + section.section;
	return node;
}

function helpTooltip(label, description) {
	return E('button', {
		type: 'button', class: 'cbi-button cbi-button-neutral xb-help-button', 'aria-label': label,
		'data-tooltip': description, 'data-tooltip-style': 'xb-help-tooltip', 'aria-description': description
	}, ['?']);
}

function normalizeClients(value) {
	return Array.from(new Set(value.split(/[\s,，]+/).filter(Boolean))).join(',');
}

function sameSetting(key, first, second) {
	first ??= settingDefaults[key] || '';
	second ??= settingDefaults[key] || '';
	if (key === 'client') return normalizeClients(first) === normalizeClients(second);
	if (key === 'paused_devices') return normalizeClients(first).split(',').sort().join(',') ===
		normalizeClients(second).split(',').sort().join(',');
	if (key === 'ipv6_devices') {
		const active = value => value.toUpperCase().split(',').filter(row => !row.endsWith('//SYSTEM')).sort().join(',');
		return active(first) === active(second);
	}
	return first === second;
}

function allDevicesPaused(state) {
	return Boolean(state.client) && sameSetting('paused_devices', state.client, state.paused_devices);
}

function mergePauses(base, draft, current) {
	const addresses = value => new Set(normalizeClients(value || '').split(',').filter(Boolean));
	const before = addresses(base);
	const wanted = addresses(draft);
	const merged = addresses(current);
	for (const ip of before) if (!wanted.has(ip)) merged.delete(ip);
	for (const ip of wanted) if (!before.has(ip)) merged.add(ip);
	return Array.from(merged).join(',');
}

function formatUptime(seconds) {
	if (seconds == null) return '—';
	const days = Math.floor(seconds / 86400);
	const hours = Math.floor(seconds / 3600) % 24;
	const minutes = Math.floor(seconds / 60) % 60;
	return [days && days + ' 天', (days || hours) && hours + ' 小时', minutes + ' 分', seconds % 60 + ' 秒']
		.filter(Boolean).join(' ');
}

function usesIndependentIPs(settings) {
	return settings.mode === 'redirect' && settings.deployment === 'aliases';
}

function settingsPatch(settings, original) {
	const patch = Object.fromEntries(Object.entries(settings).filter(([key, value]) =>
		!sameSetting(key, value, original[key])));
	if ('client' in patch || 'ipv6_devices' in patch || 'device_routes' in patch) {
		patch.client = settings.client;
		patch.ipv6_devices = settings.ipv6_devices;
	}
	return patch;
}

return view.extend({
	load: async function() {
		const cached = session.getLocalData('menu');
		const oldEntry = cached?.children?.admin?.children?.services?.children?.xboxdownload_openwrt;
		if (oldEntry?.action?.type === 'view' || (oldEntry?.children && !oldEntry.children.settings)) {
			ui.menu.flushCache();
			if (session.getLocalData('menu') == null) location.reload();
		}
		for (let attempt = 0; attempt < 3; attempt++) {
			try {
				const status = await getStatus('none', 1);
				if (typeof status?.enabled === 'boolean') return status;
			} catch (error) { /* rpcd may still be registering the plugin. */ }
			if (attempt < 2) await new Promise(resolve => setTimeout(resolve, 1000));
		}
		return null;
	},
	addFooter: function() {
		return this.stageSettings ? this.super('addFooter', arguments) : E([]);
	},
	handleSave: function() {
		return this.stageSettings();
	},
	handleReset: function() {
		return this.restoreSettings(true);
	},
	handleSaveApply: function() {
		return this.submitSettings();
	},

	render: async function(initial) {
		if (initial == null) {
			return E('section', { class: 'cbi-section' }, [
				E('p', { role: 'alert' }, '暂时无法读取 Xbox 下载助手状态。请稍后重试，或到系统日志查看错误。'),
				E('button', { type: 'button', class: 'cbi-button cbi-button-action', click: () => location.reload() }, '重试')
			]);
		}
		const nodeLabels = {
			main_ip: 'Xbox CN1（assets1）下载 IP', main2_ip: 'Xbox CN1（assets2）下载 IP',
			legacy_ip: 'Xbox CN2（dlassets）下载 IP', legacy2_ip: 'Xbox CN2（dlassets2）下载 IP', global_ip: 'Xbox com 下载 IP',
			app_ip: '微软商店 / Xbox 应用 IP', ps_ip: 'PlayStation 下载 IP', ns_ip: 'Nintendo Switch 下载 IP',
			ea_ip: 'EA 下载 IP', battle_ip: '战网国际服下载 IP'
		};
		const settings = settingsSection('settings', null, { ...settingDefaults, ...initial });
		settings.tab('routes', '默认线路');
		settings.tab('dns', 'DNS 设置');
		settings.tab('ports', '端口与后端');
		settings.tab('proxy', '兼容模式');
		settings.tab('accelerator', '加速器避让');
		settings.tab('rules', '规则更新');
		const refreshRules = rulePanel.render(settings, L.hasViewPermission() !== false);
		settings.tab('config', '配置备份');
		const proxy = proxyPanel.render(L.hasViewPermission() !== false);
		settings.taboption('proxy', form.DummyValue, '_proxy').render = () => proxy.element;
		const logSettings = settingsSection('logging', null, initial);
		const serviceLogLimits = [8, 16, 32];
		let serviceLogLimit = 32;
		try {
			const stored = Number(localStorage.getItem(serviceLogLimitKey));
			if (serviceLogLimits.includes(stored)) serviceLogLimit = stored;
		} catch (error) { /* Use the default when storage is unavailable. */ }
		const logTable = new ui.Table(['时间', '客户端 IP', '请求', '域名 / 跳转'], { sortable: false });
		const log = E('div', { class: 'xb-log' }, [logTable.render()]);
		const clear = E('button', { class: 'cbi-button cbi-button-remove', type: 'button',
			title: '仅重置此页显示，旧记录仍保留在系统日志中。' }, ['重置日志显示']);
		const options = {};
		function option(section, type, key, label, description, tab) {
			const value = tab ? section.taboption(tab, type, key, label, description) : section.option(type, key, label, description);
			options[key] = value;
			return value;
		}
		const uu = settingsSection('uu', 'UU 加速器', { avoid_uu: initial.avoid_uu ?? settingDefaults.avoid_uu });
		uu.option(form.DummyValue, '_uu_status', '运行状态').default = '—';
		const uuDevices = E('div');
		uu.option(form.DummyValue, '_uu_devices', '加速设备').renderWidget = () => uuDevices;
		option(uu, form.Flag, 'avoid_uu', '自动避让',
			'加速期间暂停接管该设备，结束后自动恢复。手动暂停的设备保持不变。').default = settingDefaults.avoid_uu;
		settings.taboption('accelerator', form.DummyValue, '_uu').render = () => renderSettings(uu);
		const mode = option(settings, form.ListValue, 'mode', '服务模式', null, 'routes');
		mode.default = 'redirect';
		for (const [key, label] of Object.entries(modeLabels)) mode.value(key, label);
		const deployment = option(settings, form.ListValue, 'deployment', '部署模式',
			'旁路由模式为试验性功能。若 Xbox 登录或下载异常，请先恢复原来的 DNS 设置。', 'routes');
		deployment.default = 'gateway';
		for (const [key, label] of Object.entries(deploymentLabels)) deployment.value(key, label);
		option(settings, form.Value, 'alias_start', '独立 IP 起始地址',
			'请在主路由 DHCP 地址池外预留连续 17 个空闲地址。插件会检查在线冲突，无法识别关机设备或未来的 DHCP 租约。', 'routes').placeholder = '例如 192.168.1.220';
		for (const [key, label] of Object.entries(nodeLabels)) {
			option(settings, form.Value, key, label, null, 'routes').placeholder = devicePicker.nodePlaceholder(key);
		}
		option(settings, form.Value, 'upstream', '上游 DNS', null, 'dns').placeholder = '使用路由器现有 DNS';
		option(settings, form.Value, 'probe_domain', 'DNS 探测域名',
			'可填写一个本网络允许解析且返回公网 IPv4 的域名。插件优先查询它，失败时再使用内置探针。', 'dns').placeholder = '使用内置探针';
		option(settings, form.Flag, 'filter_aaaa', '过滤默认线路 DNS 应答中的 IPv6 地址',
			'开启后，使用默认线路的设备通过插件查询域名时只会收到 IPv4 地址。选择「保留 IPv6，接管 DNS」的设备仍可查询普通域名的 IPv6 地址。', 'dns');
		option(settings, form.Value, 'dns_port', 'DNS 起始端口',
			'默认 25353。需要独立 DNS 实例的设备会从后续空闲端口分配。', 'ports').datatype = 'range(1024,65535)';
		option(settings, form.Value, 'http_port', 'HTTP 302 监听端口',
			'默认 18080。所有设备共用，仅在启用「跳转加速」时监听。', 'ports').datatype = 'range(1024,65535)';
		const runtimePorts = E('div', { class: 'xb-overview-values' });
		settings.taboption('ports', form.DummyValue, '_runtime_ports', '当前监听端口').renderWidget = () => runtimePorts;

		const backend = option(settings, form.ListValue, 'http_backend', 'HTTP 后端',
			'自动模式优先使用 uhttpd，未安装时使用 nginx。选择「节点加速」时不启动 HTTP 后端。', 'ports');
		backend.default = 'auto';
		backend.value('auto', '自动');
		backend.value('uhttpd', 'uhttpd');
		backend.value('nginx', 'nginx');
		option(settings, form.Value, 'nginx_path', 'nginx 程序路径',
			'留空自动查找。手动指定时填写 /usr、/opt、/bin 或 /sbin 下名为 nginx 的可执行文件绝对路径，例如 /opt/sbin/nginx。程序需包含 HTTP rewrite 模块。', 'ports').placeholder = '自动查找，优先 /usr/sbin/nginx';
		const backendSources = E('div', { class: 'xb-overview-values' });
		settings.taboption('ports', form.DummyValue, '_http_backends', 'HTTP 组件来源').renderWidget = () => backendSources;
		settings.taboption('config', form.DummyValue, '_config_backup', '配置文件').renderWidget = () => backupPanel.render({
			keys: ['client', 'main_ip', 'legacy_ip', ...extraKeys], defaults: settingDefaults, modeLabels,
			read: getStatus, isUpdating: () => updating, writable: L.hasViewPermission() !== false,
			validate: async saved => {
				try {
					const result = await validateBackup(JSON.stringify(saved));
					return { code: result?.error, message: result?.error === '' ? '' : errors[result?.error] || '备份中的设置无效。' };
				} catch (error) {
					return { message: '无法在路由器上验证配置，请稍后重试。' };
				}
			},
			remap: saved => devices.remapBackup(saved),
			restore: saved => { restoreFields(saved); updateControls(); }
		});
		logSettings.tab('recent-logs', '转发日志');
		logSettings.tab('service-events', '插件日志');
		logSettings.tab('log-settings', '日志设置');
		const recentLogs = logSettings.taboption('recent-logs', form.DummyValue, '_recent_logs');
		recentLogs.render = () => E([
			log,
			E('div', { class: 'cbi-page-actions' }, [E('small', { class: 'xb-muted' }, ['最多 32 条']), ' ', clear])
		]);
		const serviceEvents = logSettings.taboption('service-events', form.TextValue, '_service_events', null,
			'显示最近的插件运行事件。');
		serviceEvents.readonly = true;
		serviceEvents.rows = 7;
		serviceEvents.wrap = true;
		serviceEvents.monospace = true;
		const forwardSettings = settingsSection('forward-log-settings', '转发日志设置', initial);
		const logMode = option(forwardSettings, form.ListValue, 'log_mode', '记录范围');
		logMode.default = 'http';
		logMode.value('http', '仅 HTTP 302');
		logMode.value('all', 'HTTP 302 和 DNS 查询');
		logMode.value('off', '关闭');
		option(forwardSettings, form.Flag, 'log_path', '显示跳转路径', '省略查询参数。');
		const pluginSettings = settingsSection('plugin-log-settings', '插件日志设置', { display_lines: String(serviceLogLimit) });
		const logLimit = pluginSettings.option(form.ListValue, 'display_lines', '显示条数', '仅应用于当前浏览器，选择后立即生效。');
		for (const limit of serviceLogLimits) logLimit.value(String(limit), limit + ' 条');
		const [settingsForm, forwardLogForm, pluginLogForm] = await Promise.all(
			[settings, forwardSettings, pluginSettings].map(renderSettings));
		const uuStatus = settingsForm.querySelector('[data-name="_uu_status"] output');
		logSettings.taboption('log-settings', form.DummyValue, '_log_settings').render = () =>
			E('div', { class: 'xb-log-settings' }, [forwardLogForm, pluginLogForm]);
		const logForm = await renderSettings(logSettings);
		const serviceLogField = logForm.querySelector('[data-name="_service_events"]');
		const serviceLog = serviceLogField.querySelector('textarea');
		serviceLog.setAttribute('aria-label', '插件日志记录');
		const displayedLogLimit = E('span');
		const serviceLogDescription = serviceLogField.querySelector('.cbi-value-description');
		serviceLogDescription.replaceChildren(
			displayedLogLimit,
			'更多记录可在 OpenWrt「',
			E('a', { class: 'xb-system-log-link', href: L.url('admin', 'status', 'logs', 'syslog') }, ['状态 → 系统日志']),
			'」查看。');
		const diagnosticScopes = { current: '本次启动', failed: '最近一次启动失败' };
		const diagnosticScope = E('select', { 'aria-label': '诊断日志导出范围' },
			Object.entries(diagnosticScopes).map(([value, label]) => E('option', { value }, [label])));
		const exportLog = E('button', { type: 'button', class: 'cbi-button cbi-button-action' }, ['导出诊断日志']);
		serviceLogDescription.after(E('div', { class: 'xb-row xb-diagnostic-actions' }, [diagnosticScope, exportLog]));
		exportLog.addEventListener('click', async function() {
			const scope = diagnosticScope.value;
			exportLog.disabled = true;
			try {
				const result = await exportDiagnosticLog(scope);
				if (result?.error === 'diagnostic_no_run') {
					notify(scope === 'failed' ? '暂无已记录的启动失败。' : '暂无已记录的启动。', 'info');
					return;
				}
				if (result?.error === 'diagnostic_expired') {
					notify('系统日志中没有保留这一轮启动的记录。', 'warning');
					return;
				}
				if (result?.error !== '' || !result.run || !result.log) throw new Error('Invalid diagnostic log');
				const header = ['Xbox 下载助手诊断日志', '导出范围　' + diagnosticScopes[scope], '启动编号　' + result.run];
				if (result.incomplete) header.push('这次启动的日志可能不完整。起始记录可能已被覆盖，或已达到导出大小上限。');
				downloadText(`xboxdownload-diagnostics-${result.run}.txt`, header.join('\n') + '\n\n' + result.log + '\n');
			} catch (error) {
				notify('无法导出诊断日志，请稍后重试。');
			} finally {
				exportLog.disabled = false;
			}
		});
		const widgets = Object.fromEntries(Object.entries(options).map(([key, value]) => [
			key, value.getUIElement(value.section.section)
		]));
		const backendRow = settingsForm.querySelector('[data-name="_http_backends"]');
		const deploymentRow = settingsForm.querySelector('[data-name="deployment"]');
		const sideRouterNotice = deploymentRow.querySelector('.cbi-value-description');
		const aliasRow = settingsForm.querySelector('[data-name="alias_start"]');
		const goSpeed = E('button', { class: 'cbi-button cbi-button-action', type: 'button' }, ['去测速选节点']);
		widgets.mode.node.parentElement.classList.add('xb-row');
		widgets.mode.node.after(goSpeed);

		const devices = await devicePicker.render(initial, validateAddresses, nodeLabels, () =>
			helpTooltip('如何查看 Xbox 设备名称',
				'按手柄上的 Xbox 键，依次打开「档案和系统 → 设置 → 系统 → 主机信息 → 名称」。默认名称为 XBOX，改过名则以主机显示为准。'),
			() => getStatus('forward', 0).then(data => data.log));
		const status = E('strong', { class: 'xb-state', role: 'status' });
		const serviceError = E('p', { class: 'xb-error', role: 'status' });
		const serviceDetail = E('div');
		const viewServiceLog = E('a', { href: L.url(...viewPath.split('/'), 'logs') }, ['查看插件日志']);
		const statLabels = {
			dns_queries: 'DNS 查询次数', http_redirects: 'HTTP 302 跳转次数', uptime: '本次服务运行时长',
			devices: '加速设备', dns_fallbacks: 'DNS 回退次数', abnormal_restarts: '异常重启次数'
		};
		const statValues = {};
		const httpStatNote = E('small', { class: 'xb-muted' });
		const stats = settingsSection('stats', '运行统计', {});
		stats.option(form.DummyValue, '_runtime_stats').render = () =>
			E('dl', { class: 'xb-stats-grid' }, Object.entries(statLabels).map(([key, label]) => {
				statValues[key] = E('dd', {}, ['—']);
				return E('div', { class: 'xb-stat' }, [
					E('dt', {}, [label]), statValues[key], ...(key === 'http_redirects' ? [E('dd', {}, [httpStatNote])] : [])
				]);
			}));
		const primary = E('button', { class: 'cbi-button cbi-button-apply', type: 'button' });
		const stop = E('button', { class: 'cbi-button cbi-button-negative', type: 'button' }, ['停止服务']);
		const goDevices = E('button', { class: 'cbi-button cbi-button-add', type: 'button' }, ['添加设备']);
		const manageDevices = E('button', { class: 'cbi-button cbi-button-action', type: 'button' }, ['管理设备']);
		const viewAddressChanges = E('button', { class: 'cbi-button cbi-button-action', type: 'button' }, ['去确认新地址']);
		const addressChanges = E('p', { class: 'xb-address-changes' });
		const addressNotice = E('section', { class: 'xb-address-notice', 'aria-label': '设备地址变化', 'aria-live': 'polite' });
		const runtimeNotices = E('section', { class: 'xb-address-notice', 'aria-label': '服务诊断提示', 'aria-live': 'polite' });
		let shownNotices = '';
		const overviewIPv4 = E('div', { class: 'xb-overview-values' });
		const overviewIPv6 = E('div', { class: 'xb-overview-values' });
		const overviewDevices = E('div', { class: 'xb-overview-values' });
		const overviewRoutes = E('div', { class: 'xb-overview-values' });
		const editRoutes = E('button', { class: 'cbi-button cbi-button-action', type: 'button' }, ['编辑线路']);
		const editPorts = E('button', { class: 'cbi-button cbi-button-action', type: 'button' }, ['修改监听端口']);
		const editBackend = E('button', { class: 'cbi-button cbi-button-action', type: 'button' }, ['设置 HTTP 后端']);
		const overviewCount = E('span', { class: 'xb-muted' });
		const overviewEmpty = E('p', { class: 'xb-muted' }, ['尚未选择设备']);
		const overviewPending = E('small', { class: 'xb-muted', hidden: true }, ['设备选择待保存']);
		const ipv6HelpText = '使用加速时，请让 Xbox 使用路由器的 DNS。Xbox 实际收到的 DNS 以主机网络设置为准。';
		const ipv6Help = helpTooltip('IPv6 与下载加速', ipv6HelpText);
		const overview = settingsSection('overview', '总览', {});
		overview.option(form.DummyValue, '_ipv4', '路由器 IPv4 DNS').renderWidget = () => overviewIPv4;
		overview.option(form.DummyValue, '_ipv6', '路由器 IPv6 DNS').renderWidget = () =>
			E('div', { class: 'xb-row' }, [overviewIPv6, ipv6Help]);
		overview.option(form.DummyValue, '_devices', '已选设备').renderWidget = () => E([
			E('div', { class: 'xb-row' }, [overviewCount, overviewPending, manageDevices]),
			overviewEmpty, overviewDevices
		]);
		overview.option(form.DummyValue, '_routes', '默认线路').renderWidget = () => E([
			overviewRoutes, editRoutes
		]);
		const [statsForm, overviewForm] = await Promise.all([stats, overview].map(renderSettings));
		const statsSection = statsForm.querySelector('.cbi-section');
		statsSection.setAttribute('role', 'region');
		statsSection.setAttribute('aria-label', '运行统计');
		const statsHeading = statsSection.querySelector('h3');
		statsHeading.classList.add('xb-stats-header');
		statsHeading.append(viewServiceLog);
		overviewForm.classList.add('xb-overview');
		let state = initial;
		let formBase = initial;
		let pending = session.getLocalData(pendingKey);
		let updating = false;
		let shown;
		let lastConflictCheck = Date.now();
		let refreshId = 0;

		function visibleLogs() {
			if (logForm.hidden) return 'none';
			const tab = logForm.querySelector('[data-tab-active="true"]')?.dataset.tab;
			return tab === 'service-events' ? 'service' : tab === 'recent-logs' ? 'forward' : 'none';
		}

		async function refreshStatus() {
			if (updating || document.hidden) return;
			const id = ++refreshId;
			const snapshot = state;
			const check = Date.now() - lastConflictCheck >= 60000;
			const data = await getStatus(visibleLogs(), Number(check));
			if (updating || id !== refreshId || state !== snapshot) return;
			if (check) lastConflictCheck = Date.now();
			else if (data.running && state.running) data.dns_nat_conflict = state.dns_nat_conflict;
			update(data);
		}

		function updateServiceLog(data) {
			const events = data.service_log?.split('\n').slice(-serviceLogLimit).join('\n') || '暂无运行事件。';
			if (serviceLog.value !== events) serviceLog.value = events;
			displayedLogLimit.textContent = '显示最近 ' + serviceLogLimit + ' 条插件运行事件。';
		}

		logLimit.getUIElement(pluginSettings.section).node.addEventListener('widget-change', () => {
			const limit = Number(logLimit.formvalue(pluginSettings.section));
			if (!serviceLogLimits.includes(limit)) return;
			serviceLogLimit = limit;
			try { localStorage.setItem(serviceLogLimitKey, String(limit)); } catch (error) { /* Apply to this page. */ }
			updateServiceLog(state);
		});

		function updateControls() {
			const settings = fields();
			deploymentRow.hidden = settings.mode !== 'redirect';
			sideRouterNotice.hidden = settings.deployment !== 'shared' && settings.deployment !== 'aliases';
			aliasRow.hidden = !usesIndependentIPs(settings);
			const selected = devices.selected();
			const hasDevices = selected.length > 0;
			widgets.global_ip.setPlaceholder(settings.mode === 'dns' ? '留空使用系统 DNS' : '留空默认跳转到 CN 下载');
			const retryUpstream = state.running && state.upstream_state === 'fallback';
			const hasStartDevices = selected.some(device => !device.paused) || Boolean(state.client) && !allDevicesPaused(state);
			primary.hidden = (state.running && !retryUpstream) || dnsPaused(state) || state.enabled && allDevicesPaused(state);
			primary.textContent = retryUpstream ? '重试上游 DNS' : state.enabled ? '重试启动' : '启动服务';
			primary.disabled = updating || !state.router || !hasStartDevices;
			primary.title = hasStartDevices ? '' : hasDevices ? '请先继续一台设备的加速' : '请先添加设备';
			goDevices.hidden = hasDevices;
			manageDevices.hidden = !hasDevices;
			overviewPending.hidden = sameSetting('client', settings.client, state.client) &&
				sameSetting('paused_devices', settings.paused_devices, state.paused_devices);
			stop.hidden = !state.enabled;
			stop.disabled = updating;
			clear.disabled = updating || !state.log;
		}

		function updateRuntimePorts() {
			const sources = [];
			if (state.http_backends?.uhttpd) sources.push('uhttpd　/usr/sbin/uhttpd');
			if (state.http_backends?.nginx && state.nginx_binary) sources.push(`nginx　${state.nginx_binary}`);
			showReadonlyValues(backendSources, sources);
			backendRow.hidden = !sources.length;
			const listeners = (state.listeners || []).map(({ kind, port, address, backend }) => {
				if (kind === 'http') return `HTTP 302${backend ? '（' + backend + '）' : ''}　${port} TCP`;
				if (kind === 'dns') return `默认 DNS　${port} TCP/UDP`;
				const name = devices.discoveredName(address);
				const device = name ? `${name} (${address})` : address;
				return `独立 DNS　${device}　${port} TCP/UDP`;
			});
			showReadonlyValues(runtimePorts, listeners.length ? listeners : ['暂无已验证的监听端口']);
		}

		function updateRuntimeNotices(data, portError, backendNotice) {
			const notices = [];
			if (backendNotice) notices.push(['HTTP 302 后端不可用', backendNotice, editBackend]);
			if (portError) notices.push(['监听端口异常', portError, editPorts]);
			const conflict = data.running ? data.dns_nat_conflict : null;
			if (conflict) notices.push(['检测到 DNS 接管可能冲突',
				`${conflict.chain} 的优先级为 ${conflict.priority}，插件为 ${conflict.plugin_priority}。请检查相关的 DNS 重定向设置。`]);
			if (data.previous_router && data.router && data.previous_router !== data.router) {
				notices.push(['检测到路由器 LAN 地址变化',
					`${data.previous_router} → ${data.router}。请核对 Xbox 使用的 DNS 地址。`]);
			}
			if (data.running && data.upstream_state === 'fallback') {
				notices.push(['已回退到系统 DNS', '自定义上游 DNS 无响应，普通域名已切回系统 DNS，下载加速继续运行。']);
			}
			const restarts = data.stats?.abnormal_restarts;
			if (data.enabled && restarts > 0) {
				notices.push(['加速服务曾异常重启', `本次路由器开机以来，加速服务异常重启 ${restarts} 次。`]);
			}
			const signature = JSON.stringify(notices.map(([title, message]) => [title, message]));
			if (signature === shownNotices) return;
			shownNotices = signature;
			runtimeNotices.replaceChildren(...notices.map(([title, message, action]) =>
				ui.addNotification(title, [E('p', {}, [message]), ...(action ? [action] : [])], 'warning')));
		}

		function updateAccelerator(data) {
			const selected = normalizeClients(data.client || '').split(',');
			const pausedDevices = normalizeClients(data.paused_devices || '').split(',');
			const avoided = (data.uu_avoided || '').split(',').filter(Boolean);
			uuStatus.textContent = ({ active: '加速中', idle: '待机中', stopped: '未运行' })[data.uu_state] || '检测失败';
			const uuIPs = (data.uu_devices || '').split(',').filter(Boolean);
			const rows = [...new Set([...uuIPs, ...avoided])].map(ip => {
				const name = devices.discoveredName(ip);
				const reason = avoided.includes(ip) ? '已避让' : pausedDevices.includes(ip) ? '已手动暂停' :
					!selected.includes(ip) ? '未选中' : data.avoid_uu === '0' ? '自动避让已关闭' :
					data.running ? '等待避让' : '下载助手未运行';
				return (name ? name + ' · ' : '') + ip + ' · ' + reason;
			});
			if (!rows.length) rows.push(data.uu_state === 'unknown' ? '—' : '无');
			rows.forEach((row, i) => {
				const field = uuDevices.children[i] || uuDevices.appendChild(new ui.Textfield('', { readonly: true }).render());
				const input = field.querySelector('input');
				input.setAttribute('aria-label', '加速设备 ' + (i + 1));
				if (input.value !== row) input.value = row;
			});
			while (uuDevices.children.length > rows.length) uuDevices.lastElementChild.remove();
		}

		function update(data) {
			// Partial status replies omit inactive logs. An explicit empty string clears the view.
			data.log ??= state.log;
			data.service_log ??= state.service_log;
			state = data;
			devices.update(data);
			speed.updateSamples(data);
			const addresses = (data.lan_ipv6_dns || '').split(/\s+/).filter(Boolean);
			showReadonlyValues(overviewIPv4, [data.router || '无可用地址']);
			showReadonlyValues(overviewIPv6, addresses.length ? addresses : ['无可用地址']);
			const route = { present: '已发现 IPv6 默认路由。', absent: '未发现 IPv6 默认路由。' };
			const announced = (data.lan_advertised_dns || '').split(/\s+/).filter(ip => ip.includes(':'));
			ipv6Help.dataset.tooltip = ipv6HelpText + (route[data.wan6_state] || '') +
				(announced.length ? '配置的 IPv6 通告 DNS 为 ' + announced.join('、') + '。' : '');
			ipv6Help.setAttribute('aria-description', ipv6Help.dataset.tooltip);
			const paused = dnsPaused(data);
			const serviceLabel = data.running ? '服务运行中' : paused ? '加速已暂停' : !data.enabled ? '服务已停止' :
				data.error ? '服务异常' : allDevicesPaused(data) ? '所有设备已暂停' : '服务正在启动';
			if (status.textContent !== serviceLabel) status.textContent = serviceLabel;
			status.dataset.state = data.running ? 'running' : data.enabled ? 'pending' : 'stopped';
			const portNotice = listenerError(data.error);
			const diagnostic = portNotice || Object.hasOwn(backendErrors, data.error);
			const notice = data.error ? diagnostic ? '' : serviceErrors[data.error] || data.error :
				!data.router ? '路由器的 LAN 接口没有可用的 IPv4 地址。' :
				paused ? dnsPauseNotices[data.upstream_state] : '';
			if (serviceError.textContent !== notice) serviceError.textContent = notice;
			const detail = data.diagnostic || data.listener_diagnostic || '';
			const detailMessage = notice || portNotice || httpBackendNotice(data) || '本次启动中最近一次监听进程退出';
			if (serviceDetail.dataset.detail !== detail || serviceDetail.dataset.message !== detailMessage) {
				serviceDetail.dataset.detail = detail;
				serviceDetail.dataset.message = detailMessage;
				serviceDetail.replaceChildren();
				if (detail) serviceDetail.append(diagnosticButton({ diagnostic: detail }, detailMessage));
			}
			updateRuntimeNotices(data, portNotice, httpBackendNotice(data));
			updateRuntimePorts();
			const routes = Object.entries(nodeLabels).filter(([key]) => data[key]).map(([key, label]) => `${label}　${data[key]}`);
			showReadonlyValues(overviewRoutes, [modeLabels[data.mode] || modeLabels.redirect,
				...(data.mode !== 'dns' && data.deployment && data.deployment !== 'gateway' ? [deploymentLabels[data.deployment]] : []), ...(routes.length ? routes : ['下载节点自动解析'])]);
			const selected = normalizeClients(data.client || '').split(',').filter(Boolean);
			const pausedDevices = normalizeClients(data.paused_devices || '').split(',');
			const avoided = (data.uu_avoided || '').split(',').filter(Boolean);
			updateAccelerator(data);
			pausedDevices.push(...avoided);
			const runningDevices = data.enabled && data.running ? selected.filter(ip => !pausedDevices.includes(ip)).length : 0;
			const counters = data.stats || {};
			const number = value => value == null ? '—' : value.toLocaleString();
			const values = {
				dns_queries: number(counters.dns_queries),
				http_redirects: data.mode === 'dns' ? '不适用' : number(counters.http_redirects),
				uptime: formatUptime(counters.uptime),
				devices: `${runningDevices}/${selected.length}`,
				dns_fallbacks: number(counters.dns_fallbacks),
				abnormal_restarts: number(counters.abnormal_restarts)
			};
			for (const [key, value] of Object.entries(values)) {
				if (statValues[key].textContent !== value) statValues[key].textContent = value;
			}
			httpStatNote.textContent = data.mode === 'dns' && counters.http_redirects
				? '本次开机累计 ' + number(counters.http_redirects) + ' 次' : '';
			updateServiceLog(data);
			if (shown !== data.log) {
				shown = data.log;
				const rows = devicePicker.logRows(data.log)
					.map(([time, request, client, detail]) => [time, client, request, detail]);
				logTable.update(rows, '暂无记录。').querySelectorAll('th[data-sortable-row]')
					.forEach(th => th.removeAttribute('data-sortable-row'));
			}
			updateControls();
		}

		function updateDeviceOverview() {
			const selected = devices.selected();
			overviewCount.textContent = selected.length + ' 台';
			overviewCount.hidden = !selected.length;
			overviewEmpty.hidden = selected.length > 0;
			overviewDevices.hidden = !selected.length;
			showReadonlyValues(overviewDevices, selected.map(({ ip, device, paused }) =>
				(device ? device.name + ' · ' + ip : ip) + (paused ? ' · 暂停' :
					(state.uu_avoided || '').split(',').includes(ip) ? ' · 已避让 UU' : '')));
			const changes = devices.addressChanges().map(({ name, ip, nextIP }) => [name + ' · ' + ip + ' → ', nextIP]);
			const text = changes.map(([prefix, ip]) => prefix + ip).join('\n');
			if (addressChanges.textContent === text) return;
			addressChanges.replaceChildren(...changes.flatMap(([prefix, ip], index) => [
				(index ? '\n' : '') + prefix, E('strong', {}, [ip])
			]));
			addressNotice.replaceChildren();
			if (changes.length) {
				addressNotice.append(ui.addNotification('检测到设备新地址', [
					addressChanges,
					E('p', {}, '请确认新 IP 并「保存并应用」，让 IPv4 加速规则使用新地址。'),
					viewAddressChanges
				], 'warning'));
			}
		}

		async function save(enabled, patch = {}) {
			if (updating)
				return false;
			updating = true;
			update(state);
			speed.refresh();
			try {
				const extra = Object.fromEntries(extraKeys.filter(key => key in patch).map(key => [key, patch[key]]));
				if ('paused_devices' in extra) extra.paused_devices_base = formBase.paused_devices || '';
				let response = await configure(patch.client, patch.main_ip, patch.legacy_ip, enabled,
					JSON.stringify(extra), 1);
				const job = response?.job;
				if (typeof job === 'string') {
					const deadline = Date.now() + 120000;
					do {
						await new Promise(resolve => setTimeout(resolve, 500));
						// The router owns the pending job even if an RPC status request fails.
						response = await configureStatus(job).catch(() => null);
						if (response?.pending !== true && typeof response?.error === 'string') break;
					} while (Date.now() < deadline);
				}
				if (typeof response?.error !== 'string') throw new Error('Invalid configuration reply');
				if (response.error !== '') {
					const portNotice = listenerError(response.error);
					const message = portNotice ? portNotice + '已恢复原设置。' : errors[response.error] || '参数无效或服务暂时不可用。';
					if (response.diagnostic || response.rollback_diagnostic) {
						ui.addNotification(null, E('div', {}, [E('p', {}, [message]), diagnosticButton(response, message)]), 'error');
					} else {
						notify(message);
					}
					if (['deployment', 'alias_start', 'alias_busy'].includes(response.error)) openSettings('routes');
					if (portNotice || ['dns_port', 'http_port', 'listener_ports', 'http_backend', 'nginx_path', 'missing_auto',
						'missing_uhttpd', 'missing_nginx', 'nginx_config', 'nginx HTTP rewrite module unavailable',
						'nginx could not start', 'nginx version not recognized'].includes(response.error)) openSettings('ports');
					if (response.error === 'rollback' || response.error === 'rollback_rules')
						await getStatus(visibleLogs(), 1).then(update, () => {});
					return false;
				}
				const saved = await getStatus(visibleLogs(), 1);
				lastConflictCheck = Date.now();
				if (typeof saved?.enabled !== 'boolean' || (enabled != null && saved.enabled !== Boolean(enabled)) ||
					Object.entries(patch).some(([key, value]) => {
						if (key === 'paused_devices') value = mergePauses(extra.paused_devices_base, value, saved[key]);
						return !sameSetting(key, value, saved[key]);
					}))
					throw new Error('Could not verify applied settings');
				update(saved);
				return true;
			} catch (error) {
				notify('无法确认路由器设置已应用。请稍后重试。');
				return false;
			} finally {
				updating = false;
				update(state);
				speed.refresh();
			}
		}

		function fields() {
			const settings = Object.fromEntries(Object.entries(widgets).map(([key, widget]) => [
				key, (widget.getValue() || '').trim()
			]));
			// Keep the draft in the widget, but never submit a hidden address.
			if (!usesIndependentIPs(settings)) delete settings.alias_start;
			return Object.assign(settings, devices.values());
		}

		primary.addEventListener('click', async function() {
			if (updating || L.hasViewPermission() === false) return;
			if (Object.keys(settingsPatch(fields(), formBase)).length || speed.settingsChanged()) {
				notify('您还有未保存或未应用的内容。请先「保存并应用」或「复位」，再启动服务。', 'warning');
				return;
			}
			if (speed.isTesting()) {
				notify('请等待测速结束，或停止测速后再启动服务。', 'warning');
				return;
			}
			await save(1);
		});
		stop.addEventListener('click', async function() {
			if (updating || L.hasViewPermission() === false) return;
			speed.stopTest();
			await save(0);
		});
		function storePending(draft) {
			if (draft && 'paused_devices' in draft.patch) draft.pauseBase = formBase.paused_devices || '';
			pending = draft;
			return session.setLocalData(pendingKey, draft);
		}
		function speedDraft() {
			const draft = speed.draftSettings();
			if (speed.validSettings(draft)) return draft;
			notify('整批流量上限请输入非负数字，最多 9 位小数。填 0 表示不限。');
			return null;
		}
		this.stageSettings = function() {
			if (updating || L.hasViewPermission() === false) return;
			const patch = settingsPatch(fields(), formBase);
			const speedSettings = speedDraft();
			if (!speedSettings) return;
			if (!Object.keys(patch).length && !speed.settingsChanged(speedSettings)) {
				storePending(null);
				return;
			}
			const stored = storePending({ patch, speedSettings });
			notify(stored ? '已保存，等待应用。' : '修改已暂存在当前页面。', 'info');
		};
		function restoreFields(patch) {
			formBase = state;
			const settings = { ...state, ...patch };
			for (const [key, widget] of Object.entries(widgets))
				widget.setValue(settings[key] ?? settingDefaults[key] ?? '');
			devices.restoreDraft(settings);
		}
		this.restoreSettings = function(discardDraft = false) {
			if (updating || L.hasViewPermission() === false) return;
			if (discardDraft) storePending(null);
			if (pending?.settings && !pending.patch)
				notify('旧版暂存草稿无法区分已修改的字段，已载入路由器当前设置，请重新核对。', 'warning');
			const patch = { ...pending?.patch };
			if ('paused_devices' in patch && typeof pending.pauseBase === 'string')
				patch.paused_devices = mergePauses(pending.pauseBase, patch.paused_devices, state.paused_devices);
			restoreFields(patch);
			speed.restoreDraft(pending?.speedSettings);
		};
		this.submitSettings = async function() {
			if (updating || L.hasViewPermission() === false) return;
			const settings = fields();
			const speedSettings = speedDraft();
			if (!speedSettings) return;
			const patch = settingsPatch(settings, formBase);
			const changed = Object.keys(patch).length > 0;
			if (!changed && !speed.settingsChanged(speedSettings)) {
				storePending(null);
				return;
			}
			if (speed.isTesting()) {
				notify('测速正在进行。请等待测速结束，或停止测速后再应用设置。', 'warning');
				return;
			}
			storePending({ patch, speedSettings });
			// Both LuCI apply actions use the plugin's configuration transaction.
			if (changed) {
				if (!await save(undefined, patch)) return;
				restoreFields(settingsPatch(fields(), settings));
			}
			const persisted = speed.applySettings(speedSettings);
			const remaining = settingsPatch(fields(), formBase);
			const remainingSpeed = speed.draftSettings();
			storePending(Object.keys(remaining).length || speed.settingsChanged(remainingSpeed) ?
				{ patch: remaining, speedSettings: remainingSpeed } : null);
			notify(persisted ? '已保存并应用。' : '测速设置仅在当前页面生效，浏览器无法保存。', 'info');
			updateControls();
		};
		clear.addEventListener('click', async function() {
			if (updating) return;
			updating = true;
			update(state);
			try {
				const response = await clearLogs();
				if (response?.error !== '') throw new Error('Log reset was not confirmed');
				const data = await getStatus('forward', 0);
				data.dns_nat_conflict = state.dns_nat_conflict;
				update(data);
			} catch (error) {
				notify('重置日志显示失败。');
			} finally {
				updating = false;
				update(state);
			}
		});

		const speed = await speedTest.render(validateAddresses, function(group, ip) {
			widgets[group + '_ip'].setValue(ip);
			updateControls();
		}, function(group) {
			const key = group + '_ip';
			return { saved: state[key] || '', draft: (widgets[key].getValue() || '').trim(), running: state.running };
		}, () => updating);
		const toolbar = E('section', { class: 'cbi-section xb-row xb-service-head', 'aria-label': '服务状态' }, [
			E('div', {}, [status, serviceError, serviceDetail]),
			E('div', { class: 'xb-row' }, [goDevices, primary, stop])
		]);
		const serviceOverview = E('div', { class: 'xb-service-overview' }, [statsForm, overviewForm]);
		const service = E('div', {}, [addressNotice, runtimeNotices, serviceOverview]);
		const about = await aboutPage.render(L.resource('xboxdownload_openwrt/logo.svg'), () => {
			if (updating) return '请等待配置操作完成后再安装更新。';
			if (Object.keys(settingsPatch(fields(), formBase)).length || speed.settingsChanged())
				return '您还有未保存或未应用的内容。请先「保存并应用」或「复位」，再安装更新。';
			if (speed.isTesting()) return '请等待测速结束，或停止测速后再安装更新。';
			return '';
		});
		const pages = { service, settings: settingsForm, devices: devices.element, speed: speed.element, logs: logForm, about };
		const header = await new form.JSONMap({}, 'Xbox 下载助手', [
			'在 OpenWrt 上为选定设备加速 Xbox 下载。 ',
			E('a', {
				href: 'https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki',
				target: '_blank',
				rel: 'noopener noreferrer'
			}, ['使用说明'])
		]).render();
		header.id = 'cbi-xboxdownload-header';
		const title = header.querySelector('h2');
		const description = header.querySelector('.cbi-map-descr');
		title.classList.add('xb-title');
		title.append(' ', E('small', {}, '(OpenWrt)'));
		devices.element.addEventListener('xbox-devices-changed', function() {
			updateDeviceOverview();
			updateAccelerator(state);
			updateRuntimePorts();
			updateControls();
		});
		const rulesPane = settingsForm.querySelector('[data-tab-title][data-tab="rules"]');
		function refreshVisibleRules() {
			if (!settingsForm.hidden && rulesPane?.dataset.tabActive === 'true') refreshRules();
		}
		rulesPane?.addEventListener('cbi-tab-active', refreshVisibleRules);
		settingsForm.addEventListener('cbi-tab-active', refreshVisibleRules);
		const proxyPane = settingsForm.querySelector('[data-tab-title][data-tab="proxy"]');
		const refreshProxy = () => {
			if (!settingsForm.hidden && proxyPane?.dataset.tabActive === 'true') proxy.refresh();
		};
		proxyPane?.addEventListener('cbi-tab-active', refreshProxy);
		settingsForm.addEventListener('cbi-tab-active', refreshProxy);
		const acceleratorPane = settingsForm.querySelector('[data-tab-title][data-tab="accelerator"]');
		acceleratorPane?.addEventListener('cbi-tab-active', refreshVisibleDevices);
		const portsPane = settingsForm.querySelector('[data-tab-title][data-tab="ports"]');
		function refreshVisibleDevices() {
			if (updating || document.hidden) return;
			const showingDevices = !service.hidden && devices.selected().length;
			const showingPorts = !settingsForm.hidden && portsPane?.dataset.tabActive === 'true';
			const showingAccelerator = !settingsForm.hidden && acceleratorPane?.dataset.tabActive === 'true';
			if (showingDevices || showingPorts || showingAccelerator) return devices.refresh();
		}
		service.addEventListener('cbi-tab-active', refreshVisibleDevices);
		settingsForm.addEventListener('cbi-tab-active', refreshVisibleDevices);
		portsPane?.addEventListener('cbi-tab-active', refreshVisibleDevices);
		devices.element.addEventListener('cbi-tab-active', devices.refresh);
		const tabs = E('div', {}, Object.values(pages));
		tabs.addEventListener('input', updateControls);
		tabs.addEventListener('change', updateControls);
		const app = E('div', { class: 'xb-app' }, [
			E('link', { rel: 'stylesheet', href: L.resource('xboxdownload_openwrt/style.css') }),
			header, toolbar, tabs
		]);
		document.addEventListener('tooltip-open', function(event) {
			const tooltip = event.target;
			if (!tooltip.classList.contains('xb-help-tooltip')) return;
			const trigger = event.detail.target.getBoundingClientRect();
			const rightLimit = document.documentElement.clientWidth - tooltip.offsetWidth - 8;
			tooltip.style.left = Math.max(8, Math.min(trigger.left, rightLimit)) + window.scrollX + 'px';
		});
		const urls = Object.fromEntries(Object.keys(pages).map(name => [name, L.url(...viewPath.split('/'), name)]));
		const paths = new Map(Object.entries(urls).map(([name, url]) => [new URL(url, location.href).pathname, name]));
		let activePage;
		function openTab(name, push = true) {
			if (activePage === name) return;
			activePage = name;
			if (push) history.pushState(null, '', urls[name]);
			description.hidden = name !== 'service';
			header.hidden = name === 'about';
			toolbar.hidden = name === 'about';
			for (const [key, pane] of Object.entries(pages)) pane.hidden = key !== name;
			for (const link of document.querySelectorAll('#tabmenu a[href]')) {
				const page = paths.get(link.pathname);
				if (!page) continue;
				link.closest('li')?.classList.toggle('active', page === name);
				if (page === name) link.setAttribute('aria-current', 'page');
				else link.removeAttribute('aria-current');
			}
			pages[name].dispatchEvent(new CustomEvent('cbi-tab-active', { detail: { tab: name } }));
		}
		// Keep draft edits and in-flight measurements when switching the native menu links in this tab.
		document.querySelector('#tabmenu')?.addEventListener('click', event => {
			const link = event.target.closest('a[href]');
			const name = link?.origin === location.origin && paths.get(link.pathname);
			if (!name || event.button || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
			event.preventDefault();
			openTab(name);
		});
		function showCurrentPage() {
			openTab(paths.get(location.pathname.replace(/\/$/, '')) || 'service', false);
		}
		window.addEventListener('popstate', showCurrentPage);
		function openSettings(section) {
			openTab('settings');
			settingsForm.querySelector(`[data-tab="${section}"] > a`)?.click();
		}
		editRoutes.addEventListener('click', () => openSettings('routes'));
		editPorts.addEventListener('click', () => openSettings('ports'));
		editBackend.addEventListener('click', () => openSettings('ports'));
		goSpeed.addEventListener('click', function() {
			openTab('speed');
			speed.element.querySelector('[data-tab="speed-nodes"] > a')?.click();
		});
		goDevices.addEventListener('click', function() {
			openTab('devices');
			devices.openEditor();
		});
		manageDevices.addEventListener('click', () => openTab('devices'));
		viewServiceLog.addEventListener('click', event => {
			if (event.button || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
			event.preventDefault();
			openTab('logs');
			logForm.querySelector('[data-tab="service-events"] > a')?.click();
		});
		viewAddressChanges.addEventListener('click', () => openTab('devices'));
		if (pending && L.hasViewPermission() !== false) this.restoreSettings();
		updateDeviceOverview();
		update(initial);
		let logFrame;
		logForm.addEventListener('cbi-tab-active', function() {
			// LuCI signals the new pane before deactivating its previous sibling.
			cancelAnimationFrame(logFrame);
			logFrame = requestAnimationFrame(() => {
				if (visibleLogs() !== 'none') refreshStatus().catch(() => {});
			});
		}, true);
		document.addEventListener('visibilitychange', () => {
			if (!document.hidden && app.isConnected) refreshStatus().catch(() => {});
		});
		showCurrentPage();
		poll.add(refreshStatus, 10);
		poll.add(refreshVisibleDevices, 30);
		return app;
	}
});
