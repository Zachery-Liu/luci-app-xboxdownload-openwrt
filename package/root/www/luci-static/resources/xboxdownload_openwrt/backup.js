'use strict';
'require baseclass';
'require ui';

const format = 'xboxdownload-openwrt';
const version = 1;
const maxBytes = 16384;

function button(label, style) {
	return E('button', { type: 'button', class: 'cbi-button cbi-button-' + style }, [label]);
}

function readBackup(text, keys, defaults) {
	let data;
	try {
		data = JSON.parse(text);
	} catch (error) {
		throw new Error('无法读取 JSON 配置备份。');
	}
	if (data?.format !== format || data.version !== version)
		throw new Error('配置备份的格式或版本不受支持。');
	const settings = data.settings;
	const legacyDefaults = { paused_devices: '', dns_port: defaults.dns_port, http_port: defaults.http_port,
		deployment: defaults.deployment, alias_start: '', http_backend: defaults.http_backend, nginx_path: '',
		main2_ip: settings?.main_ip, legacy2_ip: settings?.legacy_ip };
	if (!settings || Object.keys(settings).some(key => !keys.includes(key)) ||
	    !keys.every(key => typeof settings[key] === 'string' || Object.hasOwn(legacyDefaults, key) && !Object.hasOwn(settings, key)))
		throw new Error('配置备份的字段不完整或有误。');
	return { ...legacyDefaults, ...settings };
}

function download(settings) {
	const bytes = JSON.stringify({ format, version, settings }, null, 2) + '\n';
	const url = URL.createObjectURL(new Blob([bytes], { type: 'application/json' }));
	const date = new Date().toISOString().slice(0, 10);
	const link = E('a', { href: url, download: format + '-' + date + '.json', hidden: true });
	document.body.append(link);
	link.click();
	link.remove();
	setTimeout(() => URL.revokeObjectURL(url), 1000);
}

return baseclass.extend({
	render: function({ keys, defaults, modeLabels, read, validate, remap, restore, isUpdating, writable }) {
		const save = button('导出配置', 'action');
		const load = button('导入配置', 'action');
		load.hidden = !writable;
		save.addEventListener('click', async () => {
			if (isUpdating()) {
				ui.addNotification(null, E('p', {}, '请等待配置操作完成后再导出。'), 'warning');
				return;
			}
			save.disabled = true;
			try {
				const state = await read();
				if (typeof state?.enabled !== 'boolean' || isUpdating()) throw new Error('Invalid snapshot');
				download(Object.fromEntries(keys.map(key => [key, state[key] ?? defaults[key] ?? ''])));
			} catch (error) {
				ui.addNotification(null, E('p', {}, '无法导出路由器当前配置，请稍后重试。'), 'error');
			} finally {
				save.disabled = false;
			}
		});
		load.addEventListener('click', () => {
			if (isUpdating()) {
				ui.addNotification(null, E('p', {}, '请等待配置操作完成后再导入。'), 'warning');
				return;
			}
			const fileInput = E('input', { type: 'file', accept: '.json,application/json', 'aria-label': '选择配置备份' });
			const status = E('p', { role: 'status' });
			const preview = E('div', { class: 'xb-config-preview', hidden: true });
			const rematch = button('重新匹配设备', 'action');
			const cancel = button('取消', 'neutral');
			const confirm = button('载入草稿', 'positive');
			let prepared, revision = 0;
			rematch.hidden = true;
			confirm.disabled = true;
			cancel.addEventListener('click', () => ui.hideModal());

			function active(request) {
				return revision === request && fileInput.isConnected && document.body.classList.contains('modal-overlay-active');
			}

			async function remapAndValidate(source) {
				const match = await remap(source);
				const { message } = await validate(match.settings);
				if (message) throw new Error(message);
				return { ...match, source };
			}

			function showPreview(result, message) {
				prepared = result;
				const { settings, changes } = result;
				const addresses = settings.client.split(/[\s,]+/).filter(Boolean);
				preview.replaceChildren(
					E('p', {}, ['设备 IPv4：', addresses.length ? addresses.join('、') : '暂无设备']),
					E('p', {}, ['服务模式：', modeLabels[settings.mode]])
				);
				if (settings.mode === 'redirect' && settings.deployment !== 'gateway')
					preview.append(E('p', {}, settings.deployment === 'aliases' ?
						`旁路由（完整模式）使用 17 个独立 IP，起始地址为 ${settings.alias_start}。请确认这些地址已在当前网络预留。` :
						'旁路由（精简模式）共用本机 IP，已应用加速的设备无法通过默认端口管理旁路由。'));
				if (changes.length) preview.append(E('ul', {}, changes.map(({ name, ip, target }) =>
					E('li', {}, [name, ' · ', ip, ' → ', E('strong', {}, [target])])
				)));
				preview.hidden = false;
				status.textContent = message;
				confirm.textContent = changes.length ? '确认新地址并载入' : '载入草稿';
				confirm.disabled = false;
			}

			async function inspect() {
				const request = ++revision;
				const file = fileInput.files[0];
				prepared = null;
				confirm.disabled = true;
				preview.hidden = true;
				rematch.hidden = true;
				status.textContent = file ? '正在校验配置和设备网段…' : '';
				if (!file) return;
				try {
					if (file.size > maxBytes) throw new Error('配置备份超过 16 KiB。');
				const candidate = readBackup(await file.text(), keys, defaults);
					const { code, message } = await validate(candidate);
					if (!active(request)) return;
					if (code === 'client_subnet') {
						rematch.hidden = false;
						rematch.disabled = true;
						status.textContent = '正在按 MAC 地址匹配当前 LAN 的设备…';
						const result = await remapAndValidate(candidate);
						if (active(request)) showPreview(result, '请核对匹配到的设备地址。');
					} else if (message) {
						throw new Error(message);
					} else {
						showPreview({ settings: candidate, changes: [] }, '校验通过。');
					}
				} catch (error) {
					if (active(request)) status.textContent = error.message;
				} finally {
					if (active(request)) rematch.disabled = false;
				}
			}
			fileInput.addEventListener('change', inspect);
			rematch.addEventListener('click', inspect);
			confirm.addEventListener('click', async () => {
				if (!prepared || isUpdating()) {
					status.textContent = '请等待配置操作完成后再载入。';
					return;
				}
				const request = revision;
				let { settings, source } = prepared;
				if (source) {
					confirm.disabled = rematch.disabled = true;
					status.textContent = '正在重新核对设备地址…';
					try {
						const latest = await remapAndValidate(source);
						if (!active(request)) return;
						if (latest.settings.client !== settings.client) {
							showPreview(latest, '设备地址有变化，请重新确认。');
							return;
						}
						settings = latest.settings;
					} catch (error) {
						if (active(request)) {
							prepared = null;
							preview.hidden = true;
							status.textContent = error.message;
						}
						return;
					} finally {
						if (active(request)) {
							confirm.disabled = !prepared;
							rematch.disabled = false;
						}
					}
				}
				if (isUpdating()) {
					status.textContent = '请等待配置操作完成后再载入。';
					return;
				}
				restore(settings);
				ui.hideModal();
				ui.addNotification(null, E('p', {}, '已载入配置草稿。请核对后选择「保存并应用」。'), 'info');
			});
			ui.showModal('导入配置', [
				E('p', {}, '载入会替换当前页面的插件配置草稿，应用前请核对设备和设置。'),
				fileInput, status, preview,
				E('div', { class: 'right xb-backup-actions' }, [cancel, rematch, confirm])
			], 'cbi-modal', 'xb-backup-modal').setAttribute('aria-label', '导入配置');
		});
		return E('div', {}, [
			E('p', {}, '导出路由器上已应用的配置。导入的配置会先载入草稿。'),
			E('div', { class: 'xb-row' }, [save, load])
		]);
	}
});
