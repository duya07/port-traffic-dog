#!/usr/bin/env python3
"""Run real Guard status entry points with external-command fixtures only."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / 'port-ip-guard.sh'
BASH = shutil.which('bash')
AWK = shutil.which('awk')


class Status(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.config_dir = self.root / 'config'
        self.config = self.config_dir / 'ip-guard.json'
        self.state = self.config_dir / 'ip-guard-state.json'
        self.installed = self.config_dir / 'port-ip-guard.sh'
        self.unit = self.root / 'guard.service'
        self.queue = self.root / 'queue'
        self.calls = self.root / 'external-calls'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.env = dict(os.environ, PTD_IP_GUARD_CONFIG_DIR=str(self.config_dir),
                        PTD_IP_GUARD_CONFIG_FILE=str(self.config),
                        PTD_IP_GUARD_QUEUE_NUMBER='47683', PTD_IP_GUARD_RECONCILE_SECONDS='2',
                        PTD_IP_GUARD_LOCK_FILE=str(self.root / 'guard.lock'),
                        PTD_IP_GUARD_SERVICE_FILE=str(self.unit),
                        PTD_IP_GUARD_SCRIPT_PATH=str(self.installed),
                        PTD_IP_GUARD_SYSTEMCTL='guard-systemctl',
                        PTD_QUEUE_FIXTURE=str(self.queue), PTD_TEST_CALLS=str(self.calls), PTD_REAL_AWK=AWK,
                        PTD_SERVICE_STATE='absent', NO_COLOR='1')
        self.env['PATH'] = str(self.bin) + ':' + os.environ['PATH']
        self.command('guard-systemctl', '''case "$*" in
 *--property=LoadState*)
   case "$PTD_SERVICE_STATE" in absent) echo not-found;; error) exit 1;; *) echo loaded;; esac ;;
 *--property=ActiveState*) echo "$PTD_SERVICE_STATE" ;;
 *) printf '%s\n' "SYSTEMCTL $*" >> "$PTD_TEST_CALLS"; exit 77 ;;
esac
''')
        # Execute the shipped AWK program against a synthetic queue table; PID,
        # hash, freshness and all other runtime_state_valid checks stay real.
        self.command('awk', '''args=("$@")
if [ "${args[${#args[@]}-1]}" = /proc/net/netfilter/nfnetlink_queue ]; then
    args[${#args[@]}-1]="$PTD_QUEUE_FIXTURE"
fi
exec "$PTD_REAL_AWK" "${args[@]}"
''')
        for name in ('nft', 'tc', 'flock', 'mkdir', 'mktemp', 'chmod', 'mv', 'install', 'curl'):
            self.command(name, 'printf "%s\\n" "' + name + ' $*" >> "$PTD_TEST_CALLS"\nexit 77\n')

    def command(self, name, body):
        target = self.bin / name
        target.write_text('#!/bin/bash\nset -euo pipefail\n' + body)
        target.chmod(0o755)

    def snapshot(self):
        files = [self.config_dir, self.unit, self.installed, self.root / 'guard.lock']
        if self.config_dir.exists():
            files += list(self.config_dir.rglob('*'))
        return {str(path): (path.stat().st_mode, path.stat().st_mtime_ns,
                            hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None)
                for path in files if path.exists()}

    def run_status(self, *args):
        before = self.snapshot()
        result = subprocess.run([BASH, str(GUARD), '--status', *args], env=self.env,
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(self.snapshot(), before, 'status changed a configuration, lock or runtime file')
        self.assertFalse(self.calls.exists(), self.calls.read_text() if self.calls.exists() else '')
        return result

    def status_json(self):
        result = self.run_status('--json')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, '')
        data = json.loads(result.stdout)
        self.assertEqual(set(data), {'installed', 'service', 'engine_live', 'queue', 'started_at',
                                     'rejected_total', 'last_reject', 'ports'})
        self.assertNotIn('192.0.2.', result.stdout)
        self.assertNotIn('sources', result.stdout)
        return data

    def configured(self):
        self.config_dir.mkdir()
        self.config.write_text(json.dumps({'schema': 'port-traffic-dog-ip-guard-v1', 'ports': {
            '8443': {'max_ips': 2, 'max_connections': 20, 'idle_timeout': 300},
            '9000': {'max_ips': 0, 'max_connections': 5}}}))
        self.installed.write_text('#!/bin/bash\n# PORT_TRAFFIC_DOG_IP_GUARD\n')
        self.unit.write_text('# PORT_TRAFFIC_DOG_IP_GUARD_SERVICE:v1\n')
        self.env['PTD_SERVICE_STATE'] = 'active'
        self.queue.write_text('47683 %d 0 2 65535 0 0 0 1\n' % os.getpid())
        runtime = {'owner': 'port-traffic-dog-ip-guard:v2', 'pid': os.getpid(), 'queue': 47683,
                   'updated_at': time.time(),
                   'config_sha256': hashlib.sha256(self.config.read_bytes()).hexdigest(),
                   'started_at': int(time.time()) - 120, 'rejected_total': 17,
                   'last_reject': {'at': int(time.time()) - 5, 'port': 8443,
                                   'source': '192.0.2.9', 'reason': 'ip_limit'},
                   'ports': {'8443': {'online_ips': 2, 'connections': 5, 'idle_ips': 1,
                                      'rejected': 17, 'sources': [{'ip': '192.0.2.9', 'connections': 5,
                                                                 'last_seen': int(time.time())}],
                                      'sources_truncated': False},
                             '9000': {'online_ips': 1, 'connections': 3, 'idle_ips': 0, 'rejected': 0,
                                      'sources': [], 'sources_truncated': False}}}
        self.state.write_text(json.dumps(runtime))
        return runtime

    def assert_unknown(self, data):
        self.assertFalse(data['engine_live'])
        self.assertIsNone(data['started_at'])
        self.assertIsNone(data['rejected_total'])
        self.assertIsNone(data['last_reject'])
        for port in data['ports'].values():
            for field in ('online_ips', 'connections', 'idle_ips', 'rejected'):
                self.assertIsNone(port[field], field)

    def test_unconfigured_json_is_read_only_and_does_not_initialize(self):
        data = self.status_json()
        self.assertFalse(data['installed'])
        self.assertEqual(data['service'], 'absent')
        self.assertEqual(data['queue'], 47683)
        self.assertEqual(data['ports'], {})
        self.assert_unknown(data)
        self.assertFalse(self.config_dir.exists())

    def test_live_json_uses_real_runtime_validation_without_addresses(self):
        runtime = self.configured()
        data = self.status_json()
        self.assertTrue(data['installed'])
        self.assertEqual(data['service'], 'active')
        self.assertTrue(data['engine_live'])
        self.assertEqual(data['started_at'], runtime['started_at'])
        self.assertEqual(data['rejected_total'], 17)
        self.assertEqual(data['last_reject'], {'at': runtime['last_reject']['at'], 'port': 8443,
                                               'reason': 'ip_limit'})
        self.assertEqual(data['ports']['8443'], {'max_ips': 2, 'max_connections': 20, 'idle_timeout': 300,
                                                'online_ips': 2, 'connections': 5, 'idle_ips': 1, 'rejected': 17})
        self.assertEqual(data['ports']['9000']['idle_timeout'], 300)

    def test_bad_runtime_is_unknown_and_preserves_policy(self):
        runtime = self.configured()
        mutations = [dict(runtime, owner='foreign'), dict(runtime, pid=99999999),
                     dict(runtime, updated_at=0), dict(runtime, queue=1),
                     dict(runtime, config_sha256='wrong'), {'ports': []}, None]
        for value in mutations:
            with self.subTest(value=value):
                self.state.write_text(json.dumps(value))
                data = self.status_json()
                self.assert_unknown(data)
                self.assertEqual(data['ports']['8443']['max_ips'], 2)
        self.state.write_text('{')
        self.assert_unknown(self.status_json())
        self.state.write_text(json.dumps(runtime))
        self.queue.write_text('47682 %d 0 0\n' % os.getpid())
        self.assert_unknown(self.status_json())

    def test_bad_or_missing_config_still_returns_an_unknown_object(self):
        self.configured()
        for value in ('{', 'null', '[]', '{"schema":"foreign","ports":{}}'):
            with self.subTest(config=value):
                self.config.write_text(value)
                data = self.status_json()
                self.assertEqual(data['ports'], {})
                self.assert_unknown(data)
        self.config.unlink()
        self.assert_unknown(self.status_json())

    def test_old_live_runtime_keeps_missing_new_statistics_unknown(self):
        runtime = self.configured()
        for name in ('started_at', 'rejected_total', 'last_reject'):
            runtime.pop(name)
        for port in runtime['ports'].values():
            port.pop('rejected')
        self.state.write_text(json.dumps(runtime))
        data = self.status_json()
        self.assertTrue(data['engine_live'])
        self.assertIsNone(data['started_at'])
        self.assertIsNone(data['rejected_total'])
        self.assertIsNone(data['ports']['8443']['rejected'])
        self.assertEqual(data['ports']['8443']['connections'], 5)

    def test_service_states_are_independent_of_runtime(self):
        self.configured()
        for value, expected in (('inactive', 'inactive'), ('absent', 'absent'), ('error', 'unknown')):
            self.env['PTD_SERVICE_STATE'] = value
            self.assertEqual(self.status_json()['service'], expected)

    def test_missing_jq_returns_an_unknown_object_without_initializing(self):
        self.env['PATH'] = str(self.bin)
        data = self.status_json()
        self.assertFalse(data['installed'])
        self.assert_unknown(data)
        self.assertFalse(self.config_dir.exists())

    def test_status_views_use_the_snapshot_that_passed_validation(self):
        runtime = self.configured()
        replacement = self.root / 'worker-next-state.json'
        replacement.write_text(json.dumps({'owner': 'foreign', 'ports': {
            '8443': {'online_ips': 99, 'connections': 88}}}))
        self.env.update(PTD_TEST_STATE=str(self.state), PTD_TEST_NEXT_STATE=str(replacement))
        self.command('awk', '''args=("$@")
last=$((${#args[@]} - 1))
if [ "${args[$last]}" = /proc/net/netfilter/nfnetlink_queue ]; then
    args[$last]="$PTD_QUEUE_FIXTURE"
    "$PTD_REAL_AWK" "${args[@]}" || exit "$?"
    # The writer advances after the queue check, before status displays any counts.
    cp -- "$PTD_TEST_NEXT_STATE" "$PTD_TEST_STATE"
else
    exec "$PTD_REAL_AWK" "${args[@]}"
fi
''')
        for arguments in (('--list',), ('--status', '--json')):
            with self.subTest(arguments=arguments):
                self.state.write_text(json.dumps(runtime))
                before = self.snapshot()
                result = subprocess.run([BASH, str(GUARD), *arguments], env=self.env,
                                        text=True, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stderr, '')
                self.assertEqual(self.state.read_bytes(), replacement.read_bytes())
                del before[str(self.state)]
                after = self.snapshot()
                del after[str(self.state)]
                self.assertEqual(before, after)
                self.assertFalse(self.calls.exists())
                if arguments[0] == '--list':
                    self.assertIn('端口 8443: 在线 IP 2 / 2；连接 5 / 20', result.stdout)
                    self.assertIn('端口 9000: 在线 IP 1 / 0；连接 3 / 5', result.stdout)
                else:
                    data = json.loads(result.stdout)
                    self.assertTrue(data['engine_live'])
                    self.assertEqual(data['ports']['8443']['connections'], 5)
                    self.assertEqual(data['ports']['9000']['connections'], 3)

    def test_text_and_bad_arguments_never_initialize(self):
        result = self.run_status()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('尚未设置任何限制', result.stdout)
        self.assertFalse(self.config_dir.exists())
        for arguments in (('--bad',), ('--json', 'extra')):
            result = self.run_status(*arguments)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertFalse(self.config_dir.exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
