"""Local parser tests and validation of the generated Actions artifact."""
import hashlib
import json
from pathlib import Path
import re
import runpy
import sys
import unittest

preview = runpy.run_path(str(Path(__file__).with_name('preview-rules.py')))
redirects = preview['xbox_redirects']
example = r'''$HTTP["host"] =~ "^(assets1|d1)\.xboxlive\.com$" {
    url.redirect-code = 302
    url.redirect = ( "(.*)" => "http://assets1.xboxlive.cn$1" )
}'''


class BundledRulesTests(unittest.TestCase):
    def test_tables(self):
        targets = set()
        sources = set()
        for line in (preview['DATA'] / 'domains').read_text().splitlines():
            source, target = map(preview['domain'], line.split())
            self.assertNotIn(source, sources)
            sources.add(source)
            targets.add(target)
        self.assertTrue(sources)
        self.assertFalse(sources & targets, 'Unexpected redirect chain')

        keys = set()
        hosts = set()
        for line in (preview['DATA'] / 'cdn-hosts').read_text().splitlines():
            key, values = line.split()
            self.assertNotIn(key, keys)
            keys.add(key)
            for host in values.split(','):
                self.assertNotIn(host, hosts)
                hosts.add(preview['domain'](host))
        self.assertEqual(keys, {'main_ip', 'main2_ip', 'legacy_ip', 'legacy2_ip',
                                'app_ip', 'ps_ip', 'ns_ip', 'ea_ip', 'battle_ip'})
        self.assertFalse(targets - hosts, 'Redirect target missing from cdn-hosts')


class ParserTests(unittest.TestCase):
    def test_group(self):
        self.assertEqual(redirects(example), {
            'assets1.xboxlive.com': 'assets1.xboxlive.cn',
            'd1.xboxlive.com': 'assets1.xboxlive.cn',
        })

    def test_reject_incomplete_or_ambiguous_rules(self):
        for broken in [example, example.replace('302', '301'),
                       example.replace('d1', '.*'), example.replace(r'\.', '.')]:
            with self.subTest(broken=broken), self.assertRaises(ValueError):
                redirects(example + '\n' + broken)

    def test_bad_domains(self):
        for host in ('*.example.org', 'a.example.org:80', 'a.-example.org', 'a.test\n'):
            with self.subTest(host=host), self.assertRaises(ValueError):
                preview['domain'](host)

    def test_no_signed_url_or_duplicate_samples(self):
        line = 'new SpeedTestFile("A", "Ps", ResourceHelper.GetString("a"), "https://a.test/file")'
        self.assertEqual(preview['samples'](line), {'A': 'https://a.test/file'})
        for source in (line + line, line.replace('file', 'file?token=example')):
            with self.assertRaises(ValueError):
                preview['samples'](source)


def verify(out):
    manifest = json.loads((out/'manifest.json').read_text())
    require = preview['require']
    require(manifest['preview_only'] is True and re.fullmatch('[0-9a-f]{40}', manifest['upstream']),
            'Missing preview metadata')
    names = {'redirects.tsv', 'cdn-hosts.tsv', 'xbox-direct.txt', 'samples.json',
             'dns-groups.json', 'report.md'}
    require(set(manifest['sha256']) == names, 'Unexpected output list')
    for name in names:
        data = (out/name).read_bytes()
        require(data and hashlib.sha256(data).hexdigest() == manifest['sha256'][name], name)
    direct = (out/'xbox-direct.txt').read_text().splitlines()
    require(direct == sorted(set(direct)), 'Duplicate targets')
    groups = json.loads((out/'dns-groups.json').read_text())
    known = set(groups['XboxCn1']['Hosts'] + groups['XboxCn2']['Hosts'])
    require(set(direct) <= known, 'Review unexpected Xbox redirect target')
    for row in (out/'cdn-hosts.tsv').read_text().splitlines():
        require(row.split('\t')[1], 'Empty CDN group')
    print('Validated preview files for', manifest['upstream'])


if __name__ == '__main__':
    if sys.argv[1:2] == ['--verify']:
        verify(Path(sys.argv[2]))
    else:
        unittest.main()
