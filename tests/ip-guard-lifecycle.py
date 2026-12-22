#!/usr/bin/env python3
"""Exercise the component lifecycle and Dog menu 12 with external commands mocked."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / 'port-ip-guard.sh'
DOG = ROOT / 'port-traffic-dog.sh'
FS = 'port_traffic_dog_ip_guard'
SCHEMA = 'port-traffic-dog-ip-guard-v1'
OWNER = 'port-traffic-dog-ip-guard:v1'
PORT = '8443'
EMPTY = '尚未设置任何限制'
DESCRIPTION = 'Port Traffic Dog active source IP guard'
UNIT_MARKER = '# PORT_TRAFFIC_DOG_IP_GUARD_SERVICE:v1'


class Lifecycle(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='guard-lifecycle.')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        # systemd ExecStart requires an ASCII path. The fixture can live in a
        # workspace whose absolute path contains non-ASCII characters.
        self.fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.fd)
        path = Path('/proc/self/fd') / str(self.fd)
        self.config_dir = self.root / 'config'
        self.config = self.config_dir / 'ip-guard.json'
        self.state = self.config_dir / 'ip-guard-state.json'
        self.installed = self.config_dir / 'port-ip-guard.sh'
        self.unit = self.root / 'guard.service'
        self.lock = self.root / 'guard.lock'
        self.log = self.config_dir / 'logs' / 'ip-guard.log'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.calls = self.root / 'calls.jsonl'
        self.kernel = self.root / 'kernel.json'
        self.manager = self.root / 'manager.json'
        self.restarted_unit = self.root / 'restarted.service'
        self.queue = self.root / 'queue'
        self.shortcut = self.root / 'dog'
        self.shortcut.touch(mode=0o755)
        self.env = dict(os.environ, TMPDIR=str(self.root), PATH=str(self.bin) + ':' + os.environ['PATH'],
                        SSH_CONNECTION='', TERM='dumb', NO_COLOR='1',
                        PTD_IP_GUARD_CONFIG_DIR=str(path / 'config'),
                        PTD_IP_GUARD_CONFIG_FILE=str(path / 'config/ip-guard.json'),
                        PTD_IP_GUARD_SCRIPT_PATH=str(path / 'config/port-ip-guard.sh'),
                        PTD_IP_GUARD_SERVICE_NAME='port-traffic-dog-ip-guard.service',
                        PTD_IP_GUARD_SERVICE_FILE=str(path / 'guard.service'),
                        PTD_IP_GUARD_SYSTEMCTL='guard-systemctl', PTD_IP_GUARD_TABLE_NAME=FS,
                        PTD_IP_GUARD_LOCK_FILE=str(path / 'guard.lock'), PTD_IP_GUARD_QUEUE_NUMBER='47683',
                        PTD_IP_GUARD_RECONCILE_SECONDS='2', PORT_TRAFFIC_DOG_CONFIG_DIR=str(path / 'config'),
                        PORT_TRAFFIC_DOG_INSTALL_PATH=str(DOG), PORT_TRAFFIC_DOG_SHORTCUT_PATH=str(self.shortcut),
                        PORT_TRAFFIC_DOG_DEPENDENCY_STATE_DIR=str(path / 'dependencies'),
                        PORT_TRAFFIC_DOG_LOCK_FILE=str(path / 'dog.lock'),
                        PTD_TEST_KERNEL=str(self.kernel), PTD_TEST_MANAGER=str(self.manager),
                       PTD_TEST_RESTARTED_UNIT=str(self.restarted_unit),
                        PTD_TEST_CALLS=str(self.calls), PTD_TEST_QUEUE=str(self.queue),
                        PTD_TEST_PID=str(os.getpid()), PTD_TEST_KEEP_ACTIVE='0', PTD_TEST_DAEMON_RELOAD_RC='0',
                        PTD_REAL_AWK=shutil.which('awk'), PTD_REAL_MKTEMP=shutil.which('mktemp'))
        self.mock_commands()

    def command(self, name, source, interpreter='/bin/bash'):
        path = self.bin / name
        path.write_text(f'#!{interpreter}\n' + source)
        path.chmod(0o755)

    def mock_commands(self):
        for name in ('apt-get', 'curl', 'crontab', 'ip', 'tc', 'modprobe', 'systemctl'):
            self.command(name, f'echo "unexpected external command: {name}" >&2\nexit 77\n')
        for name in ('clear', 'conntrack', 'cron', 'ss', 'pgrep'):
            self.command(name, 'exit 0\n')
        self.command('id', 'if [ "$*" = -u ]; then echo 0; else exit 77; fi\n')
        self.command('python3', f'''if [ "$1" = -c ] && [[ "$2" == *'libnetfilter_queue.so.1'* ]]; then
    exit 0
fi
exec "{sys.executable}" "$@"
''')
        self.command('awk', '''args=("$@")
last=$((${#args[@]} - 1))
if [ "$last" -ge 0 ] && [ "${args[$last]}" = /proc/net/netfilter/nfnetlink_queue ]; then
    args[$last]="$PTD_TEST_QUEUE"
fi
exec "$PTD_REAL_AWK" "${args[@]}"
''')
        self.command('mktemp', '''case "${1:-}" in
    /tmp/port-traffic-dog-ip-guard-remove.XXXXXX) set -- "$TMPDIR/${1##*/}" ;;
esac
exec "$PTD_REAL_MKTEMP" "$@"
''')
        # The mocks persist exactly the effects a systemd restart and a checked
        # nft delete would have. All component ownership and self-check code runs.
        external = '''import hashlib, json, os, sys, time
from pathlib import Path

env = os.environ
args = sys.argv[1:]
name = Path(sys.argv[0]).name
kernel = Path(env['PTD_TEST_KERNEL'])
manager = Path(env['PTD_TEST_MANAGER'])
config = Path(env['PTD_IP_GUARD_CONFIG_FILE'])
unit = Path(env['PTD_IP_GUARD_SERVICE_FILE'])
table = env['PTD_IP_GUARD_TABLE_NAME']
owner = 'port-traffic-dog-ip-guard:v1'
state = config.parent / 'ip-guard-state.json'


def load(path, default):
    return json.loads(path.read_text()) if path.exists() else default


def save(path, value):
    path.write_text(json.dumps(value))


def output(value):
    print(json.dumps(value))


with open(env['PTD_TEST_CALLS'], 'a') as log:
    log.write(json.dumps([name, *args]) + '\\n')

if name == 'nft':
    rules = load(kernel, [])
    if args == ['-j', 'list', 'tables']:
        output({'nftables': [row for row in rules if 'table' in row]})
    elif args == ['-j', 'list', 'table', 'inet', table] and rules:
        output({'nftables': rules})
    elif args == ['list', 'table', 'inet', table] and rules:
        print('table inet %s {\\n comment "%s"\\n}' % (table, rules[0]['table']['comment']))
    elif args[:-1] in (['-c', '-f'], ['-f']):
        batch = Path(args[-1]).read_text()
        if batch.strip() == 'delete table inet ' + table and rules:
            if len(args) == 2:
                kernel.unlink()
        elif f'create table inet {table} {{ comment "{owner}"; }}' in batch:
            if len(args) == 2:
                save(kernel, [{'table': {'family': 'inet', 'name': table, 'comment': owner}}])
        else:
            sys.exit(77)
    else:
        sys.exit(77)
    sys.exit(0)

service = load(manager, {'enabled': False, 'active': False})
if args[0] == 'show':
    if '--property=LoadState' in args:
        print('loaded' if unit.exists() else 'not-found')
    elif '--property=ActiveState' in args:
        print('active' if service['active'] else 'inactive')
    else:
        sys.exit(77)
elif args[0] == 'is-active':
    sys.exit(0 if service['active'] else 3)
elif args[0] == 'is-enabled':
    print('enabled' if service['enabled'] else 'disabled')
    sys.exit(0 if service['enabled'] else 1)
elif args[0] == 'daemon-reload':
    sys.exit(int(env.get('PTD_TEST_DAEMON_RELOAD_RC', '0')))
elif args[0] in ('stop', 'disable'):
    if args[0] == 'disable':
        service['enabled'] = False
    if env['PTD_TEST_KEEP_ACTIVE'] != '1':
        service['active'] = False
    save(manager, service)
elif args[0] == 'enable':
    service['enabled'] = True
    save(manager, service)
elif args[0] == 'restart':
    ports = json.loads(config.read_text())['ports']
    ports = {port: value for port, value in ports.items()
             if value['max_ips'] or value.get('max_connections', 0)}
    if not ports or not unit.is_file():
        sys.exit(77)
    Path(env['PTD_TEST_RESTARTED_UNIT']).write_bytes(unit.read_bytes())
    rules = [
        {'table': {'family': 'inet', 'name': table, 'comment': owner}},
        {'chain': {'name': 'guard_input', 'type': 'filter', 'hook': 'input',
                   'prio': -20, 'policy': 'accept'}},
        {'rule': {'chain': 'guard_input', 'comment': 'ptd_ip_guard_existing', 'expr': [
            {'match': {'op': 'in', 'left': {'ct': {'key': 'state'}},
                       'right': ['established', 'related']}}, {'accept': None}]}}]
    for port in ports:
        rules.append({'rule': {'chain': 'guard_input', 'comment': f'ptd_ip_guard_{port}_syn_queue',
                               'expr': [
            {'match': {'op': '==', 'left': {'payload': {'protocol': 'tcp', 'field': 'dport'}},
                       'right': int(port)}},
            {'match': {'op': '==', 'left': {'&': [{'payload': {'protocol': 'tcp', 'field': 'flags'}},
                                              ['syn', 'ack', 'rst', 'fin']]}, 'right': 'syn'}},
            {'queue': {'num': 47683, 'flags': 'bypass'}}]}})
    save(kernel, rules)
    save(state, {'owner': 'port-traffic-dog-ip-guard:v2', 'pid': int(env['PTD_TEST_PID']),
                 'queue': 47683, 'updated_at': time.time(),
                 'config_sha256': hashlib.sha256(config.read_bytes()).hexdigest(),
                 'ports': {port: {'online_ips': 0, 'connections': 0} for port in ports}})
    Path(env['PTD_TEST_QUEUE']).write_text('47683 ' + env['PTD_TEST_PID'] + ' 0 0\\n')
    service['active'] = True
    save(manager, service)
else:
    sys.exit(77)
'''
        self.command('nft', external, sys.executable)
        self.command('guard-systemctl', external, sys.executable)
        self.command('sleep', 'exit 0\n')

    def run_entry(self, *args, script=GUARD, keys='', ssh=False, good=True):
        env = dict(self.env)
        if ssh:
            env['SSH_CONNECTION'] = '192.0.2.20 50123 198.51.100.10 8443'
        result = subprocess.run(['bash', str(script), *args], input=keys, text=True,
                                capture_output=True, env=env, pass_fds=(self.fd,), timeout=10)
        self.assertEqual(result.returncode == 0, good, result.stdout + result.stderr)
        return result

    def write_config(self, ports=None):
        self.config_dir.mkdir(exist_ok=True)
        self.config.write_text(json.dumps({'schema': SCHEMA, 'ports': ports or {}}))

    def configured(self):
        self.write_config({PORT: {'max_ips': 2, 'max_connections': 20, 'idle_timeout': 300}})
        shutil.copyfile(GUARD, self.installed)
        self.installed.chmod(0o755)
        installed = self.env['PTD_IP_GUARD_SCRIPT_PATH']
        self.unit.write_text('# PORT_TRAFFIC_DOG_IP_GUARD_SERVICE:v1\n'
                             f'ExecStart={installed} --run\nExecStopPost=-{installed} --fail-open\n')
        self.kernel.write_text(json.dumps([{'table': {'family': 'inet', 'name': FS, 'comment': OWNER}}]))
        self.manager.write_text(json.dumps({'enabled': True, 'active': True}))
        self.state.write_text('{}\n')
        self.lock.touch()

    def snapshot(self):
        paths = [self.config_dir, self.unit, self.lock]
        if self.config_dir.is_dir():
            paths.extend(self.config_dir.rglob('*'))
        return {p: (p.stat().st_mode, p.stat().st_mtime_ns, p.read_bytes() if p.is_file() else None)
                for p in paths if p.exists()}

    def operations(self):
        if not self.calls.exists():
            return []
        return [(row[0], row[1]) for row in map(json.loads, self.calls.read_text().splitlines())]

    def test_missing_config_views_and_usage_are_read_only(self):
        for args, keys in [(('--status',), ''), (('--list',), ''), (('--logs',), ''), ((), '0\n')]:
            with self.subTest(args=args):
                result = self.run_entry(*args, keys=keys)
                self.assertIn(EMPTY, result.stdout)
                self.assertEqual(self.snapshot(), {})
        data = json.loads(self.run_entry('--status', '--json').stdout)
        self.assertEqual(data['ports'], {})
        self.assertFalse(data['engine_live'])
        help_text = self.run_entry('--invalid', good=False).stderr
        for flag in ('--status [--json]', '--list', '--logs'):
            self.assertIn(flag, help_text)
        self.assertEqual(self.snapshot(), {})

    def test_existing_views_preserve_mode_and_skip_malformed_log_lines(self):
        self.write_config({PORT: {'max_ips': 2}})
        self.config_dir.chmod(0o750)
        self.log.parent.mkdir()
        self.log.write_text('{"time":"t1","message":"first"}\n{bad\nnull\n[]\n{}\n'
                            '{"time":"t2","event":"last"}')
        before = self.snapshot()
        self.assertEqual(self.run_entry('--logs').stdout.splitlines(), ['t1 first', 't2 last'])
        listing = self.run_entry('--list').stdout
        status = self.run_entry('--status').stdout
        self.assertIn(PORT, listing)
        self.assertIn(PORT, status)
        self.assertEqual(listing.splitlines()[0], '=== 在线 IP 与连接数限制 ===')
        self.assertEqual(status.splitlines()[0], '在线 IP 与连接数限制')
        self.run_entry(keys='0\n')
        self.assertEqual(before, self.snapshot())

    def test_each_menu_eof_is_a_clean_return_without_mutation(self):
        self.configured()
        before = self.snapshot()
        for keys in ('', '1\n', '1\n8443\n', '1\n8443\n2\n', '2\n', '2\n8443',
                     '4\n', '4\ny', '5\n'):
            with self.subTest(keys=keys):
                result = self.run_entry(keys=keys)
                self.assertNotIn('端口无效', result.stdout)
                self.assertEqual(before, self.snapshot())
                self.assertNotIn(('guard-systemctl', 'stop'), self.operations())
        self.run_entry('--uninstall')
        self.assertEqual(before, self.snapshot())

    def test_ssh_requires_two_complete_inputs_before_creating_config(self):
        prompt = '1\n8443\n2\n20\n'
        for incomplete in ('', 'y', 'y\n', 'y\nRESTRICT_SSH'):
            with self.subTest(incomplete=incomplete):
                self.run_entry(keys=prompt + incomplete, ssh=True)
                self.assertEqual(self.snapshot(), {})
                self.assertNotIn(('guard-systemctl', 'restart'), self.operations())
        result = self.run_entry(keys=prompt + 'y\nRESTRICT_SSH\n\n0\n', ssh=True)
        self.assertIn(f'已保存：端口 {PORT}，在线 IP 最多 2，连接最多 20。', result.stdout)
        self.assertEqual(json.loads(self.config.read_text())['ports'][PORT]['max_connections'], 20)
        self.assertIn(('guard-systemctl', 'restart'), self.operations())

    def test_missing_systemctl_names_ip_guard(self):
        self.write_config({PORT: {'max_ips': 2}})
        self.env['PTD_IP_GUARD_SYSTEMCTL'] = 'ptd-test-missing-systemctl'
        result = self.run_entry('--apply', good=False)
        self.assertIn('系统没有 systemd，无法持续运行 IP Guard。', result.stderr)
        self.assertNotIn('测试功能', result.stderr)
        self.assertFalse(self.unit.exists())

    def test_uninstall_cleans_only_guard_and_dog_menu_12_reinstalls(self):
        self.configured()
        self.log.parent.mkdir()
        extras = [self.log, *(self.log.with_name(f'{self.log.name}.{i}') for i in range(1, 4)),
                  self.log.with_name(f'{self.log.name}.lock')]
        for item in extras:
            item.write_text('synthetic guard log\n')
        dog_config = self.config_dir / 'config.json'
        dog_config.write_text('{"schema":2,"global":{"next_monitor_id":1},"monitors":{},"notifications":{}}\n')
        other_log = self.log.parent / 'traffic.log'
        other_log.write_text('synthetic Dog log\n')
        originals = {item: (item.read_bytes(), item.stat().st_mtime_ns) for item in (dog_config, other_log)}
        result = self.run_entry('--uninstall', '--yes', script=self.installed)
        self.assertIn('在线 IP 与连接数限制组件已卸载。', result.stdout)
        self.assertNotIn('测试功能', result.stdout)
        for path in (self.config, self.state, self.lock, self.installed, self.unit, self.kernel, *extras):
            self.assertFalse(path.exists(), path)
        self.assertEqual(json.loads(self.manager.read_text()), {'enabled': False, 'active': False})
        result = self.run_entry(script=DOG, keys='12\n0\n0\n')
        self.assertIn(EMPTY, result.stdout)
        self.assertNotIn('组件执行失败', result.stdout)
        self.assertEqual(self.installed.read_bytes(), GUARD.read_bytes())
        self.assertFalse(self.config.exists())
        for item, expectation in originals.items():
            self.assertEqual((item.read_bytes(), item.stat().st_mtime_ns), expectation)

    def test_uninstall_refuses_active_service_and_busy_standalone_lock(self):
        self.configured()
        before = self.snapshot()
        self.env['PTD_TEST_KEEP_ACTIVE'] = '1'
        self.run_entry('--uninstall', '--yes', good=False)
        self.assertEqual(before, self.snapshot())
        self.assertTrue(self.kernel.exists())
        self.env['PTD_TEST_KEEP_ACTIVE'] = '0'
        self.unit.unlink()
        before = self.snapshot()
        with self.lock.open('r') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.run_entry('--uninstall', '--yes', good=False)
        self.assertEqual(before, self.snapshot())
        self.assertTrue(self.kernel.exists())

    def test_last_policy_removal_stops_disables_and_can_reinstall(self):
        self.configured()
        result = self.run_entry(keys='2\n8443\n\n0\n')
        self.assertIn(f'已删除端口 {PORT} 的全部限制。', result.stdout)
        self.assertEqual(json.loads(self.config.read_text())['ports'], {})
        self.assertFalse(self.kernel.exists())
        self.assertEqual(json.loads(self.manager.read_text()), {'enabled': False, 'active': False})
        self.assertTrue(self.unit.exists())
        self.assertIn('IP_GUARD_STATUS=IDLE', self.run_entry('--self-check').stdout)
        actions = self.operations()
        self.assertLess(actions.index(('guard-systemctl', 'disable')), actions.index(('nft', '-f')))
        self.assertLess(actions.index(('guard-systemctl', 'stop')), actions.index(('nft', '-f')))
        self.assertNotIn(('guard-systemctl', 'restart'), actions)
        self.run_entry(keys='1\n8443\n2\n20\n\n0\n')
        self.assertEqual(json.loads(self.manager.read_text()), {'enabled': True, 'active': True})
        self.assertIn('IP_GUARD_STATUS=OK PORTS=1', self.run_entry('--self-check').stdout)

    def unit_text(self, description=DESCRIPTION, restart='on-failure', marked=True):
        installed = self.env['PTD_IP_GUARD_SCRIPT_PATH']
        return ((UNIT_MARKER + '\n' if marked else '') + '[Unit]\n'
                f'Description={description}\nAfter=network-online.target\n'
                '[Service]\nType=simple\n'
                f'ExecStart={installed} --run\nExecStopPost=-{installed} --fail-open\n'
                f'Restart={restart}\nRestartSec=5\nEnvironment=PTD_SYNTHETIC=1\n'
                '[Install]\nWantedBy=multi-user.target\n')

    def old_guard_owns_unit(self):
        # Run the complete original script, rather than emulating its checker.
        original = subprocess.run(['git', 'show', '5604fc7:port-ip-guard.sh'], cwd=ROOT,
                                  capture_output=True, check=True).stdout
        path = self.root / 'guard-2.4.0.sh'
        path.write_bytes(original)
        result = subprocess.run(['bash', '-c', 'set -euo pipefail; source "$1"; service_file_is_owned',
                                 '--', str(path)], env=self.env, pass_fds=(self.fd,),
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)

    def assert_current_unit(self):
        text = self.unit.read_text()
        self.assertIn(UNIT_MARKER + '\n', text)
        self.assertIn('Description=' + DESCRIPTION + '\n', text)
        self.assertIn('Restart=on-failure\n', text)
        installed = self.env['PTD_IP_GUARD_SCRIPT_PATH']
        self.assertIn(f'ExecStart={installed} --run\n', text)
        self.assertIn(f'ExecStopPost=-{installed} --fail-open\n', text)
        self.old_guard_owns_unit()

    def test_install_unit_is_downgrade_compatible(self):
        self.write_config({PORT: {'max_ips': 2, 'max_connections': 20, 'idle_timeout': 300}})
        self.run_entry('--apply')
        # Capture what systemd received before readiness self-check can refresh it.
        self.assertIn('Description=' + DESCRIPTION + '\n', self.restarted_unit.read_text())
        self.assert_current_unit()

    def test_empty_policy_idle_unit_is_current_after_apply(self):
        self.configured()
        self.write_config()
        self.unit.write_text(self.unit_text(DESCRIPTION + ' (experimental)', 'always', marked=False))
        self.run_entry('--apply-if-configured')
        self.assertEqual(json.loads(self.manager.read_text()), {'enabled': False, 'active': False})
        self.assertFalse(self.kernel.exists())
        self.assertNotIn(('guard-systemctl', 'restart'), self.operations())
        self.assert_current_unit()

    def test_apply_recognizes_both_unmarked_owned_descriptions(self):
        self.configured()
        for description, restart in ((DESCRIPTION + ' (experimental)', 'always'),
                                     (DESCRIPTION, 'on-failure')):
            with self.subTest(description=description):
                self.unit.write_text(self.unit_text(description, restart, marked=False))
                self.run_entry('--apply')
                self.assert_current_unit()

    def ready_for_self_check(self):
        self.configured()
        self.config_dir.chmod(0o700)
        subprocess.run([str(self.bin / 'guard-systemctl'), 'restart',
                        self.env['PTD_IP_GUARD_SERVICE_NAME']], env=self.env, check=True,
                       pass_fds=(self.fd,), capture_output=True)
        self.calls.write_text('')

    def test_self_check_refreshes_owned_unit_once_without_restart(self):
        self.ready_for_self_check()
        self.unit.write_text(self.unit_text(DESCRIPTION + ' (experimental)', 'always'))
        self.unit.chmod(0o640)
        original = self.unit.read_text()
        before_config = (self.config.read_bytes(), self.config.stat().st_mtime_ns)
        self.run_entry('--self-check')
        expected = original.replace('Description=' + DESCRIPTION + ' (experimental)',
                                    'Description=' + DESCRIPTION).replace('Restart=always',
                                                                          'Restart=on-failure')
        self.assertEqual(self.unit.read_text(), expected)
        self.assertEqual(self.unit.stat().st_mode & 0o777, 0o640)
        self.assertEqual((self.config.read_bytes(), self.config.stat().st_mtime_ns), before_config)
        self.assertEqual(self.operations().count(('guard-systemctl', 'daemon-reload')), 1)
        for action in ('enable', 'restart', 'stop', 'disable'):
            self.assertNotIn(('guard-systemctl', action), self.operations())
        self.assert_current_unit()
        snapshot = (self.unit.read_bytes(), self.unit.stat().st_mtime_ns)
        self.calls.write_text('')
        self.run_entry('--self-check')
        self.assertEqual((self.unit.read_bytes(), self.unit.stat().st_mtime_ns), snapshot)
        self.assertNotIn(('guard-systemctl', 'daemon-reload'), self.operations())

    def test_self_check_does_not_refresh_foreign_units(self):
        self.ready_for_self_check()
        variants = (self.unit_text('Synthetic foreign service', 'always', marked=False),
                    self.unit_text().replace('Type=simple', 'Type=forking').replace(UNIT_MARKER + '\n', ''),
                    self.unit_text().replace(' --run\n', ' --wrong\n'),
                    self.unit_text().replace(' --fail-open\n', ' --wrong\n'))
        for unit in variants:
            with self.subTest(unit=unit):
                self.unit.write_text(unit)
                self.calls.write_text('')
                before = self.snapshot()
                self.run_entry('--self-check', good=False)
                self.assertEqual(self.snapshot(), before)
                self.assertNotIn(('guard-systemctl', 'daemon-reload'), self.operations())

    def test_failed_unit_reload_restores_old_unit_and_reports_failure(self):
        self.ready_for_self_check()
        self.unit.write_text(self.unit_text(DESCRIPTION + ' (experimental)', 'always'))
        before = (self.unit.read_bytes(), self.unit.stat().st_mode, self.unit.stat().st_mtime_ns)
        self.env['PTD_TEST_DAEMON_RELOAD_RC'] = '19'
        self.run_entry('--self-check', good=False)
        self.assertEqual((self.unit.read_bytes(), self.unit.stat().st_mode,
                          self.unit.stat().st_mtime_ns), before)
        for action in ('enable', 'restart', 'stop', 'disable'):
            self.assertNotIn(('guard-systemctl', action), self.operations())

    def test_generated_unit_stops_restarting_after_empty_run(self):
        self.write_config({PORT: {'max_ips': 2}})
        self.run_entry('--apply')
        self.write_config()
        result = self.run_entry('--run')
        self.assertEqual(result.returncode, 0)
        for unit in (self.restarted_unit, self.unit):
            restart_lines = [row for row in unit.read_text().splitlines() if row.startswith('Restart=')]
            self.assertEqual(restart_lines, ['Restart=on-failure'])

    def test_empty_policy_run_exits_successfully_without_worker(self):
        self.write_config()
        result = self.run_entry('--run')
        self.assertEqual(result.returncode, 0)
        self.assertNotIn('IP Guard 已启动', result.stdout)
        self.assertFalse(self.state.exists())
        self.assertFalse(self.kernel.exists())
        events = [json.loads(row)['event'] for row in self.log.read_text().splitlines()]
        self.assertEqual(events.count('startup_requested'), 1)
        self.assertFalse(any(action in ('enable', 'restart') for _, action in self.operations()))

    def daemon_result(self, stop_requested):
        self.configured()
        worker = self.root / 'test-worker.py'
        worker.write_text('''import json, os, signal, sys, time
from pathlib import Path

parent = os.getppid()


def finish(signum, _frame):
    sys.exit(0 if signum == signal.SIGTERM else 23)


signal.signal(signal.SIGTERM, finish)
signal.signal(signal.SIGUSR1, finish)
state = Path(sys.argv[4])
state.write_text(json.dumps({'owner': 'port-traffic-dog-ip-guard:v2',
                            'pid': os.getpid(), 'queue': int(sys.argv[3])}))
while parent > 1 and os.getppid() == parent:
    time.sleep(0.05)
''')
        self.env['PTD_TEST_WORKER'] = str(worker)
        self.command('python3', f'''if [ "$1" = -c ] && [[ "$2" == *'libnetfilter_queue.so.1'* ]]; then
    exit 0
fi
if [ "$1" = - ] && [ "$#" -eq 6 ]; then
    exec "{sys.executable}" "$PTD_TEST_WORKER" "$@"
fi
exec "{sys.executable}" "$@"
''')
        wait_pid = self.root / 'sleep.pid'
        self.env['PTD_TEST_WAIT_PID'] = str(wait_pid)
        real_sleep = shutil.which('sleep')
        self.command('sleep', f'''if [ "$1" = 0.2 ]; then
    printf '%s\\n' "$$" > "$PTD_TEST_WAIT_PID"
    exec "{real_sleep}" 1
fi
exec "{real_sleep}" "$@"
''')
        with subprocess.Popen(['bash', str(GUARD), '--run'], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                              env=self.env, pass_fds=(self.fd,)) as process:
            try:
                deadline = time.monotonic() + 5
                sleeper = None
                while process.poll() is None and time.monotonic() < deadline:
                    if wait_pid.exists():
                        raw = wait_pid.read_text().strip()
                        if raw:
                            sleeper = int(raw)
                            break
                    time.sleep(0.01)
                self.assertIsNotNone(sleeper, 'daemon did not reach its running wait')
                worker_pid = json.loads(self.state.read_text())['pid']
                if stop_requested:
                    # The service manager signals both the supervisor and its
                    # foreground wait. Signal only the observed test PIDs.
                    process.terminate()
                    os.kill(sleeper, signal.SIGTERM)
                else:
                    os.kill(worker_pid, signal.SIGUSR1)
                stdout, stderr = process.communicate(timeout=5)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.communicate(timeout=3)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.communicate(timeout=3)
        self.assertIn('IP Guard 已启动', stdout)
        self.assertFalse(self.state.exists())
        self.assertFalse(self.kernel.exists())
        return process.returncode, stderr

    def test_term_during_running_wait_exits_successfully(self):
        code, stderr = self.daemon_result(stop_requested=True)
        self.assertEqual(code, 0, stderr)

    def test_unexpected_worker_exit_still_fails(self):
        code, stderr = self.daemon_result(stop_requested=False)
        self.assertEqual(code, 1, stderr)
        self.assertIn('准入引擎意外退出', stderr)


if __name__ == '__main__':
    unittest.main(verbosity=2)
