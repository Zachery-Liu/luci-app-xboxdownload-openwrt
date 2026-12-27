"""Test the generated provider, ownership checks and custom process paths offline."""
from pathlib import Path
import subprocess
import tempfile

source = Path('package/root/usr/share/xboxdownload_openwrt')
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    home = root/'etc/openclash'
    home.mkdir(parents=True)
    provider = root/'run/mihomo/selected.yaml'
    mirror = home/'xboxdownload_openwrt.yaml'
    script = (source/'common.sh').read_text().replace('. "$DATA/mihomo.sh"', ':')
    script += '\n' + (source/'mihomo.sh').read_text().replace('/proc/', tmp+'/proc/')
    script = script.replace('/etc/openclash', str(home)).replace('/etc/nikki/run', tmp+'/nikki')
    script += '''
RUNDIR=$1/run
UPDATE_HISTORY=$1/history
RULE_DATA=$1
shift
json_add_object() { :; }
json_close_object() { :; }
json_add_string() { printf '%s=%s\\n' "$1" "$2"; }
"$@"
'''
    (root/'test.sh').write_text(script)

    def call(*args, ok=True):
        result = subprocess.run(['sh', root/'test.sh', root, *args], capture_output=True, text=True)
        assert (result.returncode == 0) == ok, (args, result.stderr)
        return result.stdout

    domains = root/'domains'
    domains.write_bytes((source/'domains').read_bytes())
    call('refresh_mihomo')
    inactive = provider.read_bytes()
    assert b'NETWORK,UDP' in inactive and b'SRC-IP' not in inactive
    call('refresh_mihomo', '192.168.1.2,192.168.1.3')
    assert not mirror.exists()
    manual = root/'run/mihomo/xbox.yaml'
    assert manual.read_bytes() == inactive
    call('mirror_mihomo', 'manual', 'on')
    assert manual.read_bytes() == provider.read_bytes()
    call('mirror_mihomo', 'manual', 'off')
    assert manual.read_bytes() == inactive
    lines = provider.read_text().splitlines()
    targets = {r.split()[1] for r in domains.read_text().splitlines() if r.endswith('.xboxlive.cn')}
    assert len(lines) == 1 + 2 * len(targets)
    assert set(lines[1:]) == {
        f'  - "AND,((SRC-IP-CIDR,192.168.1.{i}/32),(NETWORK,TCP),(DST-PORT,80),(DOMAIN,{host}))"'
        for i in [2, 3] for host in targets}
    call('mirror_mihomo', 'openclash', 'on')
    assert mirror.read_bytes().endswith(provider.read_bytes())
    original = mirror.read_bytes()
    for malformed in ['payload: [', 'payload:\n  - "BAD,token"', 'payload:', '\n'.join(lines[:-1]),
                      '\n'.join(lines).replace('/32', '/0'), '\n'.join(lines).replace('TCP', 'UDP'),
                      '\n'.join(lines).replace('80', '443'), '\n'.join(lines).replace('assets1.xboxlive.cn', 'login.live.com')]:
        provider.write_text(malformed)
        call('mirror_mihomo', 'openclash', 'on', ok=False)
        assert mirror.read_bytes() == original

    call('refresh_mihomo', '192.168.1.3')
    assert '192.168.1.2' not in mirror.read_text()
    domains.write_text('a d2.xboxlive.cn\nb login.live.com\n')
    call('refresh_mihomo', '192.168.1.3')
    assert 'DOMAIN,d2.xboxlive.cn' in mirror.read_text() and 'login' not in mirror.read_text()
    call('refresh_mihomo')
    assert mirror.read_bytes().endswith(inactive)
    call('mirror_mihomo', 'openclash', 'off')
    call('refresh_mihomo', '192.168.1.3')
    assert mirror.read_bytes().endswith(inactive)
    call('mirror_mihomo', '../../tmp', 'on', ok=False)
    mirror.write_text('user file')
    call('mirror_mihomo', 'openclash', 'on', ok=False)
    call('refresh_mihomo')
    assert mirror.read_text() == 'user file'
    mirror.unlink()
    mirror.symlink_to(domains)
    call('mirror_mihomo', 'openclash', 'on', ok=False)
    call('publish_mihomo', '192.168.1.1/0', ok=False)
    proc = root/'proc/111'
    proc.mkdir(parents=True)
    (proc/'comm').write_text('mihomo\n')
    (proc/'exe').symlink_to('/opt/bin/mihomo')
    (proc/'cwd').symlink_to('/srv')
    for args, home_path, config in [
        (['-d', 'core', '-f', 'custom path/my.yaml'], '/srv/core', '/srv/custom path/my.yaml'),
        (['--d=/opt/core/', '--f=/tmp/active.yaml'], '/opt/core', '/tmp/active.yaml'),
        (['-d', '/etc/nikki/run'], '/etc/nikki/run', '/etc/nikki/run/config.yaml'),
        (['-d', '/tmp/runtime', '-config', 'hidden'], '/tmp/runtime', ''),
        (['-f', '/tmp/other.yaml'], '', '/tmp/other.yaml'),
        (['-d', '/tmp/my data', '-f', '/tmp/configs/my profile.yaml'], '/tmp/my data', '/tmp/configs/my profile.yaml'),
    ]:
        (proc/'cmdline').write_bytes(('\0'.join(['mihomo', '-secret', 'hidden'] + args) + '\0').encode())
        result = call('mihomo_instances')
        assert 'hidden' not in result and f'home={home_path}\n' in result and f'config={config}\n' in result, result
print('PASS: Mihomo file lifecycle, exact rules, custom config paths and ownership')
