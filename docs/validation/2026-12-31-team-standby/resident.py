from pathlib import Path
from itertools import permutations
from statistics import median
import json
import sys

root = Path.cwd()
sys.path.insert(0, str(root / 'base/bench/compare'))
from run_flat import CASES, TIMINGS, process

cpus = [int(cpu) for cpu in sys.argv[1].split(',')] if sys.argv[1] else []
binaries = {
    'base': root / 'build/flat-compare',
    'candidate': root / 'build/final-bin',
    'control': root / 'build/flat-compare',
}
orderings = list(permutations(binaries))
report = {'cpus': cpus, 'cases': {}}
for extended in (False, True):
    for case, count in [('scan-4k-hot', 8192), ('scan-64k-hot', 2048)]:
        kind, n, repetitions, idle, chunks, schedule = CASES[case]
        if extended:
            CASES[case] = kind, n, count, idle, chunks, schedule
        key = f'{case}-{count if extended else repetitions}'
        runs = {engine: [] for engine in binaries}
        for trial in range(18):
            for engine in orderings[trial % len(orderings)]:
                output = root / 'resident' / key / engine
                output.mkdir(exist_ok=True, parents=True)
                row = process(binaries[engine], output, cpus, len(cpus) or 6, 'active', case, 'team', trial)
                runs[engine].append(row)
        checksum, = {row['checksum'] for group in runs.values() for row in group}
        summary = {engine: {k: median(row[k] for row in rows) for k in TIMINGS} for engine, rows in runs.items()}
        for engine, row in summary.items():
            row['speedup'] = row['serial_ns'] / row['parallel_ns']
            ratios = [item['parallel_ns'] / base['parallel_ns'] for item, base in zip(runs[engine], runs['base'])]
            row['median_paired_ratio'] = median(ratios)
            row['wins'] = sum(ratio < 1 for ratio in ratios)
        report['cases'][key] = {'checksum': checksum, 'summary': summary, 'runs': runs}
        (root / 'resident.json').write_text(json.dumps(report) + '\n')
        print(key, summary, flush=True)
