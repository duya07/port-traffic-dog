#!/usr/bin/env python3
"""Capture the real component in a PTY; only external commands use fixtures."""
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pty
import re
import select
import struct
import subprocess
import termios
import time
import unicodedata
import unittest


ROOT = Path(__file__).resolve().parents[1]
namespace = {'__name__': 'guard_lifecycle_fixture', '__file__': str(ROOT / 'tests/ip-guard-lifecycle.py')}
exec(compile(Path(namespace['__file__']).read_text(), namespace['__file__'], 'exec'), namespace)
ANSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')


def plain(text):
    return ANSI.sub('', text)


def width(text):
    return sum(0 if unicodedata.combining(c) else 2 if unicodedata.east_asian_width(c) in 'WF' else 1
               for c in plain(text))


class GuardUI(unittest.TestCase):
    def setUp(self):
        self.base = namespace['Lifecycle']('runTest')
        self.base.setUp()
        self.addCleanup(self.base.doCleanups)
        self.base.env.update(TERM='xterm-256color', NO_COLOR='')
        self.base.command('clear', "printf '\\033[2J\\033[H'\n")

    def configured(self):
        self.base.configured()
        ports = {'8443': {'max_ips': 4, 'max_connections': 20, 'idle_timeout': 300},
                 '9000': {'max_ips': 0, 'max_connections': 10, 'idle_timeout': 300},
                 '9443': {'max_ips': 2, 'max_connections': 0, 'idle_timeout': 300}}
        self.base.write_config(ports)
        now = int(time.time())
        sources = [{'ip': '2001:db8:ffff:ffff:ffff:ffff:ffff:ffff', 'connections': 999, 'last_seen': now}]
        sources += [{'ip': f'192.0.2.{i}', 'connections': 60-i, 'last_seen': now-60} for i in range(1, 49)]
        sources += [{'ip': '192.0.2.250', 'connections': 0, 'last_seen': now-120},
                    {'ip': '198.51.100.99', 'connections': 0, 'last_seen': now-120}]
        self.data = {'owner': 'port-traffic-dog-ip-guard:v2', 'pid': os.getpid(), 'queue': 47683,
                     'updated_at': now, 'config_sha256': hashlib.sha256(self.base.config.read_bytes()).hexdigest(),
                     'started_at': now - 3*86400 - 4*3600, 'rejected_total': 17,
                     'last_reject': {'at': now-120, 'port': 8443, 'source': '198.51.100.254', 'reason': 'ip_limit'},
                     'ports': {'8443': {'online_ips': 3, 'connections': 18, 'idle_ips': 1, 'rejected': 10,
                                        'sources': sources, 'sources_truncated': True},
                               '9000': {'online_ips': 99, 'connections': 3, 'idle_ips': 0, 'rejected': 7},
                               '9443': {'online_ips': 1, 'connections': 88, 'idle_ips': 0, 'rejected': 0}}}
        self.save_state()
        self.base.queue.write_text(f'47683 {os.getpid()} 0 0\n')

    def save_state(self):
        self.data['updated_at'] = int(time.time())
        self.base.state.write_text(json.dumps(self.data))

    def render(self, columns=80, keys='0\n', no_color='', term='xterm-256color', eof=False,
               script=namespace['GUARD'], args=()):
        master, slave = pty.openpty()
        process = None
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 60, columns, 0, 0))
            attrs = termios.tcgetattr(slave)
            attrs[3] &= ~(termios.ECHO | termios.ECHONL)
            termios.tcsetattr(slave, termios.TCSANOW, attrs)
            env = dict(self.base.env, NO_COLOR=no_color, TERM=term)
            env.pop('COLUMNS', None)
            process = subprocess.Popen(['bash', str(script), *args], stdin=slave, stdout=slave,
                                       stderr=slave, env=env, pass_fds=(self.base.fd,))
            os.close(slave)
            slave = -1
            os.write(master, keys.encode() + (attrs[6][termios.VEOF] if eof else b''))
            chunks = []
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                ready, _, _ = select.select([master], [], [], .1)
                if ready:
                    try:
                        block = os.read(master, 65536)
                    except OSError as error:
                        if error.errno != errno.EIO:
                            raise
                        break
                    if not block:
                        break
                    chunks.append(block)
                elif process.poll() is not None:
                    break
            output = b''.join(chunks).decode().replace('\r', '')
            self.assertEqual(process.wait(timeout=1), 0, output)
            return output
        finally:
            if process is not None and process.poll() is None:
                process.kill()
                process.wait()
            if slave != -1:
                os.close(slave)
            os.close(master)

    def assert_width(self, output, columns):
        for line in output.splitlines():
            self.assertLessEqual(width(line), columns, repr(line))

    def test_tty_width_and_menu_layout(self):
        self.configured()
        before = self.base.snapshot()
        for columns in (80, 60, 40):
            with self.subTest(columns=columns):
                output = self.render(columns)
                text = plain(output)
                self.assert_width(output, columns)
                self.assertIn('\x1b[1;36m', output)
                self.assertIn('\x1b[2J', output)
                self.assertIn(' ' + '─' * min(columns - 2, 76), text.splitlines())
                self.assertIn('● 运行中', text)
                self.assertIn('47683', text)
                self.assertIn('3 天 4 小时', text)
                self.assertIn('自启动以来拒绝 17 次', text)
                self.assertIn('6. 端口详情', text)
                self.assertNotIn('NAT', text)
                self.assertNotIn('INPUT', text)
                self.assertNotIn('198.51.100.254', text)
                for item in range(7):
                    self.assertRegex(text, rf'(?m)\b{item}\. ')
                if columns >= 60:
                    starts = [width(line.split(f'{item}. ', 1)[0]) for item in (4, 5, 6)
                              for line in text.splitlines() if f'{item}. ' in line]
                    self.assertEqual(starts, [24, 24, 24])
                else:
                    self.assertNotRegex(text, r'1\. .*4\. ')
        self.assertEqual(before, self.base.snapshot())

    def test_uninstall_confirmation_names_ip_guard(self):
        self.configured()
        before = self.base.snapshot()
        for columns in (80, 60, 40):
            with self.subTest(columns=columns):
                output = self.render(columns, keys='n\n', no_color='1', args=('--uninstall',))
                self.assertIn('确认卸载这个组件？会删除它的限制规则、服务、配置和日志 [y/N]',
                              output.replace('\n', ''))
                self.assertNotIn('测试功能', output)
                self.assert_width(output, columns)
                self.assertEqual(self.base.snapshot(), before)

    def test_title_matches_dog_at_all_widths(self):
        title = '在线 IP 与连接数限制'
        for columns in (80, 60, 40, 27):
            with self.subTest(columns=columns):
                output = self.render(columns)
                all_lines = output.splitlines()
                index = next(index for index, line in enumerate(all_lines) if title in line)
                lines = all_lines[index:index + 2]
                self.assertEqual(lines[0], ' \x1b[1;36m' + title + '\x1b[0m')
                self.assertEqual(lines[1], ' \x1b[2m' + '─' * min(columns - 2, 76) + '\x1b[0m')
                self.assertNotIn('测试中', output)
                self.assert_width('\n'.join(lines), columns)

    def test_wrapped_rejection_summary_keeps_indent(self):
        self.configured()
        for columns in (60, 40):
            with self.subTest(columns=columns):
                output = self.render(columns, no_color='1')
                lines = output.splitlines()
                index = lines.index('  自启动以来拒绝 17 次')
                self.assertRegex(lines[index + 1], r'^  最近 \d\d-\d\d \d\d:\d\d 端口 8443')
                self.assertIn('在线 IP 已满', '\n'.join(lines[index + 1:index + 3]))
                self.assert_width(output, columns)

    def test_offline_unlimited_values_keep_unknown_usage(self):
        self.configured()
        self.data['pid'] = 2147483647
        self.save_state()
        before = self.base.snapshot()
        output = self.render(60, keys='6\n9000\n\n0\n', no_color='1')
        menu, details = output.split('端口 9000 详情', 1)
        details = details.split('按回车继续', 1)[0]
        self.assertRegex(menu, r'9000\s+未知 / 不限\s+未知 / 10')
        self.assertRegex(menu, r'9443\s+未知 / 2\s+未知 / 不限')
        self.assertIn('在线 IP 未知 / 不限', details)
        self.assertIn('连接 未知 / 10', details)
        self.assertEqual(before, self.base.snapshot())

    def test_no_ansi_for_non_tty_no_color_and_dumb(self):
        self.configured()
        result = self.base.run_entry(keys='0\n')
        self.assertNotIn('\x1b[', result.stdout)
        for no_color, term in (('1', 'xterm-256color'), ('0', 'xterm-256color'), ('', 'dumb')):
            with self.subTest(no_color=no_color, term=term):
                output = self.render(60, no_color=no_color, term=term)
                self.assertNotIn('\x1b[', output)
                self.assert_width(output, 60)

    def test_thresholds_and_unlimited_are_independent(self):
        self.configured()
        output = self.render()
        self.assertIn('\x1b[0;33m3 / 4\x1b[0m', output)
        self.assertIn('\x1b[0;31m18 / 20\x1b[0m', output)
        self.assertIn('99 / 不限', output)
        self.assertIn('88 / 不限', output)
        self.assertNotRegex(output, r'\x1b\[[0-9;]*m(?:99|88) / 不限')
        config = json.loads(self.base.config.read_text())
        config['ports']['8443']['max_ips'] = 100
        self.base.config.write_text(json.dumps(config))
        self.data['config_sha256'] = hashlib.sha256(self.base.config.read_bytes()).hexdigest()
        for used in (74, 75, 89, 90):
            self.data['ports']['8443']['online_ips'] = used
            self.save_state()
            output = self.render()
            cell = f'{used} / 100'
            if used >= 90:
                self.assertIn('\x1b[0;31m' + cell + '\x1b[0m', output)
            elif used >= 75:
                self.assertIn('\x1b[0;33m' + cell + '\x1b[0m', output)
            else:
                self.assertNotRegex(output, '\x1b\\[(31|33)m' + re.escape(cell))

    def test_unconfigured_and_engine_down_are_distinct(self):
        output = self.render(40, no_color='1')
        self.assertIn('○ 尚未设置任何限制', output)
        self.assertIn('NAT', output)
        self.assertIn('- 只限制连到本机的连接，不管本机转发的流量。', output.replace('\n', ''))
        self.assertIn('SSH', output)
        self.assert_width(output, 40)
        self.assertEqual(self.base.snapshot(), {})
        self.configured()
        self.data['pid'] = 2147483647
        self.save_state()
        before = self.base.snapshot()
        output = self.render(40, no_color='1')
        self.assertIn('■ 组件没有运行，或者无法确认。', output)
        self.assertIn('3. 自检并重建', output)
        self.assertNotIn('● 运行中', output)
        self.assertIn('未知', output)
        self.assertEqual(before, self.base.snapshot())
        self.assert_width(output, 40)

    def test_legacy_and_partial_counters_remain_unknown(self):
        self.configured()
        for key in ('started_at', 'rejected_total', 'last_reject'):
            del self.data[key]
        del self.data['ports']['8443']['online_ips']
        del self.data['ports']['8443']['rejected']
        self.save_state()
        before = self.base.snapshot()
        output = self.render(80, keys='6\n8443\n\n0\n', no_color='1')
        menu, details = output.split('端口 8443 详情', 1)
        details = details.split('按回车继续', 1)[0]
        self.assertRegex(menu, r'8443\s+未知 / 4\s+18 / 20.*▲ 用量未知')
        self.assertIn('运行时长未知', menu)
        self.assertIn('自启动以来拒绝 未知 次', menu)
        self.assertIn('自启动以来拒绝 未知 次', details)
        self.assertNotIn('integer expression expected', output)
        self.assertIn('● 运行中', menu)
        self.assert_width(output, 80)
        self.assertEqual(before, self.base.snapshot())

    def test_max_limits_and_both_rejection_reasons_fit(self):
        self.configured()
        config = json.loads(self.base.config.read_text())
        config['ports']['8443'] = {'max_ips': 65535, 'max_connections': 65535, 'idle_timeout': 86400}
        self.base.config.write_text(json.dumps(config))
        self.data['config_sha256'] = hashlib.sha256(self.base.config.read_bytes()).hexdigest()
        self.data['ports']['8443'].update(online_ips=65535, connections=65535)
        for reason, text in (('ip_limit', '在线 IP 已满'), ('connection_limit', '连接数已满')):
            self.data['last_reject']['reason'] = reason
            self.save_state()
            for columns in (80, 60, 40):
                with self.subTest(reason=reason, columns=columns):
                    output = self.render(columns, keys='6\n8443\n\n0\n', no_color='1')
                    self.assertIn(text, output)
                    self.assertIn('65535 / 65535', output)
                    self.assertIn('86400 秒', output)
                    self.assert_width(output, columns)

    def test_details_limit_sources_and_show_idle_and_ipv6(self):
        self.configured()
        before = self.base.snapshot()
        for columns in (80, 60, 40):
            with self.subTest(columns=columns):
                output = self.render(columns, keys='6\n8443\n\n0\n', no_color='1')
                self.assertIn('端口 8443 详情', output)
                self.assertIn('只显示前 50', output)
                self.assertIn('空闲保留中', output)
                self.assertIn('2001:db8:ffff:ffff:ffff:ffff:ffff:ffff', output)
                last = time.strftime('%m-%d %H:%M', time.localtime(self.data['ports']['8443']['sources'][0]['last_seen']))
                self.assertIn('最后活动 ' + last, output)
                self.assertNotIn('198.51.100.99', output)
                self.assertNotIn('198.51.100.254', output)
                self.assertLess(output.index('2001:db8:'), output.index('192.0.2.1'))
                self.assert_width(output, columns)
        self.assertEqual(before, self.base.snapshot())

    def test_details_use_the_same_verified_source_snapshot(self):
        self.configured()
        count = self.base.root / 'queue-checks'
        replacement = self.base.root / 'worker-next-state.json'
        replacement.write_text(json.dumps({'owner': 'foreign', 'ports': {'8443': {'sources': [
            {'ip': '192.0.2.254', 'connections': 5, 'last_seen': int(time.time())}]}}}))
        self.base.env.update(PTD_TEST_STATE=str(self.base.state), PTD_TEST_NEXT_STATE=str(replacement),
                             PTD_TEST_QUEUE_CHECKS=str(count))
        self.base.command('awk', '''args=("$@")
last=$((${#args[@]} - 1))
if [ "${args[$last]}" = /proc/net/netfilter/nfnetlink_queue ]; then
    args[$last]="$PTD_TEST_QUEUE"
    "$PTD_REAL_AWK" "${args[@]}" || exit "$?"
    if [ -f "$PTD_TEST_QUEUE_CHECKS" ]; then
        cp -- "$PTD_TEST_NEXT_STATE" "$PTD_TEST_STATE"
    else
        touch "$PTD_TEST_QUEUE_CHECKS"
    fi
else
    exec "$PTD_REAL_AWK" "${args[@]}"
fi
''')
        output = self.render(80, keys='6\n8443\n\n0\n', no_color='1')
        detail = output.split('端口 8443 详情', 1)[1].split('按回车继续', 1)[0]
        self.assertEqual(self.base.state.read_bytes(), replacement.read_bytes())
        self.assertIn('2001:db8:ffff:ffff:ffff:ffff:ffff:ffff', detail)
        self.assertNotIn('192.0.2.254', output)

    def test_details_fit_twenty_columns_and_preserve_values(self):
        self.configured()
        config = json.loads(self.base.config.read_text())
        config['ports']['8443'] = {'max_ips': 65535, 'max_connections': 65535, 'idle_timeout': 86400}
        self.base.config.write_text(json.dumps(config))
        self.data['config_sha256'] = hashlib.sha256(self.base.config.read_bytes()).hexdigest()
        self.data['ports']['8443'].update(online_ips=65535, connections=65535)
        sources = self.data['ports']['8443']['sources']
        address = '2001:0db8:ffff:abcd:0123:4567:89ab:cdef'
        sources[0]['ip'] = address
        self.assertEqual(len(address), 39)
        self.assertEqual(len(sources), 51)
        self.save_state()
        before = self.base.snapshot()
        output = self.render(20, keys='6\n8443\n\n0\n', no_color='1')
        detail = output.split('端口 8443 详情', 1)[1].split('按回车继续', 1)[0]
        self.assert_width('端口 8443 详情\n' + detail, 20)
        self.assertEqual(detail.count('65535 / 65535'), 2)
        self.assertIn('86400 秒', detail)
        self.assertIn('拒绝 10 次', detail)
        self.assertIn('只显示前 50', detail)
        lines = detail.splitlines()
        row = lines.index(address[:20])
        self.assertEqual(lines[row] + lines[row + 1], address)
        last = time.strftime('%m-%d %H:%M', time.localtime(sources[0]['last_seen']))
        self.assertEqual(lines[row + 2:row + 4], ['连接 999', '最后活动 ' + last])
        ipv4_rows = [line for line in lines if re.fullmatch(r'(?:[0-9]+\.){3}[0-9]+', line)]
        self.assertEqual(ipv4_rows, [source['ip'] for source in sources[1:50]])
        last_row = lines.index(sources[49]['ip'])
        self.assertEqual(lines[last_row + 1], '空闲保留中')
        self.assertNotIn(sources[50]['ip'], detail)
        self.assertEqual(before, self.base.snapshot())

    def test_details_unknown_and_eof_never_write(self):
        self.configured()
        self.data['pid'] = 2147483647
        self.save_state()
        before = self.base.snapshot()
        output = self.base.run_entry(keys='6\n8443\n\n0\n').stdout
        self.assertIn('暂无来源记录', output)
        self.assertNotIn('192.0.2.1', output)
        self.base.run_entry(keys='6\n')
        result = self.base.run_entry(keys='6\n9999\n\n0\n')
        self.assertIn('这个端口没有设置限制', result.stdout)
        self.assertEqual(before, self.base.snapshot())

    def assert_zero_limits_refused(self):
        before = self.base.snapshot()
        operations = len(self.base.operations())
        output = self.render(40, keys='1\n8443\n0\n0\n\n0\n', no_color='1')
        with self.subTest(check='files'):
            self.assertEqual(before, self.base.snapshot())
        with self.subTest(check='operations'):
            self.assertFalse([action for _, action in self.base.operations()[operations:]
                              if action in ('-f', 'stop', 'disable', 'enable', 'restart', 'daemon-reload')])
        with self.subTest(check='notice'):
            self.assertIn('两项都是 0 等于不限制，没有保存。要取消这个端口的限制，选 2 删除限制。',
                          output.replace('\n', ''))
            self.assert_width(output, 40)

    def test_zero_limits_do_not_create_configuration(self):
        self.assert_zero_limits_refused()

    def test_zero_limits_do_not_replace_an_existing_policy(self):
        self.configured()
        self.assert_zero_limits_refused()

    def test_legacy_zero_limits_still_read_as_unrestricted(self):
        self.base.write_config({'8443': {'max_ips': 0, 'max_connections': 0, 'idle_timeout': 300}})
        before = self.base.snapshot()
        self.assertEqual(json.loads(self.base.run_entry('--status', '--json').stdout)['ports'], {})
        self.assertIn('尚未设置任何限制', self.base.run_entry('--list').stdout)
        self.assertEqual(before, self.base.snapshot())

    def test_delete_rejects_bad_port_with_range(self):
        self.configured()
        before = self.base.snapshot()
        for port in ('abc', '0', '65536'):
            with self.subTest(port=port):
                output = self.render(40, keys=f'2\n{port}\n\n0\n', no_color='1')
                self.assertIn('端口要在 1-65535 之间。', output)
                self.assertNotIn('端口无效', output)
                self.assertEqual(before, self.base.snapshot())

    def test_add_flow_has_explanation(self):
        self.configured()
        before = self.base.snapshot()
        for keys in ('1\n', '1\n8443\n', '1\n8443\n2\n'):
            with self.subTest(keys=keys):
                output = self.render(40, keys=keys, no_color='1', eof=True)
                self.assertIn('NAT', output)
                self.assertIn('- 只限制连到本机的连接，不管本机转发的流量。', output.replace('\n', ''))
                self.assertIn('SSH', output)
                self.assert_width(output, 40)
                self.assertEqual(before, self.base.snapshot())

    def test_dog_menu_does_not_repeat_component_explanation(self):
        self.configured()
        config = self.base.config_dir / 'config.json'
        config.write_text('{"schema":2,"global":{"next_monitor_id":1},"monitors":{},"notifications":{}}\n')
        output = self.render(80, keys='12\n0\n\n0\n', no_color='1', script=namespace['DOG'])
        self.assertNotIn('\x1b[', output)
        component = output.split('请选择 [0-17]:', 1)[1].split('6. 端口详情', 1)[0]
        self.assertEqual(component.count('在线 IP 与连接数限制'), 1, component)
        self.assertIn(' 在线 IP 与连接数限制\n', component)
        self.assertNotIn('测试中', output)
        self.assertNotIn('NAT', output)
        self.assertNotIn('FORWARD', output)
        self.assertNotIn('不建议', output)
        self.assertIn('6. 端口详情', output)


if __name__ == '__main__':
    unittest.main(verbosity=2)
