from pathlib import Path
import argparse
import json
from statistics import median
import sys

parser = argparse.ArgumentParser()
parser.add_argument("source", type=Path)
parser.add_argument("baseline", type=Path)
parser.add_argument("candidate", type=Path)
parser.add_argument("rayon", type=Path)
parser.add_argument("output", type=Path)
parser.add_argument("--cpus", default="")
parser.add_argument("--trials", type=int, default=16)
parser.add_argument("--control", action="store_true")
parser.add_argument("--variant", action="append", default=[])
parser.add_argument("--case", action="append", help="case:rounds:repetitions[:policy:startup]")
args = parser.parse_args()
sys.path.insert(0, str((args.source / "bench/compare").resolve()))
from run_flat import CASES, TIMINGS, process

cpus = [int(cpu) for cpu in args.cpus.split(",")] if args.cpus else []
checksums = {
    0: lambda n: (n - 1) * n // 2,
    1: {1_000_000: 12485666630435346316}.__getitem__,
    2: {65536: 12993408474768613646}.__getitem__,
}
default_cases = [
    "scan-64k-hot:1:24",
    "scan-64k-hot:1:512",
    "scan-4k-hot:1:2048",
    "scan-64k-hot:8:128",
    "scan-64k-hot:0:512",
    "scan-4k-gap-1:1:1:adaptive:on_demand",
]
variants = {
    "baseline": (args.baseline.resolve(), "team"),
    "candidate": (args.candidate.resolve(), "team"),
    "openmp": (args.baseline.resolve(), "openmp_team"),
    "rayon": (args.rayon.resolve(), "rayon_current_thread"),
}
for named_path in args.variant:
    name, path = named_path.split("=", 1)
    assert name not in variants and name != "same_binary"
    variants[name] = (Path(path).resolve(), "team")
if args.control:
    variants["same_binary"] = (args.baseline.resolve(), "team")
report = {"cpus": cpus, "cases": {}}
for spec in args.case or default_cases:
    name, rounds, reps, *extra = spec.split(":")
    rounds, reps = int(rounds), int(reps)
    wait, startup = extra or ("active", "eager")
    original = CASES[name]
    kind, count, _, idle, chunks, schedule = original
    CASES[name] = kind, count, reps, idle, chunks, schedule
    names = tuple(variants)
    runs = {key: [] for key in names}
    orders = []
    for trial in range(args.trials):
        offset = (trial // 2) % len(names)
        order = names[offset:] + names[:offset]
        if trial % 2:
            order = order[::-1]
        orders.append(order)
        for key in order:
            binary, engine = variants[key]
            out = args.output / spec.replace(":", "-") / key
            out.mkdir(exist_ok=True, parents=True)
            runs[key].append(process(binary, out, cpus, len(cpus) or 6, wait, name, engine, trial,
                                     scope_rounds=rounds, team_startup=startup))
    checksum, = {row["checksum"] for variant in runs.values() for row in variant}
    if kind in checksums:
        assert checksum == checksums[kind](count), (checksum, count)
    summaries = {}
    for key, rows in runs.items():
        row = {column: median(sample[column] for sample in rows) for column in TIMINGS}
        row["speedup"] = row["serial_ns"] / row["parallel_ns"]
        row["paired_ratio_to_baseline"] = median(a["parallel_ns"] / b["parallel_ns"]
                                                 for a, b in zip(rows, runs["baseline"]))
        row["wins_vs_baseline"] = sum(a["parallel_ns"] < b["parallel_ns"]
                                      for a, b in zip(rows, runs["baseline"]))
        summaries[key] = row
    report["cases"][spec] = {"checksum": checksum, "orders": orders, "medians": summaries, "runs": runs}
    (args.output / "results.json").write_text(json.dumps(report, indent=2) + "\n")
    print(spec, checksum, {v: (s["serial_ns"], s["parallel_ns"], round(s["speedup"], 3),
                              s["parallel_p90_ns"], round(s["paired_ratio_to_baseline"], 3))
                          for v, s in summaries.items()}, flush=True)
    CASES[name] = original
