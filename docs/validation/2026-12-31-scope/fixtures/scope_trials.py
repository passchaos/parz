from pathlib import Path
from statistics import median
import json
import os
import sys

root = Path.cwd()
sys.path.insert(0, str(root / "base/bench/compare"))
from run_flat import process, TIMINGS

cpus = list(map(int, sys.argv[1].split(","))) if sys.argv[1] else []
candidate = Path(sys.argv[2]).resolve()
label = sys.argv[3]
rounds = int(sys.argv[4]) if len(sys.argv) > 4 else 9
binaries = {"base": (root / os.environ.get("PARZ_SCOPE_BASE", "build/flat-compare")).resolve(), "candidate": candidate}
report = {"cpus": cpus, "process_pairs": rounds, "cases": {}}
for wait, name, passes in [
    *[("active", case, passes)
      for passes in (1, 2, 4, 8)
      for case in ("scan-4k-hot", "scan-64k-hot")],
    *[("adaptive", case, passes)
      for passes in (1, 8)
      for case in ("scan-4k-gap-1", "scan-64k-gap-1")],
    ("active", "scan-4k-hot", 0),
    ("active", "scan-64k-hot", 0),
    ("adaptive", "scan-64k-gap-1", 0),
    ("active", "scan-16m", 0),
    ("active", "skew-64k", 0),
]:
    key = f"{wait}:{name}:{passes}"
    output = root / (label + "-" + key.replace(":", "-"))
    output.mkdir(exist_ok=True)
    records = {name: [] for name in binaries}
    for trial in range(rounds):
        order = binaries if trial % 2 == 0 else reversed(binaries)
        for engine in order:
            result = process(
                binaries[engine], output, cpus, len(cpus) or 6, wait,
                name, "team", trial, scope_rounds=passes,
            )
            (output / f"{name}-team-{trial}.log").rename(output / f"{engine}-{trial}.log")
            records[engine].append(result)
    checksum, = {item["checksum"] for group in records.values() for item in group}
    stats = {name: {key: median(r[key] for r in group) for key in TIMINGS} for name, group in records.items()}
    for name, row in stats.items():
        row["speedup"] = row["serial_ns"] / row["parallel_ns"]
        row["idle_cpu_ns"] = median(r["parallel_idle_cpu_ns"] for run in records[name] for r in run["samples"])
    wins = sum(a["parallel_ns"] < b["parallel_ns"] for a, b in zip(records["candidate"], records["base"]))
    report["cases"][key] = {"checksum": checksum, "medians": stats, "wins": wins, "runs": records}
    Path(label + ".json").write_text(json.dumps(report, indent=2) + "\n")
    print(key, checksum, {n: (r["serial_ns"], r["parallel_ns"], r["parallel_p90_ns"]) for n, r in stats.items()}, wins, flush=True)
