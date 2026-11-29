'use strict';
'require baseclass';
'require form';
'require rpc';
'require ui';

const getHints = rpc.declare({ object: 'luci-rpc', method: 'getHostHints', expect: { '': {} }, reject: true });
const getLan = rpc.declare({ object: 'network.interface.lan', method: 'status', expect: { '': {} }, reject: true });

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
	const entries = new Map((settings.client || '').split(/[\s,，]+/).filter(Boolean)
		.map(ip => [ip, saved.get(ip) || { mode: 'system', mac: '' }]));
	for (const row of (settings.device_routes || '').split(',')) {
		const [ip, ...values] = row.split('/');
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

return baseclass.extend({
	logRows,
	render: async function(initial, validateAddresses, nodeLabels, deviceNameHelp, getStatus) {
		const routeKeys = ['filter_aaaa', 'upstream', ...Object.keys(nodeLabels)];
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
			const rows = Array.from(entries, ([ip, profile]) => {
				const device = discovered.get(ip);
				const matches = movedAddresses(ip, profile.mac);
				const name = (matches.length === 1 && !discovered.get(matches[0]).ambiguous ? discovered.get(matches[0]) : device)?.name;
				const diagnose = button('检查加速', 'action', '检查加速 ' + ip);
				const edit = button('编辑', 'edit', '编辑设备 ' + ip);
				const remove = button('移除', 'remove', '移除设备 ' + ip);
				diagnose.addEventListener('click', () => openDiagnostic(ip));
				edit.addEventListener('click', () => openEditor(ip));
				remove.addEventListener('click', () => {
					entries.delete(ip);
					draw();
				});
				const policy = profile.route ? E('div', {}, [modes[profile.mode], E('small', { class: 'xb-node' }, ['自定义线路'])]) : modes[profile.mode];
				return [name || '未命名设备', addressCell(ip, profile, matches), profile.mac || device?.mac || '—', policy,
					E('div', { class: 'xb-row' }, [diagnose, edit, remove])];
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

		function openDiagnostic(ip) {
			const output = E('div', { class: 'xb-device-diagnostics', 'aria-live': 'polite' });
			const refresh = button('刷新诊断', 'action');
			const close = button('关闭', 'neutral');
			const showRows = rows => E('dl', {}, rows.flatMap(([label, value]) => [
				E('dt', {}, [label]), E('dd', {}, [value])
			]));
			const addressKey = value => value.toLowerCase().split('%')[0];
			async function check() {
				refresh.disabled = true;
				output.textContent = '正在读取设备和服务状态…';
				try {
					const [data] = await Promise.all([getStatus(), refreshDevices()]);
					if (typeof data?.running !== 'boolean') throw new Error('Invalid service status');
					const profile = selectedDevices(data, routeKeys).get(ip);
					const host = discovered.get(ip);
					const name = (host?.name ? host.name + ' · ' : '') + ip;
					if (!profile) {
						output.replaceChildren(E('p', {}, [name]), E('p', {}, '该设备尚未应用。请先保存并应用配置。'));
						return;
					}
					const mismatch = profile.mac && host && profile.mac !== host.mac;
					const paused = ['unavailable', 'dns_unavailable'].includes(data.upstream_state);
					const service = data.running ? '运行中' : !data.enabled ? '已停止' : paused ?
						'已暂停，设备使用系统 DNS' : '尚未就绪';
					const ipv4 = !data.dns_running ? '未接管' : mismatch ? '路由器发现的 MAC 与配置不同' : 'DNS 接管规则已启用';
					const ipv6Active = { dns: data.ipv6_dns_active, block: data.ipv6_block_active }[profile.mode];
					const ipv6 = modes[profile.mode] + (ipv6Active == null ? '' : data.running && ipv6Active ? ' · 已启用' : ' · 未启用');
					const route = profile.route || data;
					const defaultFallback = !profile.route && data.upstream_state === 'fallback';
					const configured = Object.entries(nodeLabels).filter(([key]) => route[key])
						.map(([key, label]) => [label, route[key]]);
					const rows = [
						['设备', name], ['服务', service], ['IPv4', ipv4], ['IPv6 策略', ipv6],
						['下载线路', (profile.route ? '设备自定义' : '使用服务页设置') +
							(data.mode === 'redirect' ? ' · DNS + HTTP 302' : ' · 仅 DNS 选点')],
						['配置的上游 DNS', (route.upstream || '系统 DNS') + (defaultFallback ? ' · 当前已切回系统 DNS' : '')],
						...configured
					];
					if (!route.global_ip && data.mode === 'redirect') rows.push(['Xbox com 下载', '符合规则的 HTTP 请求跳转到 CN']);
					if (profile.mac) rows.push(['配置的 MAC 地址', profile.mac]);
					if (mismatch) rows.push(['发现的 MAC 地址', host.mac]);
					const known = profile.mac ? Array.from(discovered.values()).find(device => device.mac === profile.mac) : host;
					const addresses = new Set((known?.ipv6 || []).map(addressKey));
					if (!mismatch) addresses.add(ip);
					const activity = logRows(data.log).filter(([, , address]) => addresses.has(addressKey(address)));
					const dns = activity.find(([, type]) => type.startsWith('DNS '));
					const redirect = activity.find(([, type]) => type === 'HTTP 302');
					const recent = [dns, redirect].filter(Boolean).map(([time, type, address, detail]) =>
						[type, [time, address, detail].join(' · ')]);
					output.replaceChildren(showRows(rows), E('h5', {}, '最近命中'),
						recent.length ? showRows(recent) : E('p', {}, data.log_mode === 'off' ? '日志记录已关闭。' :
							'暂无这台设备的命中记录。发起一次下载后可刷新诊断。'),
						E('p', { class: 'xb-muted' }, data.log_mode === 'http' ?
							'当前仅记录 HTTP 302。DNS 查询可在日志设置中开启。' :
							'命中记录只表示观察到请求，下载速度以设备显示为准。')
					);
					if (discoveryError) output.append(E('p', { class: 'xb-muted' }, [discoveryError]));
				} catch (error) {
					output.textContent = '无法读取服务状态，请稍后刷新诊断。';
				} finally {
					refresh.disabled = false;
				}
			}
			refresh.addEventListener('click', check);
			close.addEventListener('click', () => ui.hideModal());
			ui.showModal('设备诊断', [output, E('div', { class: 'right' }, [close, ' ', refresh])],
				'cbi-modal', 'xb-device-modal').setAttribute('aria-label', '设备诊断');
			check();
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
				value.placeholder = key === 'upstream' ? '使用路由器现有 DNS' : '自动解析';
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

			function updateNote() {
				const ip = address.value.trim(), device = discovered.get(ip);
				const reports = [];
				const typedMac = mac.value.trim().replace(/-/g, ':').toUpperCase();
				if (device && typedMac && typedMac !== device.mac)
					reports.push('路由器记录的 MAC 为 ' + device.mac + '，请确认设备。');
				const ipv6 = device?.ipv6.find(value => /^[23][0-9a-f]{3}:/i.test(value)) || device?.ipv6[0];
				address6.value = ipv6 || '未发现';
				if (state.running && (state.client || '').split(',').includes(ip)) {
					reports.push('IPv4 加速已启用');
					const currentMode = profiles(state.ipv6_devices).get(ip)?.mode;
					if (currentMode === 'dns' && state.ipv6_dns_active)
						reports.push('IPv6 DNS 接管已启用');
					if (currentMode === 'block' && state.ipv6_block_active)
						reports.push('公网 IPv6 限制已启用');
					if (state.http_running && state.log_mode !== 'off') {
						const hit = latestRedirects(state.log).get(ip);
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
				if (route && [route.main_ip, route.legacy_ip].some(value => value.includes(':'))) {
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
				entries.set(ip, { mode: policy, mac: value, route });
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
					.map(ip => ({ ip, device: discovered.get(ip) }));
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
					ipv6_devices: Array.from(entries, ([ip, { mode, mac }]) =>
						[ip, mac, mode].join('/')).join(','),
					device_routes: Array.from(entries).filter(([, profile]) => profile.route)
						.map(([ip, { route }]) => [ip, ...routeKeys.map(key => route[key])].join('/')).join(',')
				};
			},
			update: function(data) { state = data; },
			remapBackup,
			restoreDraft: function(settings) {
				entries = selectedDevices(settings, routeKeys);
				draw();
			},
			refresh: refreshDevices
		};
	}
});
