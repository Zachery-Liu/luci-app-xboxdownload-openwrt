"""Isolated live-core tests. Set MIHOMO to the executable and put ucode on PATH."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import urllib.request

source = Path('package/root/usr/share/xboxdownload_openwrt').resolve()
binary = Path(os.environ['MIHOMO']).resolve()
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp).resolve()
    for core in ('openclash', 'nikki'):
        home = root/core
        home.mkdir()
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        def api(route):
            req = urllib.request.Request(f'http://127.0.0.1:{port}/{route}', headers={'Authorization':'Bearer local-test'})
            return json.load(opener.open(req, timeout=3))
        def rules():
            return [(r['type'], r['payload'], r['proxy']) for r in api('rules')['rules']]
        profile = home/'config.yaml'
        config = f'''external-controller: 127.0.0.1:{port}
secret: local-test
mode: rule
log-level: warning
rule-providers:
  Other:
    type: inline
    behavior: classical
    payload:
      - DOMAIN,other.example
rules:
  - DOMAIN,deny.example,REJECT
  - RULE-SET,Other,DIRECT
  - MATCH,REJECT
'''
        if core == 'nikki':
            config = config.split('rule-providers:')[0] + 'rules:\n- DOMAIN,deny.example,REJECT\n- MATCH,REJECT\n'
        if core == 'nikki':
            config = config.replace('secret: local-test', "secret: 'local-test'")
        profile.write_text(config)
        proc = root/"proc"/("1" if core == "openclash" else "2")
        proc.mkdir(parents=True)
        (proc/'exe').symlink_to(binary)
        (proc/'environ').write_bytes(b'TEST=0\0SAFE_PATHS=/usr/share/openclash:/etc/ssl\0')
        (proc/'cwd').symlink_to(home)
        (proc/'comm').write_text('mihomo\n')
        (proc/'cmdline').write_bytes(('mihomo\0-d\0'+str(home)+'\0').encode())
        script = (source/'mihomo.sh').read_text() + '\n' + (source/'mihomo-auto.sh').read_text()
        script = script.replace('/etc/openclash/clash','"$BIN"').replace('/usr/bin/mihomo','"$BIN"')
        script = script.replace('/etc/openclash',str(root/'openclash')).replace('/etc/nikki/run',str(root/'nikki'))
        script = script.replace('/proc/', str(root/'proc')+'/')
        script += '''
DATA=$1
RULE_DATA=$1
BIN=$2
RUNDIR=$3
UPDATE_HISTORY=$3/history
# Darwin has no Linux procfs listener table. Use a synthetic one.
shift 3
publish_mihomo 192.168.1.2 || exit 90
if [ "$3" = fail ]; then
    eval "$(sed -n '/^mh_verify() {/,/^}/p' "$0" | sed 's/^mh_verify/mh_readback/')"
    mh_verify() {
        if [ "$loading" = 1 ] && [ ! -f "$work/fault" ]; then touch "$work/fault"; return 1; fi
        mh_readback "$@"
    }
fi
mh_transaction "$1" "$2"
'''
        test = root/'test.sh'
        test.write_text(script)
        net = root/'proc/net'
        net.mkdir(exist_ok=True)
        (net/'tcp').write_text(f'0: 0100007F:{port:04X} 00000000:0000 0A 0 0 0 0 0 456\n')
        (net/'tcp6').touch()
        (proc/'fd').mkdir()
        (proc/'fd/5').symlink_to('socket:[456]')
        def call(action, code=0, fault=''):
            r = subprocess.run(['sh',test,source,binary,home,core,action,fault],capture_output=True,text=True,timeout=25)
            assert r.returncode == code, (action, r.returncode, r.stdout, r.stderr)
            assert not list(home.glob('.xbox-*')) and not list((home/'mihomo').glob('.txn.*'))
        running = subprocess.Popen([binary,'-d',home], stdout=subprocess.DEVNULL)
        try:
            for _ in range(60):
                try:
                    initial = rules()
                    break
                except OSError:
                    time.sleep(.1)
            else:
                raise RuntimeError('controller unavailable')
            provider = home/'xboxdownload_openwrt.yaml'
            flag = home/'history'/('mihomo-'+core)
            (proc/'fd/5').unlink()
            call('on', 13)
            assert not provider.exists() and rules() == initial
            (proc/'fd/5').symlink_to('socket:[456]')
            call('on', 11, 'fail')
            assert rules() == initial and not provider.exists() and not flag.exists()
            call('on')
            expected = initial[:-1] + [('RuleSet','XboxDownloadOW','DIRECT'), initial[-1]]
            assert rules() == expected and flag.exists()
            saved = provider.read_bytes()
            call('check')
            running.terminate()
            running.wait(timeout=5)
            running = subprocess.Popen([binary,'-d',home], stdout=subprocess.DEVNULL)
            for _ in range(60):
                try:
                    assert rules() == initial
                    break
                except OSError:
                    time.sleep(.1)
            else:
                raise RuntimeError('restart failed')
            call('check')
            assert rules() == expected
            profile.write_text(config.replace('deny.example', 'different.example'))
            call('off', 10)
            assert rules() == expected and provider.read_bytes() == saved and flag.exists()
            profile.write_text(config)
            call('off', 11, 'fail')
            assert rules() == expected and saved == provider.read_bytes() and flag.exists()
            call('off')
            assert rules() == initial and not flag.exists()
            assert profile.read_text() == config
            profile.write_text(config + 'mixed-port: invalid\n')
            call('on',10)
            assert rules() == initial and not flag.exists()
            profile.write_text(config)
            provider.write_text('other file')
            call('on',10)
            assert provider.read_text() == 'other file'
            print('PASS:', core, 'enable, restart, drift, disable, verification failure rollback, invalid profile and ownership')
        finally:
            running.terminate()
            running.wait(timeout=5)
