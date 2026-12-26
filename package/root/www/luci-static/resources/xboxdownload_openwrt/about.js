'use strict';
'require baseclass';
'require form';
'require rpc';
'require ui';

const authorProfile = 'https://github.com/Zachery-Liu';
const project = authorProfile + '/luci-app-xboxdownload-openwrt';
const object = 'xboxdownload_openwrt';
const checkUpdate = rpc.declare({ object, method: 'update_check', reject: true });
const updateStatus = rpc.declare({ object, method: 'update_status', reject: true });
const startUpdate = rpc.declare({ object, method: 'update_start', params: ['version'], reject: true });
const phases = {
	checking: '正在确认发布版本…',
	downloading: '正在下载安装包…',
	verifying: '正在验证安装包…',
	installing: '正在安装更新，请保持路由器通电…'
};
const errors = {
	network: '无法连接 GitHub 检查更新，请稍后再试。',
	metadata: '发布信息或安装包版本有误，请查看发布页。',
	version: '无法读取当前安装版本，请检查插件的安装状态。',
	istore: '此插件由 iStore 管理，请前往 iStore 更新。',
	no_ipk: '最新正式版暂未提供 IPK，请在下载页查看可用版本。',
	no_ipk_signature: '最新正式版的 IPK 暂未提供项目签名，请在下载页查看可用版本。',
	storage: '路由器无法为更新创建临时文件，请检查可用空间。',
	busy: '配置或更新正在处理中，请稍后再试。',
	changed: '可安装版本已变化，请重新检查更新。',
	download: '安装包下载失败，请检查路由器到 GitHub 的连接。',
	integrity: '安装包大小或 SHA-256 校验失败。',
	signature: '安装包未通过项目发布签名验证。',
	feeds: '无法更新 opkg 软件源，请查看本次日志。',
	install: '软件包安装失败，请查看本次日志。',
	service: '已更新安装包，但加速服务未恢复，请查看系统日志。',
	interrupted: '更新进程中断，请核对当前版本后重试。'
};

function button(label, style) {
	return E('button', { type: 'button', class: 'cbi-button cbi-button-' + style }, label);
}

function link(href, label) {
	return E('a', { href, target: '_blank', rel: 'noopener noreferrer' }, label);
}

function showTime(element, timestamp, unavailable) {
	const seconds = Number(timestamp);
	const date = new Date(seconds * 1000);
	if (seconds > 0 && Number.isFinite(date.getTime())) {
		element.dateTime = date.toISOString();
		element.textContent = date.toLocaleString('zh-CN', { hour12: false });
	} else {
		element.removeAttribute('datetime');
		element.textContent = unavailable;
	}
}

function markdownInline(text) {
	const pattern = /\\(?<escaped>[\\`*_{}\[\]()#+.!<>~-])|`(?<code>[^`\n]+)`|(?<image>!)?\[(?<label>[^\[\]\n]+)\]\(<?(?<url>[^\s<>()]+)>?\)|\*\*(?<strong>[^*\n]+)\*\*|\*(?<emphasis>[^*\n]+)\*/g;
	const nodes = [];
	let offset = 0;
	// LuCI's E() treats scalar children as HTML. Arrays keep release text inert.
	for (const match of text.matchAll(pattern)) {
		const { escaped, code, image, label, url, strong, emphasis } = match.groups;
		nodes.push(text.slice(offset, match.index));
		if (escaped) nodes.push(escaped);
		else if (code) nodes.push(E('code', {}, [code]));
		else if (label) nodes.push(!image && /^https?:\/\//i.test(url) ? link(url, [label]) : label);
		else if (strong) nodes.push(E('strong', {}, [strong]));
		else nodes.push(E('em', {}, [emphasis]));
		offset = match.index + match[0].length;
	}
	nodes.push(text.slice(offset));
	return nodes;
}

function renderMarkdown(text) {
	const fragment = document.createDocumentFragment();
	const lines = text.split(/\r?\n/);
	let paragraph = [];
	let list = null;
	function flushParagraph() {
		if (paragraph.length) fragment.append(E('p', {}, markdownInline(paragraph.join(' '))));
		paragraph = [];
	}
	for (let index = 0; index < lines.length; index++) {
		const line = lines[index];
		const fence = line.match(/^ {0,3}(`{3,}|~{3,})/);
		const heading = line.match(/^ {0,3}(#{1,6})[ \t]+(.+?)(?:[ \t]+#+)?[ \t]*$/);
		const item = line.match(/^ {0,3}(?:[-+*]|(\d{1,9})[.)])[ \t]+(.+)$/);
		if (line.trim() && !fence && !heading && !item) {
			list = null;
			paragraph.push(line.trim());
			continue;
		}
		flushParagraph();
		if (item) {
			const tag = item[1] ? 'OL' : 'UL';
			if (list?.tagName !== tag) {
				list = E(tag, { start: item[1] });
				fragment.append(list);
			}
			list.append(E('li', {}, markdownInline(item[2])));
			continue;
		}
		list = null;
		if (fence) {
			const end = new RegExp('^ {0,3}' + fence[1][0] + '{' + fence[1].length + ',}[ \\t]*$');
			const code = [];
			while (++index < lines.length && !end.test(lines[index])) code.push(lines[index]);
			fragment.append(E('pre', {}, [E('code', {}, [code.join('\n')])]));
		} else if (heading) {
			const level = Math.min(6, Math.max(4, heading[1].length + 2));
			fragment.append(E('h' + level, {}, markdownInline(heading[2])));
		}
	}
	flushParagraph();
	return fragment;
}

async function renderLog() {
	const map = new form.JSONMap({ 'update-log': { output: '等待安装输出…' } });
	const section = map.section(form.NamedSection, 'update-log', 'update-log', '更新日志');
	const field = section.option(form.TextValue, 'output');
	field.readonly = true;
	field.rows = 7;
	field.wrap = true;
	field.monospace = true;
	const panel = await map.render();
	panel.id = 'cbi-xboxdownload-update-log';
	panel.classList.add('xb-about-output');
	panel.hidden = true;
	const region = panel.querySelector('.cbi-section');
	region.setAttribute('role', 'region');
	region.setAttribute('aria-label', '更新日志');
	const textarea = panel.querySelector('textarea');
	textarea.setAttribute('aria-label', '安装输出');
	return { panel, textarea };
}

const ruleStatus = rpc.declare({ object, method: 'rules_status', reject: true });
const ruleApply = rpc.declare({ object, method: 'rules_apply', params: ['action'], reject: true });

const passwallStatus = rpc.declare({ object, method: 'passwall_status', reject: true });
const passwallSync = rpc.declare({ object, method: 'passwall_sync', params: ['action', 'revision'], reject: true });

function passwallPanel(writable) {
	const check = button('检测 PassWall', 'neutral');
	const report = E('div', { style: 'overflow-wrap:anywhere' });
	const actions = E('div', { class: 'xb-row' });
	const messages = {
		missing: '没有找到 PassWall 配置。',
		busy: '配置正在修改、有待提交的设置或存在临时覆盖。请先处理后重新检测。',
		unsupported: '需要 PassWall 当前 TCP 节点为支持来源地址的 Xray 或 sing-box 分流节点。不会代为切换。',
		inactive: '没有可用的下载规则。请启动助手并启用设备。',
		conflict: '同名配置已存在或助手规则被手动修改，已停止写入。',
		changed: '分流节点已切换。请先移除旧节点上的助手规则。',
		dns: '检测到内核 DNS 分流，可能影响其他设备的域名解析，已停止写入。',
		stale: '设备、规则或 PassWall 配置已变化，请重新检测。',
		failed: '配置检查或写入失败，未应用更改。'
	};
	async function inspect(action, revision) {
		check.disabled = true;
		actions.replaceChildren();
		try {
			const r = action ? await passwallSync(action, revision) : await passwallStatus();
			report.replaceChildren();
			if (r.error) report.textContent = messages[r.error] || messages.failed;
			else if (action) {
				report.textContent = (action === 'apply' ? '助手规则已保存。' : '助手规则已移除。') +
					'请在 PassWall 中应用配置使其生效。';
				return;
			} else {
				report.append(E('p', {}, '目标节点　' + (r.engine === 'xray' ? 'Xray' : 'sing-box') + ' · ' + r.node),
					E('p', {}, '设备　' + r.sources), E('p', {}, 'TCP 80　' + r.domains));
			}
			if (r.sources && r.domains && !action) {
				const source = r.sources.split(' '), domains = r.domains.split(' ');
				const route = r.engine === 'xray'
					? { type: 'field', inboundTag: ['tcp_redir'], source, network: 'tcp', port: '80',
						domain: domains.map(d => 'full:' + d), outboundTag: 'direct' }
					: { source_ip_cidr: source, network: 'tcp', port: 80, domain: domains, action: 'route', outbound: 'direct' };
				report.append(E('details', {}, [E('summary', {}, '只查看路由片段（不写入 PassWall）'),
					E('p', {}, '供自管内核配置使用。核对入口和直连出站标签，合并到现有 ' +
						(r.engine === 'xray' ? 'routing.rules' : 'route.rules') + ' 的兜底规则之前。不要覆盖整个配置。'),
					E('pre', { style: 'white-space:pre-wrap;overflow-wrap:anywhere' }, JSON.stringify(route, null, 2))]));
			}
			function add(label, op) {
				const b = button(label, 'neutral');
				b.disabled = !writable;
				b.addEventListener('click', () => inspect(op, r.revision));
				actions.append(b);
			}
			if (!r.error) add(r.managed ? '更新助手分流规则' : '追加助手分流规则', 'apply');
			if (r.managed && !action) add('移除助手分流规则', 'remove');
		} catch {
			report.textContent = 'PassWall 操作未确认，请重新检测。';
		} finally { check.disabled = false; }
	}
	check.addEventListener('click', () => inspect());
	return E('section', { class: 'cbi-section' }, [
		E('h3', {}, '透明代理共存（PassWall）'),
		E('p', {}, '在现有分流规则末尾追加下载直连，原规则优先。同域名 HTTP 文件也会直连。部分版本会让其他设备对这些域名的 DNS 查询也走直连。若要保持 DNS 不变，请只查看路由片段，不写入分流规则。'),
		E('p', {}, '手动同步，不重启代理。设备或域名变化后需重新同步，停用或卸载前请移除规则。每次写入后需在 PassWall 中应用。'),
		check, report, actions
	]);
}

const mihomoStatus = rpc.declare({ object, method: 'mihomo_status', reject: true });
const mihomoSync = rpc.declare({ object, method: 'mihomo_sync', params: ['core', 'action'], reject: true });

function proxyPanel(writable) {
	const info = E('div', { style: 'overflow-wrap:anywhere' });
	const refresh = button('重新检测', 'neutral');
	const runtime = '/var/run/xboxdownload_openwrt/mihomo/xbox.yaml';
	const filename = 'xboxdownload_openwrt.yaml';
	const names = { openclash: 'OpenClash', nikki: 'Nikki' };
	const snippet = path => E('pre', { style: 'white-space:pre-wrap;overflow-wrap:anywhere' },
		'rule-providers:\n  xboxdownload:\n    type: file\n    behavior: classical\n    format: yaml\n    path: ' + path +
		'\nrules:\n  - RULE-SET,xboxdownload,DIRECT');
	async function detect() {
		refresh.disabled = true;
		try {
			const result = await mihomoStatus();
			info.replaceChildren(E('p', {}, '本地已生成 ' + result.count + ' 条直连规则。此数量不代表代理已加载。'));
			const instances = result.instances || [];
			if (!instances.length) info.append(E('p', {}, '未检测到运行中的 Mihomo。可按下方说明手动接入。'));
			for (const item of instances) {
				info.append(E('strong', {}, names[item.name] || 'Mihomo'),
					E('p', {}, '工作目录　' + (item.home || '未知')),
					E('p', {}, '启动配置　' + (item.config || '未知或由参数传入')));
				if (!names[item.name]) continue;
				const enabled = item.state === 'on';
				info.append(E('p', {}, '规则文件　' + item.home + '/' + filename));
				if (item.state === 'conflict') {
					info.append(E('p', {}, '已有同名文件，已跳过。请使用手动接入。'));
					continue;
				}
				const toggle = button(enabled ? '关闭规则文件同步' : '开启规则文件同步', 'neutral');
				toggle.disabled = !writable;
				toggle.addEventListener('click', async () => {
					toggle.disabled = true;
					try {
						const r = await mihomoSync(item.name, enabled ? 'off' : 'on');
						if (r.error) throw new Error();
						await detect();
					} catch {
						toggle.disabled = false;
						info.append(E('p', {}, '同步失败，请确认助手已启动、目录可写且无同名文件。'));
					}
				});
				info.append(toggle, E('p', {}, '开启同步后，在' + names[item.name] +
					' 的持久覆写中合并以下内容。保留原有规则，把直连项放到兜底规则之前。'), snippet('./' + filename));
			}
		} catch {
			info.replaceChildren(E('p', {}, '检测失败，请重试。'));
		} finally { refresh.disabled = false; }
	}
	refresh.addEventListener('click', detect);
	detect();
	return E('section', { class: 'cbi-section' }, [
		E('h3', {}, '透明代理共存（Mihomo）'),
		E('p', {}, '仅匹配已启用设备的 IPv4、Xbox 下载域名和 TCP 80。同域名的普通 HTTP 文件也会直连。同步只更新规则文件，不修改代理配置。'),
		info, refresh,
		E('details', {}, [E('summary', {}, '手动接入或自定义目录'),
			E('p', {}, '将规则文件所在目录加入内核 SAFE_PATHS，保留原有目录。合并以下配置，首次接入需重新加载代理。'),
			snippet(runtime), link(project + '/blob/main/docs/transparent-proxy.md', '接入与验证说明')])
	]);
}

function rulePanel(writable) {
	const info = E('p');
	const controls = E('div', { class: 'xb-row xb-update-actions' });
	const actions = { sync: '更新规则', rollback: '回退上一版', builtin: '恢复内置规则', on: '开启每日订阅', off: '关闭每日订阅' };
	const messages = ['就绪', '保存失败', '缺少验签工具，请先安装 openssl-util。', '请先启用系统 cron 服务。',
		'下载失败，已保留原规则。', '签名或规则格式错误。', '应用失败，已恢复原规则。', '服务恢复失败，请检查系统日志。',
		'远程版本较旧，已拒绝。', '配置或升级正在进行。'];
	const version = value => Number(value) ? new Date(Number(value) * 1000).toLocaleString('zh-CN') : '内置';
	async function refresh(action) {
		for (const b of controls.children) b.disabled = true;
		try {
			const r = action ? await ruleApply(action) : await ruleStatus();
			if (r.busy) {
				info.textContent = '正在处理规则…';
				window.setTimeout(() => refresh(), 1500);
				return;
			}
			info.textContent = '当前规则 ' + version(r.version) + ' · 每日订阅' + (r.auto ? '已开启' : '已关闭') +
				' · ' + (messages[r.code] || '未知状态');
			controls.replaceChildren();
			for (const key of ['sync', 'rollback', 'builtin', r.auto ? 'off' : 'on']) {
				const b = button(actions[key], key === 'sync' ? 'action' : 'neutral');
				b.disabled = !writable || (key === 'builtin' && !Number(r.version)) ||
					(key === 'rollback' && !Number(r.previous) && !Number(r.version));
				b.addEventListener('click', () => refresh(key));
				controls.append(b);
			}
		} catch {
			info.textContent = '查询失败，请刷新页面重试。';
		}
	}
	refresh();
	return E('section', { class: 'cbi-section' }, [
		E('h3', {}, '下载规则'), info, controls,
		E('p', { class: 'xb-update-note' }, '订阅每天按路由器时间 04:17 检查签名规则。切换版本时加速服务会短暂重启。要保留回退版本，请先关闭订阅。')
	]);
}

return baseclass.extend({
	render: async function(icon, installBlockReason) {
		const writable = L.hasViewPermission() !== false;
		const current = E('span', {}, '读取中…');
		const latest = E('span', {}, '点击检查更新');
		const installedAt = E('time', {}, '读取中…');
		const checkedAt = E('time', {}, '读取中…');
		const checkedAtLabel = E('dt', {}, '最近检查时间');
		const checkedAtValue = E('dd', {}, checkedAt);
		const message = E('p', { role: 'status', 'aria-live': 'polite', hidden: true });
		const check = button('检查更新', 'action');
		const install = button('安装更新', 'apply');
		const downloads = project + '/releases';
		const download = link(downloads, '前往下载');
		download.className = 'cbi-button cbi-button-action';
		download.hidden = true;
		const switchToGitHub = link(project + '/wiki/' + encodeURIComponent('从-iStore-切换到-GitHub-版'),
			'切换到 GitHub 版');
		switchToGitHub.className = 'cbi-button cbi-button-neutral';
		switchToGitHub.hidden = true;
		const ipkNote = E('p', { class: 'xb-update-note', hidden: true },
			'本机固件使用 opkg 包管理器。建议优先使用新版 OpenWrt。');
		const istoreNote = E('p', { class: 'xb-update-note', hidden: true },
			'此插件由 iStore 管理。可在商店的「已安装」页查看更新。');
		const reload = button('刷新页面', 'action');
		const logToggle = button('查看本次日志', 'neutral');
		const { panel: logs, textarea: output } = await renderLog();
		logToggle.setAttribute('aria-controls', logs.id);
		const notes = E('div', { class: 'xb-release-notes' });
		const releaseNotes = E('section', { class: 'cbi-section', 'aria-labelledby': 'xb-release-notes-title', hidden: true }, [
			E('h3', { id: 'xb-release-notes-title' }, '更新说明'),
			notes
		]);
		const pane = E('div', { class: 'xb-about' }, [
			E('section', { class: 'cbi-section' }, [
				E('div', { class: 'xb-about-identity' }, [
					E('img', { src: icon, width: 56, height: 56, alt: '' }),
					E('div', { class: 'xb-about-project' }, [
						E('h2', { class: 'xb-about-name' }, 'Xbox 下载助手（OpenWrt）'),
						E('div', {}, ['作者 ', link(authorProfile, 'Zachery Liu')]),
						E('div', {}, ['许可证 ', link(project + '/blob/main/LICENSE', 'AGPL-3.0-only')]),
						link(project, project)
					])
				])
			]),
			E('section', { class: 'cbi-section' }, [
				E('h3', {}, '插件更新'),
				E('dl', { class: 'xb-update-versions' }, [
					E('dt', {}, '当前版本'), E('dd', {}, current),
					E('dt', {}, '最新版本'), E('dd', {}, latest),
					E('dt', {}, '上次更新时间'), E('dd', {}, installedAt),
					checkedAtLabel, checkedAtValue
				]),
				E('div', { class: 'xb-row xb-update-actions' }, [check, install, download, switchToGitHub, reload, logToggle]),
				istoreNote, ipkNote, message
			]),
			logs, releaseNotes, rulePanel(writable), proxyPanel(writable), passwallPanel(writable)
		]);
		let release, busy = false, tracking = false, timer, failures = 0;
		let isIpk = false, istoreManaged = false;
		let requiresReload = false;
		let hasFailureLog = false, showFailureLog = false;

		function showMessage(text) {
			message.textContent = text;
			message.hidden = !text;
		}

		function updateControls() {
			check.disabled = busy || tracking || requiresReload;
			check.textContent = istoreManaged ? '在 iStore 中查看更新' : '检查更新';
			install.hidden = istoreManaged || !writable || !release?.available || requiresReload;
			install.disabled = busy || tracking;
			download.hidden = ipkNote.hidden = istoreManaged || !isIpk;
			istoreNote.hidden = !istoreManaged;
			switchToGitHub.hidden = !istoreManaged;
			checkedAtLabel.hidden = checkedAtValue.hidden = istoreManaged;
			if (istoreManaged) {
				latest.textContent = '在 iStore 中查看';
				releaseNotes.hidden = true;
			}
			download.href = isIpk && release?.asset
				? downloads + '/download/' + encodeURIComponent(release.tag) + '/' + encodeURIComponent(release.asset)
				: downloads;
			reload.hidden = !requiresReload;
			logToggle.hidden = tracking || !hasFailureLog;
			logToggle.textContent = showFailureLog ? '收起日志' : '查看本次日志';
			logToggle.setAttribute('aria-expanded', String(showFailureLog));
			logs.hidden = !tracking && !showFailureLog;
		}

		async function refresh() {
			if (busy || timer) return;
			busy = true;
			updateControls();
			try {
				const state = await updateStatus();
				isIpk = state.package_format === 'ipk';
				istoreManaged = state.istore_managed === true;
				const wasTracking = tracking;
				current.textContent = state.current || '无法读取';
				showTime(installedAt, state.installed_at, '暂无记录');
				showTime(checkedAt, state.checked_at, '从未检查');
				if (state.log && output.value !== state.log) {
					const follow = output.scrollTop + output.clientHeight >= output.scrollHeight - 8;
					output.value = state.log;
					if (follow) output.scrollTop = output.scrollHeight;
				}
				failures = 0;
				tracking = Object.hasOwn(phases, state.phase);
				hasFailureLog = state.phase === 'failed' && Boolean(state.log);
				if (!hasFailureLog) showFailureLog = false;
				if (tracking) showMessage(phases[state.phase]);
				if (state.phase === 'done' && state.current === state.target) {
					requiresReload ||= wasTracking;
					showMessage(requiresReload ? '更新完成，请刷新页面加载新版本。' : '已更新到 ' + state.current + '。');
				}
				if (state.phase === 'failed') {
					requiresReload ||= wasTracking && !!state.target && state.current === state.target;
					showMessage(errors[state.error] || '更新失败，请重试。');
				}
				if (state.phase === 'idle' && wasTracking) showMessage('未能确认更新已启动，请重新检查。');
			} catch (error) {
				failures += 1;
				if (tracking && failures < 10) showMessage('正在重新连接 LuCI，安装继续在路由器上运行…');
				else {
					tracking = false;
					showMessage('暂时无法读取更新状态，请稍后刷新页面。');
				}
			} finally {
				busy = false;
				updateControls();
				if (tracking) timer = window.setTimeout(() => { timer = null; refresh(); }, 2000);
			}
		}

		check.addEventListener('click', async () => {
			if (istoreManaged) {
				openIStore();
				return;
			}
			busy = true;
			release = null;
			latest.textContent = '检查中…';
			releaseNotes.hidden = true;
			showMessage('');
			updateControls();
			try {
				const result = await checkUpdate();
				isIpk = result.package_format === 'ipk';
				current.textContent = result.current || '无法读取';
				if (result.checked_at) showTime(checkedAt, result.checked_at, '从未检查');
				if (result.error === 'istore') {
					istoreManaged = true;
					openIStore();
					return;
				}
				if (result.error) throw new Error(result.error);
				release = result;
				latest.replaceChildren(link(project + '/releases/tag/' + encodeURIComponent(result.tag), result.latest));
				notes.replaceChildren(renderMarkdown(result.notes?.trim() || '该版本暂无更新说明。'));
				releaseNotes.hidden = false;
				showMessage(result.available ? '发现可安装的更新。' : '当前版本已是最新。');
			} catch (error) {
				latest.textContent = error.message === 'no_ipk' ? '暂无 IPK'
					: error.message === 'no_ipk_signature' ? '暂无签名 IPK' : '检查失败';
				showMessage(errors[error.message] || '检查更新失败，请稍后再试。');
			} finally {
				busy = false;
				updateControls();
			}
		});

		function canInstall() {
			const reason = installBlockReason();
			if (reason) ui.addNotification(null, E('p', {}, reason), 'warning');
			return !reason;
		}

		function openIStore() {
			if (canInstall()) location.assign(L.url('admin', 'store'));
		}

		install.addEventListener('click', () => {
			if (!canInstall()) return;
			const target = release.latest;
			const cancel = button('取消', 'neutral');
			const confirm = button('确认安装', 'apply');
			cancel.addEventListener('click', () => ui.hideModal());
			confirm.addEventListener('click', async () => {
				ui.hideModal();
				if (!canInstall()) return;
				busy = true;
				tracking = true;
				hasFailureLog = showFailureLog = false;
				updateControls();
				output.value = phases.checking;
				showMessage(phases.checking);
				try {
					const result = await startUpdate(target);
					if (result.error) {
						if (result.error === 'istore') istoreManaged = true;
						tracking = false;
						showMessage(errors[result.error] || '无法开始更新，请重试。');
						return;
					}
					release = null;
				} catch (error) {
					// rpcd can reload before the client has received the start response.
					release = null;
				} finally {
					busy = false;
					updateControls();
					if (tracking) refresh();
				}
			});
			ui.showModal('安装更新', [
				E('p', {}, '将安装版本 ' + target + '。加速服务和 LuCI 连接可能会短暂中断。'),
				E('div', { class: 'right' }, [cancel, ' ', confirm])
			]).setAttribute('aria-label', '安装更新');
		});
		logToggle.addEventListener('click', () => {
			showFailureLog = !showFailureLog;
			updateControls();
		});
		reload.addEventListener('click', () => location.reload());
		pane.addEventListener('cbi-tab-active', refresh);
		updateControls();
		return pane;
	}
});
