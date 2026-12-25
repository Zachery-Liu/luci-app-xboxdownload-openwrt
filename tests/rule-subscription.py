"""Exercise the production verifier and rollback with local signed data and no router."""
from pathlib import Path
from tempfile import TemporaryDirectory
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
    run([sys.executable, '-I', 'rules/generate.py', tmp])
    run(['openssl', 'genrsa', '-out', root/'key', '2048'], stderr=subprocess.DEVNULL)
    run(['openssl', 'rsa', '-in', root/'key', '-pubout', '-out',
         data/'release-keys/xboxdownload-openwrt-release.pem'], stderr=subprocess.DEVNULL)
    (data/'rules.awk').write_bytes((source/'rules.awk').read_bytes())
    script = (source/'common.sh').read_text()+'\n'+(source/'subscription.sh').read_text().split('active=0 previous=0 high=0',1)[1].split('mkdir -p "$RUNDIR" && chmod',1)[0]
    script = script.replace('/etc/xboxdownload_openwrt', str(root/'history')).replace('/usr/share/xboxdownload_openwrt', str(data)).replace('/var/run/xboxdownload_openwrt',str(root/'run')).replace('/var/lock/',tmp+'/')
    script += '''
flock() { :; }
download_rule() { cp "$UPDATE_HISTORY/../$1" "$work/$1"; }
restart_and_wait() { [ ! -f "$RUNDIR/fail" ] || { rm "$RUNDIR/fail"; return 1; }; }
transaction "$1"
'''
    (root/'test.sh').write_text(script)
    payload = (root/'payload').read_text()

    def sign(v, text=payload):
        (root/'rules.txt').write_text(f'xbox-rules-v1 {v}\n'+text)
        run(['openssl', 'dgst', '-sha256', '-sign', root/'key', '-out', root/'rules.sig', root/'rules.txt'])

    def check(action, code, version):
        rc = subprocess.call(['sh', root/'test.sh', action])
        assert rc == code, (rc, code, action)
        assert (store/'selection').read_text().split()[0] == str(version)

    sign(100)
    check('sync',0,100)
    for name in ('domains','cdn-hosts'):
        assert (store/'v100'/name).read_bytes() == (source/name).read_bytes()
    check('sync',0,100)
    (root/'rules.sig').write_bytes(b'invalid')
    check('sync',5,100)
    sign(101,payload.replace('C ps_ip ', 'C forbidden '))
    check('sync',5,100)
    sign(101)
    (root/'run/instance').write_text('running')
    (root/'run/fail').touch()
    check('sync',6,100)
    check('sync',0,101)
    check('rollback',0,100)
    sign(99)
    check('sync',8,100)
    check('builtin',0,0)
    print('PASS: signed updates, unchanged data, invalid signature/schema, restart failure, rollback and downgrade rejection')
