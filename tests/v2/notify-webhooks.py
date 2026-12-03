#!/usr/bin/env python3
"""实际 Dog CLI 和真实 curl，只向测试自建的随机回环端口投递。"""

import base64
import errno
import fcntl
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pty
import select
import ssl
import stat
import struct
import subprocess
import tarfile
import tempfile
import termios
import threading
import time
import unicodedata
import unittest


ROOT = Path(__file__).resolve().parents[2]
DOG = ROOT / 'port-traffic-dog.sh'
PREVIOUS = 'cacc2c6ae46a4575d3affaf32407d394a884803a'
STAMP = '1700000000'
PRIVATE = 'fixture-private-'
FEISHU_SECRET = PRIVATE + 'feishu-secret-safe'
OTHER_CRON = '0 3 * * * /opt/example/backup\n1 * * * * /opt/example/ntc # trafficcop-lite\n'

STUBS = r'''
check_private_args() {
    local value
    for value in "$@"; do
        if [[ "$value" == *fixture-private-* ]]; then
            touch "$PTD_NOTIFY_TMP/leaked-argv"
            return 97
        fi
    done
}
jq() { check_private_args "$@" || return; command jq "$@"; }
curl() {
    local spec first
    check_private_args "$@" || return
    spec=$(command cat) || return
    first=${spec%%$'\n'*}
    case "$first" in
        "url = \"https://127.0.0.1:$PTD_NOTIFY_PORT/"*'"') ;;
        *) touch "$PTD_NOTIFY_TMP/non-loopback"; return 98 ;;
    esac
    printf '%s\n' "$spec" | command curl "$@"
}
crontab() {
    case "$*" in
        -l) command cat "$PTD_NOTIFY_TMP/cron" ;;
        -) command cat > "$PTD_NOTIFY_TMP/cron" ;;
        *) return 1 ;;
    esac
}
nft() {
    case "$*" in
        '-j list table inet port_traffic_monitor') command cat "$PTD_NOTIFY_TMP/nft.json" ;;
        'list table inet port_traffic_monitor') printf 'table inet port_traffic_monitor {}\n' ;;
        *) return 1 ;;
    esac
}
systemctl() { [ "${1:-}" = is-active ]; }
service() { return 1; }
rc-service() { return 1; }
rc-update() { return 1; }
cron() { return 1; }
crond() { return 1; }
pgrep() { return 1; }
ip() { return 1; }
tc() { return 1; }
modprobe() { return 1; }
hostname() { printf '%s\n' node.example.invalid; }
date() {
    case "${*: -1}" in
        +%s) echo 1700000000 ;;
        +%s%3N) echo 1700000000000 ;;
        *) command date "$@" ;;
    esac
}
'''


class Recorder(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        path = self.path.split('?', 1)[0]
        settings = self.server.fixture.replies.get(path, (200, b'{"code":0}', 0))
        code, response, delay = settings
        self.server.fixture.requests.append((self.path, dict(self.headers), raw))
        if delay:
            time.sleep(delay)
        try:
            self.send_response(code)
            if code == 302:
                self.send_header('Location', self.server.fixture.url('redirect-target'))
            self.send_header('Content-Length', str(len(response)))
            self.end_headers()
            if response:
                self.wfile.write(response)
        except (BrokenPipeError, ConnectionResetError, ssl.SSLEOFError):
            pass


class Webhooks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cert_dir = tempfile.TemporaryDirectory(prefix='dog-notify-cert.')
        cls.addClassCleanup(cert_dir.cleanup)
        cls.cert = Path(cert_dir.name) / 'local.crt'
        key = Path(cert_dir.name) / 'local.key'
        subprocess.run([
            'openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
            '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1',
            '-keyout', str(key), '-out', str(cls.cert),
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cls.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.tls.load_cert_chain(cls.cert, key)

    def setUp(self):
        fixture_dir = tempfile.TemporaryDirectory(prefix='dog-notify.')
        self.addCleanup(fixture_dir.cleanup)
        self.folder = Path(fixture_dir.name)
        self.config = self.folder / 'config' / 'config.json'
        self.config.parent.mkdir(mode=0o700)
        self.requests = []
        self.replies = {}
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Recorder)
        self.server.fixture = self
        self.server.socket = self.tls.wrap_socket(self.server.socket, server_side=True)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': 0.02})
        self.thread.start()
        self.addCleanup(self.stop_server)
        self.ports = self.server.server_port
        stubs = self.folder / 'stubs.sh'
        stubs.write_text(STUBS)
        (self.folder / 'cron').write_text(OTHER_CRON)
        (self.folder / 'dog').touch()
        (self.folder / 'nft.json').write_text(json.dumps({'nftables': [
            {'counter': {'name': 'ptd_m1_in', 'bytes': 40960}},
            {'counter': {'name': 'ptd_m1_out', 'bytes': 0}},
            {'quota': {'name': 'ptd_m1_quota', 'bytes': 51200, 'used': 40960}},
        ]}))
        self.env = {k: v for k, v in os.environ.items() if k.lower() not in (
            'http_proxy', 'https_proxy', 'all_proxy', 'no_proxy', 'curl_ca_bundle', 'curl_home')}
        self.env.update(
            BASH_ENV=str(stubs), PTD_NOTIFY_TMP=str(self.folder), PTD_NOTIFY_PORT=str(self.ports),
            DOG_NOTIFY_TEST_SCRIPT=str(DOG), NO_COLOR='1', CURL_CA_BUNDLE=str(self.cert),
            PORT_TRAFFIC_DOG_CONFIG_DIR=str(self.config.parent),
            PORT_TRAFFIC_DOG_LOCK_FILE=str(self.folder / 'dog.lock'),
            PORT_TRAFFIC_DOG_INSTALL_PATH=str(self.folder / 'dog'),
            PORT_TRAFFIC_DOG_SHORTCUT_PATH=str(self.folder / 'shortcut'),
            TRAFFIC_TOOLS_CRONTAB_LOCK_FILE=str(self.folder / 'shared-cron.lock'),
            TRAFFIC_TOOLS_TC_LOCK_FILE=str(self.folder / 'shared-tc.lock'),
            TRAFFICCOP_CONFIG_FILE=str(self.folder / 'ntc.conf'),
            TRAFFICCOP_TC_STATE_FILE=str(self.folder / 'ntc.state'),
            TRAFFIC_TOOLS_TC_RECOVERY_RUNNER=str(self.folder / 'recovery.sh'),
            TRAFFIC_TOOLS_TC_RECOVERY_UNIT_FILE=str(self.folder / 'recovery.service'),
        )
        self.data = {
            'schema': 2, 'global': {'next_monitor_id': 2},
            'monitors': {'m1': {'ports': ['8443'], 'billing_mode': 'double', 'notify': True,
                               'quota': {'enabled': True, 'monthly_limit': '100KB'},
                               'expiry_date': '', 'reset_policy': {'type': 'none'},
                               'created_at': '2028-01-25T08:00:00+08:00'}},
            'notifications': {'telegram': {'enabled': False, 'bot_token': PRIVATE + 'telegram',
                                           'chat_id': '-100001'},
                              'wecom': {'enabled': False},
                              'quota_alerts': {'enabled': True, 'thresholds': [80, 90], 'state': {}}},
        }
        self.save()

    def stop_server(self):
        self.server.shutdown()
        self.thread.join(timeout=5)
        self.server.server_close()
        self.assertFalse(self.thread.is_alive(), '回环测试服务未退出')

    def url(self, item):
        return f'https://127.0.0.1:{self.ports}/{item}'

    def save(self):
        self.config.write_text(json.dumps(self.data, ensure_ascii=False))
        self.config.chmod(0o600)

    def cfg(self):
        return json.loads(self.config.read_text())

    def channel(self, name, path, **fields):
        self.data['notifications'][name] = {'enabled': True, 'webhook_url': self.url(path), **fields}
        self.save()

    def cmd(self, args, stdin=b'', script=DOG, env=None, timeout=15):
        return subprocess.run(['bash', str(script), *args], env=env or self.env,
                              input=stdin, capture_output=True, timeout=timeout)

    def functions(self, fragment, stdin=b'', env=None, timeout=15):
        command = self.function_command(fragment)
        return subprocess.run(command, env=env or self.env, input=stdin,
                              capture_output=True, timeout=timeout)

    @staticmethod
    def function_command(fragment):
        source = "source <(sed '$d' \"$DOG_NOTIFY_TEST_SCRIPT\")\n"
        return ['bash', '-c', source + fragment]

    def menu_transcript(self, answers, columns=40):
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 30, columns, 0, 0))
        with subprocess.Popen(self.function_command('manage_notifications'), env=self.env,
                              stdin=slave, stdout=slave, stderr=slave) as child:
            os.close(slave)
            transcript = bytearray()
            offset = 0
            choices = iter((prompt.encode(), value) for prompt, value in answers)
            pending = next(choices, None)
            deadline = time.monotonic() + 15
            try:
                while time.monotonic() < deadline:
                    if not select.select([master], [], [], 0.1)[0]:
                        continue
                    try:
                        transcript.extend(os.read(master, 65536))
                    except OSError as exc:
                        if exc.errno == errno.EIO:
                            break
                        raise
                    if pending and (found := transcript.find(pending[0], offset)) >= 0:
                        offset = found + len(pending[0])
                        os.write(master, pending[1] + b'\n')
                        pending = next(choices, None)
                self.assertEqual(child.wait(timeout=2), 0)
                self.assertIsNone(pending, '菜单未到达预期输入位置')
                return transcript.decode().replace('\r', '')
            finally:
                if child.poll() is None:
                    child.kill()
                os.close(master)

    def assert_rc(self, result, expected=0):
        # 不在失败时打印外部响应或测试配置。
        self.assertEqual(result.returncode, expected)
        self.assertFalse((self.folder / 'non-loopback').exists(), '请求离开了回环夹具')
        self.assertFalse((self.folder / 'leaked-argv').exists(), '凭据出现在命令参数中')

    def test_hmac_fixed_and_binary_vectors(self):
        vectors = [
            (b'1700000000\ntestsecret', b'', 'AOc8oJ7//5OlQlfWC3nRL0R+IkuzcD1FKcAyibRK9Q8='),
            (b'SECtestsecret', b'1700000000000\nSECtestsecret', '7LVwF0dAF3/+MRRulbpE4y72Ogzykc6bS2nG4I99T4s='),
            (b'x' * 64, b'message', None),
            (b'x' * 65, b'message', None),
            (('密钥\n' * 25).encode(), '内容\n'.encode(), None),
            (b'', b'', None),
        ]
        for key, message, fixed in vectors:
            with self.subTest(key_bytes=len(key), message_bytes=len(message)):
                result = self.functions('IFS= read -r -d "" key\nIFS= read -r -d "" message\n'
                                        'webhook_hmac_sha256 "$key" "$message"', key + b'\0' + message + b'\0')
                self.assert_rc(result)
                reference = base64.b64encode(hmac.new(key, message, hashlib.sha256).digest()).decode()
                self.assertEqual(result.stdout.decode().strip(), fixed or reference)
                if fixed:
                    self.assertEqual(reference, fixed)

    def test_feishu_signed_test_has_keyword_and_trusted_tls(self):
        self.channel('feishu', PRIVATE + 'feishu-endpoint-6789', secret=FEISHU_SECRET, keyword='狗狗')
        result = self.cmd(['notify', 'test', 'feishu'])
        self.assert_rc(result)
        self.assertEqual(len(self.requests), 1)
        _, headers, body = self.requests[0]
        self.assertEqual(headers.get('Content-Type'), 'application/json')
        payload = json.loads(body)
        self.assertEqual(payload['msg_type'], 'text')
        self.assertTrue(payload['content']['text'].startswith('狗狗 '))
        self.assertEqual(payload['timestamp'], STAMP)
        expected = hmac.new((STAMP + '\n' + FEISHU_SECRET).encode(), b'', hashlib.sha256).digest()
        self.assertEqual(payload['sign'], base64.b64encode(expected).decode())

    def test_http_status_and_business_code_are_both_required(self):
        self.channel('feishu', 'feishu-response')
        self.channel('wecom', 'wecom-response')
        vectors = [
            ('feishu', 200, b'{"code":0}', 0),
            ('feishu', 200, b'{"StatusCode":0}', 0),
            ('feishu', 200, b'{"code":2,"StatusCode":0}', 1),
            ('feishu', 200, b'{"code":null,"StatusCode":0}', 1),
            ('feishu', 200, b'{"code":"0"}', 1),
            ('feishu', 200, b'{"detail":"code:0"}', 1),
            ('feishu', 200, b'{"code":0}\n{"code":0}', 1),
            ('feishu', 302, b'{"code":0}', 1),
            ('feishu', 500, b'{"code":0}', 1),
            ('wecom', 200, b'{"errcode":0}', 0),
            ('wecom', 200, b'{"errcode":2,"errmsg":"fixture-private-response"}', 1),
            ('wecom', 500, b'{"errcode":0}', 1),
        ]
        for name, code, payload, rc in vectors:
            with self.subTest(channel=name, code=code, expected=rc):
                self.replies[f'/{name}-response'] = (code, payload, 0)
                before = len(self.requests)
                self.assert_rc(self.cmd(['notify', 'test', name]), rc)
                self.assertEqual(len(self.requests), before + 1)
                self.assertEqual(self.requests[-1][0], f'/{name}-response')
        log = (self.config.parent / 'logs' / 'notification.log').read_bytes()
        self.assertNotIn(b'fixture-private-response', log)
        self.assertIn(b'HTTP 500', log)

    def test_timeout_leaves_only_one_attempt(self):
        self.channel('wecom', 'slow-wecom')
        self.replies['/slow-wecom'] = (200, b'{"errcode":0}', 12)
        start = time.monotonic()
        self.assert_rc(self.cmd(['notify', 'test', 'wecom'], timeout=13), 1)
        self.assertLess(time.monotonic() - start, 12)
        self.assertEqual([path for path, _, _ in self.requests], ['/slow-wecom'])
        log = (self.config.parent / 'logs' / 'notification.log').read_text()
        self.assertIn('连接或传输失败', log)

    def test_feishu_menu_masks_input_and_keeps_numbering(self):
        self.channel('feishu', PRIVATE + 'old-feishu-6789', secret=FEISHU_SECRET)
        endpoint = self.url(PRIVATE + 'new-feishu-4567')
        transcript = self.menu_transcript([
            ('请选择 [0-6]', b'6'), ('请选择 [0-8]', b'1'),
            ('Webhook 地址（回车保留）: ', endpoint.encode()),
            ('请选择 [0-8]', b'0'), ('请选择 [0-6]', b'0'),
        ])
        for number, label in enumerate(('Telegram 设置', '企业微信设置', '选择推送的监控项',
                                        '查看通知日志', '配额提前告警', '飞书设置'), 1):
            self.assertIn(f'{number}. {label}', transcript)
        self.assertIn('飞书      ●', transcript)
        self.assertIn('…4567', transcript)
        self.assertNotIn(PRIVATE, transcript)
        self.assertNotIn('\x1b[', transcript)
        for line in transcript.splitlines():
            width = sum(2 if unicodedata.east_asian_width(c) in 'WF' else 1 for c in line)
            self.assertLessEqual(width, 40, '通知菜单超出 40 列')
        self.assertEqual(self.cfg()['notifications']['feishu']['webhook_url'], endpoint)

    def test_cfg_transaction_stdin_modes_and_unready(self):
        endpoint = self.url(PRIVATE + 'cli-endpoint-4321')
        credential_input = f'{endpoint}\n{FEISHU_SECRET}\n'.encode()
        self.assert_rc(self.cmd(['notify', 'feishu', '--url', '-', '--secret', '-',
                                 '--keyword', '通知', '--enable'], credential_input))
        state = self.cfg()['notifications']['feishu']
        self.assertEqual(state['webhook_url'], endpoint)
        self.assertEqual(state['secret'], FEISHU_SECRET)
        self.assertEqual(state['keyword'], '通知')
        self.assertTrue(state['enabled'])
        self.assertEqual(stat.S_IMODE(self.config.stat().st_mode), 0o600)
        before = self.config.read_bytes()
        for args, stdin in [
            (['--url', 'https://example.invalid/synthetic'], b''),
            (['--url', '-'], b'http://example.invalid/insecure\n'),
            (['--url', '-'], b'https://user@example.invalid/hook\n'),
            (['--url', '-'], b'https://example.invalid/sp ace\n'),
            (['--secret', '-'], b'bad\rline\n'),
            (['--keyword', '试' * 33], b''),
            (['--keyword', 'first\nsecond'], b''),
        ]:
            self.assert_rc(self.cmd(['notify', 'feishu', *args], stdin), 2)
            self.assertEqual(self.config.read_bytes(), before)
        self.assert_rc(self.cmd(['notify', 'feishu', '--url', '-'], b'\n'))
        self.assert_rc(self.cmd(['notify', 'test', 'feishu']), 1)
        self.assert_rc(self.cmd(['--send-status', 'feishu']))
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(self.requests, [])
        self.assertEqual(self.cfg()['notifications']['quota_alerts']['state'], {})
        result = self.cmd(['--self-check'])
        self.assertEqual(result.returncode, 1)
        self.assertIn('飞书已开启但'.encode(), result.stdout)
        self.assertNotIn(PRIVATE.encode(), result.stdout + result.stderr)

    def test_serialized_feishu_limit_and_wecom_utf8_limit(self):
        long_text = ('中文😀\t"\\' * 5500).encode()
        suffix = '…（已截断）'
        self.channel('feishu', 'large-feishu', secret=FEISHU_SECRET)
        self.channel('wecom', 'large-wecom')
        self.replies['/large-wecom'] = (200, b'{"errcode":0}', 0)
        for name in ('feishu', 'wecom'):
            with self.subTest(channel=name):
                fragment = (f'text=$(command cat)\nwebhook_send {name} "$text" status info 状态报告')
                self.assert_rc(self.functions(fragment, long_text))
                payload = json.loads(self.requests[-1][2])
                view = payload['content']['text'] if name == 'feishu' else payload['text']['content']
                self.assertTrue(view.endswith(suffix))
                self.assertTrue(long_text.startswith(view[:-len(suffix)].encode()))
                if name == 'feishu':
                    self.assertLessEqual(len(self.requests[-1][2]), 20000)
                    self.assertGreater(len(self.requests[-1][2]), 19970)
                else:
                    self.assertLessEqual(len(view.encode()), 2048)
                    self.assertGreater(len(view.encode()), 2040)

    def test_quota_retry_keeps_other_channel_claim(self):
        self.channel('feishu', 'quota-feishu')
        self.channel('wecom', 'quota-wecom')
        self.replies['/quota-feishu'] = (200, b'{"code":42}', 0)
        self.replies['/quota-wecom'] = (200, b'{"errcode":0}', 0)
        self.assert_rc(self.functions('quota_alerts_tick'), 1)
        self.assertCountEqual([path for path, _, _ in self.requests], ['/quota-feishu', '/quota-wecom'])
        state = self.cfg()['notifications']['quota_alerts']['state']['m1']['sent']
        self.assertIsNotNone(state['wecom']['80'])
        self.assertNotIn('80', state.get('feishu', {}))
        self.replies['/quota-feishu'] = (200, b'{"code":0}', 0)
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(len(self.requests), 3)
        self.assertEqual(self.requests[-1][0], '/quota-feishu')
        report = json.loads(self.requests[-1][2])['content']['text']
        self.assertTrue(report.startswith('配额提前告警：已达 80%'))
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(len(self.requests), 3)

    def test_previous_cron_removes_new_rows_without_changing_lock(self):
        self.channel('feishu', 'cron-feishu', status_notifications={'enabled': True, 'interval': '15m'})
        self.channel('wecom', 'cron-wecom', status_notifications={'enabled': True, 'interval': '1h'})
        self.assert_rc(self.cmd(['--refresh-notification-cron']))
        cron = self.folder / 'cron'
        content = cron.read_text()
        self.assertIn(f'*/15 * * * * {self.folder}/dog --send-status feishu >/dev/null 2>&1  # port-traffic-dog feishu\n', content)
        self.assertIn(OTHER_CRON, content)
        self.assertTrue((self.folder / 'shared-cron.lock').is_file())
        old = self.folder / 'old.sh'
        old.write_bytes(subprocess.check_output(['git', '-C', str(ROOT), 'show', f'{PREVIOUS}:port-traffic-dog.sh']))
        state = self.cfg()['notifications']['feishu']
        self.assert_rc(self.cmd(['machine', '--reset-day', '15'], script=old))
        self.assertEqual(self.cfg()['notifications']['feishu'], state)
        self.assert_rc(self.cmd(['--refresh-notification-cron'], script=old))
        downgraded = cron.read_text()
        self.assertEqual(downgraded, ''.join(line for line in content.splitlines(keepends=True) if '--send-status feishu' not in line))
        for script in (old, DOG):
            env = dict(self.env, DOG_NOTIFY_TEST_SCRIPT=str(script))
            env.pop('TRAFFIC_TOOLS_CRONTAB_LOCK_FILE')
            result = self.functions('printf "%s\\n" "$CRONTAB_SHARED_LOCK_FILE"', env=env)
            self.assert_rc(result)
            self.assertEqual(result.stdout, b'/run/lock/traffic-tools-crontab.lock\n')

    def test_export_keeps_migration_credentials_in_private_archive(self):
        endpoint = PRIVATE + 'export-address-9876'
        self.channel('feishu', endpoint, secret=FEISHU_SECRET)
        self.channel('wecom', PRIVATE + 'wecom-address-5432')
        result = self.functions('export_config "$PTD_NOTIFY_TMP"')
        self.assert_rc(result)
        archive, = self.folder.glob('port-traffic-dog-config-*.tar.gz')
        self.assertEqual(stat.S_IMODE(archive.stat().st_mode), 0o600)
        with tarfile.open(archive) as package:
            name = 'port-traffic-dog-config/config.json'
            self.assertEqual(package.getmember(name).mode, 0o600)
            moved = json.load(package.extractfile(name))
        self.assertEqual(moved['notifications'], self.data['notifications'])
        self.assertNotIn(PRIVATE.encode(), result.stdout + result.stderr)
        self.assertIn('通知凭据'.encode(), result.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
