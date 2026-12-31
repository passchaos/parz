from pathlib import Path
from statistics import median
import json
import os
import sys

base = Path(sys.argv[1]).resolve()
candidate = Path(sys.argv[2]).resolve()
cpus = [int(cpu) for cpu in sys.argv[3].split(",")] if sys.argv[3] else []
sys.path.insert(0, str(base / "bench/compare"))
from run_flat import CASES, TIMINGS, process

CASES.update({
    "scan-4k-burst-4": (0, 4096, 4, 1, 1, "static"),
    "scan-64k-burst-4": (0, 65536, 4, 1, 1, "static"),
    "scan-64k-burst-24": (0, 65536, 24, 1, 1, "static"),
    "compute-128k-gap-1": (1, 131072, 1, 1, 1, "static"),
    "skew-64k-gap-1": (2, 65536, 1, 1, 16, "dynamic"),
})
mode = sys.argv[4] if len(sys.argv) > 4 else "estimate"
binaries = {
    "base": (Path.cwd() / "hint-base-bin", "team"),
    "candidate": (candidate, "team"),
    "rayon": (base / "hot/rayon-target/release/rayon-flat", "rayon_current_thread"),
    "openmp": (base / "hot/flat-compare", "openmp_team"),
}
lane_count = len(cpus) or 6
rounds = 9
report = {"cpus": cpus, "cases": {}}

for name, wait, controls in (
    ("scan-4k-hot", "active", ()),
    ("scan-64k-hot", "active", ()),
    ("scan-4k-hot", "adaptive", ()),
    ("scan-64k-hot", "adaptive", ()),
    ("scan-4k-burst-4", "adaptive", ()),
    ("scan-64k-burst-4", "adaptive", ()),
    ("scan-64k-burst-24", "adaptive", ()),
    ("scan-4k-gap-1", "adaptive", ("rayon","openmp")),
    ("scan-64k-gap-1", "adaptive", ("rayon","openmp")),
    ("scan-64k-gap", "adaptive", ("rayon","openmp")),
    ("compute-128k-gap-1", "adaptive", ()),
    ("skew-64k-gap-1", "adaptive", ()),
):
    estimates = {0: 2_500 if CASES[name][1] == 4_096 else (32_000 if len(sys.argv) > 5 else (20_000 if name == "scan-64k-gap" else 10_000)),
                 1: 6_000_000, 2: 2_700_000}
    os.environ["PARZ_COMPARE_WORK_NS"] = str(estimates[CASES[name][0]])
    ids = ["base", "candidate", *controls]
    records = {key: [] for key in ids}
    output = Path.cwd() / (mode + "-" + wait + "-" + name)
    output.mkdir(exist_ok=True)
    for trial in range(rounds):
        for key in (ids if trial % 2 == 0 else ids[::-1]):
            binary, engine = binaries[key]
            result = process(binary, output, cpus, lane_count, wait, name, engine, trial)
            old = output / f"{name}-{engine}-{trial}.log"
            old.rename(output / f"{key}-{trial}.log")
            records[key].append(result)
    checksum, = {r["checksum"] for group in records.values() for r in group}
    if CASES[name][0] == 0:
        n = CASES[name][1]
        assert checksum == n * (n - 1) // 2
    medians = {}
    for key, group in records.items():
        row = {field: median(r[field] for r in group) for field in TIMINGS}
        row["speedup"] = row["serial_ns"] / row["parallel_ns"]
        row["wins"] = sum(a["parallel_ns"] < b["parallel_ns"] for a, b in zip(group, records["base"]))
        medians[key] = row
    report["cases"][wait + ":" + name] = {"checksum": checksum, "work_ns": int(os.environ["PARZ_COMPARE_WORK_NS"]), "medians": medians, "records": records}
    (Path.cwd() / (mode + ".json")).write_text(json.dumps(report, indent=2) + "\n")
    print(wait, name, {key: tuple(round(row[field], 3) for field in ("serial_ns", "parallel_ns", "parallel_p90_ns", "speedup", "wins"))
                       for key, row in medians.items()}, flush=True)
