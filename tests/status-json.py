#!/usr/bin/env python3
"""只读 JSON 状态：真实 main/业务函数，仅桩外部命令。"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PRODUCT = ROOT / 'port-traffic-dog.sh'
WRAPPER = r'''#!/bin/bash
set -euo pipefail
source <(sed '$d' "$PTD_PRODUCT")
nft() {
    case "$*" in '-j list table '*|'list table '*)
        [ "${PTD_NFT_FAIL:-0}" != 1 ] || return 1
        cat "$PTD_STATE/nft.json" ;;
        *) echo nft >> "$PTD_STATE/unsafe"; return 1 ;;
    esac
}
crontab() {
    if [ "$1" = -l ]; then
        [ "${PTD_CRON_FAIL:-0}" != 1 ] || { echo 'synthetic cron read failure' >&2; return 1; }
        cat "$PTD_STATE/crontab"
    else echo crontab >> "$PTD_STATE/unsafe"; return 1; fi
}
forbidden_command() { echo "$1" >> "$PTD_STATE/unsafe"; return 1; }
flock() { forbidden_command flock; }
tc() { forbidden_command tc; }
systemctl() { forbidden_command systemctl; }
curl() { forbidden_command curl; }
id() { if [ "${1:-}" = -u ]; then echo 0; else command id "$@"; fi; }
date() {
    case "${!#}" in
        +%Y-%m-%d) echo 2026-02-28 ;;
        +%Y-%m-%dT*) echo 2026-02-28T08:00:00+08:00 ;;
        *) command date "$@" ;;
    esac
}
case "${1:-}" in
    fixture-default) default_config_json ;;
    fixture-nft) nft_desired_json ;;
    fixture-cron) desired_dog_cron_lines ;;
    *) main "$@" ;;
esac
'''


def run(state, args, extra=None, check=True):
    env = dict(os.environ, PTD_PRODUCT=str(PRODUCT), PTD_STATE=str(state), NO_COLOR='1',
               PORT_TRAFFIC_DOG_CONFIG_DIR=str(state / 'config'), PORT_TRAFFIC_DOG_LOCK_FILE=str(state / 'dog.lock'),
               PORT_TRAFFIC_DOG_LOG_FILE=str(state / 'config/log/traffic.log'),
               PORT_TRAFFIC_DOG_INSTALL_PATH=str(state / 'installed.sh'), PORT_TRAFFIC_DOG_SHORTCUT_PATH=str(state / 'dog'),
               TRAFFIC_TOOLS_CRONTAB_LOCK_FILE=str(state / 'shared-crontab.lock'))
    env.update(extra or {})
    return subprocess.run(['/bin/bash', str(state / 'wrapper.sh'), *args], env=env, capture_output=True, text=True, check=check)


def prepare(state, empty=False):
    (state / 'wrapper.sh').write_text(WRAPPER)
    (state / 'installed.sh').write_text('# synthetic installation\n')
    (state / 'config').mkdir()
    cfg = json.loads(run(state, ['fixture-default']).stdout)
    values = {}
    if not empty:
        for idx, percent in enumerate([0, 79, 80, 90, 100, 0, 150], 1):
            mid = f'm{idx}'
            multiplier = 2 if idx == 3 else 1
            values[mid] = {'in': percent * 1024 // multiplier, 'out': 0}
            cfg['monitors'][mid] = {
                'ports': [str(8400 + idx)], 'remark': 'edge "quoted" \\ value\nnext' if idx == 1 else '',
                'billing_mode': 'double' if multiplier == 2 else 'single',
                'quota': {'enabled': idx != 6, 'monthly_limit': '100KB' if idx != 6 else 'unlimited'},
                'bandwidth_limit': {'enabled': False, 'rate': 'unlimited'},
                'reset_policy': {'type': 'none'}, 'expiry_date': '2000-01-01' if idx == 7 else '',
                'created_at': '2026-01-10T00:00:00Z', 'notify': idx != 1,
            }
        policies = [
            {'type': 'monthly', 'day': 31, 'last_reset_date': '2026-02-28'},
            {'type': 'interval_months', 'every': 3, 'anchor_date': '2026-01-31', 'day': 31},
            {'type': 'interval_days', 'every': 30, 'anchor_date': '2026-02-01'},
            {'type': 'yearly', 'month': 2, 'day': 29}, {'type': 'fixed_date', 'date': '2026-06-01'},
        ]
        for idx, policy in enumerate(policies, 1):
            cfg['monitors'][f'm{idx}']['reset_policy'] = policy
        cfg['global']['next_monitor_id'] = 8
    (state / 'config/config.json').write_text(json.dumps(cfg))
    want = json.loads(run(state, ['fixture-nft']).stdout)
    objects = []
    for counter in want['counters']:
        mid, direction = counter.removeprefix('ptd_').rsplit('_', 1)
        objects.append({'counter': {'name': counter, 'bytes': values[mid][direction]}})
    objects += [{'quota': {'name': key, 'bytes': limit, 'used': sum(values[key[4:-6]].values())}}
                for key, limit in want['quotas'].items()]
    for chain, rules in dict(want['chains'], input=[], output=[], forward=[]).items():
        objects.append({'chain': {'name': chain}})
        for rule in rules:
            kinds, _, comment = rule.partition('#')
            objects.append({'rule': {'chain': chain, 'comment': comment,
                                     'expr': [{kind: {}} for kind in kinds.split('+')]}})
    for key, ports in want['maps'].items():
        elems = [[{'range': list(map(int, port.split('-')))} if '-' in port else int(port),
                  {'jump': {'target': target}}] for port, target in ports.items()]
        objects.append({'map': {'name': key, 'elem': elems}})
    (state / 'nft.json').write_text(json.dumps({'nftables': objects}))
    (state / 'crontab').write_text(run(state, ['fixture-cron']).stdout)
    return cfg


def snapshot(state):
    return {str(p.relative_to(state)): (p.stat().st_mode, p.stat().st_mtime_ns,
                                      hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else 'directory')
            for p in state.rglob('*')}


def status(state, extra=None):
    before = snapshot(state)
    result = run(state, ['status', '--json'], extra, check=False)
    assert result.returncode == 0, result.stderr
    assert result.stderr == '', result.stderr
    assert '\x1b' not in result.stdout, result.stdout
    data = json.loads(result.stdout)
    assert snapshot(state) == before, 'status --json 写了文件或创建锁'
    assert data['schema'] == 1 and isinstance(data['version'], str) and data['version'], data
    assert re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\+08:00', data['generated_at']), data
    assert set(data['health']) == {'nft_table', 'nft_drift', 'cron_in_sync'}, data
    assert isinstance(data['health']['nft_table'], bool), data
    assert all(v is None or isinstance(v, bool) for v in data['health'].values()), data
    assert isinstance(data['monitors'], list), data
    return data


def test_case(name):
    with tempfile.TemporaryDirectory(prefix='dog-status-json-') as tmp:
        state = Path(tmp)
        cfg = prepare(state, empty=name == 'empty')
        if name == 'values':
            data = status(state)
            assert data['health'] == {'nft_table': True, 'nft_drift': False, 'cron_in_sync': True}, data
            rows = {row['id']: row for row in data['monitors']}
            assert len(rows) == 7 and rows['m1']['notify'] is False, data
            required = {'id', 'ports', 'remark', 'billing_mode', 'in_bytes', 'out_bytes', 'used_bytes',
                        'quota_bytes', 'used_percent', 'period_start', 'period_end', 'expiry_date',
                        'bandwidth_limit', 'notify', 'state'}
            for row in rows.values():
                assert set(row) == required, row
                assert all(isinstance(row[key], int) and row[key] >= 0 for key in ['in_bytes', 'out_bytes', 'used_bytes']), row
                assert isinstance(row['ports'], list) and row['bandwidth_limit'] == {'enabled': False, 'rate': 'unlimited'}, row
            assert rows['m1']['remark'] == cfg['monitors']['m1']['remark']
            assert [rows[f'm{i}']['used_percent'] for i in range(1, 6)] == [0, 79, 80, 90, 100], data
            assert [rows[f'm{i}']['state'] for i in range(1, 8)] == ['ok', 'ok', 'warn', 'warn', 'over', 'ok', 'expired'], data
            assert rows['m3']['in_bytes'] == 40 * 1024 and rows['m3']['used_bytes'] == 80 * 1024, rows['m3']
            assert rows['m6']['quota_bytes'] is None and rows['m6']['used_percent'] is None, rows['m6']
            assert rows['m1']['period_start'] == '2026-02-28' and rows['m1']['period_end'] == '2026-03-30', rows['m1']
            assert rows['m2']['period_end'] == '2026-04-29', rows['m2']
            assert rows['m3']['period_end'] == '2026-03-02', rows['m3']
            assert rows['m4']['period_end'] == '2027-02-27', rows['m4']
            assert rows['m5']['period_end'] == '2026-05-31' and rows['m6']['period_end'] is None, data
        elif name == 'fixed-past':
            cfg['monitors']['m5']['reset_policy'] = {'type': 'fixed_date', 'date': '2026-01-01'}
            (state / 'config/config.json').write_text(json.dumps(cfg))
            row = status(state)['monitors'][4]
            assert row['period_start'] == '2026-01-10' and row['period_end'] is None, row
            cfg['monitors']['m5']['reset_policy']['date'] = '2026-01-10'
            (state / 'config/config.json').write_text(json.dumps(cfg))
            row = status(state)['monitors'][4]
            assert row['period_end'] == row['period_start'] == '2026-01-10', row
        elif name == 'empty':
            assert status(state)['monitors'] == []
        elif name == 'unavailable':
            data = status(state, {'PTD_NFT_FAIL': '1'})
            assert data['health']['nft_table'] is False and data['health']['nft_drift'] is None, data
            assert all(row[key] is None for row in data['monitors'] for key in ['in_bytes', 'out_bytes', 'used_bytes', 'used_percent']), data
            assert all(row['state'] == ('expired' if row['id'] == 'm7' else 'unknown') for row in data['monitors']), data
        elif name == 'health':
            data = status(state, {'PTD_CRON_FAIL': '1'})
            assert data['health']['cron_in_sync'] is None, data
            assert [row['state'] for row in data['monitors']] == ['ok', 'ok', 'warn', 'warn', 'over', 'ok', 'expired'], data
            (state / 'crontab').write_text('')
            nft = json.loads((state / 'nft.json').read_text())
            nft['nftables'] = [obj for obj in nft['nftables'] if obj.get('chain', {}).get('name') != 'input']
            (state / 'nft.json').write_text(json.dumps(nft))
            data = status(state)
            assert data['health'] == {'nft_table': True, 'nft_drift': True, 'cron_in_sync': False}, data
            assert [row['state'] for row in data['monitors']] == ['ok', 'ok', 'warn', 'warn', 'over', 'ok', 'expired'], data
        elif name == 'partial':
            nft = json.loads((state / 'nft.json').read_text())
            nft['nftables'] = [obj for obj in nft['nftables'] if obj.get('counter', {}).get('name') != 'ptd_m1_in']
            (state / 'nft.json').write_text(json.dumps(nft))
            data = status(state)
            first = data['monitors'][0]
            assert data['health']['nft_table'] is True and data['health']['nft_drift'] is True, data
            assert first['in_bytes'] is None and first['out_bytes'] == 0 and first['used_bytes'] is None and first['used_percent'] is None and first['state'] == 'unknown', first
            assert data['monitors'][5]['state'] == 'ok', data
        elif name == 'errors':
            (state / 'config/config.json').write_text('{')
            before = snapshot(state)
            result = run(state, ['status', '--json'], check=False)
            assert result.returncode != 0 and result.stdout == '' and result.stderr, result
            assert snapshot(state) == before, '错误路径写了状态'
            result = run(state, ['status', '--json', 'extra'], check=False)
            assert result.returncode == 2 and result.stdout == '' and result.stderr, result
            assert snapshot(state) == before, '错误参数写了状态'
            (state / 'config/config.json').unlink()
            before = snapshot(state)
            result = run(state, ['status', '--json'], check=False)
            assert result.returncode != 0 and result.stdout == '' and result.stderr, result
            assert snapshot(state) == before, '缺失配置被初始化'
        elif name == 'legacy':
            old = run(state, ['list', '--json'])
            assert isinstance(json.loads(old.stdout), list) and len(json.loads(old.stdout)) == 7, old
            report = run(state, ['status'])
            assert '监控项: 6个' in report.stdout and '状态: 监控中' in report.stdout, report
        print(f'status-json-{name}: PASS')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    cases = ['values', 'fixed-past', 'empty', 'unavailable', 'health', 'partial', 'errors', 'legacy']
    parser.add_argument('--case', choices=cases)
    args = parser.parse_args()
    for case in [args.case] if args.case else cases:
        test_case(case)
