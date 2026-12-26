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
    script = script.replace('/usr/share/xboxdownload_openwrt/', base+'/').replace('/etc/config/passwall', base+'/passwall')
    script = script.replace('/usr/lib/lua/luci/passwall', base).replace('provider=$RUNDIR/mihomo/xbox.yaml', 'provider='+base+'/xbox.yaml')
    script = script.replace('uci -q changes passwall', f'uci -c "{base}" -t "{base}/delta" -q changes passwall')
    script = script.replace('exec 8>"$SERVICE_LOCK"', f'exec 8>"{base}/lock"')
    if not root and not shutil.which('flock'):
        script = script.replace('flock -n -x 8 || reply busy', ':')
    (work/'script').write_text(script)
    for f in ['common.sh', 'mihomo.sh']:
        shutil.copyfile(data/f, work/f)
    (work/'delta').mkdir()
    for core, checks in [('xray', 'source = source e["network"] e["port"]'),
                         ('sing-box', 'rule.source_ip_cidr rule.network rule.port regexp:')]:
        util = work/f'util_{core}.lua'
        if os.environ.get('PASSWALL_UTILS'):
            shutil.copyfile(Path(os.environ['PASSWALL_UTILS'])/util.name, util)
        else:
            util.write_text('-- e.source tproxy ' + checks)
    config = work/'passwall'
    provider = work/'xbox.yaml'

    def call(action='status', revision='', error=''):
        reply = json.loads(subprocess.check_output([*prefix, 'sh', base+'/script', action, revision]))
        assert reply['error'] == error, (action, error, reply)
        return reply

    def uci(*args):
        return subprocess.check_output([*prefix, 'uci', '-c', base, '-t', base+'/delta', *args], text=True).strip()

    def generate(addresses):
        subprocess.check_call([*prefix, 'sh', '-c', f'. "{base}/mihomo.sh"; RUNDIR="{base}"; RULE_DATA="{base}"; publish_mihomo "$1"', 'test', addresses])
        provider.write_bytes((work/'mihomo/xbox.yaml').read_bytes())

    shutil.copyfile(data/'domains', work/'domains')
    for engine, field in [('Xray', 'tcp_node'), ('sing-box', 'node')]:
        original = f"""# Keep this comment
config global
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
        preview = call()
        assert preview['engine'] == engine.lower() and preview['sources'] == '192.168.1.2/32 192.168.1.3/32'
        assert config.read_text() == original
        call('apply', preview['revision'])
        saved = config.read_bytes()
        assert saved.index(b"shunt_rules 'Reject'") < saved.index(b"shunt_rules 'XboxDownloadOW'")
        assert uci('get', 'passwall.myshunt.XboxDownloadOW') == '_direct'
        assert uci('get', 'passwall.myshunt.default_node') == 'Proxy'
        assert uci('get', 'passwall.myshunt.Reject') == '_blackhole'
        def get(key):
            return uci('get', 'passwall.XboxDownloadOW.' + key)
        assert [get(k) for k in ['inbound', 'network', 'port', 'group', 'source']] == ['tproxy', 'tcp', '80', 'games', preview['sources']]
        patterns = [re.compile(s[len('regexp:'):]) for s in get('domain_list').splitlines()]
        assert all(any(r.search(d) for r in patterns) for d in preview['domains'].split())
        assert not any(r.search(d) for r in patterns for d in ['login.live.com', 'x.assets1.xboxlive.cn', 'assets1Axboxlive.cn'])
        active = call()
        assert active['managed']
        call('apply', active['revision'])
        assert config.read_bytes() == saved
        generate('192.168.1.3')
        call('apply', active['revision'], 'stale')
        call('apply', call()['revision'])
        assert get('source') == '192.168.1.3/32'
        generate('')
        call('remove', call(error='inactive')['revision'])
        assert config.read_text() == original
        config.write_bytes(saved.replace(b"port '80'", b"port '443'"))
        call(error='conflict')
        generate('192.168.1.3')
        config.write_text(original.replace("dns_mode 'tcp'", "dns_mode 'xray'"))
        call(error='dns')
        config.write_text(original.replace("'_shunt'", "'vless'"))
        call(error='unsupported')
        config.write_text(original+"config shunt_rules 'XboxDownloadOW'\n")
        call(error='conflict')
        config.write_text(original)
        uci('set', 'passwall.myshunt.default_node=Other')
        call(error='busy')
        uci('revert', 'passwall')
        assert config.read_text() == original
        print('PASS:', engine, 'PassWall append, precedence, refresh, undo, conflicts and pending edits')
