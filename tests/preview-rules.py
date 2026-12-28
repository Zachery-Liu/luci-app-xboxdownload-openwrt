"""Compare a read-only XboxDownload checkout with this plugin. Never publish rules."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import subprocess
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
DATA = ROOT / 'package/root/usr/share/xboxdownload_openwrt'
HOST = r'[a-z0-9-]+(?:\.[a-z0-9-]+)+'


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read(root, path):
    file = root / path
    require(root.resolve() in file.resolve().parents and file.stat().st_size < 2**20, path)
    return file.read_text(encoding='utf-8-sig')


def domain(value):
    require(re.fullmatch(HOST, value) and len(value) <= 253
            and all(len(label) <= 63 and not label.startswith('-') and not label.endswith('-')
                    for label in value.split('.')), 'Unsupported domain format')
    return value


def dns_groups(source):
    block = source.split('HostRules = new()', 1)[1].split('};', 1)[0]
    groups = {}
    pattern = (r'\["(\w+)"\]\s*=\s*\(\s*"[^"]+",\s*'
               r'\[([^\]]*)\],\s*\[([^\]]*)\],\s*\[([^\]]*)\]\s*\)')
    for name, *parts in re.findall(pattern, block):
        require(name not in groups, 'Duplicate host group')
        groups[name] = {}
        for kind, part in zip(('Hosts', 'Redirects', 'Blacklist'), parts):
            items = json.loads('[' + part + ']')
            require(len(set(items)) == len(items), 'Duplicate domain')
            groups[name][kind] = [domain(x) for x in items]
    require(len(groups) == block.count('["') and len(groups) >= 8, 'Check HostRules syntax')
    return groups


def xbox_redirects(doc):
    rules = {}
    pattern = (r'\$HTTP\["host"\] (==|=~) "([^"]+)" \{\s*url.redirect-code = 302\s*'
               r'url.redirect = \( "\(\.\*\)" => "http://([^/"]+)\$1" \)\s*\}')
    matches = re.findall(pattern, doc)
    require(matches and len(matches) == doc.count('url.redirect-code'), 'Review Lighttpd blocks')
    for op, expr, target in matches:
        if op == '==':
            hosts = [expr]
        else:
            group = re.fullmatch(r'\^\(([^()]+)\)([^()]*)\$', expr)
            require(group and '.' not in expr.replace(r'\.', ''), 'Unsupported host expression')
            hosts = [(x + group[2]).replace(r'\.', '.') for x in group[1].split('|')]
        for host in hosts:
            require(host not in rules, 'Duplicate redirect')
            rules[domain(host)] = domain(target)
    return rules


def battle_redirects(source):
    body = source.split('private Task HttpThread(', 1)[1].split('if (redirect)', 1)[0]
    blocks = re.findall(r'((?:case "[^"]+":\s*)+)redirect = true;\s*newHost = "blzddist1-a.akamaihd.net";', body)
    require(len(blocks) == 1, 'Review Battle.net handler')
    hosts = re.findall(r'case "([^"]+)":', blocks[0])
    require(len(hosts) == len(set(hosts)), 'Duplicate Battle.net redirect')
    return {domain(h): 'blzddist1-a.akamaihd.net' for h in hosts}


def samples(source):
    items = {}
    pattern = r'new SpeedTestFile\("([\w-]+)", "(\w+)", ResourceHelper.GetString\("[^"]+"\), "([^"]+)"\)'
    for key, group, value in re.findall(pattern, source):
        require(key not in items, 'Duplicate speed test ID')
        if group == 'XboxApp':
            require(re.fullmatch(r'[0-9a-f-]{36}\|\w+\|[A-Z0-9]+', value), 'Unexpected app ID')
        else:
            parsed = urlsplit(value)
            require(parsed.scheme in ('http', 'https') and parsed.path.startswith('/')
                    and not parsed.query and not parsed.fragment, 'Review speed test URL')
            domain(parsed.netloc)
        items[key] = value
    require(items and len(items) == source.count('new SpeedTestFile('), 'Review sample format')
    return items


def show(items):
    return '、'.join(f'`{x}`' for x in sorted(items)) or '无'


def main(upstream, out):
    sha = subprocess.check_output(['git', '-C', upstream, 'rev-parse', 'HEAD'], text=True).strip()
    groups = dns_groups(read(upstream, 'XboxDownload/Services/DnsMappingGenerator.cs'))
    xbox = xbox_redirects(read(upstream, 'README_OpenWrt2.md'))
    alt = dict(re.findall(r'(?m)^([a-z0-9.-]+)\s+192\.168\.1\.1 302 http://([a-z0-9.-]+)/$', read(upstream, 'README_OpenWrt.md')))
    require(alt, 'Review alternative OpenWrt examples')
    battle = battle_redirects(read(upstream, 'XboxDownload/Services/TcpConnectionListener.cs'))
    require(not xbox.keys() & battle.keys(), 'Conflicting redirects')
    redirects = {**xbox, **battle}
    current = dict(row.split() for row in (DATA/'domains').read_text().splitlines())
    blocked = set((DATA/'blocked').read_text().splitlines())
    # Alias allocation in common.sh uses row numbers. Keep existing relative order.
    redirects = {k: redirects[k] for k in dict.fromkeys([*current, *redirects]) if k in redirects}
    local = {k: set(v.split(',')) for k, v in
             (row.split() for row in (DATA/'cdn-hosts').read_text().splitlines())}
    mapping = {'XboxCn1': ('main_ip','main2_ip'), 'XboxCn2': ('legacy_ip','legacy2_ip'),
               'XboxApp': ('app_ip',), 'Ps': ('ps_ip',), 'Ns': ('ns_ip',),
               'Ea': ('ea_ip',), 'Battle': ('battle_ip',)}
    hosts = {key: set() for key in local}
    unassigned = set()
    for name, keys in mapping.items():
        for h in groups[name]['Hosts']:
            # Preserve local line assignments. Never guess a destination for new hosts.
            choices = [k for k in keys if h in local[k]] if len(keys)>1 else keys
            if len(choices) != 1:
                unassigned.add(h)
                continue
            hosts[choices[0]].add(h)
    direct = set(xbox.values())
    existing_direct = {v for v in current.values() if v.endswith('.xboxlive.cn')}
    resources = samples(read(upstream, 'XboxDownload/Models/SpeedTest/SpeedTestDataBuilder.cs'))
    labels = dict(re.findall(r'SpeedTest.TestFile.([\w-]+)">([^<]+)', read(upstream, 'XboxDownload/Resources/Languages/zh-Hans.axaml')))
    require(resources.keys() <= labels.keys(), 'Missing sample names')
    probe = runpy.run_path(str(ROOT/'tests/check-upstreams.py'))
    local_samples = probe['static_samples']()
    urls = {url for _,url,_ in local_samples}
    apps = {dict(row.split() for row in (DATA/'samples').read_text().splitlines())['app']}
    matched = {k for k,v in resources.items() if v in urls or v.split('|')[0] in apps}
    missing = {k for k,url,_ in local_samples if url not in resources.values()}
    missing.update(apps - {v.split('|')[0] for v in resources.values()})
    lines = ['# 上游规则差异预览', '',
             f'[上游提交 {sha[:10]}](https://github.com/skydevil88/XboxDownload/tree/{sha})。仅供审核，未修改插件。',
             '', '需要手动分配线路的域名 '+show(unassigned), '',
             '## HTTP 302', '',
             '| 来源 | 提取条数 | 与本地目标相同 |', '|---|---:|---:|']
    for name, table in [('Xbox · OpenWrt2',xbox),('战网 · HTTP 监听器',battle)]:
        lines.append(f'| {name} | {len(table)} | {sum(current.get(k)==v for k,v in table.items())} |')
    lines += ['', '仅本地存在的跳转域名为 '+show(current.keys()-redirects.keys()),'',
              '仅上游存在的跳转域名为 '+show(redirects.keys()-current.keys()),'']
    for k in sorted(current.keys() & redirects.keys()):
        if current[k]!=redirects[k]:
            lines.append(f'- 目标变化 `{k}` 从 `{current[k]}` 到 `{redirects[k]}`')
    for k,v in alt.items():
        if xbox.get(k)!=v:
            lines.append(f'- 文档分歧 `{k}` 在 OpenWrt 中指向 `{v}`，OpenWrt2 中为 `{xbox.get(k)}`。')
    blacklist = set(groups['XboxGlobal']['Blacklist'])
    lines += ['', '战网 DNS Redirects 中未在 HTTP 对应分支找到的域名 '+show(set(groups['Battle']['Redirects'])-battle.keys()),
              '', '## DNS 屏蔽', '', '本地屏蔽 '+show(blocked),
              '', '上游屏蔽、插件仍跳转的域名 '+show(blacklist & current.keys()),
              '', '上游屏蔽、插件交给上游解析的域名 '+show(blacklist - blocked - current.keys()),
              '', '仅本地屏蔽 '+show(blocked - blacklist),
              '', 'Xbox 302 来源中也列为上游 DNS Blacklist 的域名 '+show(blacklist & xbox.keys()),
              '', '## CDN 域名分组', '', '| 本地配置 | 相同 | 仅本地 | 仅上游 |','|---|---:|---|---|']
    for k,v in local.items():
        lines.append(f'| {k} | {len(v & hosts[k])} | {show(v-hosts[k])} | {show(hosts[k]-v)} |')
    lines += ['', 'Xbox 双线路沿用本地归组。DNS Hosts、Redirects 和 Blacklist 分开统计。',
              '', '## Xbox 直连候选', '', show(direct),
              '', '与本地 Xbox 302 目标集合的差集（双向） '+show(direct ^ existing_direct),
              '', '## 测速样本', '', f'上游 {len(resources)} 个条目，按 URL 或商店类别 ID 匹配本地 {len(matched)} 个。各线路独立比较，重复 URL 按上游条目分别列出。',
              '', '上游额外条目 '+show(resources.keys()-matched),'', '本地未匹配 '+show(missing)]
    lines += ['', '| 额外样本 | 上游名称 |', '|---|---|']
    for k in sorted(resources.keys()-matched):
        label = re.sub(r'[^\w：:（）() .-]', '', labels[k])
        lines.append(f'| {k} | {label} |')
    lines += ['', '候选表保留本地相对顺序。删除条目可能改变后续虚拟地址编号，请勿直接替换运行文件。']
    out.mkdir(parents=True, exist_ok=True)
    files = {'redirects.tsv': ''.join(f'{k}\t{v}\n' for k,v in redirects.items()),
             'cdn-hosts.tsv': ''.join(k+'\t'+','.join(sorted(v))+'\n' for k,v in hosts.items()),
             'xbox-direct.txt': '\n'.join(sorted(direct))+'\n',
             'dns-groups.json': json.dumps(groups,indent=2)+'\n',
             'samples.json': json.dumps({k: {'name': labels[k], 'value': v} for k,v in resources.items()},ensure_ascii=False,indent=2)+'\n',
             'report.md': '\n'.join(lines)+'\n'}
    manifest = {'upstream':sha, 'preview_only':True, 'unassigned':sorted(unassigned), 'sha256':{}}
    for name, data in files.items():
        (out/name).write_bytes(data.encode())
        manifest['sha256'][name] = hashlib.sha256(data.encode()).hexdigest()
    (out/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('upstream', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    main(args.upstream, args.out)
