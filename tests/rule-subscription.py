"""Exercise the production verifier and rollback with local signed data and no router."""
from pathlib import Path
from tempfile import TemporaryDirectory
import json
import os
import subprocess
import sys

source = Path('package/root/usr/share/xboxdownload_openwrt')
run = subprocess.check_call
with TemporaryDirectory() as tmp:
    root = Path(tmp)
    data = root/'data'
    store = root/'history/rules'
    (data/'release-keys').mkdir(parents=True)
    (root/'run').mkdir()
    run([sys.executable, '-I', 'rules/generate.py', tmp, 'v1'])
    legacy = (root/'payload').read_text()
    run([sys.executable, '-I', 'rules/generate.py', tmp, 'v2'])
    run(['openssl', 'genrsa', '-out', root/'key', '2048'], stderr=subprocess.DEVNULL)
    run(['openssl', 'rsa', '-in', root/'key', '-pubout', '-out',
         data/'release-keys/xboxdownload-openwrt-release.pem'], stderr=subprocess.DEVNULL)
    for name in ('rules.awk', 'samples', 'samples-v1', 'srv', 'domains', 'cdn-hosts', 'blocked', 'accelerators'):
        (data/name).write_bytes((source/name).read_bytes())
    subscription = (source/'subscription.sh').read_text()
    def sandbox(text):
        return (text.replace('/etc/xboxdownload_openwrt', str(root/'history'))
                    .replace('/usr/share/xboxdownload_openwrt', str(data))
                    .replace('/var/run/xboxdownload_openwrt', str(root/'run'))
                    .replace('/var/lock/', tmp+'/'))

    common = sandbox((source/'common.sh').read_text())
    script = common+'\n'+sandbox(subscription[subscription.index('active=0 previous=0 high=0'):])
    script = script.replace('/etc/crontabs', str(root/'crontabs')).replace('/etc/init.d/cron', 'true')
    script, main = script.split('mkdir -p "$RUNDIR" && chmod', 1)
    script += '''
flock() { [ ! -f "$RUNDIR/locked" ]; }
date() {
    if [ "$1" = "+%s %H %H%M %Y-%m-%d" ]; then echo "$TEST_TIME"
    elif [ "$1" = "-d" ] && [ "$(uname)" = Darwin ]; then command date -r "${2#@}" "$3"
    else command date "$@"; fi
}
download_rule() { cp "$UPDATE_HISTORY/../$1" "$work/$1"; }
restart_and_wait() { [ ! -f "$RUNDIR/fail" ] || { rm "$RUNDIR/fail"; return 1; }; }
case "$1" in status|migrate|start) ;; *) transaction "$1"; exit $? ;; esac
''' + 'mkdir -p "$RUNDIR" && chmod' + main
    (root/'test.sh').write_text(script)
    payload = (root/'payload').read_text()
    run([sys.executable, '-I', 'rules/generate.py', tmp, 'v3'])
    current = (root/'payload').read_text()
    profile = (data/'accelerators').read_text()
    assert current == payload + 'A ' + profile
    assert not any(line.startswith('A ') for line in (legacy + payload).splitlines())

    def detect(tables, clients=''):
        result = subprocess.check_output(['sh', root/'detect.sh', tables, clients], text=True)
        return result.split(' ', 1)

    (root/'detect.sh').write_text(common + '''
nft() { echo "$fixture"; }
pidof() { echo "$1" > "$RUNDIR/process"; }
fixture=$1
uu_running || exit 1
printf '%s ' "$(cat "$RUNDIR/process")"
uu_devices "$2"
''')
    _, process, prefix, suffixes = profile.split()
    table = f'table ip {prefix}192.0.2.2{suffixes.split(",")[0]}'
    assert detect(table) == [process, '192.0.2.2']
    ns_sample = 'ctest-dl.p01.lp1.ctest.srv.nintendo.net/100m'
    srv_queries = ('assets-srvs.xboxlive.com', 'assets-srvs-net.trafficmanager.net',
                   'assets-srvs-apac.delivery.microsoft.com', 'assets-srvs-na.delivery.microsoft.com')
    backups = ('5.xb.delivery.microsoft.com', 'assets1.xboxlive.com.edgesuite.net',
               'cl-glcb907925.gcdn.co', 'fg.microsoft.map.fastly.net')

    # Run the actual DNS writer and probe against the selected generation.
    init = Path('package/root/etc/init.d/xboxdownload_openwrt').read_text()
    rpc = Path('package/root/usr/libexec/rpcd/xboxdownload_openwrt').read_text()
    runtime = (source/'common.sh').read_text()
    runtime += init[init.index('write_dns() {'):init.index('write_device_dns() (')]
    runtime += rpc[rpc.index('sample_table='):rpc.index('status() {')]
    runtime += rpc[rpc.index('static_sample() {'):rpc.index('case "$1:$2" in\n\tlist:')]
    runtime += '''
write_redirect_dns() { :; }
node_ip() { :; }
node_family_supported() { :; }
lock() { :; }
json_get_vars() { :; }
json_init() { :; }
json_add_int() { :; }
json_add_string() { :; }
json_dump() { :; }
ping_metrics() { :; }
curl() { echo "$*" >&2; echo '206|93.184.216.20|0.01|100|100|0'; }
lan_ip=192.168.1.1
mode=$1
global_ip=$2
write_dns
group=ns ip=93.184.216.20 sample=1
probe
static_sample main2 halo
static_sample legacy2
'''
    (root/'runtime.sh').write_text(sandbox(runtime))

    def settings(mode='redirect', ip=''):
        result = subprocess.run(['sh', root/'runtime.sh', mode, ip], text=True, capture_output=True, check=True)
        return result.stdout, result.stderr

    def sign(v, text=payload, schema='v2'):
        (root/'rules.txt').write_text(f'xbox-rules-{schema} {v}\n'+text)
        run(['openssl', 'dgst', '-sha256', '-sign', root/'key', '-out', root/'rules.sig', root/'rules.txt'])

    def check(action, code, version):
        rc = subprocess.call(['sh', root/'test.sh', action])
        assert rc == code, (rc, code, action)
        assert (store/'selection').read_text().split()[0] == str(version)

    sign(100, legacy.replace('S ns /30m', 'S ns /old-file'), 'v1')
    check('sync',0,100)
    assert detect(table) == [process, '192.0.2.2']
    dns, request = settings()
    assert 'srv-host=assets-srvs-net.trafficmanager.net,assets1.xboxlive.cn,80,0,0' in dns
    assert 'http://ctest-dl-lp1.cdn.nintendo.net/old-file' in request
    assert 'assets2.xboxlive.cn/8/' in dns and 'dlassets2.xboxlive.cn/public/' in dns
    stamp = store/'updated-at'
    assert stamp.read_text().strip().isdigit()
    stamp.write_text('1704067200\n')

    def report(now='1704081599 03 0359 2024-01-01'):
        env = dict(os.environ, TZ='UTC', TEST_TIME=now)
        return json.loads(subprocess.check_output(['sh', root/'test.sh', 'status'], env=env))

    assert report()['version_label'] == 'v1970.01.01-080140'
    assert report()['last_update'] == '2024-01-01 00:00'
    cron = root/'crontabs/root'
    cron.parent.mkdir()
    other = '17 4 * * * /bin/other\n'
    job = f'4 * * * /bin/sh {data}/subscription.sh daily # xboxdownload-rules\n'
    cron.write_text(other + '17 ' + job + '0 ' + job)
    check('migrate',0,100)
    assert cron.read_text() == other + '0 ' + job
    assert report()['next_check'] == '2024-01-01 04:00'
    assert report('1704081600 04 0400 2024-01-01')['next_check'] == '2024-01-02 04:00'
    check('off',0,100)
    check('migrate',0,100)
    assert cron.read_text() == other
    assert report()['auto'] == 0 and report()['next_check'] == ''
    check('on',0,100)
    assert cron.read_text() == other + '0 ' + job
    assert report()['auto'] == 1
    lock = root/'run/locked'
    lock.touch()
    rejected = json.loads(subprocess.check_output(['sh', root/'test.sh', 'start', 'off'],
                                                 env=dict(os.environ, TEST_TIME='1704081599 03 0359 2024-01-01')))
    assert rejected['busy'] == 1 and rejected['code'] == 10 and rejected['auto'] == 1
    lock.unlink()
    assert report()['code'] == 0 and report()['auto'] == 1
    for name in ('domains','cdn-hosts'):
        assert (store/'v100'/name).read_bytes() == (source/name).read_bytes()
    check('sync',0,100)
    (root/'rules.sig').write_bytes(b'invalid')
    check('sync',5,100)
    sign(101,payload.replace('C ps_ip ', 'C forbidden '))
    check('sync',5,100)
    for broken in (
        payload.replace(f'S ns {ns_sample}', 'S ns /100m'),
        payload.replace(f'S ns {ns_sample}', 'S ns gst.prod.dl.playstation.net/100m'),
        payload.replace(f'S ns {ns_sample}', 'S ns ctest-dl.p01.lp1.ctest.srv.nintendo.net/../100m'),
        payload + 'B 5.xb.delivery.microsoft.com 0.0.0.0\n',
        payload + 'B login.live.com 0.0.0.0\n',
        payload.replace('assets1.xboxlive.cn 80', 'assets1.xboxlive.cn 65536'),
        payload.replace('assets1.xboxlive.cn 80', 'login.live.com 80'),
        payload.replace('V assets-srvs.xboxlive.com assets1.xboxlive.cn 80\n', ''),
        legacy,
    ):
        sign(101, broken)
        check('sync',5,100)
    sign(101)
    (root/'run/instance').write_text('running')
    (root/'run/fail').touch()
    check('sync',6,100)
    assert stamp.read_text() == '1704067200\n'
    check('sync',0,101)
    for name in ('domains', 'cdn-hosts', 'samples', 'srv', 'blocked'):
        assert (store/'v101'/name).read_bytes() == (source/name).read_bytes()
    check('sync',0,101)
    assert stamp.read_text() != '1704067200\n'
    check('rollback',0,100)
    assert 'http://ctest-dl-lp1.cdn.nintendo.net/old-file' in settings()[1]
    check('rollback',0,101)
    sign(99)
    check('sync',8,101)
    # Exercise a future policy without changing the shipped redirects.
    backup = backups[0]
    changed = payload.replace(f'R {backup} assets2.xboxlive.cn', f'B {backup} 0.0.0.0')
    changed = changed.replace('assets1.xboxlive.cn 80', 'assets2.xboxlive.cn 8080')
    changed = changed.replace(ns_sample, 'ctest-dl-lp1.cdn.nintendo.net/30m')
    sign(102, changed)
    check('sync',0,102)
    dns, request = settings()
    assert f'address=/{backup}/0.0.0.0\nlocal=/{backup}/' in dns
    assert 'srv-host=assets-srvs-net.trafficmanager.net,assets2.xboxlive.cn,8080,0,0' in dns
    assert '--resolve ctest-dl-lp1.cdn.nintendo.net:80:93.184.216.20' in request
    assert 'http://ctest-dl-lp1.cdn.nintendo.net/30m' in request
    dns, _ = settings('dns')
    assert 'srv-host=' not in dns and backup not in dns
    dns, _ = settings('dns', '93.184.216.30')
    assert 'srv-host=' in dns and backup in dns
    check('rollback',0,101)
    dns, request = settings()
    assert 'address=/' not in dns
    assert {line for line in dns.splitlines() if line.startswith('srv-host=')} == {
        f'srv-host={host},assets1.xboxlive.cn,80,0,0' for host in srv_queries
    }
    assert '--resolve ctest-dl.p01.lp1.ctest.srv.nintendo.net:80:93.184.216.20' in request
    assert f'http://{ns_sample}' in request
    assert '--range 0-1048575 --max-filesize 1048576' in request
    redirects = dict(row.split() for row in (store/'v101/domains').read_text().splitlines())
    selected = (root/'run/redirect-domains.25353').read_text().splitlines()
    for host in backups:
        assert host in selected and redirects[host] == 'assets2.xboxlive.cn'
    check('builtin',0,0)
    assert settings() == (dns, request)
    assert report()['version_label'] == ''
    check('rollback',0,101)
    assert detect(table) == [process, '192.0.2.2']
    for invalid in ('', 'A ' + profile + 'A ' + profile,
                    'A unknown example GAME_ACCOUNT_ _route\n',
                    'A uu -x GAME_ACCOUNT_ _route\n',
                    'A uu plugin;id GAME_ACCOUNT_ _route\n',
                    'A uu plugin .* _route\n',
                    'A uu plugin GAME_ACCOUNT_ _route,_route\n',
                    'A uu plugin GAME_ACCOUNT_ _route,.*\n'):
        sign(103, payload + invalid, 'v3')
        check('sync',5,101)
    sign(103, current, 'v2')
    check('sync',5,101)
    sign(103, current, 'v3')
    check('sync',0,103)
    assert (store/'v103/accelerators').read_text() == profile
    check('sync',0,103)
    # Same download policy, new accelerator process and table names.
    updated = payload + 'A uu testplugin GAME_ACCOUNT_ _route,_dns\n'
    sign(104, updated, 'v3')
    (root/'rules.txt').write_text((root/'rules.txt').read_text().replace('testplugin', 'tampered'))
    check('sync',5,103)
    sign(104, updated, 'v3')
    (root/'run/fail').touch()
    check('sync',6,103)
    assert detect(table) == [process, '192.0.2.2']
    check('sync',0,104)
    tables = '''table ip GAME_ACCOUNT_192.0.2.20_route
table ip GAME_ACCOUNT_192.0.2.2_dns
table ip6 GAME_ACCOUNT_192.0.2.2_route
table ip GAME_ACCOUNT_192.0.2.3_route_extra
table ip GAME_ACCOUNT_192.0.2.999_dns
table ip GAME_ACCOUNT_192.0.2.04_dns
table ip OTHER_GAME_ACCOUNT_192.0.2.5_dns'''
    assert detect(tables) == ['testplugin', '192.0.2.20,192.0.2.2']
    assert detect(tables, '192.0.2.2') == ['testplugin', '192.0.2.2']
    assert detect(tables, '192.0.2.3') == ['testplugin', '']
    assert settings() == (dns, request)
    check('rollback',0,103)
    assert detect(table) == [process, '192.0.2.2']
    # The RPC sample initializer and DNS writer must agree when a generation is damaged.
    header = store/'v103/rules.txt'
    header.unlink()
    builtin = settings()
    assert report()['damaged'] == 1
    for text in ('', 'xbox-rules-v2 104\n', 'invalid 103\n'):
        header.write_text(text)
        assert settings() == builtin
        assert report()['damaged'] == 1
    check('builtin',0,0)
    assert settings() == builtin
    assert report()['damaged'] == 0
    assert (store/'selection').read_text().split()[2] == '104'
    check('rollback',5,0)
    assert detect(table) == [process, '192.0.2.2']
    print('PASS: signed v1/v2/v3 updates, DNS, SRV, samples, accelerator detection, rejection and rollback')
