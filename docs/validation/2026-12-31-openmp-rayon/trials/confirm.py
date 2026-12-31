from pathlib import Path
from statistics import median
import json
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
binaries = {
    "base": (base / "hot/flat-compare", "team"),
    "candidate": (candidate, "team"),
    "rayon_current_thread": (base / "hot/rayon-target/release/rayon-flat", "rayon_current_thread"),
    "openmp_team": (base / "hot/flat-compare", "openmp_team"),
}
rounds = 15
report = {"cpus": cpus, "lanes": len(cpus) or 6, "rounds": rounds, "cases": {}}
for mode, name, competitors in (
    ("active", "scan-4k-hot", False),
    ("active", "scan-64k-hot", False),
    ("adaptive", "scan-4k-hot", False),
    ("adaptive", "scan-64k-hot", False),
    ("adaptive", "scan-4k-burst-4", False),
    ("adaptive", "scan-64k-burst-4", False),
    ("adaptive", "scan-64k-burst-24", False),
    ("adaptive", "scan-4k-gap-1", True),
    ("adaptive", "scan-64k-gap-1", True),
    ("adaptive", "scan-64k-gap", False),
    ("adaptive", "compute-128k-gap-1", False),
    ("adaptive", "skew-64k-gap-1", False),
    ("active", "scan-16m", False),
):
    ids = list(binaries) if competitors else ["base", "candidate"]
    records = {key: [] for key in ids}
    output = Path.cwd() / f"confirm-{mode}-{name}"
    output.mkdir(exist_ok=True)
    for trial in range(rounds):
        for key in ids if trial % 2 == 0 else reversed(ids):
            binary, engine = binaries[key]
            row = process(binary, output, cpus, report["lanes"], mode, name, engine, trial)
            (output / f"{name}-{engine}-{trial}.log").rename(output / f"{key}-{trial}.log")
            records[key].append(row)

    checksum, = {row["checksum"] for rows in records.values() for row in rows}
    kind, count, *_ = CASES[name]
    if kind == 0:
        assert checksum == count * (count - 1) // 2
    sums = {}
    for key, rows in records.items():
        summary = {field: median(row[field] for row in rows) for field in TIMINGS}
        summary["speedup"] = summary["serial_ns"] / summary["parallel_ns"]
        summary["idle_cpu_ns"] = median(sample["parallel_idle_cpu_ns"] for run in rows for sample in run["samples"])
        summary["candidate_wins_against"] = sum(a["parallel_ns"] < b["parallel_ns"] for a, b in zip(records["candidate"], rows))
        sums[key] = summary
    report["cases"][f"{mode}:{name}"] = {"input": CASES[name], "checksum": checksum, "medians": sums, "records": records}
    Path("confirm.json").write_text(json.dumps(report, indent=2) + "\n")
    print(mode, name, checksum, {key: tuple(round(val, 3) for val in row.values()) for key, row in sums.items()}, flush=True)
