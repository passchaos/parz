import argparse
import importlib.util
import json
from pathlib import Path
import statistics

p = argparse.ArgumentParser()
p.add_argument("runner", type=Path)
p.add_argument("baseline", type=Path)
p.add_argument("candidate", type=Path)
p.add_argument("output", type=Path)
p.add_argument("--cpus", default="")
p.add_argument("--wait", choices=("active", "passive"), default="active")
p.add_argument("--rounds", type=int, default=9)
p.add_argument("--case", action="append", default=[])
p.add_argument("--against-openmp", action="store_true")
a = p.parse_args()
spec = importlib.util.spec_from_file_location("flat_compare", a.runner)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
variants = {"old": (a.baseline, "team"), "new": (a.candidate, "team")}
if a.against_openmp:
    variants["omp"] = (a.baseline, "openmp_team")
for name in variants:
    (a.output / name).mkdir(parents=True, exist_ok=True)
cpus = [int(i) for i in a.cpus.split(",")] if a.cpus else []
report = {"cpus": cpus, "wait": a.wait, "cases": {}}
for case in a.case or ("scan-4k-hot", "scan-64k-hot", "scan-64k-single"):
    groups = {name: [] for name in variants}
    for i in range(a.rounds):
        order = list(variants)
        if i % 2 == 1:
            order.reverse()
        for label in order:
            binary, engine = variants[label]
            groups[label].append(mod.process(binary, a.output / label, cpus, len(cpus) or 6, a.wait, case, engine, i))
    assert len({r["checksum"] for group in groups.values() for r in group}) == 1
    medians = {name: {field: statistics.median(r[field] for r in group) for field in mod.TIMINGS}
               for name, group in groups.items()}
    wins = {name: sum(x["parallel_ns"] < y["parallel_ns"] for x, y in zip(groups["new"], group))
            for name, group in groups.items() if name != "new"}
    result = {"medians": medians, "wins": wins, "runs": groups}
    report["cases"][case] = result
    print(case, medians, wins, flush=True)
    (a.output / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
