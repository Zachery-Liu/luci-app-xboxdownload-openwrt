'use strict';
'require baseclass';
'require rpc';
'require ui';

const object = 'xboxdownload_openwrt';
const readPw = rpc.declare({ object, method: 'passwall_status', reject: true });
const writePw = rpc.declare({ object, method: 'passwall_sync', params: ['action', 'revision'], reject: true });
const readPw2 = rpc.declare({ object, method: 'passwall2_status', reject: true });
const writePw2 = rpc.declare({ object, method: 'passwall2_sync', params: ['action', 'revision'], reject: true });
const readMh = rpc.declare({ object, method: 'mihomo_status', reject: true });
const writeMh = rpc.declare({ object, method: 'mihomo_sync', params: ['core', 'action'], reject: true });
const jobStatus = rpc.declare({ object, method: 'configure_status', params: ['job'], reject: true });
const names = { openclash: 'OpenClash', nikki: 'Nikki', manual: '自定义目录' };
const errors = {
	missing: '未安装 PassWall', busy: '配置正在使用或有未提交的更改，请稍后重试。',
	malformed: 'PassWall 配置格式错误，请先修复。', stopped: '请先启动 PassWall 并确认全局分流节点正常运行。',
	unsupported: '请选择 Xray 或 sing-box 分流节点。', inactive: '请先启动助手并启用设备。',
	conflict: '同名规则已被修改，无法自动覆盖。', changed: '请先关闭旧节点上的规则。',
	ruleset: '当前版本无法安全加载 sing-box 本地规则集。',
	dns: '当前 DNS 模式仅支持查看路由片段。', stale: '配置已变化，请重新检测。',
	profile: '规则冲突或配置校验未通过，未应用更改。',
	controller: '请确认代理已运行、使用规则模式，且本机可访问控制接口。',
	restored: '应用失败，已恢复原配置。',
	rollback: '未能确认恢复结果，请检查代理运行状态。',
	unknown: '暂时无法确认结果，请稍后重新检测。',
	failed: '无法写入，请检查文件权限和配置。'
};
function btn(label, fn, cls = 'cbi-button') {
	return E('button', { class: cls, type: 'button', click: fn }, label);
}
function details(title, text, code) {
	return E('details', {}, [E('summary', {}, title), E('p', {}, text),
		E('pre', {}, code)]);
}
function row(label, value) {
	return E('div', { class: 'xb-pair' }, [E('span', {}, label), E('div', {}, value)]);
}
function pwDetails(pw) {
	const domains = pw.domains.split(' '), source = pw.sources.split(' ');
	const rule = pw.engine === 'xray'
		? { type: 'field', inboundTag: ['tcp_redir'], source, network: 'tcp', port: '80',
			domain: domains.map(d => 'full:' + d), outboundTag: 'direct' }
		: { source_ip_cidr: source, network: 'tcp', port: 80, domain: domains, action: 'route', outbound: 'direct' };
	return details('查看路由片段', '仅供自管配置使用。核对直连标签后，放在兜底规则前。', JSON.stringify(rule, null, 2));
}

return baseclass.extend({
	render(writable) {
		const panel = E('div', { class: 'xb-proxy' }, '正在检测…');
		let pw, versions, mh, mode, core, enabled, busy = false, note = '';
		const active = () => pw?.managed ? 'PassWall' : enabled?.length ? 'Mihomo' : '关闭';
		async function refresh() {
			if (busy) return;
			busy = true;
			try {
				// Both status handlers use the same service lock.
				const [first, mihomo] = await Promise.all([readPw(), readMh()]);
				mh = mihomo;
				versions = [
					{ ...first, name: 'PassWall', write: writePw },
					{ ...await readPw2(), name: 'PassWall 2', write: writePw2 }
				];
				pw = versions.find(v => v.managed) || versions.find(v => !v.error) ||
					versions.find(v => v.error !== 'missing') || versions[0];
				enabled = Object.keys(names).filter(k => mh.synced?.[k] === 'on' ||
					mh.instances?.some(i => i.name === k && i.state === 'on'));
				core = enabled[0] || mh.instances?.find(i => names[i.name])?.name || 'manual';
				mode = active();
				draw();
			} catch {
				panel.replaceChildren(E('span', {}, '检测失败'), btn('重试', refresh, 'cbi-button cbi-button-reload'));
			} finally { busy = false; }
		}
		async function save() {
			if (busy) return;
			busy = true;
			panel.querySelectorAll('button,select,input').forEach(b => b.disabled = true);
			async function waitJob(r) {
				if (r?.job) {
					const job = r.job, deadline = Date.now() + 300000;
					do {
						await new Promise(resolve => setTimeout(resolve, 1000));
						r = await jobStatus(job).catch(() => null);
						if (typeof r?.error === 'string') break;
					} while (Date.now() < deadline);
				}
				if (r?.error !== '') throw new Error(r?.error || 'unknown');
			}
			panel.append(E('p', { role: 'status' }, '正在应用并核对规则…'));
			try {
				if (mode === 'PassWall' || pw.managed) {
					await waitJob(await pw.write(mode === '关闭' ? 'remove' : 'apply', pw.revision));
					note = mode === '关闭' ? '已关闭兼容模式。' : pw.name + ' 已应用分流规则。';
				} else {
					for (const target of mode === '关闭' ? enabled : [core])
						await waitJob(await writeMh(target, mode === '关闭' ? 'off' : 'on'));
					note = mode === '关闭' ? '已关闭兼容模式。' : core === 'manual' ?
						'已开启同步，请确认代理已引用规则文件。' : names[core] + ' 已加载直连规则。';
				}
			} catch (e) { note = errors[e.message] || errors.unknown; }
			finally { busy = false; }
			await refresh();
		}
		function confirmPw() {
			ui.showModal('写入 ' + pw.name + ' 分流规则？', [
				E('p', {}, pw.engine === 'sing-box' ?
					'使用本地规则集，不添加全局 DNS 规则。切换内核前请先关闭兼容模式。' :
					'规则追加到现有规则末尾。其他设备对这些下载域名的 DNS 解析也可能改变。'),
				E('p', {}, '应用时会重启 ' + pw.name + '，连接可能短暂中断。设备变化后需更新分流规则。'),
				E('div', { class: 'right' }, [
					btn('取消', () => ui.hideModal(), 'cbi-button'), ' ',
					btn('确认写入', () => { ui.hideModal(); save(); }, 'cbi-button cbi-button-apply')
				])
			]);
		}
		function draw() {
			const current = active();
			const locked = current !== '关闭' && current !== mode && mode !== '关闭';
			const choices = { '关闭': '关闭', Mihomo: 'Mihomo', PassWall: 'PassWall' };
			const controls = new ui.Select(mode, choices, {
				id: 'xb-proxy-mode', widget: 'radio', orientation: 'horizontal'
			}).render();
			controls.setAttribute('role', 'radiogroup');
			controls.setAttribute('aria-label', '兼容模式');
			controls.querySelectorAll('input').forEach(input => input.setAttribute('aria-label', choices[input.value]));
			controls.addEventListener('change', ev => {
				if (busy) return;
				mode = ev.target.value;
				note = '';
				draw();
				panel.querySelector('input:checked')?.focus();
			});
			const pending = mode === '关闭' ? '待关闭' : '待启用';
			const status = current === '关闭' ? '已关闭' : current === 'Mihomo' && mh.automatic?.[core] ?
				(mh.automatic[core] === 'active' ? '已启用' : '待接入') : (pw.managed ? pw.name : current) + ' 已配置';
			const state = E('span', { role: 'status' },
				current === '关闭' && ['busy','conflict','malformed'].includes(pw.error) ? '待检查' : mode !== current && !locked ? pending : status);
			panel.replaceChildren(E('div', { class: 'xb-proxy-head' }, [
				E('strong', {}, '兼容模式（试验性）'), state, btn('重新检测', () => { note = ''; refresh(); }, 'cbi-button cbi-button-reload')
			]), controls);
			let blocked = locked;
			const bothInstalled = versions.every(v => v.error !== 'missing');
			if (mode === 'PassWall' && !locked && bothInstalled) {
				const picker = new ui.Select(String(versions.indexOf(pw)), { 0: 'PassWall', 1: 'PassWall 2' },
					{ id: 'xb-passwall-version', disabled: !!pw.managed }).render();
				picker.querySelector('select').setAttribute('aria-label', '代理版本');
				picker.addEventListener('change', ev => {
					if (busy || pw.managed) return;
					pw = versions[ev.target.value];
					note = '';
					draw();
				});
				panel.append(row('代理版本', picker));
			}
			if (current === '关闭' && ['busy','conflict','malformed'].includes(pw.error)) {
				panel.append(E('p', {}, errors[pw.error].replace('PassWall', pw.name)));
				blocked = true;
			} else if (locked) panel.append(E('p', {}, '请先关闭当前模式，再切换代理。'));
			else if (mode === '关闭') {
				blocked = current === '关闭';
				panel.append(E('p', {}, blocked ? '沿用原有代理规则。' : pw.managed ? '撤回助手规则并重启运行中的 ' + pw.name + '。' : '只停用助手管理的规则，保留原有代理设置。'));
			} else if (mode === 'PassWall') {
				blocked = !!pw.error;
				if (pw.error) panel.append(E('p', {}, (errors[pw.error] || errors.failed).replace('PassWall', pw.name)));
				if (pw.engine) {
					const engine = pw.engine === 'xray' ? 'Xray' : 'sing-box';
					panel.append(row('分流节点', (bothInstalled ? '' : pw.name + '  ·  ') + engine + '  ·  ' + pw.node));
				}
				if (pw.sources && pw.domains) {
					panel.append(row('加速设备', pw.sources.replaceAll('/32', '').split(' ').join('、')),
						row('直连范围', 'Xbox 下载域名  ·  TCP 80'), pwDetails(pw));
				}
			} else {
				const targets = Object.entries(names).filter(([k]) =>
					k === 'manual' || enabled.includes(k) || mh.instances.some(i => i.name === k));
				const select = new ui.Select(core, Object.fromEntries(targets), {
					id: 'xb-proxy-instance', disabled: !!enabled.length
				}).render();
				select.querySelector('select').setAttribute('aria-label', '代理实例');
				select.addEventListener('change', ev => { core = ev.target.value; draw(); });
				panel.append(row('代理实例', select), row('直连范围', 'Xbox 下载域名  ·  TCP 80'));
				if (core === 'manual') {
					const help = details('查看接入配置', '首次使用需合并到持久覆写，保留原有规则。自定义目录需允许读取助手规则目录。',
						'rule-providers:\n  xboxdownload:\n    type: file\n    behavior: classical\n    format: yaml\n    path: /var/run/xboxdownload_openwrt/mihomo/xbox.yaml' +
						'\nrules:\n  - RULE-SET,xboxdownload,DIRECT');
					for (const i of mh.instances.filter(i => i.name === 'mihomo'))
						help.append(E('p', {}, '工作目录　' + (i.home || '未知') + '　启动配置　' + (i.config || '未知')));
					panel.append(help);
				}
				blocked = !!enabled.length || mh.synced?.[core] === 'conflict';
				if (mh.synced?.[core] === 'conflict') panel.append(E('p', {}, errors.conflict));
			}
			if (note) panel.append(E('p', { role: 'status' }, note));
			if (!blocked && writable) {
				const label = mode === '关闭' ? '关闭兼容模式' : current === mode ? '更新分流规则' : '启用兼容模式';
				panel.append(btn(label, mode === 'PassWall' ? confirmPw : save, 'cbi-button cbi-button-apply xb-proxy-save'));
			}
		}
		return { element: panel, refresh };
	}
});
