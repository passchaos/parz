import json
from collections import Counter
from pathlib import Path
from statistics import median
import subprocess
import sys

root = Path(__file__).resolve().parent
cpus = sys.argv[1]
rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 9
caller = cpus.split(",")[-1] if cpus else "-1"
prefix = ["taskset", "-c", cpus] if cpus else []
engines = ("base", "admission")
cases = (
    ("busy", "admission", "passive"),
    ("returning-active", "admission-free", "active"),
    ("returning-passive", "admission-free", "passive"),
)
def parse(line):
    return dict(item.split("=", 1) for item in line.split())

rows = {}
for case, mode, policy in cases:
    data = {name: [] for name in engines}
    for trial in range(rounds):
        for name in engines if trial % 2 == 0 else engines[::-1]:
            binary = root / (name + "-probe")
            result = subprocess.run([*prefix, binary, mode, "6", policy, caller, str(trial)],
                                    text=True, capture_output=True, timeout=10)
            if result.returncode:
                raise SystemExit(f"{name} {case} {result.returncode}\n{result.stderr}")
            raw = result.stderr.strip().splitlines()
            summary = parse(raw[-1])
            assert summary["checksum"] == "8386560"
            data[name].append({"summary": summary, "samples": [parse(line) for line in raw[:-1]]})
    def metric(name, field):
        return [int(r["summary"][field]) for r in data[name]]
    medians = {name: {field: median(metric(name, field))
                      for field in ("admission_ns", "admission_p90_ns", "scope_ns")} for name in engines}
    admitted = {name: Counter(sample["admitted_lanes"] for run in data[name] for sample in run["samples"])
                for name in engines}
    wins = sum(a < b for a, b in zip(metric("admission", "scope_ns"), metric("base", "scope_ns")))
    strict = max(metric("admission", "scope_ns")) < min(metric("base", "scope_ns"))
    print(case, medians, admitted, f"scope wins {wins}/{rounds} strict={strict}", flush=True)
    rows[case] = {"medians": medians, "admitted": admitted, "wins": wins, "strict": strict, "data": data}
(root / "admission-results.json").write_text(json.dumps({"cpus": cpus, "cases": rows}, indent=2) + "\n")
