from pathlib import Path
from statistics import median
import json
import sys

root = Path.cwd()
sys.path.insert(0, str(root / 'final/bench/compare'))
from run_flat import process, TIMINGS

cpus = [int(x) for x in sys.argv[1].split(',')] if sys.argv[1] else []
rayon = Path(sys.argv[2]).resolve()
base = (root / 'build/flat-compare').resolve()
final = (root / 'build/demand-bin').resolve()
native = ('baseline', 'eager', 'on_demand')
variants = {
    'baseline': (base, 'team', 'eager'),
    'eager': (final, 'team', 'eager'),
    'on_demand': (final, 'team', 'on_demand'),
    'openmp': (final, 'openmp_team', 'eager'),
    'rayon': (rayon, 'rayon_current_thread', 'eager'),
}
report = {'cpus': cpus, 'cases': {}}
for wait, case, passes, selected, trials in [
    *[('adaptive', case, passes, tuple(variants), 15)
      for passes in (1, 8) for case in ('scan-4k-gap-1', 'scan-64k-gap-1')],
    ('adaptive', 'scan-64k-gap', 1, tuple(variants), 9),
    ('adaptive', 'scan-4k-hot', 8, native, 15),
    ('adaptive', 'scan-64k-hot', 8, native, 15),
    *[('active', case, passes,
       ('baseline', 'eager', 'openmp', 'rayon') if passes and case == 'scan-64k-hot' else native[:2], 15)
      for passes in (0, 1, 8) for case in ('scan-4k-hot', 'scan-64k-hot')],
    ('active', 'scan-16m', 0, native[:2], 9),
    ('active', 'skew-64k', 0, native[:2], 9),
]:
    group = f'{wait}:{case}:{passes}'
    runs = {name: [] for name in selected}
    for trial in range(trials):
        rotation = (trial // 2) % len(selected)
        order = selected[rotation:] + selected[:rotation]
        if trial % 2:
            order = order[::-1]
        for name in order:
            binary, engine, startup = variants[name]
            out = root / 'qualified' / group.replace(':', '-') / name
            out.mkdir(parents=True, exist_ok=True)
            runs[name].append(process(binary, out, cpus, len(cpus) or 6, wait, case, engine, trial,
                                      scope_rounds=passes, team_startup=startup))
    checksum, = {row['checksum'] for rows in runs.values() for row in rows}
    medians = {}
    for name, rows in runs.items():
        row = {key: median(r[key] for r in rows) for key in TIMINGS}
        row['speedup'] = row['serial_ns'] / row['parallel_ns']
        row['idle_cpu_ns'] = median(s['parallel_idle_cpu_ns'] for r in rows for s in r['samples'])
        row['wins_vs_baseline'] = sum(a['parallel_ns'] < b['parallel_ns'] for a, b in zip(rows, runs['baseline']))
        medians[name] = row
    report['cases'][group] = {'checksum': checksum, 'trials': trials, 'medians': medians, 'runs': runs}
    Path('qualification.json').write_text(json.dumps(report, indent=2) + '\n')
    print(group, checksum, {n: (r['serial_ns'], r['parallel_ns'], r['parallel_p90_ns'], r['wins_vs_baseline'])
                            for n, r in medians.items()}, flush=True)
