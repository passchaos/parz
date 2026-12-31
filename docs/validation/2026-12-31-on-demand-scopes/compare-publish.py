from itertools import permutations
import json
from pathlib import Path
from statistics import median
import sys

root = Path.cwd()
sys.path.insert(0, str(root / 'final/bench/compare'))
from run_flat import CASES, TIMINGS, process

cpus = [int(cpu) for cpu in sys.argv[1].split(',')] if sys.argv[1] else []
proof = root.parent / 'proof' / 'build'
variants = {
    'baseline': (proof / 'flat-compare', 'eager'),
    'dispatch': (proof / 'demand-bin', 'eager'),
    'publish': (root / 'publish-bin', 'eager'),
    'control': (proof / 'flat-compare', 'eager'),
}
report = {}
for case, rounds, reps in [('scan-4k-hot', 1, 4096), ('scan-64k-hot', 1, 512), ('scan-64k-hot', 0, 2048),
                           ('scan-4k-hot', 8, 512), ('scan-64k-hot', 8, 256),
                           ('scan-4k-gap-1', 1, None), ('scan-64k-gap-1', 8, None)]:
    original = CASES[case]
    variants_now = variants
    wait = 'active'
    if reps is None:
        wait = 'adaptive'
        variants_now = {
            'dispatch': (proof / 'demand-bin', 'on_demand'),
            'publish': (root / 'publish-bin', 'on_demand'),
            'control': (proof / 'demand-bin', 'on_demand'),
        }
    else:
        kind, count, _, idle, chunks, schedule = original
        CASES[case] = kind, count, reps, idle, chunks, schedule
    key = f'{wait}:{case}:{rounds}:{CASES[case][2]}'
    orders = list(permutations(variants_now))
    runs = {name: [] for name in variants_now}
    for trial in range(24 if wait == 'active' else 18):
        for name in orders[trial % len(orders)]:
            binary, startup = variants_now[name]
            out = root / 'test' / key.replace(':', '-') / name
            out.mkdir(parents=True, exist_ok=True)
            runs[name].append(process(binary, out, cpus, len(cpus) or 6, wait, case, 'team', trial,
                                      scope_rounds=rounds, team_startup=startup))
    checksum, = {row['checksum'] for rows in runs.values() for row in rows}
    base = next(iter(runs.values()))
    stats = {name: {t: median(row[t] for row in rows) for t in TIMINGS} for name, rows in runs.items()}
    for name, row in stats.items():
        row['speedup'] = row['serial_ns'] / row['parallel_ns']
        row['paired_ratio'] = median(a['parallel_ns'] / b['parallel_ns'] for a, b in zip(runs[name], base))
    report[key] = {'checksum': checksum, 'medians': stats, 'runs': runs}
    Path('compare.json').write_text(json.dumps(report) + '\n')
    print(key, {name: (r['serial_ns'], r['parallel_ns'], r['parallel_p90_ns'], round(r['paired_ratio'], 3))
                for name, r in stats.items()}, flush=True)
    CASES[case] = original
