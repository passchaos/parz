"""Compare Veyra's forward and adjoint BSR products on equal inputs."""
import json
import os
from pathlib import Path
import platform
from statistics import median
import subprocess
import sys

cpus = sys.argv[1]
rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 9
cpu_list = cpus.split(",") if cpus else []
pin = ["taskset", "-c", cpus] if cpus else []
caller = cpu_list[-1] if cpu_list else "-1"
env = {k: v for k, v in os.environ.items() if not k.startswith(("OMP_", "KMP_", "GOMP_"))}

def fields(line):
    return dict(item.split("=", 1) for item in line.split())

report = {"platform": platform.platform(), "cpus": cpu_list, "rounds": rounds, "cases": {}}
for blocks, reps, gap in [(96, 8, 0), (384, 4, 0), (96, 1, 5)]:
    engines = {
        "baseline-active": ("baseline-veyra", "team", "active"),
        "team-active": ("final-veyra", "team", "active"),
        "team-adaptive": ("final-veyra", "team", "adaptive"),
        "team-passive": ("final-veyra", "team", "passive"),
        "pool": ("final-veyra", "pool", "passive"),
        "openmp-active": ("final-veyra", "openmp", "active"),
    }
    if gap:
        engines["openmp-passive"] = ("final-veyra", "openmp", "passive")
    runs = {engine: [] for engine in engines}
    for trial in range(rounds):
        order = list(engines) if trial % 2 == 0 else list(reversed(engines))
        for name in order:
            binary, engine, policy = engines[name]
            environment = dict(env)
            if engine == "openmp":
                environment.update(OMP_DYNAMIC="FALSE", OMP_WAIT_POLICY=policy.upper())
                if cpu_list:
                    environment.update(
                        OMP_PLACES=",".join("{" + cpu + "}" for cpu in cpu_list[-1:] + cpu_list[:-1]),
                        OMP_PROC_BIND="close",
                    )
            result = subprocess.run([*pin, "./" + binary, engine, *map(str, (
                blocks, 6, caller, trial, reps, policy, gap,
            ))], capture_output=True, text=True, timeout=30, env=environment)
            if result.returncode:
                raise SystemExit(f"{name} {blocks} {gap}: {result.returncode}\n{result.stderr}")
            *lines, summary = result.stderr.strip().splitlines()
            row = fields(summary)
            entry = {field: int(row[field])
                     for field in ("checksum", "serial_ns", "parallel_ns", "parallel_p90_ns", "startup_ns")}
            entry["samples"] = [{key: int(value) for key, value in fields(line).items()} for line in lines]
            assert len(entry["samples"]) == 11
            entry["idle_cpu_ns"] = median(s["idle_cpu_ns"] for s in entry["samples"])
            runs[name].append(entry)
    checksums = {r["checksum"] for group in runs.values() for r in group}
    assert len(checksums) == 1, checksums
    medians = {}
    for name, group in runs.items():
        row = {field: median(r[field] for r in group)
               for field in ("serial_ns", "parallel_ns", "parallel_p90_ns", "idle_cpu_ns", "startup_ns")}
        row["speedup"] = row["serial_ns"] / row["parallel_ns"]
        row["wins_vs_openmp_active"] = sum(a["parallel_ns"] < b["parallel_ns"]
                                          for a, b in zip(group, runs["openmp-active"]))
        medians[name] = row
    report["cases"][f"{blocks}-{gap}"] = {
        "checksum": checksums.pop(), "reps": reps, "blocks": blocks, "gap_ms": gap,
        "medians": medians, "runs": runs,
    }
    print(blocks, gap, {k: (v["serial_ns"], v["parallel_ns"], v["parallel_p90_ns"], v["idle_cpu_ns"])
                       for k, v in medians.items()}, flush=True)
    Path("veyra-results.json").write_text(json.dumps(report, indent=2) + "\n")
