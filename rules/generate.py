"""Build a deterministic, signed-channel payload from reviewed main-branch data only.

v3 adds A records for accelerator detection (id, process, literal table prefix
and comma-separated suffixes around a device IPv4 address).
v2 uses B for blocked Xbox hosts, V for SRV query/target/port and S for
sample host/path pairs (the Store still uses its category ID). A backup host
in domains redirects, one in blocked resolves to zero, and omission lets DNS
use its upstream. Keep samples-v1 pinned to hosts built into legacy clients.
"""
from pathlib import Path
import sys

root = Path(__file__).resolve().parents[1]
data = root/'package/root/usr/share/xboxdownload_openwrt'
schema = sys.argv[2] if len(sys.argv) > 2 else 'v3'
if schema not in ('v1', 'v2', 'v3'):
    sys.exit('Expected v1, v2 or v3')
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
if schema != 'v1':
    for row in (data/'blocked').read_text().splitlines():
        lines.append(f'B {row} 0.0.0.0')
    for row in (data/'srv').read_text().splitlines():
        lines.append('V ' + row)
    for row in (data/'samples').read_text().splitlines():
        lines.append('S ' + row)
else:
    # Old clients pin their hosts in rpcd. Keep their matching paths intact.
    for row in (data/'samples-v1').read_text().splitlines():
        key, address = row.split()
        if key.startswith('main2-') or key == 'legacy2':
            continue
        value = address if key == 'app' else '/' + address.split('/', 1)[1]
        lines.append(f'S {key} {value}')
if schema == 'v3':
    for row in (data/'accelerators').read_text().splitlines():
        lines.append('A ' + row)
(out/'payload').write_text('\n'.join(lines)+'\n')
(out/'xbox-direct.txt').write_text(''.join(h+'\n' for h in sorted(direct)))
