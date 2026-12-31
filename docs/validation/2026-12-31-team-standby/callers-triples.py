from itertools import permutations
import json
from pathlib import Path
from statistics import median
import subprocess
import sys

cpus = sys.argv[1]
variants = {'base': './fair-base', 'candidate': './fair-candidate', 'control': './fair-base'}
orders = list(permutations(variants))
report = {'cpus': cpus, 'cases': {}}
for callers in (1, 2, 4):
    runs = {key: [] for key in variants}
    for trial in range(18):
        for name in orders[trial % len(orders)]:
            cmd = ['taskset', '-c', cpus, variants[name], str(callers), '4096', '8', cpus, '9', 'fair']
            log = subprocess.run(cmd, text=True, check=True, capture_output=True, timeout=30).stderr
            fields = dict(field.split('=', 1) for field in log.split() if '=' in field)
            runs[name].append({k: float(fields[k]) for k in ('serial_ns', 'parallel_ns', 'speedup', 'p50_ns', 'p95_ns')}
                              | {'checksum': int(fields['checksum'])})
    checksum, = {item['checksum'] for group in runs.values() for item in group}
    summary = {name: {key: median(row[key] for row in rows) for key in ('serial_ns', 'parallel_ns', 'speedup', 'p50_ns', 'p95_ns')}
               for name, rows in runs.items()}
    for name, row in summary.items():
        row['paired_ratio'] = median(a['parallel_ns'] / b['parallel_ns'] for a, b in zip(runs[name], runs['base']))
    report['cases'][str(callers)] = {'checksum': checksum, 'summary': summary, 'runs': runs}
    Path('fair-triples.json').write_text(json.dumps(report) + '\n')
    print(callers, summary, flush=True)
