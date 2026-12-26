"""Exercise the private redirect server on loopback, without touching system nginx."""
from http.client import HTTPConnection
from pathlib import Path
import os
import shutil
import socket
import subprocess
import tempfile
import time

data = Path(__file__).resolve().parents[1] / 'package/root/usr/share/xboxdownload_openwrt'
nginx = shutil.which('nginx')
assert nginx, 'Install nginx to run this test'
host = '127.0.0.1'
probe = '/__xboxdownload_openwrt_health?probe=302&path=%2F'


def shell(*args):
    return ['sh', '-c', '. "$1"; shift; "$@"', 'sh', script, *args]


def helper(*args, check=True):
    return subprocess.run(shell(*args),
                          text=True, stdout=subprocess.PIPE, check=check)


def request(port, domain, uri, method='GET', status=302):
    connection = HTTPConnection(host, port, timeout=3)
    try:
        connection.request(method, uri, headers={'Host': domain})
        response = connection.getresponse()
        body = response.read()
        if status == 200:
            assert response.getheader('Cache-Control') == 'no-store'
            assert 'text/html' in response.getheader('Content-Type')
            if method == 'GET':
                assert '已应用加速的设备'.encode() in body and host.encode() in body
            else:
                assert not body
        assert response.status == status, (domain, uri, response.status)
        if status == 302:
            assert response.getheader('Cache-Control') == 'no-store'
        else:
            assert not response.getheader('Location')
        if status == 405:
            assert response.getheader('Allow') == 'GET, HEAD'
        return response.getheader('Location')
    finally:
        connection.close()


def check_redirects(mode, paths, binary, shared=False):
    with socket.socket() as sock:
        sock.bind((host, 0))
        port = sock.getsockname()[1]
    if shared:
        (lab / 'notice.html').write_text((data / 'notice.html').read_text().replace('@LAN_IP@', host))
        lab.chmod(0o711)
    helper('prepare_nginx', prefix, binary, host, str(port), data / 'domains', mode, paths, lab if shared else '')
    config = (prefix / 'nginx.conf').read_text()
    assert 'map_hash_' not in config and 'map $' not in config
    assert 'include redirect.conf;' in config and '/etc/nginx' not in config
    command = shell('exec_nginx', prefix, binary)
    server = subprocess.Popen(command, stdout=subprocess.PIPE)
    expected = []
    try:
        for _ in range(100):
            assert server.poll() is None, 'nginx exited'
            try:
                assert request(port, 'assets1.xboxlive.com', probe) == 'http://assets1.xboxlive.cn' + probe
                break
            except ConnectionRefusedError:
                time.sleep(.03)
        else:
            raise AssertionError('nginx did not bind')
        assert int((prefix / 'nginx.pid').read_text()) == server.pid
        # XboxDownload README_OpenWrt.md, method 2: verify the upstream smoke test independently.
        sample = '/Z/routing/extraextralarge.txt'
        assert request(port, 'xvcf1.xboxlive.com', sample) == 'http://assets1.xboxlive.cn' + sample
        if mode != 'off':
            expected.append(f'HTTP 302 {host} xvcf1.xboxlive.com -> assets1.xboxlive.cn' + (sample if paths == '1' else ''))
        for line in (data / 'domains').read_text().splitlines():
            source, target = line.split()
            for method, path in [('GET', '/game%2Fpart+1'), ('HEAD', '/' + 'a' * 190)]:
                uri = path + '?sig=secret%2B%2F&part=2&part=3'
                assert request(port, source.upper() + ':80', uri, method) == 'http://' + target + uri
                if mode != 'off':
                    suffix = path[:160] if paths == '1' else ''
                    expected.append(f'HTTP 302 {host} {source} -> {target}{suffix}')
        request(port, host, '/', status=200 if shared else 404)
        if shared:
            request(port, host + ':80', '/cgi-bin/luci/', 'HEAD', 200)
            request(port, host, '/', 'POST', 405)
        request(port, 'unknown.invalid', '/', status=404)
        request(port, 'assets1.xboxlive.com', '/', 'POST', 405)
    finally:
        server.terminate()
        records, _ = server.communicate(timeout=5)
    assert server.returncode == 0 and not (prefix / 'nginx.pid').exists()
    assert b'secret' not in records and b'probe' not in records
    if mode == 'off':
        assert set(records.splitlines()) == {b'XBOX302'}
    counter = lab / 'stat-http'
    subprocess.run(['awk', '-v', f'http_path={counter}', '-v', 'http_initial=7', '-v', f'mode={mode}',
                    '-f', data / 'dns-stats.awk'], input=records + b'\n', check=True,
                   env={**os.environ, 'PATH': f"{lab}:{os.environ['PATH']}"})
    assert int(counter.read_text()) == 7 + 1 + 2 * len((data / 'domains').read_text().splitlines())
    logs = capture.read_text().splitlines()
    assert len(logs) == len(expected), (len(logs), len(expected))
    for actual, wanted in zip(logs, expected):
        assert actual == wanted, (actual, wanted)
    print(f'PASS: nginx redirects, health check, statistics and privacy (log_mode={mode}, log_path={paths})')


def check_game_proxy():
    from http.server import BaseHTTPRequestHandler, HTTPServer
    from threading import Thread
    import re

    seen = []

    class Origin(BaseHTTPRequestHandler):
        def do_GET(self):
            seen.append((self.command, self.path, self.headers['Host'], self.headers['Range'],
                         self.headers.get('Cookie'), self.headers.get('Authorization')))
            self.send_response(206)
            self.send_header('Content-Length', '4')
            self.send_header('Content-Range', 'bytes 1-4/8')
            self.end_headers()
            if self.command == 'GET':
                self.wfile.write(b'game')

        do_HEAD = do_GET

        def log_message(self, *args):
            pass

    with socket.socket() as sock:
        sock.bind((host, 0))
        port = sock.getsockname()[1]
    setup = """
        . "$1/common.sh"
        DATA=$1
        . "$2"
        http_backend=nginx-game
        client=192.0.2.10,192.0.2.11
        main_ip=93.184.216.12
        legacy_ip=10.0.0.1
        device_routes=192.0.2.10/0//93.184.216.10////////93.184.216.11/
        prepare_nginx "$3" "$4" 127.0.0.1 "$5" "$1/domains" off 0
    """
    subprocess.run(['sh', '-c', setup, 'sh', data, script, prefix, nginx, str(port)], check=True)
    rules = prefix / 'redirect.conf'
    text = rules.read_text()
    assert '192.0.2.10:assets1.xboxlive.cn") { set $game_node 93.184.216.10;' in text, text
    assert '192.0.2.10:assets2.xboxlive.cn") { set $game_node 93.184.216.11;' in text
    assert '192.0.2.11:assets2.xboxlive.cn") { set $game_node 93.184.216.12;' in text
    assert '10.0.0.1' not in text
    samples = re.findall(r'(?:halo|gears|forza)\) path=(/\S+)', (data.parents[1] / 'libexec/rpcd/xboxdownload_openwrt').read_text())
    assert len(samples) == 3
    with HTTPServer((host, 0), Origin) as origin:
        # Replace only the fixture client and primary CDN endpoint with loopback.
        rules.write_text(text.replace('192.0.2.10:', host + ':').replace('93.184.216.10;', host + ';')
                         .replace('http://$game_node$request_uri', f'http://$game_node:{origin.server_port}$request_uri'))
        Thread(target=origin.serve_forever, daemon=True).start()
        server = subprocess.Popen(shell('exec_nginx', prefix, nginx), stdout=subprocess.PIPE)
        try:
            for _ in range(100):
                assert server.poll() is None
                try:
                    request(port, 'assets1.xboxlive.com', probe)
                    break
                except ConnectionRefusedError:
                    time.sleep(.03)
            for sample in samples:
                uri = sample + '?sig=A%2Fb&part=2&part=3'
                for method in ['GET', 'HEAD']:
                    conn = HTTPConnection(host, port, timeout=3)
                    conn.request(method, uri, headers={'Host': 'xvcf1.xboxlive.com', 'Range': 'bytes=1-4',
                                                      'Authorization': 'secret', 'Cookie': 'secret'})
                    res = conn.getresponse()
                    assert res.status == 206 and res.getheader('Content-Range') == 'bytes 1-4/8', res.status
                    assert res.read() == (b'game' if method == 'GET' else b'')
                    conn.close()
                    assert seen[-1] == (method, uri, 'assets1.xboxlive.cn', 'bytes=1-4', None, None)
            for path in ['/store.json?file=' + sample, '/logo.xvc', sample + '.json', '/Z/routing/extraextralarge.txt',
                         re.sub(r'_\d+[.]', '_999.', sample, count=1), sample.replace('/', '/%2F', 1)]:
                request(port, 'assets1.xboxlive.com', path)
            # An unselected device cannot opt in via a forwarded address.
            if Path('/proc/self/fd').exists():
                conn = HTTPConnection(host, port, timeout=3, source_address=('127.0.0.2', 0))
                conn.request('GET', sample, headers={'Host': 'assets1.xboxlive.com', 'X-Forwarded-For': host})
                assert conn.getresponse().status == 302
                conn.close()
            request(port, 'dlassets.xboxlive.com', sample)
            request(port, 'us.cdn.blizzard.com', sample)
            request(port, 'assets1.xboxlive.com', sample, 'POST', 405)
            assert len(seen) == 6
        finally:
            server.terminate()
            server.communicate(timeout=5)
            origin.shutdown()
    print('PASS: game proxy verifies device, target and version, preserves Range and falls back to 302')


with tempfile.TemporaryDirectory() as tmp:
    lab = Path(tmp)
    prefix = lab / 'private'
    script = data / 'http-backend.sh'
    if not Path('/proc/self/fd').exists():
        # macOS exposes the same process descriptors through /dev/fd.
        original = script.read_text()
        script = lab / script.name
        script.write_text(original.replace('/proc/self/fd/1', '/dev/fd/1'))
    for path in ['/usr/sbin/nginx', '/usr/local/nginx/sbin/nginx', '/opt/apps/nginx-1.28/sbin/nginx']:
        helper('valid_nginx_path', path)
    for path in ['nginx', '/tmp/nginx', '/usr/../tmp/nginx', '/bin/sh', '/opt/foo//nginx',
                 '/opt/bin/nginx -t', '/opt/$(cmd)/nginx', '/opt/test\n/nginx', '/opt/' + 'a' * 250 + '/nginx']:
        assert helper('valid_nginx_path', path, check=False).returncode, path
    assert helper('resolve_nginx', '/opt/xbox-test-missing/nginx', check=False).returncode
    assert helper('trusted_nginx', lab, check=False).returncode
    fake = lab / 'nginx'
    fake.write_text('#!/bin/sh\necho "other program 1.28.1" >&2\n')
    fake.chmod(0o755)
    result = helper('nginx_build_flags', fake, check=False)
    assert result.returncode and result.stdout == 'nginx version not recognized'
    fake.unlink()
    unsupported = lab / 'minimal'
    unsupported.write_text('#!/bin/sh\necho "nginx version: nginx/1.28.1" >&2\necho "configure arguments: --without-http_rewrite_module" >&2\n')
    unsupported.chmod(0o755)
    result = helper('nginx_build_flags', unsupported, check=False)
    assert result.returncode and result.stdout == 'nginx HTTP rewrite module unavailable'
    flags = subprocess.check_output([nginx, '-V'], stderr=subprocess.STDOUT, text=True).split()
    if '--without-http_rewrite_module' in flags or '--without-http' in flags:
        result = helper('nginx_build_flags', nginx, check=False)
        assert result.returncode and result.stdout == 'nginx HTTP rewrite module unavailable'
        print('PASS: unsupported nginx rejected before activation')
        raise SystemExit(0)

    uhttpd = lab / 'uhttpd'
    assert helper('select_http_backend', 'dns', 'auto', '', uhttpd).stdout == 'none'
    assert helper('select_http_backend', 'redirect', 'auto', '', uhttpd, check=False).returncode
    (lab / 'nginx').symlink_to(nginx)
    assert helper('select_http_backend', 'redirect', 'auto', nginx, uhttpd).stdout == 'nginx'
    assert helper('select_http_backend', 'redirect', 'uhttpd', nginx, uhttpd, check=False).returncode
    uhttpd.symlink_to(nginx)
    assert helper('select_http_backend', 'redirect', 'nginx', nginx, uhttpd).stdout == 'nginx'
    assert helper('select_http_backend', 'redirect', 'nginx', '', uhttpd, check=False).returncode
    assert helper('select_http_backend', 'redirect', 'uhttpd', nginx, uhttpd).stdout == 'uhttpd'
    assert helper('select_http_backend', 'dns', 'nginx', nginx, uhttpd).stdout == 'none'
    assert helper('select_http_backend', 'redirect', 'auto', nginx, uhttpd).stdout == 'uhttpd'
    assert helper('select_http_backend', 'redirect', 'nginx-game', nginx, uhttpd).stdout == 'nginx'
    check_game_proxy()
    capture = lab / 'records'
    logger = lab / 'logger'
    logger.write_text('#!/bin/sh\ncat >> "$(dirname "$0")/records"\n')
    logger.chmod(0o755)
    for log_mode, log_path in [('http', '1'), ('all', '0'), ('off', '1')]:
        capture.write_text('')
        check_redirects(log_mode, log_path, nginx)
    capture.write_text('')
    check_redirects('http', '0', nginx, shared=True)
    # A pre-1.19.5 binary must receive neither -e during validation nor -e on startup.
    legacy = lab / 'legacy'
    legacy.write_text('#!/bin/sh\nfor arg do [ "$arg" != -e ] || exit 1; done\nexec "$(dirname "$0")/nginx" "$@"\n')
    legacy.chmod(0o755)
    capture.write_text('')
    check_redirects('http', '0', legacy)
