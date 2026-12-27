#!/usr/bin/env python3
"""Summarize desktop JSONL and flag incomplete samples."""
import json
import math
import sys
from pathlib import Path


def pct(values, q):
    return round(sorted(values)[math.ceil(q * len(values)) - 1], 2) if values else None


def gaps(t):
    return [b - a for a, b in zip(t, t[1:])]


LEGACY = ('Safari', 'NeteaseMusic', 'WorkBuddy', 'System Settings')

def touch_summary(rows, index):
    health = index.get('touch-end', {}).get('delta', {})
    issues = []
    if len(health) != 10 or any(health.values()):
        issues.append('health or incomplete run')
    print('health delta', health)
    for app in index['touch-start'].get('apps', LEGACY):
        idle = index.get(app + '-idle', {}).get('hz')
        gestures = [r for r in rows if r['case'] == 'gesture' and r['app'] == app and r['valid']]
        samples = [r for r in rows if r['case'].startswith(app + '-touch-')]
        if len(gestures) != 2 or len(samples) != 2 or idle is None:
            issues.append(app + ' missing gestures')
            continue
        active = [[t for t in s['ticks_ms'] if 200 <= t < 2700] for s in samples]
        intervals = [v for ticks in active for v in gaps(ticks)]
        rates = [round(len(t)/2.5, 1) for t in active]
        print(app, 'idle, active Hz', idle, rates, 'p50/p95/p99/max ms',
              *(pct(intervals, p) for p in (.5, .95, .99, 1)),
              '>50ms', sum(d > 50 for d in intervals))
        if min(rates) < idle + 5 or not intervals:
            issues.append(app + ' verify scrollability')
    print('REVIEW', issues or 'check visible content and compare timings against baseline')
    return int(bool(issues))


def wb_summary(rows, index):
    health = index.get('wb-end', {}).get('delta', {})
    issues = []
    if len(health) != 10 or any(health.values()):
        issues.append('health or incomplete run')
    print('health delta', health)
    phases = ['early', 'late']
    if 'existing-idle' in index:
        phases.insert(0, 'existing')
    if sum(r['case'] == 'gesture' and r['valid'] for r in rows) != 2 * len(phases):
        issues.append('gesture coverage')
    for phase in phases:
        samples = [r for r in rows if r['case'].startswith(phase + '-touch-')]
        if len(samples) != 2:
            issues.append(phase + ' incomplete')
            continue
        active = [[t for t in r['ticks_ms'] if 200 <= t < 2700] for r in samples]
        rates = [round(len(ts)/2.5, 1) for ts in active]
        # Count non-empty 250 ms bins so unrelated bursts cannot pass as sustained motion.
        bins = [len({int((t-200)//250) for t in ts}) for ts in active]
        rest = [r for r in rows if r['case'].startswith(phase + '-rest-')]
        if not rest:
            rest = [index[phase + '-idle']]
        baseline = round(sum(r['flips'] for r in rest)/sum(r['seconds'] for r in rest), 1)
        print(phase, 'idle Hz', baseline, 'motion Hz', rates, 'active bins of 10', bins)
        if min(bins) < 8 or min(rates) < baseline + 5:
            issues.append(phase + ' no sustained response')
    print('REVIEW', issues or 'confirm page movement visually')
    return int(bool(issues))


def summarize(path):
    rows = [json.loads(line) for line in Path(path).read_text().splitlines()]
    by_case = {r['case']: r for r in rows}
    if 'wb-start' in by_case:
        return wb_summary(rows, by_case)
    if 'touch-start' in by_case:
        return touch_summary(rows, by_case)
    issues = []
    if 'end' not in by_case or any(by_case.get('end', {}).get('delta', {}).values()):
        issues.append('health or incomplete run')
    print('health delta', by_case.get('end', {}).get('delta'))
    raf = by_case.get('raf', {})
    dt = gaps(raf.get('frames', []))
    print('Safari rAF FPS, p95/p99/max ms', raf.get('fps'), pct(dt, .95), pct(dt, .99), pct(dt, 1))
    if not dt or not raf.get('scrolls') or raf['frames'][-1] < 5000:
        issues.append('Safari auto-scroll incomplete')
    wheels = by_case.get('wheel', {}).get('wheels') or 0
    print('Safari wheel events', wheels)
    if wheels <= 10:
        issues.append('wheel calibration failed')
    apps = by_case['start'].get('apps', LEGACY)
    for app in apps:
        r = by_case.get(app + '-scroll')
        idle = by_case.get(app + '-idle', {}).get('hz', 0)
        if not r or by_case.get(app, {}).get('aborted', True) or r['hz'] < idle + 5:
            issues.append(app + ' scroll unverified')
        if r and wheels > 10:
            print(app, 'idle/scroll Hz, p95/p99/max ms', idle, r['hz'], r['p95_ms'], r['p99_ms'], r['max_ms'])
    front = [r for r in rows if r['case'] == 'front']
    good = [r['front_ms'] for r in front if r['ok'] and r['front_ms'] is not None]
    print('switches, front p50/p95/max ms', len(good), pct(good, .5), pct(good, .95), pct(good, 1))
    if len(good) != 50 or set(r['app'] for r in front) != set(apps) or by_case['start']['stage'] != '1':
        issues.append('stage coverage')
    if 'apps' in by_case['start']:
        path_apps = ['Safari'] + [r['app'] for r in front if r['ok']]
        edges = set(zip(path_apps, path_apps[1:]))
        expected = {(a, b) for a in apps for b in apps if a != b}
        print('directions', len(edges), '/', len(expected))
        if edges != expected:
            issues.append('missing switch directions')
    switches = [r for r in rows if r['case'].startswith('switch-')]
    for app in sorted(set(r['app'] for r in front)):
        samples = [r for r in switches if r['case'].endswith('-' + app)]
        dt = [d for r in samples for d in gaps(r['ticks_ms'])]
        print(app, 'n, shown/s, p50/p95/p99/max ms, >50ms', len(samples),
              round(sum(r['flips'] for r in samples)/sum(r['seconds'] for r in samples), 1),
              pct(dt, .5), pct(dt, .95), pct(dt, .99), pct(dt, 1), sum(d > 50 for d in dt))
        if any(r['flips'] < 2 for r in samples):
            issues.append(app + ' no animation sample')
    print('REVIEW', issues or 'check visible content and compare timings against baseline')
    return int(bool(issues))


if __name__ == '__main__':
    sys.exit(summarize(sys.argv[1]))
