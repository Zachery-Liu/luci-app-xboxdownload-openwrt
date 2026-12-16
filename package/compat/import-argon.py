"""Rebuild vendor/cascade.css from the local Argon 3.2.2 IPK listed in NOTICE."""

import base64
import hashlib
import re
import sys
import tarfile
from pathlib import Path

root = Path(__file__).resolve().parent
package = Path(sys.argv[1])
digest = hashlib.sha256(package.read_bytes()).hexdigest()
if f'{digest}  luci-theme-argon_3.2.2_all.ipk' not in (root / 'NOTICE').read_text():
    sys.exit('Unexpected Argon IPK checksum')

with tarfile.open(package) as ipk, tarfile.open(fileobj=ipk.extractfile('./data.tar.gz')) as assets:
    def read(name):
        return assets.extractfile('./www/luci-static/argon/' + name).read()

    def inline_icon(match):
        name = match[1]
        if not name.startswith('icon/'):
            return 'none'
        icon = base64.b64encode(read(name)).decode('ascii')
        return f'url(data:image/svg+xml;base64,{icon})'

    css = '\n'.join(read(f'css/{name}.css').decode() for name in ('base', 'admin'))
    css = re.sub(r'@font-face\s*\{[^}]+\}', '', css)
    css = re.sub(r"""url\(['"]?\.\./([^)'"]+)['"]?\)""", inline_icon, css)

if '@import' in css or re.search(r"""url\((?!['"]?data:)""", css):
    sys.exit('Unexpected external resource in Argon CSS')

header = '/* Argon 3.2.2 / jerrykuku / Apache-2.0. Adapted for embedded LuCI, omitting fonts and background images. */'
stylesheet = '\n'.join(line.strip() for line in css.splitlines())
(root / 'vendor/cascade.css').write_text(header + '\n' + stylesheet, encoding='utf-8')
