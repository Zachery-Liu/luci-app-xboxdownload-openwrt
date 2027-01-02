import json
import os
import re
from ipaddress import ip_address, ip_interface
from pathlib import Path
from urllib.parse import urlparse

from playwright.sync_api import expect, sync_playwright

root = Path.cwd()
openwrt = Path(os.environ['OPENWRT_WWW'])
local = root / 'package/root/www'
html = '''<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="stylesheet" href="/theme.css">
<script src="/luci-static/resources/cbi.js"></script>
<script src="/luci-static/resources/luci.js"></script>
</head><body><div class="main-right"><main id="maincontent"><div class="container" id="view"></div></main></div>
<script>
window._ = message => ({'Save & Apply': '保存并应用', 'Apply unchecked': '应用（不检查）', 'Save': '保存', 'Reset': '复位', 'Dismiss': '关闭'})[message] || message;
document.addEventListener('luci-loaded', async () => {
    try {
        const ui = await L.require('ui');
        await ui.instantiateView('xboxdownload_openwrt');
    } catch (error) {
        window.testFailure = error.stack;
    }
});
window.L = new LuCI({
    scriptname: '/cgi-bin/luci', documentroot: '/www', resource: '/luci-static/resources',
    media: '/luci-static/bootstrap', ubuspath: '/ubus', sessionid: '00000000000000000000000000000000',
    pollinterval: 5, nodespec: {satisfied: true}, requestpath: []
});
</script></body></html>'''
initial = {
    'running': True, 'enabled': True, 'dns_running': True, 'http_running': True,
    'http_backends': {'uhttpd': True, 'nginx': False},
    'router': '192.168.1.1', 'mode': 'redirect', 'client': '192.168.1.156',
    'main_ip': '220.194.72.94', 'main2_ip': '220.194.72.94', 'legacy_ip': '', 'legacy2_ip': '',
    'log_mode': 'http', 'log_path': '0', 'filter_aaaa': '0',
    'lan_ipv6_dns': '2001:db8::1\nfdaa:9067:4831::1\nfe80::1', 'lan_advertised_dns': 'fdaa:9067:4831::1',
    'wan6_state': 'present', 'ipv6_devices': '192.168.1.156/02:00:00:00:00:56/dns',
    'ipv6_dns_active': True, 'log': '17:14:20\tHTTP 302\t192.168.1.156\tassets1.xboxlive.com -> assets1.xboxlive.cn'
}
hints = {
    '02:00:00:00:00:56': {'name': 'Xbox', 'ipaddrs': ['192.168.1.156'], 'ip6addrs': ['2001:db8::56']},
    '02:00:00:00:00:55': {'name': '书房电脑', 'ipaddrs': ['192.168.1.155'], 'ip6addrs': ['fe80::55']},
    '02:00:00:00:00:59': {'name': '仅 IPv4', 'ipaddrs': ['192.168.1.159'], 'ip6addrs': []}
}
install_command = ('curl -fsSL https://raw.githubusercontent.com/Zachery-Liu/'
                   'luci-app-xboxdownload-openwrt/main/install.sh && sh "$installer"')
release_notes = (
    '## 更新内容\n\n- **修复示例** <b>原文</b>\n- 支持 `apk`\n\n'
    '[发布页](https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases) '
    '[不安全链接](javascript:alert%281%29)\n\n'
    '<img src="/unexpected" onerror="window.notesExecuted=true">\n\n'
    f'```sh\n{install_command}\n```'
)

def configure_reply(state, call, requests):
    import json
    object_name, method, args = (call.get('params') or [None, None, None, {}])[1:]
    lan = ip_interface(state.get('_lan', '192.168.1.1/24'))

    def lan_client(address):
        host = ip_address(address)
        return host in lan.network and host not in (lan.ip, lan.network.network_address, lan.network.broadcast_address)

    data = {}
    if object_name == 'network.interface.lan':
        data = {'ipv4-address': [{'address': str(lan.ip), 'mask': lan.network.prefixlen}]}
    elif method == 'getHostHints':
        data = state.get('_hints', hints)
    elif method == 'status':
        if state.get('_status_failures', 0) > 0:
            state['_status_failures'] -= 1
            return {'jsonrpc': '2.0', 'id': call['id'],
                    'error': {'code': -32000, 'message': 'Object not found'}}
        if '_status_calls' in state:
            state['_status_calls'].append(dict(args))
        data = state.copy()
        if args.get('logs') not in (None, 'forward'):
            data.pop('log', None)
        if args.get('logs') not in (None, 'service'):
            data.pop('service_log', None)
        if args.get('check_conflict') == 0:
            data.pop('dns_nat_conflict', None)
    elif method in ('passwall_status', 'passwall2_status'):
        key = '_pw2' if method == 'passwall2_status' else '_pw'
        data = dict(managed=state.get(key, 0), revision=method.split('_')[0], engine='sing-box',
                    node='myshunt', sources='192.168.1.2/32', domains='assets1.xboxlive.cn')
        if state.get('_missing') == key:
            data = dict(managed=0, error='missing')
    elif method in ('passwall_sync', 'passwall2_sync'):
        assert args['revision'] == method.split('_')[0]
        if not state.get('_pw_error'):
            state['_pw2' if method == 'passwall2_sync' else '_pw'] = int(args['action'] == 'apply')
        data = {'job': 'test0001'}
    elif method == 'mihomo_status':
        data = {'count': 4, 'automatic': {'openclash': 'active'} if state.get('_sync') == 'on' else {}, 'instances': [{'name': 'openclash', 'home': '/etc/openclash',
                'config': '/etc/openclash/active.yaml', 'state': state.get('_sync', 'absent')},
                {'name': 'mihomo', 'home': '/opt/core', 'config': '/opt/profile.yaml'}]}
    elif method == 'mihomo_sync':
        assert args['core'] == 'openclash'
        if not state.get('_mh_error'):
            state['_sync'] = args['action']
        data = {'job': 'test0001'}
    elif method in ('rules_status', 'rules_apply'):
        rejected = method == 'rules_apply' and state.get('_rule_busy')
        if method == 'rules_apply' and not rejected and args['action'] in ('on', 'off'):
            state['_auto'] = args['action'] == 'on'
        auto = state.get('_auto', False)
        data = dict(version=state.get('_rule_version', '0'), previous='0', auto=int(auto),
                    busy=int(bool(rejected)), code=10 if rejected else 0, damaged=state.get('_rule_damaged', 0),
                    version_label='v2026.12.25-192122' if state.get('_rule_version') == '1798197682' else '',
                    last_update=state.get('_last_update', ''), next_check='2026-12-28 04:00' if auto else '')
    elif method == 'update_status':
        data = {'current': '1.2.0-r0', 'phase': 'idle', 'installed_at': 1700000000,
                'checked_at': state.get('_checked_at'), 'package_format': state.get('_package_format', 'apk'),
                'istore_managed': state.get('_istore_managed', False)}
        if state.get('_updates'):
            stages = state['_update_stages']
            phase = stages.pop(0) if stages else state.get('_update_outcome', 'done')
            if phase == 'reconnecting':
                return {'jsonrpc': '2.0', 'id': call.get('id'), 'result': [7]}
            data.update(phase=phase, target='1.2.1-r0', log='(1/1) Upgrading luci-app-xboxdownload-openwrt')
            if phase == 'done':
                data.update(current='1.2.1-r0', installed_at=1700000060)
            elif phase == 'failed':
                data['error'] = 'signature'
    elif method == 'update_check':
        state['_checked_at'] = 1700000030
        data = {'current': '1.2.0-r0', 'latest': '1.2.1-r0', 'tag': 'v1.2.1', 'available': True,
                'checked_at': state['_checked_at'], 'notes': release_notes,
                'package_format': state.get('_package_format', 'apk')}
        if data['package_format'] == 'ipk':
            data['asset'] = 'luci-app-xboxdownload-openwrt_1.2.1-r0_all.ipk'
        if state.get('_update_check_error'):
            data['error'] = state['_update_check_error']
    elif method == 'update_start':
        state.setdefault('_updates', []).append(args['version'])
        state['_update_stages'] = ['installing', 'reconnecting']
    elif method == 'configure':
        background = args.pop('background', 0)
        requests.append(args)
        if failure := state.pop('_configure_error', ''):
            reply = {'error': failure, **state.pop('_configure_detail', {})}
            return {'jsonrpc': '2.0', 'id': call.get('id'), 'result': [0, reply]}
        extra = json.loads(args['extra'])
        if 'paused_devices_base' in extra:
            before = set(extra.pop('paused_devices_base').split(',')) - {''}
            wanted = set(extra['paused_devices'].split(',')) - {''}
            current = set(state.get('paused_devices', '').split(',')) - {''}
            extra['paused_devices'] = ','.join(sorted((current - (before - wanted)) | (wanted - before)))
        state.update(extra)
        state.update({key: args[key] for key in ['client', 'main_ip', 'legacy_ip'] if key in args})
        if 'enabled' in args:
            state.update(enabled=bool(args['enabled']), running=bool(args['enabled']))
        if 'paused_devices' in extra and state['enabled']:
            paused = set(state['paused_devices'].split(','))
            state['running'] = bool(set(state['client'].split(',')) - paused)
        if background:
            state['_pending_apply'] = True
            data = {'job': 'test0001'}
        else:
            data = {'error': ''}
    elif method == 'configure_status':
        assert args['job'] == 'test0001'
        if state.pop('_configure_status_timeout', False):
            return {'jsonrpc': '2.0', 'id': call['id'], 'result': [7]}
        data = {'pending': True} if state.pop('_pending_apply', False) else {'error': state.pop('_pw_error', '') or state.pop('_mh_error', '')}
    elif method == 'dns_trace_start':
        assert args['address'] == '192.168.1.156'
        state['_trace_active'] = True
        data = {'job': 'trace-test'}
    elif method == 'dns_trace_status':
        assert args['job'] == 'trace-test'
        if state.pop('_trace_active', False):
            data = {'phase': 'running'}
        else:
            data = state['_trace_outcome']
    elif method == 'download_diagnostics':
        assert args['address'] == initial['client']
        data = state['_download']
    elif method == 'nat_diagnostics':
        assert args['address'] == '192.168.1.156'
        data = state['_nat_diagnostics']
    elif method == 'validate_backup':
        settings = json.loads(args['settings'])
        data = {'error': 'client_subnet' if any(not lan_client(ip) for ip in
                                              settings['client'].split(',') if ip) else ''}
    elif method == 'validate_addresses':
        if args['kind'] == 'client':
            data = {'error': '' if lan_client(args['addresses']) else 'client_subnet'}
        elif any(ip.startswith(('198.18.', '198.19.')) for ip in args['addresses'].splitlines()):
            data = {'error': 'fake_ip'}
        else:
            data = {'error': '' if all(ip_address(value).is_global for value in args['addresses'].splitlines())
                    else 'cdn'}
    elif method == 'clear_logs':
        failures = state.get('_clear_failures')
        if failures:
            return {'jsonrpc': '2.0', 'id': call['id'], 'result': failures.pop(0)}
        state['log'] = ''
        data = {'error': ''}
    elif method == 'export_diagnostic_log':
        state.setdefault('_diagnostic_scopes', []).append(args['scope'])
        data = state.get('_diagnostic_exports', {}).get(args['scope'], {'error': 'diagnostic_no_run'})
    elif method == 'import_nodes':
        data = {'origin': 'github', 'nodes': state.get('_nodes', '93.184.216.21\t示例节点')}
    elif method == 'probe':
        state.setdefault('_probes', []).append(dict(args))
        maximum = args.get('max_bytes') or int(args.get('sample', 50)) * 1048576
        data = {'ip': args.get('ip', '93.184.216.20'), 'bytes': str(maximum),
                'connect': '0.002', 'namelookup': '0', 'speed': '50000000', 'rtt': '2',
                'ttl': '58', 'code': '206', 'exit': 0}
        data.update(state.get('_probe_results', {}).get(args.get('ip'), {}))
    elif method == 'access':
        data = {'access': True}
    return {'jsonrpc': '2.0', 'id': call.get('id'), 'result': [0, data]}

prefix = 'admin/services/xboxdownload_openwrt'
base_url = 'http://luci.test/cgi-bin/luci/' + prefix
menu_file = root / 'package/root/usr/share/luci/menu.d/luci-app-xboxdownload_openwrt.json'
menu = json.loads(menu_file.read_text(encoding='utf-8'))
children = {path.rsplit('/', 1)[1]: dict(page, satisfied=True) for path, page in menu.items() if path.startswith(prefix + '/')}
entry = dict(menu[prefix], satisfied=True, children=children)
tree = {'children': {'admin': {'satisfied': True, 'title': '管理', 'children': {'services': {'satisfied': True, 'title': '服务', 'children': {'xboxdownload_openwrt': entry}}}}}}

def serve_luci(page, theme, state, requests, loads, menu_script='menu-bootstrap', legacy=False):
    def serve(route):
        path = urlparse(route.request.url).path
        if path.startswith('/cgi-bin/luci/' + prefix):
            loads.append(path)
            dispatch = path.removeprefix('/cgi-bin/luci/').split('/')
            if len(dispatch) == 3:
                dispatch += ['service']
            doc = html.replace('<body>', '<body><ul id="modemenu"></ul><ul id="topmenu"></ul><ul id="mainmenu"></ul>')
            doc = doc.replace('<div class="container" id="view">', '<div id="tabmenu"></div><div class="container" id="view">')
            doc = doc.replace("const ui = await L.require('ui');", f"const ui = await L.require('ui');\n        await L.require('{menu_script}');")
            doc = doc.replace("'Dismiss': '关闭'", "'Dismiss': '关闭', 'Edit': '编辑'")
            doc = doc.replace('requestpath: []', 'dispatchpath: ' + json.dumps(dispatch) + ', requestpath: ' + json.dumps(dispatch))
            return route.fulfill(content_type='text/html; charset=utf-8', body=doc)
        if path == '/cgi-bin/luci/admin/menu':
            return route.fulfill(json=tree)
        if path == '/ubus':
            call = route.request.post_data_json
            reply = lambda item: configure_reply(state, item, requests)
            return route.fulfill(json=[reply(item) for item in call] if isinstance(call, list) else reply(call))
        if path == '/theme.css':
            return route.fulfill(content_type='text/css', body=theme)
        if path == '/luci-static/resources/xboxdownload_openwrt/logo.svg':
            return route.fulfill(path=str(root / 'docs/assets/logo.svg'), content_type='image/svg+xml')
        # A Lua-only firmware has none of the modern system JS modules.
        for directory in ([local] if legacy else [local, openwrt]):
            file = directory / path.lstrip('/')
            if file.is_file():
                return route.fulfill(path=str(file), content_type='text/javascript' if file.suffix == '.js' else None)
        return route.fulfill(status=404)
    page.route('http://luci.test/**', serve)


bootstrap = (openwrt / 'luci-static/bootstrap/cascade.css').read_text(encoding='utf-8')

normal_reply = configure_reply
fault = None


def configure_reply(state, call, requests):
    if call.get('params', [None, None, None])[2] == 'configure' and fault:
        result = {'timeout': [7], 'unconfirmed': [0, {}], 'not-written': [0, {'error': ''}]}[fault]
        return {'jsonrpc': '2.0', 'id': call['id'], 'result': result}
    return normal_reply(state, call, requests)


def apply(page):
    page.locator('#view > .cbi-page-actions .cbi-button-apply').click(position={'x': 25, 'y': 15})


def hold_rpc(page, method):
    pending = []

    def intercept(route):
        request = route.request.post_data_json
        calls = request if isinstance(request, list) else [request]
        if any((call.get('params') or [None, None, None])[2] == method for call in calls):
            pending.append(route)
        else:
            route.fallback()

    page.route(lambda url: urlparse(url).path == '/ubus', intercept)
    return pending


def field(page):
    return page.locator('.xb-app').get_by_label('Xbox CN1（assets1）下载 IP')


def check_mobile_service(browser, theme):
    ipv6 = ['fd12:3456:789a:bcde:0123:4567:89ab:cdef', '2001:db8:1234:5678:9abc:def0:1111:2222', 'fe80::1']
    events = [f'Service event {number}' for number in range(1, 13)]
    state = dict(initial, lan_ipv6_dns='\n'.join(ipv6), service_log='\n'.join(events),
                 previous_router='192.168.1.254', upstream_state='fallback',
                 dns_nat_conflict=dict(chain='inet dnsmasq / prerouting', priority=-130, plugin_priority=-110),
                 stats=dict(dns_queries=42, http_redirects=7, uptime=62, dns_fallbacks=2, abnormal_restarts=1))
    device = hints['02:00:00:00:00:56']
    device_name = device['name']
    page = browser.new_page(viewport={'width': 320, 'height': 900}, is_mobile=True, has_touch=True)
    device['name'] = 'PLAYSTATION-LIVING-ROOM-CONSOLE-WITH-A-LONG-NAME.lan'
    try:
        serve_luci(page, theme, state, [], [])
        page.goto(base_url + '/service')
        overview = page.locator('#cbi-xboxdownload-overview')
        settings = page.locator('#cbi-xboxdownload-settings')
        stats = page.get_by_role('region', name='运行统计')
        notices = page.get_by_role('region', name='服务诊断提示')
        expect(notices.locator('.alert-message.warning').get_by_role('heading')).to_have_text([
            '检测到 DNS 接管可能冲突', '检测到路由器 LAN 地址变化', '已回退到系统 DNS', '加速服务曾异常重启'
        ])
        expect(notices.get_by_text('inet dnsmasq / prerouting 的优先级为 -130，插件为 -110。', exact=False)).to_be_visible()
        expect(stats.locator('dt')).to_have_text([
            'DNS 查询次数', 'HTTP 302 跳转次数', '本次服务运行时长', '加速设备', 'DNS 回退次数', '异常重启次数'
        ])
        expect(stats.locator('.xb-stat dd:first-of-type')).to_have_text([
            '42', '7', '1 分 2 秒', '1/1', '2', '1'
        ])
        stats.get_by_role('link', name='查看插件日志').click()
        plugin_log = page.get_by_role('textbox', name='插件日志记录')
        expect(plugin_log).to_have_value(state['service_log'])
        expect(plugin_log).to_have_attribute('readonly', '')
        expect(page.get_by_role('link', name='状态 → 系统日志')).to_have_attribute(
            'href', '/cgi-bin/luci/admin/status/logs/syslog')
        page.get_by_role('link', name='转发日志', exact=True).click()
        expect(page.get_by_role('table').filter(has_text='HTTP 302')).to_be_visible()
        page.get_by_role('link', name='日志设置', exact=True).click()
        expect(page.get_by_role('heading', name='转发日志设置')).to_be_visible()
        expect(page.get_by_role('heading', name='插件日志设置')).to_be_visible()
        page.get_by_label('显示条数').select_option('8')
        page.get_by_role('link', name='插件日志', exact=True).click()
        expect(plugin_log).to_be_visible()
        expect(plugin_log).to_have_value('\n'.join(events[-8:]))
        page.go_back()
        expect(stats).to_be_visible()
        expect(overview.get_by_role('button', name='管理设备')).to_be_visible()
        values = [state['router'], *ipv6, f"{device['name']} · {state['client']}"]
        for value in values:
            expect(overview.get_by_text(value, exact=True)).to_be_visible()
        help_sizes = {}
        for width in (320, 412):
            page.set_viewport_size({'width': width, 'height': 900})
            assert stats.evaluate('section => section.scrollWidth <= section.clientWidth'), width
            first = stats.locator('h3').bounding_box()
            second = overview.locator('h3').bounding_box()
            assert first and second and abs(first['x'] - second['x']) <= 1, (width, first, second)
            assert abs(first['width'] - second['width']) <= 1, (width, first, second)
            bounds = stats.bounding_box()
            assert bounds and second['y'] - bounds['y'] - bounds['height'] >= 12, width
            assert overview.evaluate('section => section.scrollWidth <= section.clientWidth'), width
            assert overview.locator('.cbi-value').evaluate_all('''rows => rows.every(row => {
                const title = row.querySelector('.cbi-value-title').getBoundingClientRect();
                const field = row.querySelector('.cbi-value-field').getBoundingClientRect();
                return field.top >= title.bottom && Math.abs(field.left - title.left) <= 1;
            })'''), width
            assert overview.locator('.xb-overview-value').evaluate_all(
                'values => values.every(value => value.scrollWidth <= value.clientWidth)')
            help_button = overview.get_by_role('button', name='IPv6 与下载加速').bounding_box()
            assert help_button and help_button['width'] == help_button['height'] >= 24, help_button
            help_sizes[width] = help_button['width']
            overview.get_by_role('button', name='编辑线路').click()
            expect(field(page)).to_be_visible()
            assert settings.evaluate('section => section.scrollWidth <= section.clientWidth'), width
            page.go_back()
        overview.get_by_role('button', name='管理设备').click()
        expect(page.locator('.xb-device-table').get_by_text(device['name'], exact=True)).to_be_visible()
        page.get_by_role('button', name='新增设备').click()
        device_help = page.get_by_role('dialog', name='新增设备').get_by_role('button', name='如何查看 Xbox 设备名称')
        for width, size in help_sizes.items():
            page.set_viewport_size({'width': width, 'height': 900})
            box = device_help.bounding_box()
            assert box and box['width'] == box['height'] == size, (width, box)
            assert 0 <= box['x'] <= width - size, (width, box)
    finally:
        device['name'] = device_name
        page.close()


def check_dns_trace(browser, theme):
    page = browser.new_page()
    rule = 'inet fw4 input rule udp dport 15353 drop comment "<b>test</b>" # handle 9 (verdict drop)'
    state = dict(initial, _trace_outcome={'phase': 'blocked', 'rule': rule})
    try:
        serve_luci(page, theme, state, [], [])
        page.goto(base_url + '/devices')
        diagnose = page.get_by_role('button', name='DNS 接管诊断 192.168.1.156')
        diagnose.click()
        dialog = page.get_by_role('dialog', name='DNS 接管诊断 · 192.168.1.156')
        expect(dialog.get_by_text('请现在在 Xbox 上测试网络连接。', exact=False)).to_be_visible()
        expect(dialog.locator('pre')).to_be_hidden()
        expect(dialog.locator('pre')).to_have_text(rule)
        expect(dialog.locator('pre b')).to_have_count(0)
        dialog.get_by_role('button', name='关闭').click()
        state['_trace_outcome'] = {'phase': 'system', 'port': 15354, 'listener': 'ok',
                                   'plugin_host': '', 'system_host': 'www.microsoft.com'}
        diagnose.click()
        expect(dialog.get_by_text('抵达路由器的 53 端口', exact=False)).to_be_visible()
        expect(dialog.get_by_text('插件监听 15354', exact=True)).to_be_visible()
        expect(dialog.get_by_text('系统 DNS 探测成功', exact=False)).to_be_visible()
        expect(dialog.locator('pre')).to_be_hidden()
        dialog.get_by_role('button', name='关闭').click()
        state['_trace_outcome'] = {'phase': 'no_queries'}
        diagnose.click()
        expect(dialog.get_by_text('本次未观察到设备发往路由器的 DNS 请求。', exact=False)).to_be_visible()
        expect(dialog.get_by_text('已确认防火墙拦截', exact=False)).to_have_count(0)
    finally:
        page.close()


def download_response():
    return dict(mode='redirect', version_label='v2026.12.25-192122',
                dns=dict(state='ok', host='assets1.xboxlive.com', ip='192.0.0.8', port=25355,
                         checked=4, matched=4, missing=''),
                redirect=dict(state='ok', code='302', location='assets1.xboxlive.cn'),
                cdn=dict(state='ok', ip='220.194.72.94', host='assets1.xboxlive.cn', code='206'))


def check_download_diagnostics(browser, theme):
    page = browser.new_page(viewport=dict(width=390, height=844))
    state = dict(initial, _download=download_response())
    try:
        serve_luci(page, theme, state, [], [])
        page.goto(base_url + '/devices')
        diagnose = page.get_by_role('button', name='下载链路诊断 ' + initial['client'])
        expect(diagnose).to_be_visible()
        assert page.locator('.xb-device-table').evaluate('n => n.scrollWidth <= n.clientWidth + 1')
        diagnose.click()
        dialog = page.get_by_role('dialog', name='下载链路诊断 · ' + initial['client'])
        expect(dialog).to_contain_text('HTTP 206 · 已收到 1 KiB')
        expect(dialog).to_contain_text('v2026.12.25-192122')
        expect(dialog).to_contain_text('4 / 4 条匹配')
        retry = dialog.get_by_role('button', name='重新诊断')
        state['_download']['dns'].update(matched=3, missing='assets-srvs-net.trafficmanager.net')
        retry.click()
        expect(dialog).to_contain_text('部分 SRV 记录与规则不符')
        assert dialog.evaluate('n => n.scrollWidth <= n.clientWidth + 1')
        state['_download'] = dict(error='avoided')
        retry.click()
        expect(dialog).to_contain_text('正在避让 UU')
        expect(dialog).not_to_contain_text('HTTP 206')
        state['_download'] = download_response()
        state['_download'].update(mode='direct', redirect=dict(state='skipped'), cdn=dict(state='http', code='403'))
        retry.click()
        expect(dialog).to_contain_text('无需跳转')
        expect(dialog).to_contain_text('样本被拒绝')
        dialog.get_by_role('button', name='关闭').click()
    finally:
        page.close()


def check_nat_diagnostics(browser, theme):
    page = browser.new_page()
    state = dict(initial, running=False, paused_devices=initial['client'], _nat_diagnostics={
        'route': {'kind': 'shared', 'device': 'pppoe-wan', 'address': '100.72.18.24'},
        'mappings_available': True,
        'mappings': [{'protocol': 'UDP', 'external': 3074, 'internal': 3074}]
    })
    try:
        serve_luci(page, theme, state, [], [])
        page.goto(base_url + '/devices')
        diagnose = page.get_by_role('button', name='NAT 连接排查 192.168.1.156')
        diagnose.click()
        dialog = page.get_by_role('dialog', name='NAT 连接排查 · 192.168.1.156')
        expect(dialog.get_by_text('100.72.18.24', exact=True)).to_be_visible()
        expect(dialog.get_by_text('存在运营商级 NAT（CGNAT）的迹象', exact=False)).to_be_visible()
        mapping = dialog.get_by_role('table', name='自动端口映射')
        expect(mapping.get_by_role('columnheader')).to_have_text(['协议', '外网端口', '目标地址'])
        expect(mapping.get_by_role('row').nth(1).get_by_role('cell')).to_have_text(['UDP', '3074', '192.168.1.156:3074'])
        expect(dialog.get_by_text('可向运营商确认是否使用 CGNAT', exact=False)).to_be_visible()
        expect(dialog.get_by_role('link', name='NAT 连接排查（Wiki）', exact=True)).to_have_attribute(
            'href', 'https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/NAT-%E8%BF%9E%E6%8E%A5%E6%8E%92%E6%9F%A5')
        state['_nat_diagnostics'] = {'route': {'kind': 'private', 'via_lan': True, 'device': 'br-lan',
                                             'address': '192.168.1.1', 'gateway': '192.168.1.254'},
                                     'mappings_available': False}
        dialog.get_by_role('button', name='重新检查').click()
        expect(dialog.get_by_text('路由器的出口走 LAN', exact=False)).to_be_visible()
        expect(mapping).to_have_count(0)
        expect(dialog.get_by_text('当前无法读取系统的 UPnP 映射链', exact=False)).to_be_visible()
        expect(dialog.get_by_text('先在 Xbox 的网络设置里核对默认网关', exact=False)).to_be_visible()
        dialog.get_by_role('button', name='关闭').click()
        state['_nat_diagnostics'] = {'route': {'kind': 'private', 'device': 'wan', 'address': '192.168.8.2'}}
        diagnose.click()
        expect(dialog.get_by_text('先查看上一级光猫或路由器', exact=False)).to_be_visible()
        expect(dialog.get_by_role('link', name='Xbox 双重 NAT 指南')).to_have_attribute(
            'href', 'https://support.xbox.com/help/hardware-network/connect-network/double-nat-detected')
        dialog.get_by_role('button', name='关闭').click()
        state['_nat_diagnostics'] = {'route': {'kind': 'public', 'device': 'wan', 'address': '8.8.8.8'},
                                     'mappings_available': True, 'mappings': []}
        diagnose.click()
        expect(dialog.get_by_text('Xbox 所在 LAN 是否允许申请映射', exact=False)).to_be_visible()
        expect(dialog.get_by_role('link', name='Xbox UPnP 排查指南')).to_have_attribute(
            'href', 'https://support.xbox.com/help/hardware-network/connect-network/upnp-not-successful')
        state['_nat_diagnostics']['mappings'] = [{'protocol': 'UDP', 'external': 42000, 'internal': 3074}]
        dialog.get_by_role('button', name='重新检查').click()
        expect(dialog.get_by_text('目标 IP 和内网端口与主机一致', exact=False)).to_be_visible()
        expect(mapping.get_by_role('row').nth(1).get_by_role('cell')).to_have_text(['UDP', '42000', '192.168.1.156:3074'])
        expect(dialog.get_by_role('link', name='Xbox NAT 帮助', exact=True)).to_be_visible()
        page.set_viewport_size({'width': 360, 'height': 740})
        cards = dialog.locator('.xb-nat-grid > section')
        assert cards.evaluate_all('(sections) => sections[0].getBoundingClientRect().bottom <= sections[1].getBoundingClientRect().top')
        assert dialog.evaluate('(node) => node.scrollWidth <= node.clientWidth')
    finally:
        page.close()


def check_backend_notice(browser, theme):
    page = browser.new_page(viewport={'width': 320, 'height': 800})
    state = dict(initial, enabled=False, running=False, client='', ipv6_devices='',
                 http_backends={'uhttpd': False, 'nginx': False})
    requests = []
    serve_luci(page, theme, state, requests, [])
    page.goto(base_url + '/service')
    warning = page.get_by_role('region', name='服务诊断提示').locator('.alert-message.warning')
    expect(warning.get_by_role('heading')).to_have_text('HTTP 302 后端不可用')
    expect(warning).to_contain_text('请安装 uhttpd 或带 HTTP rewrite 模块的 nginx')
    expect(warning).to_contain_text('节点加速（仅 DNS）')
    assert warning.evaluate('(node) => node.scrollWidth <= node.clientWidth')
    warning.get_by_role('button', name='设置 HTTP 后端').click()
    expect(page.get_by_label('HTTP 后端', exact=True)).to_be_visible()
    expect(page.locator('[data-name="_http_backends"]')).to_be_hidden()
    state.update(http_backend='nginx', http_backends={'uhttpd': True, 'nginx': False},
                 error='Missing HTTP backend: nginx')
    page.goto(base_url + '/service')
    expect(warning).to_contain_text('未找到 nginx')
    expect(page.locator('.xb-error')).to_be_empty()
    state['http_backends']['nginx'] = True
    page.reload()
    expect(page.get_by_text('服务已停止', exact=True)).to_be_visible()
    expect(warning).to_have_count(0)
    state.update(error='nginx HTTP rewrite module unavailable')
    page.reload()
    expect(warning).to_contain_text('缺少 HTTP rewrite 模块')
    expect(page.locator('.xb-error')).to_be_empty()
    state['http_backends']['nginx'] = False
    for mode, backend in [('redirect', 'auto'), ('dns', 'nginx')]:
        state.update(mode=mode, http_backend=backend, error='')
        if mode == 'dns':
            state['http_backends'] = {'uhttpd': False, 'nginx': False}
        page.reload()
        expect(page.get_by_text('服务已停止', exact=True)).to_be_visible()
        expect(warning).to_have_count(0)
    assert not requests
    page.close()


def check_deployment(browser, theme):
    page = browser.new_page()
    state = initial.copy()
    requests = []
    serve_luci(page, theme, state, requests, [])
    page.goto(base_url + '/settings')
    mode = page.get_by_label('服务模式', exact=True)
    expect(page.get_by_label('Xbox CN1（assets2）下载 IP', exact=True)).to_have_attribute('placeholder', '留空沿用 assets1 的 IP')
    expect(page.get_by_label('Xbox CN2（dlassets2）下载 IP', exact=True)).to_have_attribute('placeholder', '留空沿用 dlassets 的 IP')
    expect(mode.locator('option')).to_have_text(['跳转加速（DNS + HTTP 302）', '节点加速（仅 DNS）'])
    expect(mode).to_have_value('redirect')
    deployment = page.get_by_label('部署模式', exact=True)
    notice = page.locator('[data-name="deployment"] .cbi-value-description')
    expect(page.locator('[data-name="mode"] .cbi-value-description')).to_have_count(0)
    start = page.get_by_label('独立 IP 起始地址', exact=True)
    expect(deployment.locator('option')).to_have_text(['主路由', '旁路由（精简模式）', '旁路由（完整模式）'])
    expect(deployment).to_have_value('gateway')
    expect(notice).to_be_hidden()
    expect(start).to_be_hidden()
    deployment.select_option('shared')
    expect(notice).to_be_visible()
    expect(notice).to_contain_text('旁路由模式为试验性功能')
    expect(notice).to_contain_text('恢复原来的 DNS 设置')
    expect(start).to_be_hidden()
    deployment.select_option('aliases')
    expect(notice).to_be_visible()
    start.fill('192.168.1.220')
    apply(page)
    expect(page.get_by_text('已保存并应用。')).to_be_visible()
    assert state['deployment'] == 'aliases' and state['alias_start'] == '192.168.1.220'
    page.reload()
    expect(start).to_have_value('192.168.1.220')
    expect(notice).to_be_visible()
    start.fill('invalid')
    deployment.select_option('shared')
    expect(start).to_be_hidden()
    expect(field(page)).to_be_visible()
    deployment.select_option('aliases')
    expect(start).to_have_value('invalid')
    deployment.select_option('shared')
    apply(page)
    expect(page.get_by_text('已保存并应用。')).to_be_visible()
    assert json.loads(requests[-1]['extra']) == {'deployment': 'shared'}, requests
    assert state['alias_start'] == '192.168.1.220'
    mode.select_option('dns')
    expect(start).to_be_hidden()
    expect(deployment).to_be_hidden()
    expect(notice).to_be_hidden()
    mode.select_option('redirect')
    expect(notice).to_be_visible()
    deployment.select_option('gateway')
    expect(notice).to_be_hidden()
    page.close()


def check_fib_notice(browser, theme):
    page = browser.new_page()
    state = dict(initial, running=False, error='nft_fib', _configure_error='nft_fib')
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/service')
    notice = page.locator('.xb-error').filter(has_text='kmod-nft-fib')
    expect(notice).to_contain_text('使用系统设置')
    expect(notice).not_to_contain_text('已恢复原设置')
    page.get_by_role('button', name='重试启动').click()
    expect(page.get_by_text('已恢复原设置。IPv6 DNS 接管规则校验失败。', exact=False)).to_be_visible()
    page.close()


def check_failure_details(browser, theme):
    page = browser.new_page(viewport={'width': 390, 'height': 850})
    raw = "BusyBox nslookup (standard, 192.168.1.1:25353, exit 1)\nnslookup: invalid number 'imeout=1'"
    state = dict(initial, running=False, error='Could not start or verify DNS on port 25353',
                 diagnostic=raw, _configure_error='start',
                 _configure_detail={'diagnostic': 'dnsmasq --test\n%s\n    ^' % ('bad option <img src=x>' + 'x' * 1500)})
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/service')
    expect(page.get_by_text('无法把 imeout=1 转换为数字', exact=False)).to_be_visible()
    page.get_by_role('button', name='查看错误详情').click()
    expect(page.locator('.modal .xb-error-detail')).to_contain_text(raw)
    page.locator('.modal').get_by_role('button', name='关闭', exact=True).click()
    page.get_by_role('button', name='重试启动').click()
    notification = page.locator('.alert-message').filter(has_text='已恢复原设置')
    expect(notification).to_contain_text('bad option')
    notification.get_by_role('button', name='查看错误详情').click()
    output = page.locator('.modal .xb-error-detail')
    expect(output).to_contain_text('bad option <img src=x>')
    assert output.text_content().endswith('x' * 1500 + '\n    ^')
    assert not output.locator('img').count()
    with page.expect_download() as download:
        page.get_by_role('button', name='导出详情').click()
    assert download.value.path().read_text(encoding='utf-8') == output.text_content() + '\n'
    page.close()


def check_listener_exit_details(browser, theme):
    page = browser.new_page()
    detail = 'dnsmasq (device DNS for 192.168.1.156 on port 25354, exit 2)\n' \
             'dnsmasq: failed to create listening socket: Address already in use'
    state = dict(initial, listener_diagnostic=detail, stats={'abnormal_restarts': 1})
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/service')
    expect(page.get_by_text('dnsmasq 监听进程退出（192.168.1.156，端口 25354，退出码 2）。')).to_be_visible()
    expect(page.locator('.xb-error-detail')).to_have_text(detail)
    page.get_by_role('button', name='查看错误详情').click()
    expect(page.locator('.modal .xb-error-detail')).to_contain_text(detail)
    page.close()


def check_listener_settings(browser, theme):
    page = browser.new_page()
    state = dict(initial, running=False, error='DNS listener port 25353 is in use')
    requests = []
    serve_luci(page, theme, state, requests, [])
    page.goto(base_url + '/service')
    menu = page.locator('#tabmenu')
    expect(menu.get_by_role('link')).to_have_text(['服务', '设置', '设备', '测速', '日志', '关于'])
    page.get_by_role('button', name='修改监听端口').click()
    settings = page.locator('#cbi-xboxdownload-settings')
    dns_port = settings.get_by_label('DNS 起始端口')
    expect(dns_port).to_have_value('25353')
    expect(settings.get_by_label('HTTP 302 监听端口')).to_have_value('18080')
    backend = settings.get_by_label('HTTP 后端', exact=True)
    expect(backend).to_have_value('auto')
    path = settings.get_by_label('nginx 程序路径', exact=True)
    expect(path).to_have_value('')
    expect(settings.get_by_text('uhttpd　/usr/sbin/uhttpd', exact=True)).to_be_visible()
    sources = settings.locator('[data-name="_http_backends"] .xb-overview-value')
    expect(sources).to_have_count(1)
    rows = settings.locator('[data-tab="ports"] [data-name]').evaluate_all('(nodes) => nodes.map(n => n.dataset.name)')
    assert rows.index('_runtime_ports') == rows.index('http_port') + 1 and rows.index('http_backend') > rows.index('_runtime_ports'), rows
    expect(settings.get_by_text('暂无已验证的监听端口')).to_be_visible()
    dns_port.fill('15353')
    settings.get_by_role('link', name='DNS 设置', exact=True).click()
    expect(settings.get_by_text('过滤默认线路 DNS 应答中的 IPv6 地址', exact=True)).to_be_visible()
    expect(settings.get_by_role('checkbox')).not_to_be_checked()
    state['_configure_error'] = 'DNS listener port 15353 is in use'
    apply(page)
    expect(page.get_by_text('DNS 监听端口 15353 已被占用。已恢复原设置。')).to_be_visible()
    expect(dns_port).to_be_visible()
    expect(dns_port).to_have_value('15353')
    dns_port.fill('25354')
    state.pop('error')
    backend.select_option('nginx')
    state['_configure_error'] = 'missing_nginx'
    apply(page)
    expect(page.get_by_text('未找到 nginx。请安装带 HTTP rewrite 模块的 nginx', exact=False)).to_be_visible()
    expect(backend).to_have_value('nginx')
    path.fill('/tmp/nginx')
    state['_configure_error'] = 'nginx_path'
    apply(page)
    expect(page.get_by_text('请检查 nginx 程序路径。', exact=False)).to_be_visible()
    expect(path).to_have_value('/tmp/nginx')
    path.fill('/opt/sbin/nginx')
    state['_configure_error'] = 'nginx version not recognized'
    apply(page)
    expect(page.get_by_text('无法从程序的 -V 输出识别 nginx 版本。', exact=False)).to_be_visible()
    state['_configure_error'] = 'nginx HTTP rewrite module unavailable'
    apply(page)
    expect(page.get_by_text('当前 nginx 缺少 HTTP rewrite 模块', exact=False)).to_be_visible()
    assert state.get('http_backend', 'auto') == 'auto'
    state.update(running=True, nginx_binary='/opt/sbin/nginx', http_backends={'uhttpd': True, 'nginx': True}, listeners=[
        {'kind': 'dns', 'port': 25354},
        {'kind': 'http', 'port': 18080, 'backend': 'nginx'},
        {'kind': 'device', 'address': '192.168.1.156', 'port': 25356},
        {'kind': 'device', 'address': '192.168.1.157', 'port': 25357}
    ])
    apply(page)
    expect(page.get_by_text('已保存并应用。')).to_be_visible()
    page.reload()
    settings.get_by_role('link', name='端口与后端', exact=True).click()
    expect(backend).to_have_value('nginx')
    expect(path).to_have_value('/opt/sbin/nginx')
    expect(sources).to_have_count(2)
    expect(settings.get_by_text('nginx　/opt/sbin/nginx', exact=True)).to_be_visible()
    assert sources.last.evaluate('(n) => n.offsetHeight === n.previousElementSibling.offsetHeight')
    expect(settings.get_by_text('uhttpd　/usr/sbin/uhttpd', exact=True)).to_be_visible()
    expect(settings.get_by_text('HTTP 302（nginx）　18080 TCP')).to_be_visible()
    expect(settings.get_by_text('独立 DNS　Xbox (192.168.1.156)　25356 TCP/UDP')).to_be_visible()
    expect(settings.get_by_text('独立 DNS　192.168.1.157　25357 TCP/UDP')).to_be_visible()
    dns_port.fill('25400')
    expect(settings.get_by_text('默认 DNS　25354 TCP/UDP')).to_be_visible()
    assert all(set(req) == {'extra'} for req in requests), requests
    assert [json.loads(req['extra']) for req in requests] == (
        [{'dns_port': '15353'}, {'dns_port': '25354', 'http_backend': 'nginx'}] +
        [{'dns_port': '25354', 'http_backend': 'nginx', 'nginx_path': value}
         for value in ['/tmp/nginx', '/opt/sbin/nginx', '/opt/sbin/nginx', '/opt/sbin/nginx']]
    ), requests
    page.close()


def check_proxy_settings(browser, theme):
    page = browser.new_page(viewport={'width': 390, 'height': 844})
    state = initial.copy()
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/settings')
    page.locator('#cbi-xboxdownload-settings').get_by_role('link', name='兼容模式').click()
    panel = page.locator('.xb-proxy')
    def button(name):
        return panel.get_by_role('button', name=name, exact=True)
    expect(panel.get_by_text('兼容模式（试验性）', exact=True)).to_be_visible()
    def mode(name):
        return panel.get_by_role('radio', name=name, exact=True)
    expect(mode('关闭')).to_be_checked()
    mode('PassWall').check()
    expect(panel.get_by_text('待启用', exact=True)).to_be_visible()
    panel.get_by_text('查看路由片段', exact=True).click()
    route = json.loads(panel.locator('pre').inner_text())
    assert route['outbound'] == 'direct' and route['network'] == 'tcp' and route['port'] == 80
    assert route['domain'] == ['assets1.xboxlive.cn'] and route['source_ip_cidr'] == ['192.168.1.2/32']
    assert not state.get('_pw')
    button('启用兼容模式').click()
    page.get_by_role('button', name='确认写入').click()
    expect(panel.get_by_text('PassWall 已应用分流规则。')).to_be_visible()
    state['_pw_error'] = 'restored'
    mode('关闭').check()
    button('关闭兼容模式').click()
    expect(panel.get_by_text('应用失败，已恢复原配置。')).to_be_visible()
    expect(mode('PassWall')).to_be_checked()
    mode('关闭').check()
    button('关闭兼容模式').click()
    expect(panel.get_by_text('已关闭', exact=True)).to_be_visible()
    assert not state['_pw']
    mode('PassWall').check()
    version = panel.get_by_role('combobox', name='代理版本')
    version.select_option(label='PassWall 2')
    button('启用兼容模式').click()
    expect(page.get_by_text('使用本地规则集，不添加全局 DNS 规则。', exact=False)).to_be_visible()
    page.get_by_role('button', name='确认写入').click()
    expect(panel.get_by_text('PassWall 2 已应用分流规则。')).to_be_visible()
    expect(version).to_be_disabled()
    assert state['_pw2'] and not state['_pw']
    mode('关闭').check()
    button('关闭兼容模式').click()
    expect(panel.get_by_text('已关闭', exact=True)).to_be_visible()
    assert not state['_pw2'] and not state['_pw']
    mode('Mihomo').check()
    expect(panel.get_by_text('查看接入配置')).to_have_count(0)
    instance = panel.get_by_role('combobox', name='代理实例')
    instance.select_option('manual')
    panel.get_by_text('查看接入配置').click()
    expect(panel.get_by_text('/opt/profile.yaml', exact=False)).to_be_visible()
    instance.select_option('openclash')
    state['_mh_error'] = 'restored'
    button('启用兼容模式').click()
    expect(panel.get_by_text('应用失败，已恢复原配置。')).to_be_visible()
    expect(mode('关闭')).to_be_checked()
    mode('Mihomo').check()
    button('启用兼容模式').click()
    expect(panel.get_by_text('OpenClash 已加载直连规则。')).to_be_visible()
    mode('关闭').check()
    button('关闭兼容模式').click()
    expect(panel.get_by_text('已关闭', exact=True)).to_be_visible()
    assert state['_sync'] == 'off'
    state['_missing'] = '_pw'
    button('重新检测').click()
    expect(panel.get_by_text('OpenClash 已加载直连规则。')).to_have_count(0)
    expect(panel.get_by_text('已关闭兼容模式。')).to_have_count(0)
    mode('PassWall').check()
    expect(version).to_have_count(0)
    expect(panel.get_by_text('PassWall 2  ·  sing-box  ·  myshunt')).to_be_visible()
    assert panel.evaluate('node => node.scrollWidth <= node.clientWidth')
    page.close()


def check_about(browser, theme):
    page = browser.new_page(viewport={'width': 320, 'height': 800})
    state = initial.copy()
    loads = []
    serve_luci(page, theme, state, [], loads)
    page.goto(base_url + '/service')
    expect(page.locator('.xb-app')).to_be_visible()
    page.locator('#tabmenu').get_by_role('link', name='关于', exact=True).click()
    about = page.locator('.xb-about')
    project = 'https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt'
    logs = about.locator('#cbi-xboxdownload-update-log')
    notes = about.get_by_role('region', name='更新说明')
    timestamps = about.locator('time')
    expect(about.get_by_role('heading', name='Xbox 下载助手（OpenWrt）')).to_be_visible()
    expect(about.get_by_text('兼容模式（试验性）', exact=True)).to_have_count(0)
    expect(about.get_by_role('link', name='Zachery Liu')).to_have_attribute('href', 'https://github.com/Zachery-Liu')
    expect(about.get_by_role('link', name='AGPL-3.0-only')).to_have_attribute('href', project + '/blob/main/LICENSE')
    expect(about.get_by_role('link', name=project, exact=True)).to_have_attribute('href', project)
    expect(about.get_by_text('1.2.0-r0', exact=True)).to_be_visible()
    expect(about.get_by_text('本机固件使用 opkg', exact=False)).to_be_hidden()
    expect(about.get_by_role('link', name='前往下载')).to_be_hidden()
    expect(about.get_by_role('link', name='切换到 GitHub 版')).to_be_hidden()
    expect(timestamps.nth(0)).to_have_attribute('datetime', '2023-11-14T22:13:20.000Z')
    expect(timestamps.nth(1)).to_have_text('从未检查')
    expect(logs).to_be_hidden()
    assert about.locator('img').evaluate('image => image.complete && image.naturalWidth > 0')
    assert about.evaluate('pane => pane.scrollWidth === pane.clientWidth')
    assert len(loads) == 1
    about.get_by_role('button', name='检查更新').click()
    expect(about.get_by_role('link', name='1.2.1-r0')).to_be_visible()
    expect(about.get_by_role('button', name='安装更新')).to_be_visible()
    expect(about.get_by_role('link', name='前往下载')).to_be_hidden()
    expect(timestamps.nth(1)).to_have_attribute('datetime', '2023-11-14T22:13:50.000Z')
    expect(notes.get_by_role('heading', name='更新说明')).to_be_visible()
    expect(notes.get_by_role('heading', name='更新内容')).to_be_visible()
    expect(notes.get_by_role('listitem')).to_have_count(2)
    expect(notes.locator('strong')).to_have_text('修复示例')
    expect(notes.get_by_text('<b>原文</b>', exact=False)).to_be_visible()
    expect(notes.get_by_role('link', name='发布页')).to_have_attribute('href', project + '/releases')
    expect(notes.get_by_role('link', name='不安全链接')).to_have_count(0)
    expect(notes.locator('img, b')).to_have_count(0)
    expect(notes.locator('pre > code')).to_have_text(install_command)
    assert notes.locator('pre').evaluate('block => block.scrollWidth > block.clientWidth')
    assert about.evaluate('pane => pane.scrollWidth === pane.clientWidth')
    expect(logs).to_be_hidden()
    about.get_by_role('button', name='安装更新').click()
    modal = page.get_by_role('dialog')
    expect(modal.get_by_text('将安装版本 1.2.1-r0', exact=False)).to_be_visible()
    modal.get_by_role('button', name='取消').click()
    assert '_updates' not in state
    expect(logs).to_be_hidden()
    state['_update_outcome'] = 'failed'
    about.get_by_role('button', name='安装更新').click()
    modal.get_by_role('button', name='确认安装').click()
    expect(logs).to_be_visible()
    expect(about.get_by_text('安装包未通过项目发布签名验证。')).to_be_visible()
    expect(logs).to_be_hidden()
    about.get_by_role('button', name='查看本次日志').click()
    expect(logs.get_by_role('textbox', name='安装输出')).to_have_value('(1/1) Upgrading luci-app-xboxdownload-openwrt')
    about.get_by_role('button', name='收起日志').click()
    expect(logs).to_be_hidden()
    state['_update_outcome'] = 'done'
    about.get_by_role('button', name='检查更新').click()
    about.get_by_role('button', name='安装更新').click()
    modal.get_by_role('button', name='确认安装').click()
    expect(about.get_by_text('正在安装更新', exact=False)).to_be_visible()
    expect(logs.get_by_role('heading', name='更新日志')).to_be_visible()
    log_body = logs.get_by_role('textbox', name='安装输出')
    expect(log_body).to_have_value('(1/1) Upgrading luci-app-xboxdownload-openwrt')
    expect(log_body).to_have_attribute('readonly', '')
    expect(about.get_by_text('正在重新连接 LuCI', exact=False)).to_be_visible()
    expect(logs).to_be_visible()
    expect(about.get_by_text('更新完成', exact=False)).to_be_visible()
    expect(logs).to_be_hidden()
    assert state['_updates'] == ['1.2.1-r0', '1.2.1-r0']
    about.get_by_role('button', name='刷新页面').click()
    expect(about.get_by_text('已更新到 1.2.1-r0。')).to_be_visible()
    expect(timestamps.nth(0)).to_have_attribute('datetime', '2023-11-14T22:14:20.000Z')
    expect(timestamps.nth(1)).to_have_attribute('datetime', '2023-11-14T22:13:50.000Z')
    expect(about.get_by_role('button', name='检查更新')).to_be_enabled()
    page.close()


def check_ipk_about(browser, theme):
    page = browser.new_page(viewport={'width': 320, 'height': 800})
    state = dict(initial, _package_format='ipk')
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/service')
    page.locator('#tabmenu').get_by_role('link', name='关于', exact=True).click()
    about = page.locator('.xb-about')
    downloads = 'https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/releases'
    download = about.get_by_role('link', name='前往下载')
    expect(download).to_have_attribute('href', downloads)
    note = about.get_by_text('本机固件使用 opkg 包管理器。建议优先使用新版 OpenWrt。', exact=True)
    expect(note).to_be_visible()
    check = page.get_by_role('button', name='检查更新', exact=True)
    actions = about.locator('.xb-update-actions').filter(has=check)
    for width in (320, 1024):
        page.set_viewport_size({'width': width, 'height': 800})
        assert note.bounding_box()['x'] == actions.bounding_box()['x']
        assert note.bounding_box()['x'] == about.locator('.xb-update-versions').bounding_box()['x']
    check.click()
    expect(about.get_by_text('发现可安装的更新。')).to_be_visible()
    expect(download).to_have_attribute('href', downloads + '/download/v1.2.1/luci-app-xboxdownload-openwrt_1.2.1-r0_all.ipk')
    install = about.get_by_role('button', name='安装更新')
    install.click()
    modal = page.get_by_role('dialog')
    expect(modal.get_by_text('将安装版本 1.2.1-r0', exact=False)).to_be_visible()
    modal.get_by_role('button', name='取消').click()
    state['_update_check_error'] = 'no_ipk'
    check.click()
    expect(about.get_by_text('最新正式版暂未提供 IPK，请在下载页查看可用版本。')).to_be_visible()
    expect(download).to_have_attribute('href', downloads)
    assert '_updates' not in state
    state.pop('_update_check_error')
    check.click()
    install.click()
    modal.get_by_role('button', name='确认安装').click()
    expect(about.get_by_text('更新完成，请刷新页面加载新版本。')).to_be_visible()
    assert state['_updates'] == ['1.2.1-r0']
    page.close()


def check_istore_about(browser, theme):
    store_url = 'http://luci.test/cgi-bin/luci/admin/store'
    for package_format in ('apk', 'ipk'):
        state = dict(initial, _package_format=package_format, _istore_managed=True)
        page = browser.new_page()
        serve_luci(page, theme, state, [], [])
        page.route(store_url, lambda route: route.fulfill(body='iStore'))
        page.goto(base_url + '/about')
        about = page.locator('.xb-about')
        expect(about.get_by_text('在 iStore 中查看', exact=True)).to_be_visible()
        expect(about.get_by_text('最近检查时间', exact=True)).to_be_hidden()
        expect(about.get_by_text('从未检查', exact=True)).to_be_hidden()
        expect(about.get_by_text('上次更新时间', exact=True)).to_be_visible()
        expect(about.get_by_role('button', name='安装更新')).to_be_hidden()
        expect(about.get_by_role('button', name='检查更新')).to_be_hidden()
        expect(about.get_by_role('link', name='前往下载')).to_be_hidden()
        migration = about.get_by_role('link', name='切换到 GitHub 版')
        expect(migration).to_be_visible()
        expect(migration).to_have_attribute('href', 'https://github.com/Zachery-Liu/luci-app-xboxdownload-openwrt/wiki/'
                                            '%E4%BB%8E-iStore-%E5%88%87%E6%8D%A2%E5%88%B0-GitHub-%E7%89%88')
        about.get_by_role('button', name='在 iStore 中查看更新', exact=True).click()
        expect(page).to_have_url(store_url)
        assert '_checked_at' not in state and '_updates' not in state
        page.close()


def check_device_address_change(browser, theme):
    old_ip, first_ip, next_ip = '192.168.1.156', '192.168.1.157', '192.168.1.158'
    mac = '02:00:00:00:00:56'
    route = '/0/8.8.8.8///2606:4700::1111/////'
    state = dict(initial, device_routes=old_ip + route, _hints=hints.copy())
    state['_hints'][mac] = device = dict(hints[mac], ipaddrs=[first_ip])
    state['_hints']['02:00:00:00:00:57'] = {'name': '新占用者', 'ipaddrs': [old_ip]}
    requests = []
    page = browser.new_page(viewport={'width': 390, 'height': 900})
    serve_luci(page, theme, state, requests, [])
    page.goto(base_url + '/service')
    service_status = page.get_by_role('region', name='服务状态')
    notice = page.get_by_role('region', name='设备地址变化')
    expect(service_status.get_by_text('服务运行中')).to_be_visible()
    expect(notice.locator('.alert-message.warning').get_by_role('heading', name='检测到设备新地址')).to_be_visible()
    expect(notice.get_by_text(f'Xbox · {old_ip} → {first_ip}')).to_be_visible()
    expect(notice.locator('strong')).to_have_text(first_ip)
    expect(notice.get_by_text('请确认新 IP 并「保存并应用」，让 IPv4 加速规则使用新地址。')).to_be_visible()
    expect(service_status.get_by_text(first_ip, exact=False)).to_have_count(0)
    notice.get_by_role('button', name='去确认新地址').click()
    move = page.get_by_role('button', name=f'使用新地址 {first_ip}')
    move.click()
    dialog = page.get_by_role('dialog', name='更新设备地址')
    expect(dialog.get_by_text(f'IPv4 地址由 {old_ip} 改为 {first_ip}。')).to_be_visible()
    dialog.get_by_role('button', name='取消').click()
    expect(move).to_be_visible()
    page.locator('#tabmenu').get_by_role('link', name='服务', exact=True).click()
    notice.get_by_role('button', name='关闭').click()
    expect(notice).to_be_hidden()
    page.locator('#tabmenu').get_by_role('link', name='设备', exact=True).click()
    move.click()
    device['ipaddrs'] = [first_ip, next_ip]
    dialog.get_by_role('button', name='确认使用新地址').click()
    expect(dialog.get_by_role('alert')).to_have_text('设备地址记录已变化，请刷新列表后重新确认。')
    assert state['client'] == old_ip and not requests
    dialog.get_by_role('button', name='取消').click()
    expect(page.get_by_text('发现多个候选地址，请编辑设备确认')).to_be_visible()
    expect(move).to_have_count(0)
    device['ipaddrs'] = [next_ip]
    page.get_by_role('button', name='刷新设备').click()
    next_move = page.get_by_role('button', name=f'使用新地址 {next_ip}')
    expect(next_move).to_be_visible()
    page.locator('#tabmenu').get_by_role('link', name='服务', exact=True).click()
    expect(notice.get_by_text(f'Xbox · {old_ip} → {next_ip}')).to_be_visible()
    notice.get_by_role('button', name='去确认新地址').click()
    next_move.click()
    dialog.get_by_role('button', name='确认使用新地址').click()
    expect(page.get_by_text('新地址已载入草稿，请「保存并应用」。')).to_be_visible()
    expect(page.get_by_role('button', name=f'编辑设备 {next_ip}')).to_be_visible()
    assert state['client'] == old_ip and not requests
    page.locator('#tabmenu').get_by_role('link', name='服务', exact=True).click()
    expect(notice).to_be_hidden()
    apply(page)
    expect(page.get_by_text('已保存并应用。')).to_be_visible()
    assert state['client'] == next_ip and state['ipv6_devices'] == f'{next_ip}/{mac}/dns'
    assert state['device_routes'] == next_ip + route and state['main_ip'] == initial['main_ip']
    assert 'enabled' not in requests[-1]
    page.close()


def check_config_backup(browser, theme):
    page = browser.new_page(viewport={'width': 320, 'height': 800})
    state = initial.copy()
    requests = []
    serve_luci(page, theme, state, requests, [])
    page.goto(base_url + '/settings')
    field(page).fill('93.184.216.30')
    page.locator('#tabmenu').get_by_role('link', name='服务', exact=True).click()
    expect(page.get_by_role('button', name='导出配置')).to_be_hidden()
    page.locator('#tabmenu').get_by_role('link', name='设置', exact=True).click()
    page.get_by_role('link', name='配置备份', exact=True).click()
    with page.expect_download() as exported:
        page.get_by_role('button', name='导出配置').click()
    backup = json.loads(exported.value.path().read_text(encoding='utf-8'))
    assert backup['format'] == 'xboxdownload-openwrt' and backup['version'] == 1
    assert backup['settings']['main_ip'] == initial['main_ip'] and 'enabled' not in backup['settings']
    page.get_by_role('button', name='导入配置').click()
    dialog = page.get_by_role('dialog', name='导入配置')
    file_input = dialog.get_by_label('选择配置备份')

    def select_file(candidate):
        file_input.set_input_files({'name': 'backup.json', 'mimeType': 'application/json',
                                    'buffer': json.dumps(candidate).encode()})

    select_file(dict(backup, version=2))
    expect(dialog.get_by_text('配置备份的格式或版本不受支持。')).to_be_visible()
    select_file(dict(backup, settings=dict(backup['settings'], client='192.168.2.155')))
    expect(dialog.get_by_text('备份中的设备 192.168.2.155 缺少 MAC 地址，无法自动匹配。')).to_be_visible()
    expect(dialog.get_by_role('button', name='载入草稿')).to_be_disabled()
    route = '192.168.1.155/0//93.184.216.30///////'
    settings = dict(backup['settings'], client='192.168.1.155', main_ip='93.184.216.31',
                    ipv6_devices='192.168.1.155/02:00:00:00:00:55/dns', device_routes=route)
    assert settings.pop('avoid_uu') == '1'
    settings.pop('paused_devices')
    settings.pop('main2_ip')
    settings.pop('legacy2_ip')
    settings.pop('dns_port')
    settings.pop('http_port')
    assert settings.pop('deployment') == 'gateway'
    assert settings.pop('alias_start') == ''
    assert settings.pop('http_backend') == 'auto'
    assert settings.pop('nginx_path') == ''
    select_file(dict(backup, settings=settings))
    expect(dialog.get_by_text('校验通过。')).to_be_visible()
    expect(dialog.get_by_text('设备 IPv4：192.168.1.155')).to_be_visible()
    expect(dialog.get_by_text('服务模式：跳转加速（DNS + HTTP 302）')).to_be_visible()
    dialog.get_by_role('button', name='载入草稿').click()
    page.get_by_role('link', name='默认线路', exact=True).click()
    expect(field(page)).to_have_value('93.184.216.31')
    expect(page.get_by_label('Xbox CN1（assets2）下载 IP', exact=True)).to_have_value('')
    assert not requests
    apply(page)
    expect(page.get_by_text('已保存并应用。')).to_be_visible()
    assert state['client'] == '192.168.1.155' and state['device_routes'] == route
    assert 'enabled' not in requests[-1] and state['enabled']
    page.close()
    return backup


def check_cross_subnet_backup(browser, theme, backup):
    old_ip, first_ip, next_ip = '192.168.1.156', '192.168.31.88', '192.168.31.90'
    mac = '02:00:00:00:00:56'
    policy = f'/{mac}/dns'
    route = '/0/8.8.8.8///2606:4700::1111/////'
    settings = dict(backup['settings'], client=old_ip, ipv6_devices=old_ip + policy, device_routes=old_ip + route,
                    paused_devices=old_ip)
    state = dict(initial, router='192.168.31.1', client='', ipv6_devices='', running=False, enabled=False,
                 _lan='192.168.31.1/24', _hints={'02:00:00:00:00:55': dict(hints[mac], ipaddrs=['192.168.31.156'])})
    requests = []
    page = browser.new_page(viewport={'width': 320, 'height': 800})
    serve_luci(page, theme, state, requests, [])
    page.goto(base_url + '/settings')
    page.get_by_role('link', name='配置备份', exact=True).click()
    page.get_by_role('button', name='导入配置').click()
    dialog = page.get_by_role('dialog', name='导入配置')
    dialog.get_by_label('选择配置备份').set_input_files({
        'name': 'backup.json', 'mimeType': 'application/json', 'buffer': json.dumps(dict(backup, settings=settings)).encode()
    })
    expect(dialog.get_by_text(f'未找到备份中的设备 {old_ip}。', exact=False)).to_be_visible()
    expect(dialog.get_by_role('button', name='载入草稿')).to_be_disabled()
    state['_hints'][mac] = device = dict(hints[mac], ipaddrs=[first_ip])
    dialog.get_by_role('button', name='重新匹配设备').click()
    expect(dialog.get_by_text(f'Xbox · {old_ip} → {first_ip}')).to_be_visible()
    assert dialog.evaluate('node => node.scrollWidth <= node.clientWidth')
    device['ipaddrs'] = [next_ip]
    confirm = dialog.get_by_role('button', name='确认新地址并载入')
    confirm.click()
    expect(dialog.get_by_text('设备地址有变化，请重新确认。')).to_be_visible()
    expect(dialog.get_by_text(f'Xbox · {old_ip} → {next_ip}')).to_be_visible()
    assert not requests
    confirm.click()
    expect(page.get_by_text('已载入配置草稿。请核对后选择「保存并应用」。')).to_be_visible()
    assert not requests and not state['client']
    apply(page)
    expect(page.get_by_text('已保存并应用。')).to_be_visible()
    assert state['client'] == next_ip and state['ipv6_devices'] == next_ip + policy
    assert state['device_routes'] == next_ip + route
    assert state['paused_devices'] == next_ip
    assert 'enabled' not in requests[-1] and not state['enabled']
    page.close()


def check_device_pause(browser, theme):
    xbox, second = '192.168.1.156', '192.168.1.155'
    route = xbox + '/0/8.8.8.8///2606:4700::1111/////'
    state = dict(initial, client=f'{xbox},{second}', device_routes=route)
    requests = []
    page = browser.new_page(viewport={'width': 390, 'height': 800})
    serve_luci(page, theme, state, requests, [])
    page.goto(base_url + '/devices')
    page.get_by_role('button', name=f'暂停加速 {xbox}').click()
    expect(page.get_by_text('暂停待应用')).to_be_visible()
    assert not requests
    apply(page)
    expect(page.get_by_text('已暂停加速', exact=True)).to_be_visible()
    assert json.loads(requests[-1]['extra']) == {'paused_devices': xbox, 'paused_devices_base': ''}
    assert state['running'] and state['device_routes'] == route
    page.get_by_role('button', name=f'暂停加速 {second}').click()
    apply(page)
    expect(page.get_by_text('所有设备已暂停', exact=True)).to_be_visible()
    assert not state['running'] and state['enabled']
    page.get_by_role('button', name=f'继续加速 {xbox}').click()
    expect(page.get_by_text('继续加速待应用')).to_be_visible()
    apply(page)
    expect(page.get_by_text('服务运行中', exact=True)).to_be_visible()
    assert state['paused_devices'] == second and state['device_routes'] == route
    assert state['ipv6_devices'] == initial['ipv6_devices'] and state['client'] == f'{xbox},{second}'
    # Another LuCI session pauses Xbox while this draft resumes the other device.
    page.get_by_role('button', name=f'继续加速 {second}').click()
    state['paused_devices'] = f'{xbox},{second}'
    apply(page)
    expect(page.get_by_text('继续加速待应用')).to_have_count(0)
    assert state['paused_devices'] == xbox
    # A saved draft must preserve a change made before the next page load.
    page.get_by_role('button', name=f'继续加速 {xbox}').click()
    page.locator('#view > .cbi-page-actions').get_by_role('button', name='保存', exact=True).click()
    state['paused_devices'] = f'{xbox},{second}'
    page.reload()
    expect(page.get_by_text('继续加速待应用')).to_be_visible()
    apply(page)
    expect(page.get_by_text('继续加速待应用')).to_have_count(0)
    assert state['paused_devices'] == second
    page.close()


def check_favorite_nodes(browser, theme):
    ip = '93.184.216.21'
    page = browser.new_page(viewport={'width': 390, 'height': 800})
    state = initial.copy()
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/speed')
    page.get_by_role('button', name=f'收藏节点 {ip}').click()
    dialog = page.get_by_role('dialog', name='收藏节点')
    dialog.get_by_label('节点备注').fill('晚上常用')
    dialog.get_by_role('button', name='保存收藏').click()
    expect(page.get_by_text('晚上常用', exact=True)).to_be_visible()
    page.reload()
    only_favorites = page.get_by_role('checkbox', name='仅显示收藏节点')
    only_favorites.check()
    expect(page.get_by_text('晚上常用', exact=True)).to_be_visible()
    source = page.get_by_label('在线 IP 来源')
    source.select_option('cn2')
    expect(page.get_by_text('当前测速目标暂无收藏节点。')).to_be_visible()
    source.select_option('cn1')
    page.get_by_role('checkbox', name=f'选择 {ip}').check()
    page.get_by_role('button', name='开始测速').click()
    expect(page.get_by_text('测速完成', exact=False)).to_be_visible()
    assert state['_probes'][-1]['ip'] == ip and state['_probes'][-1]['group'] == 'main'
    page.get_by_role('button', name=f'编辑收藏 {ip}').click()
    expect(dialog.get_by_label('节点备注')).to_have_value('晚上常用')
    dialog.get_by_role('button', name='取消收藏').click()
    expect(page.get_by_text('当前测速目标暂无收藏节点。')).to_be_visible()
    page.close()


def check_uu_settings(browser, theme):
    page = browser.new_page()
    requests = []
    state = dict(initial, uu_state='active', uu_devices=initial['client'] + ',192.168.1.159',
                 uu_avoided=initial['client'])
    serve_luci(page, theme, state, requests, [])
    page.goto(base_url + '/settings')
    settings = page.locator('#cbi-xboxdownload-settings')
    settings.get_by_role('link', name='加速器避让').click()
    uu = settings.locator('#cbi-xboxdownload-uu')
    expect(uu.get_by_role('heading', name='UU 加速器')).to_be_visible()
    expect(uu.get_by_text('运行状态', exact=True)).to_be_visible()
    expect(uu.get_by_text('加速中', exact=True)).to_be_visible()
    devices = uu.get_by_role('textbox', name=re.compile('^加速设备 '))
    expect(devices).to_have_count(2)
    for index, value in enumerate(['192.168.1.156 · 已避让', '192.168.1.159 · 未选中']):
        field = devices.nth(index)
        expect(field).to_be_visible()
        expect(field).to_be_enabled()
        expect(field).not_to_be_editable()
        expect(field).to_have_value(re.compile(re.escape(value)))
    flag = uu.get_by_role('checkbox')
    expect(flag).to_be_checked()
    flag.uncheck()
    state.update(uu_avoided='')
    apply(page)
    expect(devices.first).to_have_value(re.compile(r'192\.168\.1\.156 · 自动避让已关闭'))
    assert json.loads(requests[-1]['extra']) == {'avoid_uu': '0'}
    state.update(uu_state='idle', uu_devices='')
    flag.check()
    apply(page)
    expect(uu.get_by_text('待机中', exact=True)).to_be_visible()
    expect(devices).to_have_count(1)
    expect(devices).to_have_value('无')
    assert json.loads(requests[-1]['extra']) == {'avoid_uu': '1'}
    page.close()


def check_rule_settings(browser, theme):
    page = browser.new_page()
    state = initial.copy()
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/settings')
    settings = page.locator('#cbi-xboxdownload-settings')
    settings.get_by_role('link', name='规则更新').click()
    expect(settings.get_by_text('自动检查', exact=True)).to_be_visible()
    expect(settings.get_by_text('暂无记录', exact=True)).to_be_visible()
    expect(settings.get_by_text('已关闭', exact=True)).to_be_visible()
    expect(settings.get_by_text('内置规则', exact=True)).to_be_visible()
    state['_rule_version'] = '1798197682'
    state['_last_update'] = '2026-12-27 09:15'
    settings.get_by_role('button', name='开启每日订阅').click()
    expect(settings.get_by_text('v2026.12.25-192122')).to_be_visible()
    expect(settings.get_by_text('2026-12-27 09:15')).to_be_visible()
    expect(settings.get_by_text('2026-12-28 04:00')).to_be_visible()
    state.update(_rule_busy=True, _rule_damaged=1)
    settings.get_by_role('button', name='关闭每日订阅').click()
    expect(settings.get_by_text('本次操作未执行')).to_be_visible()
    expect(settings.get_by_text('内置规则', exact=True)).to_be_visible()
    expect(settings.get_by_role('button', name='恢复内置规则')).to_be_enabled()
    state.update(_rule_busy=False, _rule_damaged=0)
    settings.get_by_role('button', name='关闭每日订阅').click()
    expect(settings.get_by_text('已关闭', exact=True)).to_be_visible()
    page.locator('#tabmenu').get_by_role('link', name='关于', exact=True).click()
    expect(page.locator('.xb-about').get_by_text('更新规则')).to_have_count(0)
    page.close()


def check_manual_favorites(browser, theme):
    page = browser.new_page()
    state = initial.copy()
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/speed')
    source = page.get_by_label('在线 IP 来源')
    only = page.get_by_label('仅显示收藏节点')
    dialog = page.get_by_role('dialog', name='收藏节点')
    for origin, family, ip in [('akamai', 'akamai6', '2606:4700:4700::1111'),
                               ('akamai6', 'akamai', '93.184.216.22')]:
        source.select_option(origin)
        page.locator('summary').filter(has_text='手动添加 IP').click()
        page.get_by_label('手动添加 IP', exact=True).fill(ip)
        page.get_by_role('button', name='添加 IP', exact=True).click()
        page.get_by_role('button', name='收藏节点 ' + ip).click()
        dialog.get_by_label('节点备注').fill('手动 ' + ip)
        dialog.get_by_role('button', name='保存收藏').click()
        expect(page.get_by_role('button', name='编辑收藏 ' + ip)).to_be_visible()
        page.reload()
        only.check()
        source.select_option(origin)
        expect(page.get_by_role('button', name='编辑收藏 ' + ip)).to_have_count(0)
        source.select_option(family)
        expect(page.get_by_text('手动 ' + ip, exact=True)).to_be_visible()
        page.get_by_role('button', name='编辑收藏 ' + ip).click()
        expect(dialog.get_by_label('节点备注')).to_have_value('手动 ' + ip)
        dialog.get_by_role('button', name='取消收藏').click()
        page.reload()
    page.evaluate('''localStorage.setItem('xboxdownload-openwrt.favorite-nodes', JSON.stringify([
        {scope:'global/4', ip:'2606:4700:4700::1111', note:'旧收藏'}
    ]))''')
    page.reload()
    only.check()
    source.select_option('akamai6')
    expect(page.get_by_text('旧收藏', exact=True)).to_be_visible()
    page.close()


def check_running_count(browser, theme):
    page = browser.new_page()
    state = initial.copy()
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/service')
    stats = page.get_by_role('region', name='运行统计')
    expect(stats.get_by_text('1/1', exact=True)).to_be_visible()
    for count, changes in [
        ('0/1', dict(running=False, upstream_state='unavailable')),
        ('1/1', dict(running=True, upstream_state='normal')),
        ('0/1', dict(running=False, error='Service failed to start')),
        ('1/2', dict(running=True, error='', client=initial['client'] + ',192.168.1.155',
                     paused_devices='192.168.1.155')),
        ('0/2', dict(running=False)),
        ('1/2', dict(running=True)),
    ]:
        state.update(changes)
        page.evaluate("document.dispatchEvent(new Event('visibilitychange'))")
        expect(stats.get_by_text(count, exact=True)).to_be_visible()
    page.close()


def check_status_scope(browser, theme):
    page = browser.new_page()
    state = dict(initial, _status_calls=[], service_log='Plugin started',
                 dns_nat_conflict=dict(chain='inet test / dns', priority=-120, plugin_priority=-110))
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/service')
    conflict = page.get_by_text('检测到 DNS 接管可能冲突', exact=True)
    expect(conflict).to_be_visible()
    calls = state['_status_calls']
    assert calls[0] == {'logs': 'none', 'check_conflict': 1}, calls
    state['stats'] = {'dns_queries': 123}
    page.evaluate("document.dispatchEvent(new Event('visibilitychange'))")
    expect(page.get_by_role('region', name='运行统计').get_by_text('123', exact=True)).to_be_visible()
    assert calls[-1] == {'logs': 'none', 'check_conflict': 0}, calls
    expect(conflict).to_be_visible()
    del state['dns_nat_conflict']
    page.evaluate("""() => {
        const now = Date.now;
        Date.now = () => now() + 61000;
        document.dispatchEvent(new Event('visibilitychange'));
    }""")
    expect(conflict).to_be_hidden()
    assert calls[-1]['check_conflict'] == 1, calls
    menu = page.locator('#tabmenu')
    menu.get_by_role('link', name='日志', exact=True).click()
    expect(page.get_by_role('table').filter(has_text='HTTP 302')).to_be_visible()
    assert any(call['logs'] == 'forward' for call in calls), calls
    page.get_by_role('link', name='插件日志', exact=True).click()
    expect(page.get_by_role('textbox', name='插件日志记录')).to_have_value('Plugin started')
    assert calls[-1]['logs'] == 'service', calls
    menu.get_by_role('link', name='设备', exact=True).click()
    state['log'] = state['log'].replace('17:14:20', '19:25:36')
    calls.clear()
    page.get_by_role('button', name='编辑设备 192.168.1.156').click()
    expect(page.get_by_text('最近 302 19:25:36', exact=False)).to_be_visible()
    assert any(call['logs'] == 'forward' for call in calls), calls
    page.close()


def check_sample_update(browser, theme):
    page = browser.new_page()
    state = dict(initial, sample_version='100', sample_hosts={'ns': 'ctest-dl-lp1.cdn.nintendo.net'})
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/speed')
    app = page.locator('.xb-app')
    app.get_by_label('在线 IP 来源').select_option('akamai')
    app.get_by_role('link', name='测速设置').click()
    app.get_by_label('测速目标').select_option('ns')
    expect(app.locator('.xb-sample')).to_contain_text('ctest-dl-lp1.cdn.nintendo.net')
    state.update(sample_version='101', sample_hosts={'ns': 'ctest-dl.p01.lp1.ctest.srv.nintendo.net'})
    page.evaluate("document.dispatchEvent(new Event('visibilitychange'))")
    expect(app.locator('.xb-sample')).to_contain_text('ctest-dl.p01.lp1.ctest.srv.nintendo.net')
    expect(app.get_by_label('测速目标')).to_have_value('ns')
    page.close()


def check_speed_results(browser, theme):
    page = browser.new_page()
    nodes = '\n'.join(f'93.184.216.{i}\t' + ('上海电信' if i == 21 else '北京联通') for i in range(21, 26))
    state = dict(initial, _nodes=nodes, _probe_results={
        '93.184.216.21': {'speed': '5000000'},
        '93.184.216.23': {'code': '403', 'exit': 22, 'bytes': '0'},
        '93.184.216.24': {'code': '404', 'exit': 22, 'bytes': '0'},
        '93.184.216.25': {'code': '000', 'exit': 28, 'bytes': '0'},
        '': {'error': 'fake_ip', 'ip': '', 'bytes': '1024'}
    })
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/speed')
    app = page.locator('.xb-app')
    app.get_by_role('button', name='本页全选').click()
    pending = hold_rpc(page, 'probe')
    app.get_by_role('button', name='开始测速').click()
    table = app.locator('.xb-node-table')
    table.evaluate("el => el.dataset.batch = 'stable'")
    expect(app.locator('.xb-progress')).to_contain_text('1/5')
    def release_probe():
        for _ in range(100):
            if pending:
                pending.pop().fallback()
                return
            page.wait_for_timeout(20)
        raise AssertionError('Missing probe request')
    release_probe()
    expect(table.get_by_text('可用', exact=True)).to_be_visible()
    expect(table).to_have_attribute('data-batch', 'stable')
    for _ in range(4):
        release_probe()
    expect(app.locator('.xb-progress')).to_contain_text('5/5 · 成功 2 · 失败 2 · 超时 1')
    expect(table.get_by_text('HTTP 403 拒绝访问', exact=False)).to_be_visible()
    expect(table.get_by_text('HTTP 404 未找到样本，请更换测速文件')).to_be_visible()
    fastest = app.locator('.xb-best-node')
    expect(fastest).to_have_text('93.184.216.22')
    app.get_by_label('运营商', exact=True).select_option('电信')
    expect(fastest).to_have_text('93.184.216.21')
    app.get_by_role('button', name='选用到 Xbox CN1（assets1）').click()
    expect(app.locator('.xb-best').get_by_role('button', name='待应用')).to_be_visible()
    app.get_by_label('搜索位置或 IP').fill('北京')
    expect(app.locator('.xb-best')).to_be_hidden()
    app.get_by_role('button', name='测默认节点').click()
    release_probe()
    expect(table.get_by_text('可能是代理的 Fake-IP', exact=False)).to_be_visible()
    expect(app.locator('.xb-best')).to_be_hidden()
    page.close()


def check_rpc_recovery(browser, theme):
    transient = browser.new_page()
    state = dict(initial, _status_failures=1)
    loads = []
    serve_luci(transient, theme, state, [], loads)
    transient.goto(base_url + '/service')
    expect(transient.get_by_text('服务运行中', exact=True)).to_be_visible()
    assert loads == ['/cgi-bin/luci/' + prefix + '/service']
    transient.close()

    unavailable = browser.new_page()
    state = dict(initial, _status_failures=3)
    serve_luci(unavailable, theme, state, [], [])
    unavailable.goto(base_url + '/service')
    expect(unavailable.get_by_role('alert')).to_contain_text('暂时无法读取 Xbox 下载助手状态')
    expect(unavailable.locator('.cbi-page-actions')).to_have_count(0)
    unavailable.get_by_role('button', name='重试', exact=True).click()
    expect(unavailable.get_by_text('服务运行中', exact=True)).to_be_visible()
    unavailable.close()


def check_log_reset_replies(browser, theme):
    page = browser.new_page()
    state = dict(initial, _clear_failures=[[7], [0, {}]])
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/logs')
    reset = page.get_by_role('button', name='重置日志显示')
    notice = page.get_by_text('重置日志显示失败。', exact=True)
    old_log = page.get_by_text('assets1.xboxlive.com -> assets1.xboxlive.cn', exact=True)
    expect(old_log).to_be_visible()
    for count in (1, 2):
        reset.click()
        expect(notice).to_have_count(count)
        expect(old_log).to_be_visible()
    reset.click()
    expect(old_log).to_have_count(0)
    page.close()


def check_diagnostic_exports(browser, theme):
    page = browser.new_page(viewport={'width': 360, 'height': 840})
    current = '00000000-0000-4000-8000-000000000001'
    failed = '00000000-0000-4000-8000-000000000002'
    state = dict(initial, service_log='visible preview only', _diagnostic_exports={
        'current': {'error': '', 'run': current, 'incomplete': False,
                    'log': '\n'.join(f'Runtime event {i}' for i in range(40))},
        'failed': {'error': '', 'run': failed, 'incomplete': True,
                   'log': 'DNS listener port 15353 is in use'}
    })
    serve_luci(page, theme, state, [], [])
    page.goto(base_url + '/logs')
    page.get_by_role('link', name='插件日志', exact=True).click()
    expect(page.get_by_role('textbox', name='插件日志记录')).to_have_value(state['service_log'])
    scope = page.get_by_role('combobox', name='诊断日志导出范围')
    export = page.get_by_role('button', name='导出诊断日志')
    expect(scope).to_have_value('current')
    with page.expect_download() as download:
        export.click()
    assert download.value.suggested_filename == f'xboxdownload-diagnostics-{current}.txt'
    content = download.value.path().read_text(encoding='utf-8')
    assert 'Runtime event 0\n' in content and 'Runtime event 39\n' in content
    assert 'visible preview only' not in content and '可能不完整' not in content
    scope.select_option('failed')
    with page.expect_download() as download:
        export.click()
    assert download.value.suggested_filename == f'xboxdownload-diagnostics-{failed}.txt'
    content = download.value.path().read_text(encoding='utf-8')
    assert '可能不完整' in content and 'DNS listener port 15353 is in use' in content
    assert state['_diagnostic_scopes'] == ['current', 'failed']
    page.close()


def check_legacy_frame(browser):
    page = browser.new_page(color_scheme='light')
    errors = []
    page.on('pageerror', lambda error: errors.append(str(error)))
    serve_luci(page, '', initial.copy(), [], [], legacy=True)
    compat = root / 'package/compat'
    static = '/luci-static/xboxdownload-compat'
    page.route('http://luci.test' + static + '/**', lambda route: route.fulfill(
        path=str(compat / 'vendor' / Path(urlparse(route.request.url).path).name)))

    # Render the frame with the source menu and the existing fake RPC endpoint.
    template = (compat / 'frame.htm').read_text(encoding='utf-8')
    tabs = ''.join(f'<li><a href="{base_url}/{name}">{item["title"]}</a></li>'
                   for name, item in children.items())
    template = re.sub(r'<% for .*?<% end %>', tabs, template, flags=re.S)
    template = template.split('<!doctype html>', 1)[1]
    template = template.replace('<%=root%>', static).replace('@VERSION@', 'test')
    template = template.replace('<%=(url():gsub("/$", ""))%>', '/cgi-bin/luci')
    template = template.replace('<%=url("admin/services/xboxdownload_openwrt/rpc")%>', '/ubus')
    template = template.replace('<%=token%>', '0' * 32)

    def render(route):
        tab = urlparse(route.request.url).path.rsplit('/', 1)[1]
        doc = template.replace('<%=tab%>', tab).replace('<%=viewname%>', children[tab]['action']['path'])
        route.fulfill(content_type='text/html; charset=utf-8', body='<!doctype html>' + doc)

    page.route(base_url + '/**', render)
    page.route('http://luci.test/shell', lambda route: route.fulfill(
        content_type='text/html', body=f'<iframe width="1000" height="680" src="{base_url}/service"></iframe>'))
    page.goto('http://luci.test/shell')
    frame = page.frame_locator('iframe')
    expect(frame.locator('.xb-state')).to_have_text('服务运行中')
    for name, item in children.items():
        frame.locator('#tabmenu').get_by_role('link', name=item['title'], exact=True).click()
        expect(frame.locator('#tabmenu [aria-current="page"]')).to_have_text(item['title'])
        expect(frame.locator('.xb-app')).to_be_visible()
    frame.locator('#tabmenu').get_by_role('link', name='设置', exact=True).click()
    deployment = frame.get_by_label('部署模式', exact=True)
    deployment.select_option('shared')
    for scheme in ('light', 'dark', 'light'):
        page.emulate_media(color_scheme=scheme)
        expect(frame.locator('html')).to_have_css('color-scheme', scheme)
        expect(deployment).to_have_value('shared')
    assert not errors, errors
    page.close()


with sync_playwright() as playwright:
    browser = playwright.chromium.launch(channel=os.environ.get('PLAYWRIGHT_CHANNEL'), headless=True)
    check_status_scope(browser, bootstrap)
    print('PASS: status scopes log reads to active views and retains conflict notices between scans')
    check_speed_results(browser, bootstrap)
    print('PASS: failed probes, batch counts, in-place measurements and filtered recommendations')
    check_sample_update(browser, bootstrap)
    print('PASS: sample host updates with the active rule version and preserves the draft target')
    check_legacy_frame(browser)
    print('PASS: Lua compatibility frame loads all tabs without system JS and follows browser color changes')
    check_deployment(browser, bootstrap)
    print('PASS: gateway and both side router modes, address selection and DNS-only settings')
    check_rpc_recovery(browser, bootstrap)
    print('PASS: LuCI retries a missing RPC object and presents a retry action after persistent failure')
    check_log_reset_replies(browser, bootstrap)
    print('PASS: log reset reports timeouts and empty replies and refreshes only after acknowledgement')
    check_diagnostic_exports(browser, bootstrap)
    print('PASS: both diagnostic scopes download the router reply independently of the log preview')
    check_mobile_service(browser, bootstrap)
    print('PASS: phone-width service fields fit and display full DNS addresses and device names')
    check_dns_trace(browser, bootstrap)
    print('PASS: DNS tracing displays a confirmed firewall rule as text and keeps no-traffic results distinct')
    check_download_diagnostics(browser, bootstrap)
    print('PASS: download diagnostics report remote rules, SRV mismatch, UU avoidance and direct mode')
    check_nat_diagnostics(browser, bootstrap)
    print('PASS: NAT diagnostics distinguish shared IPv4 and LAN egress, and show selected-device mappings')
    check_backend_notice(browser, bootstrap)
    check_fib_notice(browser, bootstrap)
    check_failure_details(browser, bootstrap)
    check_listener_exit_details(browser, bootstrap)
    print('PASS: IPv6 DNS startup and rollback errors explain FIB support and the system policy')
    check_listener_settings(browser, bootstrap)
    print('PASS: listener settings are reachable from the service error and retain a rejected draft')
    check_device_address_change(browser, bootstrap)
    print('PASS: service address notice is independent and a confirmed device move keeps the full draft profile')
    check_proxy_settings(browser, bootstrap)
    print('PASS: choose, enable and disable PassWall and Mihomo under Settings')
    check_about(browser, bootstrap)
    print('PASS: About shows update times and release notes directly, confirms upgrades and reconnects during installation')
    check_ipk_about(browser, bootstrap)
    print('PASS: IPK About starts updates through RPC and offers a download fallback')
    check_istore_about(browser, bootstrap)
    print('PASS: iStore-managed APK and IPK redirect update checks without calling GitHub or the installer')
    backup = check_config_backup(browser, bootstrap)
    print('PASS: backup validates and restores through the LuCI draft')
    check_cross_subnet_backup(browser, bootstrap, backup)
    print('PASS: backup matches MACs across LAN subnets and reconfirms a changed address before loading the draft')
    check_device_pause(browser, bootstrap)
    print('PASS: LuCI pauses and resumes individual devices through the draft, including when all are paused')
    check_uu_settings(browser, bootstrap)
    check_rule_settings(browser, bootstrap)
    check_manual_favorites(browser, bootstrap)
    check_running_count(browser, bootstrap)
    check_favorite_nodes(browser, bootstrap)
    print('PASS: favorite nodes and notes persist, stay in their target group, and can be tested or removed')
    context = browser.new_context()

    # Exercise the primary LuCI workflow before simulating configuration failures.
    state, requests = initial.copy(), []
    smoke = context.new_page()
    serve_luci(smoke, bootstrap, state, requests, [])
    smoke.goto(base_url + '/devices')
    app = smoke.locator('.xb-app')
    app.get_by_role('button', name='新增设备').click()
    dialog = smoke.get_by_role('dialog', name='新增设备')
    dialog.get_by_label('IPv4 地址', exact=True).fill('192.168.2.155')
    dialog.get_by_label('IPv6 策略').select_option('system')
    dialog.get_by_role('button', name='添加', exact=True).click()
    expect(dialog.get_by_text('请输入路由器 LAN 子网内可用的设备 IPv4 地址。')).to_be_visible()
    dialog.get_by_label('局域网设备').select_option('192.168.1.155')
    dialog.get_by_label('IPv6 策略').select_option('dns')
    dialog.get_by_role('button', name='添加', exact=True).click()
    expect(app.get_by_text('书房电脑', exact=True)).to_be_visible()
    smoke.locator('#tabmenu').get_by_role('link', name='测速', exact=True).click()
    app.locator('summary').filter(has_text='手动添加 IP').click()
    app.get_by_label('手动添加 IP', exact=True).fill('93.184.216.22, 198.18.0.1')
    app.get_by_role('button', name='添加 IP', exact=True).click()
    expect(app.get_by_text('可能是代理的 Fake-IP', exact=False)).to_be_visible()
    app.get_by_label('手动添加 IP', exact=True).fill('93.184.216.22, 192.168.1.5')
    app.get_by_role('button', name='添加 IP', exact=True).click()
    expect(app.get_by_text('请检查列表，所有节点都必须是有效的公网 CDN IP。')).to_be_visible()
    expect(app.get_by_role('checkbox', name='选择 93.184.216.22')).to_have_count(0)
    app.get_by_label('手动添加 IP', exact=True).fill('93.184.216.22')
    app.get_by_role('button', name='添加 IP', exact=True).click()
    expect(app.get_by_role('checkbox', name='选择 93.184.216.22')).to_be_checked()
    app.get_by_role('button', name='清空勾选').click()
    print('PASS: LuCI rejects an off-LAN device and validates the complete manual CDN list before adding')
    app.get_by_role('checkbox', name='选择 93.184.216.21').check()
    app.get_by_role('button', name='开始测速').click()
    app.get_by_role('button', name='选用到 Xbox CN1（assets1）').click()
    smoke.locator('#view > .cbi-page-actions').get_by_role('button', name='保存', exact=True).click()
    expect(smoke.get_by_text('已保存，等待应用。')).to_be_visible()
    assert not requests
    smoke.goto(base_url + '/service')
    overview = app.locator('#cbi-xboxdownload-overview .cbi-section-node')
    assert overview.evaluate("node => parseFloat(getComputedStyle(node).paddingBlockEnd)") >= 8
    app.get_by_role('button', name='编辑线路').click()
    expect(field(smoke)).to_have_value('93.184.216.21')
    assert app.locator('#cbi-xboxdownload-settings .cbi-section-node:visible').first.evaluate(
        "node => parseFloat(getComputedStyle(node).paddingBlockStart)") >= 8
    state['_configure_status_timeout'] = True
    apply(smoke)
    expect(smoke.get_by_text('已保存并应用。')).to_be_visible()
    assert '_configure_status_timeout' not in state and len(requests) == 1
    assert state['main_ip'] == '93.184.216.21' and '192.168.1.155' in state['client']
    print('PASS: draft persists across navigation and applies after a transient job status timeout without resubmitting')
    state['log'] += '\n17:14:19\tDNS A\t192.168.1.155\tassets1.xboxlive.com'
    state['log'] += '\n17:14:18\tDNS SRV\tfe80::56\tassets-srvs.xboxlive.com'
    smoke.goto(base_url + '/logs')
    log = app.get_by_role('table')
    expect(log.get_by_role('columnheader')).to_have_text(['时间', '客户端 IP', '请求', '域名 / 跳转'])
    expect(log.get_by_role('row').filter(has_text='HTTP 302').get_by_role('cell')).to_have_text(
        ['17:14:20', '192.168.1.156', 'HTTP 302', 'assets1.xboxlive.com -> assets1.xboxlive.cn']
    )
    expect(log.get_by_role('row').filter(has_text='DNS A').get_by_role('cell')).to_have_text(
        ['17:14:19', '192.168.1.155', 'DNS A', 'assets1.xboxlive.com']
    )
    expect(log.get_by_role('row').filter(has_text='DNS SRV').get_by_role('cell')).to_have_text(
        ['17:14:18', 'fe80::56', 'DNS SRV', 'assets-srvs.xboxlive.com']
    )
    print('PASS: HTTP and DNS log records align with their column headings')

    state.update(running=False, dns_running=False, http_running=False, upstream_state='unavailable')
    smoke.goto(base_url + '/service')
    expect(app.get_by_text('加速已暂停', exact=True)).to_be_visible()
    expect(app.get_by_text('上游 DNS 探测失败', exact=False)).to_be_visible()
    expect(app.get_by_role('button', name='重试启动')).to_be_hidden()
    expect(app.get_by_role('button', name='停止服务')).to_be_visible()
    state['upstream_state'] = 'dns_unavailable'
    expect(app.get_by_text('本地 DNS 服务探测失败', exact=False)).to_be_visible(timeout=15000)
    state.update(running=True, dns_running=True, http_running=True, upstream_state='normal')
    expect(app.get_by_text('服务运行中', exact=True)).to_be_visible(timeout=15000)
    expect(app.get_by_text('加速已暂停', exact=True)).to_be_hidden()
    print('PASS: the service page shows both DNS pause reasons and updates after automatic recovery')
    smoke.goto(base_url + '/speed')
    for source, group, label in [('cn1_2', 'main2', 'CN1（assets2）'), ('cn2_2', 'legacy2', 'CN2（dlassets2）')]:
        app.get_by_label('在线 IP 来源').select_option(source)
        app.get_by_role('checkbox', name='选择 93.184.216.21').check()
        app.get_by_role('button', name='开始测速').click()
        app.get_by_role('button', name=f'选用到 Xbox {label}').click()
        assert state['_probes'][-1]['group'] == group
    apply(smoke)
    expect(smoke.get_by_text('已保存并应用。')).to_be_visible()
    assert state['main2_ip'] == state['legacy2_ip'] == '93.184.216.21'
    assert set(json.loads(requests[-1]['extra'])) == {'main2_ip', 'legacy2_ip'}
    assert 'main_ip' not in requests[-1] and 'legacy_ip' not in requests[-1]
    print('PASS: selecting secondary CDN probes updates only the respective secondary IP settings')
    smoke.close()

    budget_context = browser.new_context()
    budget_page = budget_context.new_page()
    budget_state = initial.copy()
    budget_state['_probe_results'] = {
        '93.184.216.22': {'speed': '90000000'},
    }
    serve_luci(budget_page, bootstrap, budget_state, [], [])
    budget_page.goto(base_url + '/speed')
    budget_app = budget_page.locator('.xb-app')
    budget_app.get_by_role('link', name='测速设置').click()
    budget = budget_app.get_by_label('整批流量上限（GB）')
    expect(budget).to_have_value('0')
    budget.fill('-1')
    apply(budget_page)
    expect(budget_page.get_by_text('整批流量上限请输入非负数字', exact=False)).to_be_visible()
    budget.fill('0.002')
    budget_app.get_by_label('样本大小').select_option('1')
    apply(budget_page)
    budget_page.reload()
    budget_app.get_by_role('link', name='测速设置').click()
    expect(budget).to_have_value('0.002')
    budget_app.get_by_role('link', name='节点测速').click()
    budget_app.locator('summary').filter(has_text='手动添加 IP').click()
    budget_app.get_by_label('手动添加 IP', exact=True).fill('93.184.216.21, 93.184.216.22, 93.184.216.23')
    budget_app.get_by_role('button', name='添加 IP', exact=True).click()
    expect(budget_app.get_by_role('checkbox', name='选择 93.184.216.23')).to_be_checked()
    budget_app.get_by_role('button', name='开始测速').click()
    expect(budget_app.get_by_text('已达到整批流量上限 · 2/3 · 已确认下载 0.002 GB / 0.002 GB')).to_be_visible()
    assert [call['max_bytes'] for call in budget_state['_probes']] == [1048576, 951424]
    expect(budget_app.get_by_text('预算限量样本')).to_be_visible()
    expect(budget_app.locator('.xb-best-node')).to_have_text('93.184.216.21')
    budget_app.get_by_role('link', name='测速设置').click()
    budget.fill('0')
    apply(budget_page)
    budget_app.get_by_role('link', name='节点测速').click()
    budget_app.get_by_role('button', name='开始测速').click()
    expect(budget_app.get_by_text('测速完成 · 3/3')).to_be_visible()
    assert len(budget_state['_probes']) == 5 and all(not call.get('max_bytes') for call in budget_state['_probes'][2:])
    print('PASS: the optional budget persists, caps the last sample and defaults to unlimited')

    budget_state['_probe_results'] = {
        '93.184.216.21': {'bytes': '250000', 'speed': '990000000', 'exit': 28,
                         'rtt': '', 'connect': '0.040', 'namelookup': '0.005'},
        '93.184.216.22': {'speed': '5000000', 'rtt': '35', 'connect': '0.004', 'namelookup': '0.001'},
        '93.184.216.23': {'speed': '4000000', 'rtt': '5', 'connect': '0.050', 'namelookup': '0.001'}
    }
    budget_app.get_by_role('button', name='开始测速').click()
    expect(budget_app.get_by_text('样本不足')).to_be_visible()
    expect(budget_app.locator('.xb-best-node')).to_have_text('93.184.216.22')
    table = budget_app.locator('.xb-node-table')
    with_ping = table.get_by_role('row').filter(has_text='93.184.216.22')
    without_ping = table.get_by_role('row').filter(has_text='93.184.216.21')
    expect(with_ping.get_by_role('cell').nth(4)).to_have_text('35 ms')
    expect(with_ping.get_by_role('cell').nth(5)).to_have_text('3 ms')
    expect(without_ping.get_by_role('cell').nth(4)).to_have_text('—')
    expect(without_ping.get_by_role('cell').nth(5)).to_have_text('35 ms')
    table.get_by_role('button', name='ICMP 延迟').click()
    expect(table.get_by_role('row').nth(1)).to_contain_text('93.184.216.23')
    table.get_by_role('button', name='TCP 建连').click()
    expect(table.get_by_role('row').nth(1)).to_contain_text('93.184.216.22')
    budget_page.set_viewport_size({'width': 460, 'height': 900})
    expect(table.get_by_role('columnheader', name='ICMP 延迟')).to_be_hidden()
    expect(with_ping.get_by_text('ICMP 35 ms', exact=True)).to_be_visible()
    expect(with_ping.get_by_text('TCP 3 ms', exact=True)).to_be_visible()
    budget_page.set_viewport_size({'width': 1280, 'height': 900})
    print('PASS: short samples stay out of ranking, and ICMP and TCP display and sort separately')

    for label, changed, original in (
        ('单节点超时', '5', '3'), ('样本大小', '8', '1'), ('测速文件', 'halo', 'default')
    ):
        budget_app.get_by_role('link', name='测速设置').click()
        budget_app.get_by_label(label, exact=True).select_option(changed)
        apply(budget_page)
        budget_app.get_by_role('link', name='节点测速').click()
        expect(table.get_by_text('待测速', exact=True)).to_have_count(3)
        expect(budget_app.locator('.xb-best')).to_be_hidden()
        budget_app.get_by_role('link', name='测速设置').click()
        budget_app.get_by_label(label, exact=True).select_option(original)
        apply(budget_page)
        budget_app.get_by_role('link', name='节点测速').click()
        expect(budget_app.locator('.xb-best-node')).to_have_text('93.184.216.22')

    budget_state['_probe_results'] = {
        '93.184.216.21': {'sample_id': 'old', 'speed': '99000000'},
        '93.184.216.22': {'sample_id': 'new', 'speed': '5000000'}
    }
    budget_app.get_by_label('在线 IP 来源').select_option('app')
    expect(table.get_by_role('checkbox', name='选择 93.184.216.21')).to_be_visible()
    if not budget_app.get_by_label('手动添加 IP', exact=True).is_visible():
        budget_app.locator('summary').filter(has_text='手动添加 IP').click()
    budget_app.get_by_label('手动添加 IP', exact=True).fill('93.184.216.21, 93.184.216.22')
    budget_app.get_by_role('button', name='添加 IP', exact=True).click()
    expect(table.get_by_role('checkbox', name='选择 93.184.216.22')).to_be_checked()
    budget_app.get_by_role('button', name='开始测速').click()
    expect(budget_app.locator('.xb-best-node')).to_have_text('93.184.216.22')
    expect(table.get_by_role('row').filter(has_text='93.184.216.21').get_by_text('待测速', exact=True)).to_be_visible()
    budget_context.close()
    print('PASS: ranking is isolated by file, sample size, timeout, and the actual store sample')

    coordination_state, coordination_requests = initial.copy(), []
    coordination = context.new_page()
    serve_luci(coordination, bootstrap, coordination_state, coordination_requests, [])
    waiting_probes = hold_rpc(coordination, 'probe')
    waiting_config = hold_rpc(coordination, 'configure')
    coordination.goto(base_url + '/settings')
    field(coordination).fill('93.184.216.42')
    coordination.locator('#tabmenu').get_by_role('link', name='测速', exact=True).click()
    app = coordination.locator('.xb-app')
    app.locator('summary').filter(has_text='手动添加 IP').click()
    app.get_by_label('手动添加 IP', exact=True).fill('93.184.216.21, 93.184.216.22')
    app.get_by_role('button', name='添加 IP', exact=True).click()
    expect(app.get_by_role('checkbox', name='选择 93.184.216.22')).to_be_checked()
    begin = app.get_by_role('button', name='开始测速')
    begin.click()
    apply(coordination)
    expect(coordination.get_by_text('测速正在进行。请等待测速结束，或停止测速后再应用设置。')).to_be_visible()
    assert not waiting_config and not coordination_requests
    stop_service = app.get_by_role('button', name='停止服务')
    stop_service.click()
    expect(app.get_by_text('当前节点结束后停止。')).to_be_visible()
    expect(stop_service).to_be_disabled()
    assert len(waiting_probes) == 1
    waiting_probes.pop().fallback()
    expect(app.get_by_text('已停止 · 1/2 · 成功 1 · 失败 0 · 超时 0', exact=True)).to_be_visible()
    assert not waiting_probes and len(coordination_state['_probes']) == 1
    expect(begin).to_be_disabled()
    assert len(waiting_config) == 1
    waiting_config.pop().fallback()
    expect(begin).to_be_enabled()
    expect(app.get_by_text('服务已停止', exact=True)).to_be_visible()
    assert coordination_requests == [{'enabled': 0, 'extra': '{}'}], coordination_requests
    coordination.locator('#tabmenu').get_by_role('link', name='设置', exact=True).click()
    expect(field(coordination)).to_have_value('93.184.216.42')
    assert coordination_state['main_ip'] == initial['main_ip']
    coordination.close()
    print('PASS: apply waits for the batch, stopping service cancels remaining probes and retains the draft')

    start_state = dict(initial, enabled=False, running=False, dns_running=False, http_running=False,
                       client='', ipv6_devices='')
    start_requests = []
    start_context = browser.new_context()
    start_page = start_context.new_page()
    serve_luci(start_page, bootstrap, start_state, start_requests, [])
    start_page.goto(base_url + '/devices')
    start_app = start_page.locator('.xb-app')
    expect(start_app.get_by_role('button', name='启动服务')).to_be_disabled()
    start_app.get_by_role('button', name='新增设备').click()
    dialog = start_page.get_by_role('dialog', name='新增设备')
    dialog.get_by_label('局域网设备').select_option('192.168.1.156')
    dialog.get_by_label('IPv6 策略').select_option('dns')
    dialog.get_by_role('button', name='添加', exact=True).click()
    start_page.locator('#tabmenu').get_by_role('link', name='设置', exact=True).click()
    field(start_page).fill('93.184.216.42')
    start_page.locator('#tabmenu').get_by_role('link', name='测速', exact=True).click()
    start_app.get_by_role('link', name='测速设置').click()
    start_budget = start_app.get_by_label('整批流量上限（GB）')
    start_budget.fill('1.5')
    start = start_app.get_by_role('button', name='启动服务')
    expect(start).to_be_enabled()
    start.click()
    warning = start_page.get_by_text('您还有未保存或未应用的内容。请先「保存并应用」或「复位」，再启动服务。')
    expect(warning).to_be_visible()
    assert not start_state['enabled'] and not start_state['client'] and not start_requests
    footer = start_page.locator('#view > .cbi-page-actions')
    footer.get_by_role('button', name='保存', exact=True).click()
    start_page.reload()
    start_app.get_by_role('link', name='测速设置').click()
    expect(start_budget).to_have_value('1.5')
    start_page.locator('#tabmenu').get_by_role('link', name='设置', exact=True).click()
    expect(field(start_page)).to_have_value('93.184.216.42')
    start.click()
    expect(warning).to_be_visible()
    assert not start_requests
    apply(start_page)
    expect(start_page.get_by_text('已保存并应用。')).to_be_visible()
    assert start_requests == [{'client': '192.168.1.156', 'main_ip': '93.184.216.42',
                               'extra': '{"ipv6_devices":"192.168.1.156/02:00:00:00:00:56/dns"}'}], start_requests
    assert not start_state['enabled']
    field(start_page).fill('93.184.216.43')
    footer.get_by_role('button', name='保存', exact=True).click()
    footer.get_by_role('button', name='复位', exact=True).click()
    expect(field(start_page)).to_have_value('93.184.216.42')
    start_page.reload()
    expect(field(start_page)).to_have_value('93.184.216.42')
    start_page.locator('#tabmenu').get_by_role('link', name='测速', exact=True).click()
    start_app.get_by_role('link', name='测速设置').click()
    expect(start_budget).to_have_value('1.5')
    start_budget.fill('2')
    start.click()
    expect(warning).to_be_visible()
    assert len(start_requests) == 1
    footer.get_by_role('button', name='复位', exact=True).click()
    expect(start_budget).to_have_value('1.5')
    start.click()
    expect(start_app.get_by_text('服务运行中', exact=True)).to_be_visible()
    assert start_requests[-1] == {'enabled': 1, 'extra': '{}'}, start_requests
    start_context.close()
    print('PASS: start prompts for dirty or staged drafts, apply and reset are explicit, and start sends only enabled')

    device_state, device_requests = initial.copy(), []
    profile_page = context.new_page()
    serve_luci(profile_page, bootstrap, device_state, device_requests, [])
    profile_page.goto(base_url + '/devices')
    edit = profile_page.get_by_role('button', name='编辑设备 192.168.1.156')
    edit.click()
    profile = profile_page.get_by_role('dialog', name='编辑设备')
    routing = profile.get_by_label('下载线路', exact=True)
    node = profile.get_by_label('Xbox com 下载 IP', exact=True)
    upstream = profile.get_by_label('上游 DNS', exact=True)
    expect(routing).to_have_value('shared')
    expect(node).to_be_hidden()
    routing.select_option('custom')
    upstream.fill('8.8.8.8')
    cn1 = profile.get_by_label('Xbox CN1（assets1）下载 IP', exact=True)
    cn1_second = profile.get_by_label('Xbox CN1（assets2）下载 IP', exact=True)
    cn2_second = profile.get_by_label('Xbox CN2（dlassets2）下载 IP', exact=True)
    expect(cn1_second).to_have_attribute('placeholder', '留空沿用 assets1 的 IP')
    expect(cn2_second).to_have_attribute('placeholder', '留空沿用 dlassets 的 IP')
    cn1.fill('2606:4700::1111')
    profile.get_by_role('button', name='确定', exact=True).click()
    expect(profile.get_by_role('alert')).to_have_text('Xbox cn1、cn2 线路请填写公网 IPv4 节点。')
    cn1.fill('93.184.216.22')
    node.fill('2606:4700::1111')
    profile.get_by_role('button', name='确定', exact=True).click()
    expect(profile_page.get_by_text('自定义线路', exact=True)).to_be_visible()
    apply(profile_page)
    expect(profile_page.get_by_text('已保存并应用。')).to_be_visible()
    assert device_state['device_routes'] == '192.168.1.156/0/8.8.8.8/93.184.216.22//2606:4700::1111/////'
    assert device_state['main_ip'] == initial['main_ip']
    profile_page.reload()
    edit.click()
    expect(upstream).to_have_value('8.8.8.8')
    expect(node).to_have_value('2606:4700::1111')
    expect(cn1_second).to_have_value('')
    cn1_second.fill('93.184.216.22')
    profile.get_by_role('button', name='确定', exact=True).click()
    apply(profile_page)
    expect(profile_page.get_by_text('已保存并应用。')).to_be_visible()
    assert device_state['device_routes'].endswith('/93.184.216.22/')
    profile_page.reload()
    edit.click()
    expect(cn1_second).to_have_value('93.184.216.22')
    routing.select_option('shared')
    profile.get_by_role('button', name='确定', exact=True).click()
    apply(profile_page)
    expect(profile_page.get_by_text('已保存并应用。')).to_be_visible()
    assert device_state['device_routes'] == ''
    profile_page.close()
    print('PASS: LuCI edits, reloads and clears custom device routes independently of service defaults')

    state, requests = initial.copy(), []
    page = context.new_page()
    serve_luci(page, bootstrap, state, requests, [], 'menu-bootstrap')
    page.goto(base_url + '/settings')
    field(page).fill('93.184.216.50')
    for fault in ('timeout', 'unconfirmed', 'not-written'):
        apply(page)
        expect(page.get_by_text('无法确认路由器设置已应用。请稍后重试。')).to_be_visible()
        expect(page.get_by_text('已保存并应用。')).to_have_count(0)
        assert state['main_ip'] == initial['main_ip']
        page.reload()
        expect(field(page)).to_have_value('93.184.216.50')
    fault = None
    apply(page)
    expect(page.get_by_text('已保存并应用。')).to_be_visible()
    assert state['main_ip'] == '93.184.216.50'
    print('PASS: ubus timeout, empty acknowledgement and readback mismatch preserve the reloadable draft')

    first, second = context.new_page(), context.new_page()
    for tab in (first, second):
        serve_luci(tab, bootstrap, state, requests, [], 'menu-bootstrap')
        tab.goto(base_url + '/settings')
        expect(field(tab)).to_have_value('93.184.216.50')
    field(first).fill('93.184.216.51')
    apply(first)
    expect(first.get_by_text('已保存并应用。')).to_be_visible()
    second.locator('#tabmenu').get_by_role('link', name='日志', exact=True).click()
    second.locator('.xb-app').get_by_role('link', name='日志设置', exact=True).click()
    second.get_by_label('记录范围').select_option('all')
    apply(second)
    expect(second.get_by_text('已保存并应用。')).to_be_visible()
    assert requests[-1] == {'extra': '{"log_mode":"all"}'}, requests[-1]
    assert state['main_ip'] == '93.184.216.51' and state['log_mode'] == 'all'
    second.locator('#tabmenu').get_by_role('link', name='设置', exact=True).click()
    expect(field(second)).to_have_value('93.184.216.51')
    print('PASS: a second tab changes logging without sending the older CDN or service state')
