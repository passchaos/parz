from pathlib import Path
from statistics import median, quantiles
import json
import sys

base = Path("macos-baseline").resolve()
baseline = base / "hot/flat-compare"
candidate = Path("verified-bin").resolve()
sys.path.insert(0, str(base / "bench/compare"))
from run_flat import process

report = {}
for qos in [None, "utility"]:
    for name in ("scan-4k-hot", "scan-64k-hot"):
        case = f"{qos or 'system'}-{name}"
        output = Path(f"mac-control-{case}")
        output.mkdir(exist_ok=True)
        records = {engine: [] for engine in ["base", "identical", "candidate"]}
        for trial in range(25):
            # Rotate the three positions so each binary starts first.
            engines = list(records)
            shift = trial % len(engines)
            engines = engines[shift:] + engines[:shift]
            if (trial // len(engines)) % 2:
                engines.reverse()
            for engine in engines:
                binary = candidate if engine == "candidate" else baseline
                result = process(binary, output, [], 6, "adaptive", name, "team", trial, qos)
                (output / f"{name}-team-{trial}.log").rename(output / f"{engine}-{trial}.log")
                records[engine].append(result)
        checksum, = {row["checksum"] for rows in records.values() for row in rows}
        report[case] = {"checksum": checksum, "runs": records}
        for engine in ("identical", "candidate"):
            before, after = records["base"], records[engine]
            win = sum(a["parallel_ns"] < b["parallel_ns"] for a, b in zip(after, before))
            ratios = [a["parallel_ns"] / b["parallel_ns"] for a, b in zip(after, before)]
            print(case, engine, *(median(r["parallel_ns"] for r in group) for group in (before, after)),
                  "pair wins", win, "median ratio", round(median(ratios), 3),
                  "quartiles", [round(value, 3) for value in quantiles(ratios)], flush=True)
Path("mac-controls.json").write_text(json.dumps(report, indent=2) + "\n")
