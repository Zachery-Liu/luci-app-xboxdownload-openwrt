"""Use real UCI in a temporary directory, optionally inside the isolated OpenWrt root."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

data = Path('package/root/usr/share/xboxdownload_openwrt')
root = Path(sys.argv[1]) if len(sys.argv) == 2 else None
if root:
    assert root.resolve() != Path('/') and (root/'bin/busybox').exists()
with tempfile.TemporaryDirectory(dir=root/'tmp' if root else None) as tmp:
    work = Path(tmp)
    base = '/tmp/' + work.name if root else str(work)
    prefix = ['chroot', root] if root else []
    script = (data/'passwall.sh').read_text()
    script = script.replace('/usr/share/xboxdownload_openwrt/', base+'/').replace('/etc/config/$service', base+'/$service')
    script = script.replace('/usr/lib/lua/luci/$service', base).replace('provider=$RUNDIR/mihomo/selected.yaml', 'provider='+base+'/xbox.yaml')
    script = script.replace('uci -q changes "$service"', f'uci -c "{base}" -t "{base}/delta" -q changes "$service"')
    script = script.replace('prefix=$UPDATE_HISTORY', f'UPDATE_HISTORY="{base}/history"\nprefix=$UPDATE_HISTORY')
    script = script.replace('exec 8>"$SERVICE_LOCK"', f'exec 8>"{base}/lock"')
    if not root and not shutil.which('flock'):
        script = script.replace('flock -n -x 8 || reply busy', ':')
    # Keep the transaction, file and UCI paths real. Substitute only the
    # service boundary so a failed restart and a failed readback are repeatable.
    service = work/'init'
    service.write_text("""#!/bin/sh
echo restart >> "$0.calls"
if [ -f "$0.fail" ]; then rm "$0.fail"; exit 1; fi
""")
    service.chmod(0o755)
    script = script.replace('/etc/init.d/$service', base+'/init')
    script = script.replace('ucode "$DATA/passwall-runtime.uc" "$engine" "$work" "$service" "$@" 2>/dev/null',
                            'if [ "$1" = after ] && [ -f "$config.bad" ]; then return 1; fi; echo 101')
    script = script.replace('sleep 1', ':')
    (work/'script').write_text(script)
    for f in ['common.sh', 'mihomo.sh']:
        shutil.copyfile(data/f, work/f)
    (work/'delta').mkdir()
    for core, checks in [('xray', 'source = source e["network"] e["port"]'),
                         ('sing-box', 'rule.source_ip_cidr rule.network rule.port regexp: if e.ip_list then parse_rule_set(w, true) rule.rule_set = #rule_set rs_ format = "source"')]:
        util = work/f'util_{core}.lua'
        if os.environ.get('PASSWALL_UTILS'):
            shutil.copyfile(Path(os.environ['PASSWALL_UTILS'])/util.name, util)
        else:
            util.write_text('-- e.source tproxy ' + checks)
    provider = work/'xbox.yaml'

    def call(action='status', revision='', error=''):
        reply = json.loads(subprocess.check_output([*prefix, 'sh', base+'/script', action, revision, package]))
        assert reply['error'] == error, (action, error, reply)
        return reply

    def uci(*args):
        return subprocess.check_output([*prefix, 'uci', '-c', base, '-t', base+'/delta', *args], text=True).strip()

    def generate(addresses):
        subprocess.check_call([*prefix, 'sh', '-c', f'. "{base}/mihomo.sh"; RUNDIR="{base}"; RULE_DATA="{base}"; publish_mihomo "$1"', 'test', addresses])
        provider.write_bytes((work/'mihomo/selected.yaml').read_bytes())

    shutil.copyfile(data/'domains', work/'domains')
    for package, engine in [('passwall', 'Xray'), ('passwall', 'sing-box'),
                            ('passwall2', 'Xray'), ('passwall2', 'sing-box')]:
        config = work/package
        other = work/('passwall2' if package == 'passwall' else 'passwall')
        other.write_text('# unrelated instance\nconfig global\n')
        untouched = other.read_bytes()
        field = 'tcp_node' if package == 'passwall' and engine == 'Xray' else 'node'
        original = f"""# Keep this comment
config global
    option enabled '1'
    option {field} 'myshunt'
    option dns_mode 'tcp'
config nodes 'myshunt'
    option type '{engine}'
    option protocol '_shunt'
    option shunt_group 'games'
    option Reject '_blackhole'
    option default_node 'Proxy'
config nodes 'Proxy'
    option type 'Xray'
    option protocol 'vless'
config shunt_rules 'Reject'
    option group 'games'
    option domain_list 'full:blocked.test'
"""
        config.write_text(original)
        generate('192.168.1.2,192.168.1.3')
        if engine == 'sing-box':
            util = work/'util_sing-box.lua'
            code = util.read_text()
            util.write_text(code.replace('if e.ip_list then', 'if e.domain_list then'))
            call(error='ruleset')
            assert config.read_text() == original
            util.write_text(code)
        preview = call()
        assert preview['engine'] == engine.lower() and preview['sources'] == '192.168.1.2/32 192.168.1.3/32'
        assert config.read_text() == original
        (work/'init.fail').touch()
        call('apply', preview['revision'], 'restored')
        assert config.read_text() == original
        call('apply', preview['revision'])
        saved = config.read_bytes()
        assert saved.index(b"shunt_rules 'Reject'") < saved.index(b"shunt_rules 'XboxDownloadOW'")
        assert uci('get', f'{package}.myshunt.XboxDownloadOW') == '_direct'
        assert uci('get', f'{package}.myshunt.default_node') == 'Proxy'
        assert uci('get', f'{package}.myshunt.Reject') == '_blackhole'
        def get(key):
            return uci('get', f'{package}.XboxDownloadOW.' + key)
        assert [get(k) for k in ['inbound', 'network', 'port', 'group', 'source']] == ['tproxy', 'tcp', '80', 'games', preview['sources']]
        if engine == 'sing-box':
            config.write_bytes(saved.replace(b"type 'sing-box'", b"type 'Xray'"))
            assert call(error='changed')['managed']
            config.write_bytes(saved)
            assert 'domain_list' not in uci('show', f'{package}.XboxDownloadOW')
            filename = f"xbox_{package}_{get('xbox_rules')}.json"
            assert get('ip_list') == f'rule-set:local:{base}/history/{filename}\n0.0.0.0/32'
            rule_file = work/'history'/filename
            contents = rule_file.read_bytes()
            assert json.loads(contents) == {'version': 3, 'rules': [{'domain': preview['domains'].split()}]}
            rule_file.write_text('{}')
            call(error='conflict')
            assert rule_file.read_text() == '{}'
            rule_file.write_bytes(contents)
        else:
            patterns = [re.compile(s[len('regexp:'):]) for s in get('domain_list').splitlines()]
            assert all(any(r.search(d) for r in patterns) for d in preview['domains'].split())
            assert not any(r.search(d) for r in patterns for d in ['login.live.com', 'x.assets1.xboxlive.cn', 'assets1Axboxlive.cn'])
        active = call()
        assert active['managed']
        config.with_suffix('.bad').touch()
        call('remove', active['revision'], 'restored')
        config.with_suffix('.bad').unlink()
        assert config.read_bytes() == saved
        calls = (work/'init.calls').read_bytes()
        call('apply', active['revision'])
        assert (work/'init.calls').read_bytes() == calls
        assert config.read_bytes() == saved
        generate('192.168.1.3')
        call('apply', active['revision'], 'stale')
        call('apply', call()['revision'])
        assert get('source') == '192.168.1.3/32'
        if engine == 'sing-box':
            assert rule_file.read_bytes() == contents
            lines = provider.read_text().splitlines()
            provider.write_text('\n'.join(lines[:-1]) + '\n')
            (work/'init.fail').touch()
            call('apply', call()['revision'], 'restored')
            assert rule_file.read_bytes() == contents
            assert list((work/'history').iterdir()) == [rule_file]
            call('apply', call()['revision'])
            assert not rule_file.exists()
        generate('')
        call('remove', call(error='inactive')['revision'])
        assert config.read_text() == original
        if engine == 'sing-box':
            assert not list((work/'history').iterdir())
            # The previous implementation used the same domain_list section
            # as Xray. It must remain removable on migration failure.
            generate('192.168.1.2')
            config.write_text(original.replace("type 'sing-box'", "type 'Xray'"))
            call('apply', call()['revision'])
            legacy = config.read_text().replace("type 'Xray'", "type 'sing-box'", 1)
            config.write_text(legacy)
            assert 'regexp:' in legacy and call()['managed']
            (work/'init.fail').touch()
            call('apply', call()['revision'], 'restored')
            assert config.read_text() == legacy
            assert not list((work/'history').iterdir())
            call('apply', call()['revision'])
            assert 'rule-set:local:' in get('ip_list')
            call('remove', call()['revision'])
            assert config.read_text() == original
        config.write_bytes(saved.replace(b"port '80'", b"port '443'"))
        call(error='conflict')
        generate('192.168.1.3')
        config.write_text(original.replace("dns_mode 'tcp'", "dns_mode 'xray'"))
        call(error='dns' if engine == 'Xray' else '')
        config.write_text(original.replace("'_shunt'", "'vless'"))
        call(error='unsupported')
        if package == 'passwall2':
            config.write_text(original.replace('option node ', 'option tcp_node '))
            call(error='unsupported')
        config.write_text(original + 'invalid-uci\n')
        call(error='malformed')
        config.write_text(original.replace("enabled '1'", "enabled '0'"))
        call('apply', call()['revision'], 'stopped')
        config.write_text(original+"config shunt_rules 'XboxDownloadOW'\n")
        call(error='conflict')
        config.write_text(original)
        uci('set', f'{package}.myshunt.default_node=Other')
        call(error='busy')
        uci('revert', package)
        assert config.read_text() == original
        assert other.read_bytes() == untouched
        print('PASS:', package, engine, 'append, precedence, refresh, undo, conflicts and pending edits')
