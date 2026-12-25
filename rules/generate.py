"""Build a deterministic, signed-channel payload from reviewed main-branch data only."""
from pathlib import Path
from urllib.parse import urlsplit
import runpy
import re
import sys

root = Path(__file__).resolve().parents[1]
data = root/'package/root/usr/share/xboxdownload_openwrt'
probe = runpy.run_path(str(root/'tests/check-upstreams.py'))
rpc = probe['RPC'].read_text()
out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
lines = []
direct = set()
for row in (data/'domains').read_text().splitlines():
    host, target = row.split()
    lines.append(f'R {host} {target}')
    if target.endswith('.xboxlive.cn'):
        direct.add(target)
for row in (data/'cdn-hosts').read_text().splitlines():
    lines.append('C ' + row)
paths = dict((key, urlsplit(url).path) for key, url, _ in probe['static_samples'](rpc))
for name, key in zip(('default','halo','forza','gears'), ('main-4','main-1','main-2','main-3')):
    lines.append('S main-' + name + ' ' + paths[key])
for name in ('legacy','global','ps','ns','ea'):
    lines.append('S '+name+' '+paths[name+'-1'])
app, = re.findall(r'GetAppPackage\?WuCategoryId=([0-9a-f-]+)', rpc)
lines.append('S app '+app)
(out/'payload').write_text('\n'.join(lines)+'\n')
(out/'xbox-direct.txt').write_text(''.join(h+'\n' for h in sorted(direct)))
