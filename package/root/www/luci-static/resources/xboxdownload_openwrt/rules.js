'use strict';
'require baseclass';
'require form';
'require rpc';

function button(label, style) {
	return E('button', { type: 'button', class: 'cbi-button cbi-button-' + style }, label);
}

const object = 'xboxdownload_openwrt';
const ruleStatus = rpc.declare({ object, method: 'rules_status', reject: true });
const ruleApply = rpc.declare({ object, method: 'rules_apply', params: ['action'], reject: true });

function rulePanel(settings, writable) {
	const versionLabel = E('span', {}, '读取中…');
	const last = E('span', {}, '读取中…');
	const next = E('span', {}, '读取中…');
	const info = E('div', { role: 'status', hidden: true });
	const controls = E('div', { class: 'xb-row' });
	const actions = { sync: '更新规则', rollback: '回退上一版', builtin: '恢复内置规则', on: '开启每日订阅', off: '关闭每日订阅' };
	const messages = ['', '保存失败', '缺少验签工具，请先安装 openssl-util。', '请先启用系统 cron 服务。',
		'下载失败，已保留原规则。', '签名或规则格式错误。', '应用失败，已恢复原规则。', '服务恢复失败，请检查系统日志。',
		'远程版本较旧，已拒绝。', '配置或升级正在进行。', '已有规则操作正在执行，本次操作未执行。'];
	let busy = false;
	async function refresh(action) {
		if (busy) return;
		busy = true;
		for (const b of controls.children) b.disabled = true;
		try {
			let r = action ? await ruleApply(action) : await ruleStatus();
			const rejected = r.code === 10;
			while (r.busy) {
				info.hidden = false;
				info.textContent = '正在处理规则…';
				await new Promise(resolve => setTimeout(resolve, 1500));
				r = await ruleStatus();
			}
			versionLabel.textContent = Number(r.version) && !r.damaged ? r.version_label || '—' : '内置规则';
			last.textContent = r.last_update || '暂无记录';
			next.textContent = r.auto ? r.next_check || '暂无计划' : '已关闭';
			const message = messages[rejected ? 10 : r.code] ?? '未知状态';
			const warning = r.damaged ? '在线规则文件异常，已回退到内置规则。请点击“恢复内置规则”重新应用。' : '';
			info.textContent = [warning, message].filter(Boolean).join(' ');
			info.hidden = !info.textContent;
			controls.replaceChildren();
			for (const key of ['sync', 'rollback', 'builtin', r.auto ? 'off' : 'on']) {
				const b = button(actions[key], key === 'sync' ? 'action' : 'neutral');
				b.disabled = !writable || (key === 'builtin' && !Number(r.version)) ||
					(key === 'rollback' && !Number(r.previous) && !Number(r.version));
				b.addEventListener('click', () => refresh(key));
				controls.append(b);
			}
		} catch {
			versionLabel.textContent = last.textContent = next.textContent = '—';
			const retry = button('重试', 'reload');
			retry.addEventListener('click', () => refresh());
			controls.replaceChildren(retry);
			info.hidden = false;
			info.textContent = '无法获取规则状态。';
		} finally { busy = false; }
	}
	settings.taboption('rules', form.DummyValue, '_rules_versionLabel', '规则版本').renderWidget = () => versionLabel;
	settings.taboption('rules', form.DummyValue, '_rules_last', '上次更新').renderWidget = () => last;
	settings.taboption('rules', form.DummyValue, '_rules_next', '自动检查').renderWidget = () => next;
	settings.taboption('rules', form.DummyValue, '_rules_actions', '操作').renderWidget =
		() => E('div', {}, [controls, info]);
	return refresh;
}

return baseclass.extend({ render: rulePanel });
