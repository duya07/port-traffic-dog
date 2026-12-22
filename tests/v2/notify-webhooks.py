#!/usr/bin/env python3
"""实际 Dog CLI 和真实 curl，只向测试自建的随机回环端口投递。"""

import base64
from datetime import datetime, timedelta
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
from urllib.parse import quote, urlsplit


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
        if [[ "$value" == *fixture-private-* || "$value" == *SECtestsecret* ]]; then
            touch "$PTD_NOTIFY_TMP/leaked-argv"
            return 97
        fi
    done
}
jq() { check_private_args "$@" || return; command jq "$@"; }
curl() {
    local spec first arg previous='' connect='' total=''
    check_private_args "$@" || return
    spec=$(command cat) || return
    first=${spec%%$'\n'*}
    case "$first" in
        "url = \"https://127.0.0.1:$PTD_NOTIFY_PORT/"*'"' | \
        "url = \"http://127.0.0.1:${PTD_NOTIFY_PLAIN_PORT:-0}/"*'"') ;;
        *) touch "$PTD_NOTIFY_TMP/non-loopback"; return 98 ;;
    esac
    for arg; do
        case "$previous" in
            --connect-timeout) connect=$arg ;;
            --max-time) total=$arg ;;
        esac
        previous=$arg
    done
    printf '%s %s\n' "$connect" "$total" >> "$PTD_NOTIFY_TMP/curl-timeouts"
    [ "${PTD_NOTIFY_CURL_RC:-0}" = 0 ] || return "$PTD_NOTIFY_CURL_RC"
    printf '%s\n' "$spec" | command curl "$@"
}
crontab() {
    case "$*" in
        -l) command cat "$PTD_NOTIFY_TMP/cron" ;;
        -) [ "${PTD_NOTIFY_CRON_WRITE_FAIL:-0}" = 0 ] || return 1
           command cat > "$PTD_NOTIFY_TMP/cron" ;;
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
        '+%Y-%m-%d %H:%M:%S') echo "2026-12-03 14:15:16" ;;
        +%Y-%m-%dT%H:%M:%S+08:00) echo "2026-12-03T14:15:16+08:00" ;;
        +%s%3N)
            if [ "${PTD_DING_DATE_NO_MILLIS:-0}" = 1 ]; then echo 1700000000%3N;
            else echo 1700000000000; fi ;;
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
                    # 长输入说明折行后用三个空格续接，合并后按完整提示应答。
                    unwrapped = transcript.replace(b'\r\n   ', b'')
                    if pending and (found := unwrapped.find(pending[0], offset)) >= 0:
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

    def test_webhooks_use_shorter_connect_timeout_than_telegram(self):
        channels = ('wecom', 'feishu', 'dingtalk', 'webhook')
        for name in channels:
            self.channel(name, name)
            self.replies[f'/{name}'] = (200, b'{"code":0,"errcode":0}', 0)
        self.data['notifications']['telegram'].update(enabled=True, api_route='custom',
                                                      custom_api_base=self.url('telegram'))
        self.save()
        telegram_path = f'/telegram/bot{PRIVATE}telegram/sendMessage'
        self.replies[telegram_path] = (200, b'{"ok":true}', 0)
        for name in channels:
            self.assert_rc(self.cmd(['notify', 'test', name]))
        self.assert_rc(self.cmd(['--send-status', 'telegram']))
        self.assertTrue([path for path, _, _ in self.requests] ==
                        [f'/{name}' for name in channels] + [telegram_path])
        timeouts = (self.folder / 'curl-timeouts').read_text().splitlines()
        self.assertEqual(timeouts[-1], '10 30')
        self.assertEqual(timeouts[:-1], ['5 10'] * len(channels))

    def test_webhook_transport_failure_reasons_are_distinct(self):
        self.channel('wecom', PRIVATE + 'wecom-timeout-7654')
        for curl_rc, reason in ((6, 'DNS 解析失败'), (7, '连接失败'), (28, '传输超时'),
                                (55, '连接或传输失败')):
            with self.subTest(curl_rc=curl_rc):
                result = self.cmd(['notify', 'test', 'wecom'],
                                  env=dict(self.env, PTD_NOTIFY_CURL_RC=str(curl_rc)))
                self.assert_rc(result, 1)
                log = (self.config.parent / 'logs' / 'notification.log').read_text().splitlines()[-1]
                self.assertTrue(log.endswith(f'，{reason}）'))
                self.assertNotIn(PRIVATE, log)
        self.assertEqual(self.requests, [])
        self.assertEqual(len((self.folder / 'curl-timeouts').read_text().splitlines()), 4)

    def test_timeout_leaves_only_one_attempt(self):
        self.channel('wecom', 'slow-wecom')
        self.replies['/slow-wecom'] = (200, b'{"errcode":0}', 12)
        start = time.monotonic()
        self.assert_rc(self.cmd(['notify', 'test', 'wecom'], timeout=13), 1)
        self.assertLess(time.monotonic() - start, 12)
        self.assertEqual([path for path, _, _ in self.requests], ['/slow-wecom'])
        log = (self.config.parent / 'logs' / 'notification.log').read_text()
        self.assertIn('传输超时', log)

    def test_wecom_menu_uses_shared_status_markers(self):
        for enabled, endpoint, expected in (
            (False, '', '○ 未开启'),
            (True, '', '▲ 未设置有效地址'),
            (True, self.url('wecom-status'), '● '),
        ):
            with self.subTest(expected=expected):
                self.data['notifications']['wecom'] = {'enabled': enabled, 'webhook_url': endpoint}
                self.save()
                transcript = self.menu_transcript([('请选择 [0-', b'0')])
                row, = [line for line in transcript.splitlines() if line.startswith('  企业微信  ')]
                self.assertTrue(row.startswith(f'  企业微信  {expected}'), row)

    def test_telegram_menu_uses_quota_readiness_and_fits_40_columns(self):
        for case, fields, expected in (
            ('disabled', {'enabled': False}, '○ 未开启'),
            ('missing-token', {'bot_token': ''}, '▲ 未填写 Bot Token 或接收者'),
            ('missing-recipient', {'chat_id': ''}, '▲ 未填写 Bot Token 或接收者'),
            ('legacy-recipient', {}, '● 已开启 · 定时报告关闭'),
            ('recipient-list', {'chat_ids': ['-100001', '@example_channel']}, '● 已开启 · 定时报告关闭'),
        ):
            with self.subTest(case=case):
                self.data['notifications']['telegram'] = {
                    'enabled': True, 'bot_token': PRIVATE + 'telegram', 'chat_id': '-100001', **fields,
                }
                self.save()
                before = self.config.read_bytes()
                transcript = self.menu_transcript([('请选择 [0-', b'0')], columns=40)
                row, = [line for line in transcript.splitlines() if line.startswith('  Telegram')]
                self.assertEqual(row, f'  Telegram  {expected}')
                self.assertLessEqual(sum(2 if unicodedata.east_asian_width(c) in 'WF' else 1 for c in row), 40)
                self.assertNotIn(PRIVATE, transcript)
                self.assertEqual(self.config.read_bytes(), before)
        self.assertEqual(self.requests, [])

    def test_feishu_menu_masks_input_and_keeps_numbering(self):
        self.channel('feishu', PRIVATE + 'old-feishu-6789', secret=FEISHU_SECRET)
        endpoint = self.url(PRIVATE + 'new-feishu-4567')
        transcript = self.menu_transcript([
            ('请选择 [0-', b'6'), ('请选择 [0-8]', b'1'),
            ('Webhook 地址（回车不变）: ', endpoint.encode()),
            ('请选择 [0-8]', b'0'), ('请选择 [0-', b'0'),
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

    def test_interval_error_names_the_accepted_range(self):
        self.channel('feishu', PRIVATE + 'interval', secret=FEISHU_SECRET)
        before = self.config.read_bytes()
        for value in (b'9', b'0'):
            with self.subTest(value=value):
                transcript = self.menu_transcript([
                    ('请选择 [0-', b'6'), ('请选择 [0-8]', b'3'),
                    ('请选择 [1-8，回车默认 4]: ', value),
                    ('请选择 [0-8]', b'0'), ('请选择 [0-', b'0'),
                ])
                self.assertIn('\n请输入 1-8 的编号。\n', transcript)
                self.assertNotIn('请输入 0-8 的编号。', transcript)
                self.assertEqual(self.config.read_bytes(), before)
        # 渠道菜单本身接受 0，仍提示 0-8。
        transcript = self.menu_transcript([
            ('请选择 [0-', b'6'), ('请选择 [0-8]', b'9'),
            ('请选择 [0-8]', b'0'), ('请选择 [0-', b'0'),
        ])
        self.assertIn('\n请输入 0-8 的编号。\n', transcript)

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
        # Simulate a legacy configuration saved before the enable check.
        self.data = self.cfg()
        self.data['notifications']['feishu']['webhook_url'] = ''
        self.save()
        before = self.config.read_bytes()
        self.assert_rc(self.cmd(['notify', 'test', 'feishu']), 1)
        self.assert_rc(self.cmd(['--send-status', 'feishu']))
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(self.requests, [])
        self.assertEqual(self.cfg()['notifications']['quota_alerts']['state'], {})
        result = self.cmd(['--self-check'])
        self.assertEqual(result.returncode, 1)
        self.assertIn('飞书已开启但'.encode(), result.stdout)
        self.assertNotIn(PRIVATE.encode(), result.stdout + result.stderr)
        self.assertEqual(self.config.read_bytes(), before)

    def test_webhook_cli_rejects_enabled_blank_address_without_writes(self):
        cron = self.folder / 'cron'
        for channel in ('wecom', 'feishu', 'dingtalk', 'webhook'):
            with self.subTest(channel=channel):
                self.data = self.cfg()
                self.data['notifications'][channel] = {
                    'enabled': False, 'status_notifications': {'enabled': True, 'interval': '15m'},
                }
                self.save()
                before = self.config.read_bytes(), self.config.stat().st_mtime_ns, cron.read_bytes()
                with self.subTest(action='enable'):
                    result = self.cmd(['notify', channel, '--enable'])
                    self.assert_rc(result, 2)
                    self.assertIn('请先填写地址再开启'.encode(), result.stderr)
                    self.assertEqual((self.config.read_bytes(), self.config.stat().st_mtime_ns, cron.read_bytes()), before)

                endpoint = (self.url(f'{PRIVATE}{channel}-valid') + '\n').encode()
                self.assert_rc(self.cmd(['notify', channel, '--enable', '--url', '-'], endpoint))
                self.assertTrue(self.cfg()['notifications'][channel]['enabled'])
                self.assertIn(f' --send-status {channel} ', cron.read_text())
                before = self.config.read_bytes(), self.config.stat().st_mtime_ns, cron.read_bytes()
                with self.subTest(action='clear-while-enabled'):
                    result = self.cmd(['notify', channel, '--url', '-'], b'\n')
                    self.assert_rc(result, 2)
                    self.assertIn('请先填写地址再开启'.encode(), result.stderr)
                    self.assertEqual((self.config.read_bytes(), self.config.stat().st_mtime_ns, cron.read_bytes()), before)

                self.assert_rc(self.cmd(['notify', channel, '--url', '-', '--disable'], b'\n'))
                stored = self.cfg()['notifications'][channel]
                self.assertFalse(stored['enabled'])
                self.assertEqual(stored['webhook_url'], '')
                self.assertNotIn(f' --send-status {channel} ', cron.read_text())
        self.assertEqual(self.requests, [])

    def test_webhook_cli_can_enable_using_stored_address(self):
        self.channel('feishu', PRIVATE + 'stored-address', enabled=False,
                     status_notifications={'enabled': True, 'interval': '15m'})
        before = self.cfg()['notifications']['feishu']['webhook_url']
        self.assert_rc(self.cmd(['notify', 'feishu', '--enable']))
        self.assertEqual(self.cfg()['notifications']['feishu']['webhook_url'], before)
        self.assertTrue(self.cfg()['notifications']['feishu']['enabled'])
        self.assertIn(' --send-status feishu ', (self.folder / 'cron').read_text())
        self.assertEqual(self.requests, [])

    def test_webhook_menu_refuses_enabling_without_address(self):
        self.data['notifications']['wecom']['webhook_url'] = ''
        self.save()
        cron = self.folder / 'cron'
        before = self.config.read_bytes(), self.config.stat().st_mtime_ns, cron.read_bytes()
        transcript = self.menu_transcript([
            ('请选择 [0-8]', b'2'), ('请选择 [0-6]', b'6'),
            ('请选择 [0-6]', b'0'), ('请选择 [0-8]', b'0'),
        ])
        self.assertIn('请先填写地址再开启', transcript)
        self.assertEqual((self.config.read_bytes(), self.config.stat().st_mtime_ns, cron.read_bytes()), before)
        self.assertEqual(self.requests, [])

    def test_saved_config_with_failed_cron_says_saved_and_how_to_repair(self):
        cron = self.folder / 'cron'
        log = self.config.parent / 'logs' / 'notification.log'
        warning = '配置已保存，但定时任务没有更新。请运行 dog --repair 修复。'
        self.data['notifications']['feishu'] = {
            'enabled': False, 'status_notifications': {'enabled': True, 'interval': '15m'},
        }
        self.save()
        failing = {**self.env, 'PTD_NOTIFY_CRON_WRITE_FAIL': '1'}
        endpoint = (self.url(PRIVATE + 'cron-fail') + '\n').encode()
        before = cron.read_bytes()
        result = self.cmd(['notify', 'feishu', '--enable', '--url', '-'], endpoint, env=failing)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.folder / 'leaked-argv').exists())
        self.assertIn(('飞书' + warning).encode(), result.stderr)
        stored = self.cfg()['notifications']['feishu']
        self.assertTrue(stored['enabled'])
        self.assertEqual(stored['webhook_url'], self.url(PRIVATE + 'cron-fail'))
        self.assertEqual(cron.read_bytes(), before)
        self.assertIn('飞书' + warning, log.read_text())

        self.env = failing
        transcript = self.menu_transcript([
            ('请选择 [0-', b'6'), ('请选择 [0-8]', b'6'),
            ('请选择 [0-8]', b'0'), ('请选择 [0-', b'0'),
        ])
        self.assertIn('飞书' + warning, transcript)
        self.assertFalse(self.cfg()['notifications']['feishu']['enabled'])
        self.assertEqual(cron.read_bytes(), before)
        self.assertEqual(self.requests, [])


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
        self.channel('dingtalk', 'cron-ding', status_notifications={'enabled': True, 'interval': '30m'})
        self.channel('webhook', PRIVATE + 'cron-webhook-2035', header='X-Auth: ' + PRIVATE + 'cron-header',
                     status_notifications={'enabled': True, 'interval': '6h'})
        self.channel('wecom', 'cron-wecom', status_notifications={'enabled': True, 'interval': '1h'})
        names = ('feishu', 'dingtalk', 'webhook')
        schedules = {'feishu': '*/15 * * * *', 'dingtalk': '*/30 * * * *',
                     'webhook': '0 */6 * * *', 'wecom': '0 * * * *'}
        self.assert_rc(self.cmd(['--refresh-notification-cron']))
        cron = self.folder / 'cron'
        content = cron.read_text()
        for name, schedule in schedules.items():
            self.assertIn(f'{schedule} {self.folder}/dog --send-status {name} >/dev/null 2>&1  # port-traffic-dog {name}\n',
                          content)
        self.assertIn(OTHER_CRON, content)
        self.assertNotIn(PRIVATE, content)
        self.assertTrue((self.folder / 'shared-cron.lock').is_file())
        old = self.folder / 'old.sh'
        old.write_bytes(subprocess.check_output(['git', '-C', str(ROOT), 'show', f'{PREVIOUS}:port-traffic-dog.sh']))
        state = {name: self.cfg()['notifications'][name] for name in names}
        self.assert_rc(self.cmd(['machine', '--reset-day', '15'], script=old))
        self.assertEqual(self.cfg()['global']['machine_reset_day'], 15)
        self.assertEqual({name: self.cfg()['notifications'][name] for name in names}, state)
        self.assert_rc(self.cmd(['--refresh-notification-cron'], script=old))
        self.assertEqual(cron.read_text(), ''.join(line for line in content.splitlines(keepends=True)
                                                   if not any(f'--send-status {name} ' in line for name in names)))
        self.assert_rc(self.cmd(['--refresh-notification-cron']))
        self.assertEqual(cron.read_text(), content)
        self.assertEqual(self.requests, [])
        for script in (old, DOG):
            env = dict(self.env, DOG_NOTIFY_TEST_SCRIPT=str(script))
            env.pop('TRAFFIC_TOOLS_CRONTAB_LOCK_FILE')
            result = self.functions('printf "%s\\n" "$CRONTAB_SHARED_LOCK_FILE"', env=env)
            self.assert_rc(result)
            self.assertEqual(result.stdout, b'/run/lock/traffic-tools-crontab.lock\n')

    def test_dingtalk_signature_query_and_keyword(self):
        endpoint = self.url(PRIVATE + 'ding-7890?marker=first&access_token=fixture-private-key-2468')
        secret = 'SECtestsecret'
        self.replies['/fixture-private-ding-7890'] = (200, b'{"errcode":0}', 0)
        self.assert_rc(self.cmd(['notify', 'dingtalk', '--url', '-', '--secret', '-',
                                 '--keyword', '钉钉通知', '--enable'], f'{endpoint}\n{secret}\n'.encode()))
        state = self.cfg()['notifications']['dingtalk']
        self.assertEqual((state['webhook_url'], state['secret'], state['keyword'], state['enabled']),
                         (endpoint, secret, '钉钉通知', True))
        self.assert_rc(self.cmd(['notify', 'test', 'dingtalk']))
        self.assertEqual(len(self.requests), 1)
        target, headers, body = self.requests[0]
        sign = '7LVwF0dAF3/+MRRulbpE4y72Ogzykc6bS2nG4I99T4s='
        self.assertEqual(target, urlsplit(endpoint).path + '?' + urlsplit(endpoint).query +
                         '&timestamp=1700000000000&sign=' + quote(sign, safe=''))
        self.assertEqual(headers.get('Content-Type'), 'application/json')
        payload = json.loads(body)
        self.assertEqual(set(payload), {'msgtype', 'text'})
        self.assertEqual(payload['msgtype'], 'text')
        self.assertTrue(payload['text']['content'].startswith('钉钉通知 '))
        log = (self.config.parent / 'logs' / 'notification.log').read_text()
        for item in (PRIVATE, secret, sign, quote(sign, safe='')):
            self.assertTrue(item not in log, '钉钉凭据出现在日志')
        self.assertIn('…2468', log)
        env = dict(self.env, PTD_DING_DATE_NO_MILLIS='1')
        self.assert_rc(self.cmd(['notify', 'test', 'dingtalk'], env=env))
        self.assertEqual(self.requests[1][0], target)

    def test_dingtalk_body_limit_and_business_code(self):
        self.channel('dingtalk', 'long-ding')
        self.replies['/long-ding'] = (200, b'{"errcode":0}', 0)
        text = ('中文😀\n"\\' * 5500).encode()
        self.assert_rc(self.functions('text=$(command cat)\nwebhook_send dingtalk "$text" status info 状态报告', text))
        target, _, body = self.requests[0]
        self.assertEqual(target, '/long-ding')
        self.assertGreater(len(body), 19970)
        self.assertLessEqual(len(body), 20000)
        view = json.loads(body)['text']['content']
        prefix, suffix = view[:-len('…（已截断）')], view[-len('…（已截断）'):]
        self.assertEqual(suffix, '…（已截断）')
        self.assertTrue(text.startswith(prefix.encode()))
        for code, response, rc in [(201, b'{"errcode":0}', 0), (200, b'{"errcode":9}', 1),
                                   (200, b'{"errcode":"0"}', 1), (429, b'{"errcode":0}', 1)]:
            with self.subTest(code=code, expected=rc):
                self.replies['/long-ding'] = (code, response, 0)
                before = len(self.requests)
                self.assert_rc(self.cmd(['notify', 'test', 'dingtalk']), rc)
                self.assertEqual(len(self.requests), before + 1)

    def test_dingtalk_quota_retry_and_ready_schedule(self):
        self.channel('feishu', 'other-feishu')
        self.channel('dingtalk', 'ding-quota', status_notifications={'enabled': True, 'interval': '30m'})
        self.replies['/ding-quota'] = (200, b'{"errcode":9}', 0)
        self.assert_rc(self.cmd(['--refresh-notification-cron']))
        cron = self.folder / 'cron'
        self.assertIn(' --send-status dingtalk ', cron.read_text())
        self.assert_rc(self.functions('quota_alerts_tick'), 1)
        self.assertCountEqual([path for path, _, _ in self.requests], ['/other-feishu', '/ding-quota'])
        state = self.cfg()['notifications']['quota_alerts']['state']['m1']['sent']
        self.assertIsNotNone(state['feishu']['80'])
        self.assertNotIn('80', state.get('dingtalk', {}))
        self.replies['/ding-quota'] = (200, b'{"errcode":0}', 0)
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(len(self.requests), 3)
        self.assertEqual(self.requests[-1][0], '/ding-quota')
        self.assertTrue(json.loads(self.requests[-1][2])['text']['content'].startswith('配额提前告警：已达 80%'))
        self.assert_rc(self.cmd(['notify', 'dingtalk', '--disable', '--url', '-'], b'\n'))
        self.assertNotIn(' --send-status dingtalk ', cron.read_text())
        self.assert_rc(self.cmd(['--send-status', 'dingtalk']))
        self.assert_rc(self.cmd(['notify', 'test', 'dingtalk']), 1)
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(len(self.requests), 3)

    def test_dingtalk_menu_slot_and_hidden_signing_input(self):
        self.channel('dingtalk', 'ding-menu')
        summary = self.menu_transcript([('请选择 [0-', b'0')])
        self.assertIn('7. 钉钉设置', summary)
        secret = (PRIVATE + 'new-ding-secret').encode()
        transcript = self.menu_transcript([
            ('请选择 [0-', b'7'), ('请选择 [0-8]', b'7'),
            ('签名密钥（机器人开了“加签”才需要；回车不变，输入 - 清除）: ', secret),
            ('请选择 [0-8]', b'0'), ('请选择 [0-', b'0'),
        ])
        self.assertIn('6. 飞书设置', transcript)
        self.assertIn('7. 钉钉设置', transcript)
        self.assertIn('钉钉      ●', transcript)
        self.assertNotIn(PRIVATE, transcript)
        self.assertEqual(self.cfg()['notifications']['dingtalk']['secret'], secret.decode())

    def test_generic_webhook_events_headers_and_http_status(self):
        plain = ThreadingHTTPServer(('127.0.0.1', 0), Recorder)
        plain.fixture = self
        thread = threading.Thread(target=plain.serve_forever, kwargs={'poll_interval': 0.02})
        thread.start()
        self.addCleanup(plain.server_close)
        self.addCleanup(thread.join, 5)
        self.addCleanup(plain.shutdown)
        self.env['PTD_NOTIFY_PLAIN_PORT'] = str(plain.server_port)
        endpoint = f'http://127.0.0.1:{plain.server_port}/{PRIVATE}generic-1597'
        header = 'Authorization: Bearer ' + PRIVATE + 'bearer-header'
        self.select_generic_endpoint(endpoint, header)
        self.replies['/fixture-private-generic-1597'] = (204, b'', 0)
        self.assert_rc(self.cmd(['notify', 'test', 'webhook']))
        self.assert_generic_event(self.requests[-1], 'test', 'info', '测试消息', '端口流量狗测试消息')
        expected = self.cmd(['status'])
        self.assert_rc(expected)
        self.assert_rc(self.cmd(['--send-status', 'webhook']))
        report = self.assert_generic_event(self.requests[-1], 'status', 'info', '状态报告', '状态: 监控中')
        self.assertEqual(report['text'], expected.stdout.decode().rstrip('\n'))
        nft = self.folder / 'nft.json'
        saved = nft.read_bytes()
        nft.write_text('{"nftables": []}')
        self.assert_rc(self.cmd(['--send-status', 'webhook']), 2)
        self.assert_generic_event(self.requests[-1], 'status', 'warning', '状态报告', '流量读取失败')
        nft.write_bytes(saved.replace(b'40960', b'46080'))
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assert_generic_event(self.requests[-2], 'quota_warning', 'warning', '配额提前告警 80%', '已达 80%')
        self.assert_generic_event(self.requests[-1], 'quota_warning', 'critical', '配额提前告警 90%', '已达 90%')
        for code, response, rc in [(204, b'', 0), (200, b'plain receiver reply', 0),
                                   (299, b'{"errcode":9}', 0), (302, b'', 1), (503, b'{"code":0}', 1)]:
            with self.subTest(code=code):
                self.replies['/fixture-private-generic-1597'] = (code, response, 0)
                before = len(self.requests)
                self.assert_rc(self.cmd(['notify', 'test', 'webhook']), rc)
                self.assertEqual(len(self.requests), before + 1)
        log = (self.config.parent / 'logs' / 'notification.log').read_text()
        self.assertNotIn(PRIVATE, log)
        self.assertIn('…1597', log)
        self.assertIn('HTTP 503', log)

    def select_generic_endpoint(self, endpoint, header):
        self.assert_rc(self.cmd(['notify', 'webhook', '--url', '-', '--header', '-', '--enable'],
                                f'{endpoint}\n{header}\n'.encode()))
        state = self.cfg()['notifications']['webhook']
        self.assertEqual((state['webhook_url'], state['header'], state['enabled']), (endpoint, header, True))
        self.assertEqual(stat.S_IMODE(self.config.stat().st_mode), 0o600)

    def assert_generic_event(self, request, event, level, title, text):
        path, headers, raw = request
        self.assertEqual(path, '/fixture-private-generic-1597')
        self.assertEqual(headers.get('Authorization'), 'Bearer ' + PRIVATE + 'bearer-header')
        self.assertEqual(headers['Content-Type'], 'application/json')
        value = json.loads(raw)
        self.assertEqual(set(value), {'source', 'version', 'host', 'event', 'level', 'title', 'text', 'time'})
        expected_version = self.cmd(['--version']).stdout.decode().strip().split()[-1].lstrip('v')
        self.assertEqual((value['source'], value['version'], value['host']),
                         ('port-traffic-dog', expected_version, 'node.example.invalid'))
        self.assertEqual((value['event'], value['level'], value['title']), (event, level, title))
        self.assertIn(text, value['text'])
        self.assertEqual(datetime.fromisoformat(value['time']).utcoffset(), timedelta(hours=8))
        return value

    def test_generic_header_validation_preserves_credentials_and_transport(self):
        endpoint = self.url(PRIVATE + 'generic-1597')
        header = 'Authorization: Bearer ' + PRIVATE + 'bearer-header'
        self.select_generic_endpoint(endpoint, header)
        original = self.config.read_bytes()
        for bad in ('No-colon', 'Without Space: bad\rvalue', 'Bad Name: x', 'Host: example.invalid',
                    'CONTENT-TYPE: text/plain', 'Content-Length: 0', 'Transfer-Encoding: chunked',
                    'Expect: 100-continue', 'Connection: close', 'Proxy-Authorization: x'):
            with self.subTest(name=bad.split(':', 1)[0]):
                rejected = self.cmd(['notify', 'webhook', '--header', '-', '--disable'], f'{bad}\n'.encode())
                self.assert_rc(rejected, 2)
                self.assertEqual(self.config.read_bytes(), original)
                self.assertIn('须为一行 Name: Value'.encode(), rejected.stderr)
                self.assertIn('proxy-*、host、content-type、content-length、transfer-encoding'.encode(), rejected.stderr)
                self.assertIn('expect、connection、upgrade、trailer、te、keep-alive'.encode(), rejected.stderr)
        self.assert_rc(self.cmd(['notify', 'webhook', '--header', header]), 2)
        self.assertEqual(self.config.read_bytes(), original)
        self.replies['/fixture-private-generic-1597'] = (200, b'{}', 0)
        injection_shaped = 'X-Synthetic: a"\\b'
        self.assert_rc(self.cmd(['notify', 'webhook', '--header', '-'], f'{injection_shaped}\n'.encode()))
        self.assert_rc(self.cmd(['notify', 'test', 'webhook']))
        self.assertEqual(self.requests[-1][1]['X-Synthetic'], 'a"\\b')
        self.assert_rc(self.cmd(['notify', 'webhook', '--header', '-'], b'\n'))
        self.assert_rc(self.cmd(['notify', 'test', 'webhook']))
        self.assertNotIn('X-Synthetic', self.requests[-1][1])

    def test_generic_webhook_menu_masks_header_and_warns_on_plain_http(self):
        self.channel('webhook', 'unused')
        self.data['notifications']['webhook']['webhook_url'] = 'http://example.invalid/' + PRIVATE + 'hook-2468'
        self.save()
        summary = self.menu_transcript([('请选择 [0-', b'0')])
        self.assertIn('6. 飞书设置', summary)
        self.assertIn('7. 钉钉设置', summary)
        self.assertIn('8. 通用 Webhook 设置', summary)
        header = ('Authorization: Bearer ' + PRIVATE + 'ui-hidden').encode()
        transcript = self.menu_transcript([
            ('请选择 [0-8]', b'8'), ('请选择 [0-7]', b'7'),
            ('自定义请求头（回车不变，输入 - 清除）: ', header),
            ('请选择 [0-7]', b'0'), ('请选择 [0-8]', b'0'),
        ])
        self.assertIn('HTTP 明文传输', transcript)
        self.assertIn('…2468', transcript)
        self.assertNotIn(PRIVATE, transcript)
        self.assertEqual(self.cfg()['notifications']['webhook']['header'], header.decode())

    def test_generic_menu_enter_keeps_header_and_dash_clears_it(self):
        header = 'X-Auth: ' + PRIVATE + 'header-to-clear'
        self.channel('webhook', 'menu-header-clear', header=header)
        before = self.config.read_bytes()

        def edit_header(value):
            return self.menu_transcript([
                ('请选择 [0-8]', b'8'), ('请选择 [0-7]', b'7'),
                ('自定义请求头（', value), ('请选择 [0-7]', b'0'), ('请选择 [0-8]', b'0'),
            ])

        edit_header(b'')
        self.assertEqual(self.config.read_bytes(), before)
        transcript = edit_header(b'-')
        self.assertEqual(self.cfg()['notifications']['webhook']['header'], '')
        self.assertIn('自定义请求头（回车不变，输入 - 清除）', transcript)
        self.assertNotIn(PRIVATE, transcript)
        self.assertEqual(stat.S_IMODE(self.config.stat().st_mode), 0o600)
        self.assertEqual(self.requests, [])

    def test_signing_menus_enter_keeps_and_dash_clears(self):
        secret = PRIVATE + 'signed-secret-to-clear'
        for channel, selection in (('feishu', b'6'), ('dingtalk', b'7')):
            self.data = self.cfg()
            self.channel(channel, f'{channel}-menu-clear', secret=secret, keyword='已存关键词')
            prompts = (
                ('secret', b'7', '签名密钥（机器人开了“加签”才需要；回车不变，输入 - 清除）: '),
                ('keyword', b'8', '关键词（机器人设了“自定义关键词”才需要，会加在消息开头；回车不变，输入 - 清除）: '),
            )
            for field, choice, prompt in prompts:
                with self.subTest(channel=channel, field=field):
                    before = self.config.read_bytes()

                    def edit_field(value):
                        return self.menu_transcript([
                            ('请选择 [0-8]', selection), ('请选择 [0-8]', choice),
                            (prompt, value), ('请选择 [0-8]', b'0'), ('请选择 [0-8]', b'0'),
                        ])

                    edit_field(b'')
                    self.assertEqual(self.config.read_bytes(), before)
                    transcript = edit_field(b'-')
                    self.assertEqual(self.cfg()['notifications'][channel][field], '')
                    self.assertIn(prompt, transcript.replace('\n   ', ''))
                    for line in transcript.splitlines():
                        width = sum(2 if unicodedata.east_asian_width(c) in 'WF' else 1 for c in line)
                        self.assertLessEqual(width, 40, repr(line))
                    self.assertNotIn(PRIVATE, transcript)
        self.assertEqual(self.requests, [])

    def test_cli_keeps_literal_dash_for_signing_fields(self):
        self.channel('feishu', 'cli-literal-dash')
        self.assert_rc(self.cmd(['notify', 'feishu', '--secret', '-', '--keyword', '-'], b'-\n'))
        channel = self.cfg()['notifications']['feishu']
        self.assertEqual((channel['secret'], channel['keyword']), ('-', '-'))
        self.assertEqual(self.requests, [])

    def test_generic_quota_retries_only_failed_channel(self):
        self.channel('webhook', 'generic-retry', webhook_url='',
                     status_notifications={'enabled': True, 'interval': '6h'})
        self.assert_rc(self.cmd(['--refresh-notification-cron']))
        cron = self.folder / 'cron'
        self.assertNotIn(' --send-status webhook ', cron.read_text())
        self.assert_rc(self.cmd(['--send-status', 'webhook']))
        self.assert_rc(self.cmd(['notify', 'test', 'webhook']), 1)
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(self.cfg()['notifications']['quota_alerts']['state'], {})
        self.assertEqual(self.requests, [])
        check = self.cmd(['--self-check'])
        self.assert_rc(check, 1)
        self.assertIn('通用 Webhook已开启但未设置 Webhook 或地址无效'.encode(), check.stdout)

        self.data = self.cfg()
        self.channel('feishu', 'generic-other')
        self.replies['/generic-retry'] = (503, b'{}', 0)
        self.assert_rc(self.cmd(['notify', 'webhook', '--url', '-'], f'{self.url("generic-retry")}\n'.encode()))
        self.assertIn(' --send-status webhook ', cron.read_text())
        self.assert_rc(self.functions('quota_alerts_tick'), 1)
        self.assertCountEqual([path for path, _, _ in self.requests], ['/generic-other', '/generic-retry'])
        state = self.cfg()['notifications']['quota_alerts']['state']['m1']['sent']
        self.assertIsNotNone(state['feishu']['80'])
        self.assertNotIn('80', state.get('webhook', {}))
        self.replies['/generic-retry'] = (204, b'', 0)
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(len(self.requests), 3)
        self.assertEqual(self.requests[-1][0], '/generic-retry')
        self.assert_rc(self.cmd(['notify', 'webhook', '--disable', '--url', '-'], b'\n'))
        self.assertNotIn(' --send-status webhook ', cron.read_text())
        self.assert_rc(self.cmd(['--send-status', 'webhook']))
        self.assert_rc(self.cmd(['notify', 'test', 'webhook']), 1)
        self.assert_rc(self.functions('quota_alerts_tick'))
        self.assertEqual(len(self.requests), 3)

    def test_export_keeps_migration_credentials_in_private_archive(self):
        endpoint = PRIVATE + 'export-address-9876'
        self.channel('feishu', endpoint, secret=FEISHU_SECRET)
        self.channel('dingtalk', PRIVATE + 'ding-address-2233', secret=PRIVATE + 'ding-secret')
        self.channel('wecom', PRIVATE + 'wecom-address-5432')
        self.channel('webhook', PRIVATE + 'export-webhook-5478', header='X-Auth: ' + PRIVATE + 'export-header')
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
        self.assertEqual(result.stdout.decode().splitlines()[-2:],
                         [f'已导出：{archive}', '文件里有通知凭据，不要发给别人。'])

    def test_import_restores_new_channels_or_rolls_back_whole_config(self):
        status = {'status_notifications': {'enabled': True, 'interval': '15m'}}
        self.channel('feishu', PRIVATE + 'import-feishu', secret=FEISHU_SECRET, keyword='流量', **status)
        self.channel('dingtalk', PRIVATE + 'import-ding', secret=PRIVATE + 'ding-secret')
        self.channel('wecom', PRIVATE + 'import-wecom')
        self.channel('webhook', PRIVATE + 'import-webhook', header='X-Auth: ' + PRIVATE + 'import-header', **status)
        exported = self.cfg()['notifications']
        self.assert_rc(self.functions('export_config "$PTD_NOTIFY_TMP"'))
        archive, = self.folder.glob('port-traffic-dog-config-*.tar.gz')

        # 运行时重建在测试里视为成功（真实 nft/tc 不在本用例范围），由 PTD_IMPORT_FAIL 控制失败。
        runtime = ('teardown_runtime() { :; }; tc_restore_all() { :; }; stats_rebaseline_all() { :; }\n'
                   'nft_rebuild_all() { [ "${PTD_IMPORT_FAIL:-0}" = 0 ]; }\n')
        replace = ('config_update \'.notifications |= with_entries('
                   'if .key == "quota_alerts" then . else .value = {enabled: false} end)\' && cron_sync\n')
        cron = self.folder / 'cron'
        names = ('config.json', 'traffic_data.json', 'traffic_stats.json', 'reset_history.json')

        with self.subTest(case='success'):
            self.assert_rc(self.functions(replace))
            self.assertNotIn(' --send-status ', cron.read_text())
            result = self.functions(runtime + f"DOG_NONINTERACTIVE=true import_config '{archive}'")
            self.assert_rc(result)
            self.assertNotIn(PRIVATE.encode(), result.stdout + result.stderr)
            self.assertEqual(self.cfg()['notifications'], exported)
            self.assertEqual(stat.S_IMODE(self.config.stat().st_mode), 0o600)
            rows = cron.read_text()
            for channel in ('feishu', 'webhook'):
                self.assertIn(f' --send-status {channel} ', rows)
            for channel in ('dingtalk', 'wecom'):
                self.assertNotIn(f' --send-status {channel} ', rows)
            for line in OTHER_CRON.splitlines():
                self.assertIn(line, rows.splitlines())

        with self.subTest(case='rollback'):
            self.assert_rc(self.functions(replace))
            before = {name: (self.config.parent / name).read_bytes() for name in names
                      if (self.config.parent / name).exists()}
            before_cron = cron.read_bytes()
            failing = {**self.env, 'PTD_IMPORT_FAIL': '1'}
            result = self.functions(runtime + f"DOG_NONINTERACTIVE=true import_config '{archive}'", env=failing)
            self.assert_rc(result, 1)
            self.assertIn('导入失败，正在恢复原配置'.encode(), result.stderr)
            after = {name: (self.config.parent / name).read_bytes() for name in names
                     if (self.config.parent / name).exists()}
            # 导入前会先刷新一次流量灾备（traffic_data.json 的时间戳可能变），配置必须逐字节还原。
            self.assertEqual(sorted(after), sorted(before))
            self.assertEqual(after['config.json'], before['config.json'])
            self.assertEqual(stat.S_IMODE(self.config.stat().st_mode), 0o600)
            self.assertEqual(cron.read_bytes(), before_cron)
        self.assertEqual(self.requests, [])


if __name__ == '__main__':
    unittest.main(verbosity=2)
