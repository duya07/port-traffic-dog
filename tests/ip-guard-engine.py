#!/usr/bin/env python3
"""Exercise the shipped admission engine without privileges or third-party Python modules."""
from pathlib import Path
import socket
import struct
import contextlib
import io
import json
import tempfile
import time
import unittest
from unittest import mock

script = Path(__file__).resolve().parents[1] / 'port-ip-guard.sh'
code = script.read_text().split("<<'PTD_IP_GUARD_PY'\n", 1)[1].split('\nPTD_IP_GUARD_PY', 1)[0]
engine = {'__name__': 'guard_test'}
exec(compile(code, str(script) + ':embedded-python', 'exec'), engine)
Admission = engine['Admission']


def key(source='192.0.2.2', sport=40000, port=443):
    return (port, source, '192.0.2.1', sport)


class Limits(unittest.TestCase):
    def setUp(self):
        self.now = 1000.0

    def model(self, ips=1, connections=0, idle=300):
        return Admission({'443': {'max_ips': ips, 'max_connections': connections, 'idle_timeout': idle}}, lambda: self.now)

    def test_first_syn_and_retransmissions(self):
        model = self.model(connections=1)
        self.assertTrue(model.admit(key()))
        self.assertTrue(model.admit(key()))
        self.assertEqual(model.status()['443']['connections'], 1)
        self.assertFalse(model.admit(key(sport=40001)))

    def test_same_source_is_one_ip_multiple_connections(self):
        model = self.model()
        self.assertTrue(model.admit(key()))
        self.assertTrue(model.admit(key(sport=40001)))
        self.assertEqual(model.status()['443']['online_ips'], 1)
        self.assertEqual(model.status()['443']['connections'], 2)
        self.assertFalse(model.admit(key('2001:db8::2')))

    def test_connection_only_cap(self):
        model = self.model(ips=0, connections=2)
        self.assertTrue(model.admit(key()))
        self.assertTrue(model.admit(key('2001:db8::2')))
        self.assertFalse(model.admit(key(sport=40001)))

    def test_both_unlimited(self):
        model = self.model(ips=0, connections=0)
        for index in range(20):
            self.assertTrue(model.admit(key('192.0.2.%d' % (index + 2), 40000 + index)))
        self.assertEqual(model.status()['443']['connections'], 20)

    def test_pending_reservation_survives_confirmation_window(self):
        model = self.model()
        model.admit(key())
        model.reconcile([])
        self.assertFalse(model.admit(key('192.0.2.3')))
        self.now += 29
        self.assertTrue(model.admit(key()))
        self.now += 2
        model.reconcile([])
        self.assertTrue(model.admit(key('192.0.2.3')))

    def test_closed_flow_releases_both_slots_and_retains_idle_preference(self):
        model = self.model(connections=1)
        model.admit(key())
        model.reconcile([(key(), 'ESTABLISHED')])
        model.reconcile([(key(), 'TIME_WAIT')])
        self.assertEqual(model.status()['443']['connections'], 0)
        self.assertEqual(model.status()['443']['idle_ips'], 1)
        self.assertTrue(model.admit(key('192.0.2.3')))
        self.assertEqual(model.status()['443']['idle_ips'], 0)

    def test_time_wait_does_not_extend_idle_retention(self):
        model = self.model()
        model.reconcile([(key(), 'ESTABLISHED')])
        model.reconcile([(key(), 'TIME_WAIT')])
        self.now += 200
        model.reconcile([(key(), 'TIME_WAIT')])
        self.now += 101
        model.reconcile([(key(), 'CLOSE')])
        self.assertEqual(model.status()['443']['idle_ips'], 0)

    def test_existing_active_connections_above_cap_are_preserved(self):
        model = self.model(connections=1)
        old = [key(), key('2001:db8::2')]
        model.reconcile([(item, 'ESTABLISHED') for item in old])
        for item in old:
            self.assertTrue(model.admit(item))
        self.assertFalse(model.admit(key(sport=40001)))
        self.assertEqual(model.status()['443']['connections'], 2)

    def test_confirmed_disappearance_releases_connection(self):
        model = self.model(connections=1)
        model.admit(key())
        model.reconcile([(key(), 'ESTABLISHED')])
        model.reconcile([])
        self.assertTrue(model.admit(key(sport=40001)))

    def test_ports_independent(self):
        model = Admission({'443': {'max_ips': 1, 'max_connections': 1}, '8443': {'max_ips': 1, 'max_connections': 1}})
        self.assertTrue(model.admit(key()))
        self.assertTrue(model.admit(key('2001:db8::2', port=8443)))
        self.assertFalse(model.admit(key(sport=40001)))

    def test_snapshot_uses_reply_service_port(self):
        text = 'tcp 6 120 ESTABLISHED src=192.0.2.2 dst=192.0.2.1 sport=40000 dport=443 src=192.0.2.1 dst=192.0.2.2 sport=8443 dport=40000'
        records = engine['conntrack_records'](text, {'192.0.2.1'})
        self.assertEqual(records[0][0][0], 8443)
        outgoing = text.replace('src=192.0.2.2 dst=192.0.2.1', 'src=192.0.2.1 dst=192.0.2.2').replace('src=192.0.2.1 dst=192.0.2.2 sport=8443', 'src=192.0.2.2 dst=192.0.2.1 sport=8443')
        self.assertEqual(engine['conntrack_records'](outgoing, {'192.0.2.1'}), [])

    def test_rejected_syn_is_not_adopted_from_conntrack(self):
        source, destination, sport, port = '192.0.2.3', '192.0.2.1', 40001, 443
        header = struct.pack('!BBHHHBBH4s4s', 69, 0, 40, 0, 0, 64, 6, 0,
                             socket.inet_pton(socket.AF_INET, source),
                             socket.inet_pton(socket.AF_INET, destination))
        tcp = struct.pack('!HHIIBBHHH', sport, port, 0, 0, 80, 2, 65535, 0, 0)
        incoming = engine['syn_key'](header + tcp)
        self.assertEqual(incoming, key(source, sport))
        active = 'ESTAB 0 0 192.0.2.1:443 192.0.2.2:40000'
        pending = (
            'ipv4 2 tcp 6 120 SYN_SENT src=192.0.2.3 dst=192.0.2.1 '
            'sport=40001 dport=443 [UNREPLIED] src=192.0.2.1 dst=192.0.2.3 '
            'sport=443 dport=40001 mark=0 use=1'
        )
        self.assertEqual(engine['conntrack_records'](pending, {source, destination}),
                         [(incoming, 'SYN_SENT')])
        for ips, connections in ((1, 0), (0, 1)):
            for conntrack in ('', pending):
                with self.subTest(ips=ips, connections=connections, snapshot_has_pending=bool(conntrack)):
                    model = self.model(ips=ips, connections=connections)
                    model.reconcile(engine['socket_records'](active))
                    self.assertFalse(model.admit(incoming))
                    model.reconcile(engine['conntrack_records'](conntrack, {source, destination}) +
                                    engine['socket_records'](active))
                    allowed = model.admit(incoming)
                    status = model.status()['443']
                    self.assertEqual((allowed, status['online_ips'], status['connections'], status['rejected']),
                                     (False, 1, 1, 2))
                    self.assertTrue(model.admit(key()))

    def test_snapshot_preserves_admitted_syn_and_server_handshake(self):
        for origin in ('admitted', 'conntrack', 'socket'):
            with self.subTest(origin=origin):
                model = self.model(connections=1)
                if origin == 'admitted':
                    self.assertTrue(model.admit(key()))
                state = 'SYN_RECV' if origin == 'conntrack' else 'SYN_SENT'
                text = (f'tcp 6 120 {state} src=192.0.2.2 dst=192.0.2.1 sport=40000 dport=443 '
                        'src=192.0.2.1 dst=192.0.2.2 sport=443 dport=40000')
                records = engine['conntrack_records'](text, {'192.0.2.1'})
                if origin == 'socket':
                    records += engine['socket_records']('SYN-RECV 0 0 192.0.2.1:443 192.0.2.2:40000')
                model.reconcile(records)
                self.assertEqual(model.status()['443']['connections'], 1)
                self.assertTrue(model.admit(key()))
                self.assertFalse(model.admit(key(sport=40001)))

    def test_packet_parser_ipv4_ipv6_and_extension(self):
        tcp = struct.pack('!HHIIBBHHH', 40000, 443, 0, 0, 80, 2, 65535, 0, 0)
        ipv4 = struct.pack('!BBHHHBBH4s4s', 69, 0, 40, 0, 0, 64, 6, 0, socket.inet_pton(socket.AF_INET, '192.0.2.2'), socket.inet_pton(socket.AF_INET, '192.0.2.1'))
        self.assertEqual(engine['syn_key'](ipv4 + tcp), key())
        ipv6 = struct.pack('!IHBB16s16s', 6 << 28, 28, 0, 64, socket.inet_pton(socket.AF_INET6, '2001:db8::2'), socket.inet_pton(socket.AF_INET6, '2001:db8::1'))
        parsed = engine['syn_key'](ipv6 + bytes([6, 0]) + bytes(6) + tcp)
        self.assertEqual(parsed, (443, '2001:db8::2', '2001:db8::1', 40000))
        self.assertIsNone(engine['syn_key'](b''))
        self.assertIsNone(engine['syn_key'](ipv4 + tcp[:5]))

    def test_socket_snapshot_covers_existing_dual_stack_and_mapped_ipv4(self):
        text = '\n'.join([
            'ESTAB 0 0 192.0.2.1:443 192.0.2.2:40000',
            'ESTAB 0 0 [2001:db8::1]:443 [2001:db8::2]:40001',
            'ESTAB 0 0 [::ffff:192.0.2.1]:443 [::ffff:192.0.2.3]:40002',
            'TIME-WAIT 0 0 192.0.2.1:443 192.0.2.4:40003',
        ])
        records = engine['socket_records'](text)
        self.assertEqual(len(records), 3)
        self.assertEqual(records[0][0], key())
        self.assertEqual(records[2][0], key('192.0.2.3', 40002))

    def test_rejection_statistics_cover_both_limits_and_restart(self):
        policies = {'443': {'max_ips': 1, 'max_connections': 2},
                    '8443': {'max_ips': 1, 'max_connections': 1}}
        before = int(time.time())
        model = Admission(policies, lambda: self.now)
        self.assertTrue(model.admit(key()))
        self.assertFalse(model.admit(key('192.0.2.3')))
        first = model.last_reject
        self.assertEqual(first['reason'], 'ip_limit')
        self.assertEqual(first['source'], '192.0.2.3')
        self.assertTrue(model.admit(key(sport=40001)))
        self.assertFalse(model.admit(key(sport=40002)))
        self.assertTrue(model.admit(key()))  # Retransmission is not a rejection.
        self.assertEqual(model.rejected_total, 2)
        self.assertEqual(model.status()['443']['rejected'], 2)
        self.assertEqual(model.status()['8443']['rejected'], 0)
        self.assertEqual(model.last_reject['reason'], 'connection_limit')
        self.assertEqual(model.last_reject['port'], 443)
        self.assertEqual(model.last_reject['source'], '192.0.2.2')
        self.assertLessEqual(before, model.last_reject['at'])
        self.assertLessEqual(model.last_reject['at'], int(time.time()))
        restarted = Admission(policies)
        self.assertLessEqual(before, restarted.started_at)
        self.assertEqual(restarted.rejected_total, 0)
        self.assertIsNone(restarted.last_reject)
        self.assertEqual(restarted.status()['443']['rejected'], 0)

    def test_source_details_include_retained_idle_addresses(self):
        model = self.model(ips=0)
        self.assertTrue(model.admit(key()))
        self.assertTrue(model.admit(key(sport=40001)))
        self.assertTrue(model.admit(key('192.0.2.3')))
        model.reconcile([(key(), 'ESTABLISHED'), (key(sport=40001), 'ESTABLISHED'),
                         (key('192.0.2.3'), 'ESTABLISHED')])
        rows = model.status()['443']['sources']
        self.assertEqual([(row['ip'], row['connections']) for row in rows],
                         [('192.0.2.2', 2), ('192.0.2.3', 1)])
        self.assertTrue(all(model.started_at <= row['last_seen'] <= int(time.time()) for row in rows))
        last_seen = rows[1]['last_seen']
        model.reconcile([(key(), 'ESTABLISHED'), (key(sport=40001), 'ESTABLISHED'),
                         (key('192.0.2.3'), 'TIME_WAIT')])
        idle = next(row for row in model.status()['443']['sources'] if row['ip'] == '192.0.2.3')
        self.assertEqual(idle['connections'], 0)
        self.assertEqual(idle['last_seen'], last_seen)
        self.now += 301
        self.assertEqual([row['ip'] for row in model.status()['443']['sources']], ['192.0.2.2'])
        self.assertFalse(model.status()['443']['sources_truncated'])

    def test_source_details_are_sorted_and_bounded_to_fifty(self):
        model = self.model(ips=0)
        for index in range(60):
            for connection in range(index % 3 + 1):
                self.assertTrue(model.admit(key('198.51.100.%d' % (index + 1), 40000 + connection)))
        status = model.status()['443']
        self.assertTrue(status['sources_truncated'])
        self.assertEqual(len(status['sources']), 50)
        counts = [row['connections'] for row in status['sources']]
        self.assertEqual(counts, sorted(counts, reverse=True))
        self.assertEqual(status['online_ips'], 60)
        self.assertEqual(status['connections'], 120)
        empty = self.model().status()['443']
        self.assertEqual(empty['sources'], [])
        self.assertFalse(empty['sources_truncated'])

    def test_last_seen_tracks_observation_without_extending_idle(self):
        with mock.patch.object(engine['time'], 'time', return_value=1800000000):
            model = self.model(ips=0, idle=3)
            model.admit(key())
        with mock.patch.object(engine['time'], 'time', return_value=1800000100):
            model.reconcile([(key(), 'ESTABLISHED')])
            self.assertEqual(model.status()['443']['sources'][0]['last_seen'], 1800000100)
        with mock.patch.object(engine['time'], 'time', return_value=1800000200):
            model.reconcile([(key(), 'TIME_WAIT')])
            idle = model.status()['443']['sources'][0]
            self.assertEqual(idle['connections'], 0)
            self.assertEqual(idle['last_seen'], 1800000100)
        self.now += 4
        self.assertEqual(model.status()['443']['sources'], [])

    def test_status_file_contains_private_atomic_statistics(self):
        model = self.model()
        model.admit(key())
        model.admit(key('192.0.2.3'))
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'state.json'
            engine['write_status'](str(path), model, 47683, 'synthetic-config-hash')
            data = json.loads(path.read_text())
            self.assertEqual(data['owner'], 'port-traffic-dog-ip-guard:v2')
            self.assertEqual(data['started_at'], model.started_at)
            self.assertEqual(data['rejected_total'], 1)
            self.assertEqual(data['last_reject']['reason'], 'ip_limit')
            self.assertEqual(data['ports']['443']['sources'][0]['ip'], '192.0.2.2')
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            before = path.read_bytes()
            with mock.patch.object(engine['os'], 'replace', side_effect=OSError('synthetic atomic failure')):
                with self.assertRaises(OSError):
                    engine['write_status'](str(path), model, 47683, 'new-synthetic-hash')
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(list(Path(directory).iterdir()), [path])

    def test_audit_is_private_bounded_chinese_and_rate_limited(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'logs' / 'ip-guard.log'
            audit = engine['Audit'](str(path))
            for _ in range(100):
                audit.limited('reject', 443, source='192.0.2.2', reason='connection_limit')
            audit.flush(force=True)
            text = path.read_text()
            self.assertNotIn('192.0.2.2', text)
            self.assertIn('并发连接数达到上限', text)
            entries = [json.loads(line) for line in text.splitlines()]
            self.assertEqual(len(entries), 2)
            self.assertEqual(entries[1]['count'], 99)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
            with path.open('ab') as output:
                output.write(b'x' * 1048576)
            audit.emit('shutdown', result=0, token='DO_NOT_LOG')
            self.assertTrue(Path(str(path) + '.1').exists())
            self.assertLess(path.stat().st_size, 4096)
            self.assertNotIn('DO_NOT_LOG', path.read_text())

    def test_audit_failure_does_not_change_admission(self):
        with tempfile.TemporaryDirectory() as directory:
            blocker = Path(directory) / 'file'
            blocker.write_text('not a directory')
            audit = engine['Audit'](str(blocker / 'ip-guard.log'))
            model = Admission({'443': {'max_ips': 1}}, audit=audit)
            errors = io.StringIO()
            with contextlib.redirect_stderr(errors):
                self.assertTrue(model.admit(key()))
                self.assertFalse(model.admit(key('192.0.2.3')))
            self.assertIn('日志写入失败', errors.getvalue())


if __name__ == '__main__':
    unittest.main(verbosity=2)
