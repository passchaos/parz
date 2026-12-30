"""Alternate native parz revisions and OpenMP using one C kernel per device."""
import json
import os
from pathlib import Path
import platform
from statistics import median
import subprocess
import sys

CPUS = sys.argv[1]
MODE = sys.argv[2]
ROOT = Path.cwd()
ROUNDS = int(sys.argv[3]) if len(sys.argv) > 3 else 9
CPU_LIST = CPUS.split(",") if CPUS else []
QOS = os.environ.get("PARZ_SCOPE_QOS")
PIN = ["taskset", "-c", CPUS] if CPUS else (["taskpolicy", "-c", QOS] if QOS else [])
CALLER = CPU_LIST[-1] if CPU_LIST else "-1"
ENV = {k: v for k, v in os.environ.items() if not k.startswith(("OMP_", "KMP_", "GOMP_"))}

def case(kind=0, count=4096, reps=128, width=6, gap=0, chunks=1, schedule="static"):
    return kind, count, reps, width, gap, chunks, schedule

if MODE in ("width", "select", "final-ab", "hot-fast"):
    cases = {
        "4k-two": case(width=2),
        "4k-three": case(width=3),
        "4k-six": case(),
        "64k-six": case(count=65536, reps=24),
        "64k-skew": case(kind=2, count=65536, reps=1, chunks=16, schedule="dynamic"),
    }
    policies = {
        w: {"baseline": ("admission-compare", "team", w), "candidate": ("participation-compare", "team", w)}
        for w in ("passive", "active")
    }
    if MODE == "select":
        for w, configs in policies.items():
            configs["select"] = ("select-compare", "team", w)
    if MODE in ("final-ab", "hot-fast"):
        policies = {
            w: {"baseline": ("capacity-compare", "team", w), "final": ("final-compare", "team", w)}
            for w in ("passive", "active")
        }
    if MODE == "hot-fast":
        for w, configs in policies.items():
            configs["hot"] = ("hot-compare", "team", w)
elif MODE == "hot-64k":
    cases = {"64k-six": case(count=65536, reps=24)}
    policies = {
        "active": {"baseline": ("capacity-compare", "team", "active"),
                   "previous": ("final-compare", "team", "active"),
                   "hot": ("hot-compare", "team", "active"),
                   "control": ("capacity-compare", "team", "active")},
        "adaptive": {"previous": ("final-compare", "team", "adaptive"),
                     "hot": ("hot-compare", "team", "adaptive")},
    }
elif MODE in ("park", "assist"):
    cases = {
        "4k-six": case(),
        "4k-two": case(width=2),
        "64k-six": case(count=65536, reps=24),
        "64k-gap-1": case(count=65536, reps=1, gap=1),
        "64k-gap-50": case(count=65536, reps=1, gap=50),
        "64k-skew": case(kind=2, count=65536, reps=1, chunks=16, schedule="dynamic"),
    }
    policies = {
        "mixed": {
            "passive": ("participation-compare", "team", "passive"),
            "adaptive": ("adaptive-compare", "team", "adaptive"),
            "active": ("participation-compare", "team", "active"),
            "openmp-passive": ("participation-compare", "openmp_team", "passive"),
        },
    }
    if MODE == "assist":
        configs = policies["mixed"]
        configs["assist"] = ("assist-compare", "team", "adaptive")
        configs["pool"] = ("select-compare", "pool", "passive")
        del configs["adaptive"]
        configs["passive"] = ("select-compare", "team", "passive")
elif MODE in ("final-adaptive", "arm-spin"):
    cases = {
        "4k-six": case(),
        "64k-six": case(count=65536, reps=24),
        "64k-gap-1": case(count=65536, reps=1, gap=1),
        "64k-gap-50": case(count=65536, reps=1, gap=50),
    }
    if MODE == "arm-spin":
        policies = {
            "adaptive": {
                "4096-spins": ("final-compare", "team", "adaptive"),
                "512-spins": ("spin-compare", "team", "adaptive"),
            },
        }
    else:
        policies = {
            "parked": {
                "passive": ("final-compare", "team", "passive"),
                "adaptive": ("final-compare", "team", "adaptive"),
                "pool": ("final-compare", "pool", "passive"),
                "openmp-passive": ("final-compare", "openmp_team", "passive"),
            },
        }
elif MODE == "final":
    cases = {
        "4k-six": case(),
        "64k-six": case(count=65536, reps=24),
        "64k-gap-50": case(count=65536, reps=1, gap=50),
        "64k-skew": case(kind=2, count=65536, reps=1, chunks=16, schedule="dynamic"),
        "16m-scan": case(count=16000003, reps=1),
        "1m-compute": case(kind=1, count=1000000, reps=1),
    }
    policies = {
        w: {"team": ("final-compare", "team", w), "pool": ("final-compare", "pool", w),
            "openmp-for": ("final-compare", "openmp", w), "openmp-team": ("final-compare", "openmp_team", w)}
        for w in ("active", "passive")
    }
else:
    raise SystemExit(f"Unknown mode: {MODE}")

def fields(line):
    return dict(item.split("=", 1) for item in line.split())

def measure(params, configs, trial):
    kind, count, reps, width, gap, chunks, schedule = params
    binary, engine, policy = configs
    env = dict(ENV)
    if engine.startswith("openmp"):
        env.update(OMP_DYNAMIC="FALSE", OMP_WAIT_POLICY=policy.upper())
        if CPU_LIST:
            env.update(
                OMP_PLACES=",".join("{" + cpu + "}" for cpu in CPU_LIST[-1:] + CPU_LIST[:-1]),
                OMP_PROC_BIND="close",
            )
    args = [*PIN, str(ROOT / binary), engine, policy, *map(str, [
        kind, count, width, CALLER, reps, gap, chunks, trial, schedule, 6 if engine in ("team", "pool") else width,
    ])]
    run = subprocess.run(args, text=True, capture_output=True, timeout=30, env=env)
    if run.returncode:
        raise SystemExit(f"{args}: {run.returncode}\n{run.stderr}")
    lines = run.stderr.strip().splitlines()
    data = fields(lines[-1])
    result = {key: int(data[key]) for key in ("checksum", "serial_ns", "parallel_ns", "parallel_p90_ns", "startup_ns")}
    result["samples"] = [{k: int(v) for k, v in fields(line).items()} for line in lines[:-1]]
    assert len(result["samples"]) == 11
    return result

def metric(row, field):
    if field != "idle_cpu_ns":
        return row[field]
    return median(sample["parallel_idle_cpu_ns"] for sample in row["samples"])

report = {"platform": platform.platform(), "cpus": CPU_LIST, "mode": MODE, "qos": QOS, "rounds": ROUNDS, "cases": {}}
output = ROOT / f"{MODE}-results.json"
for policy, configs in policies.items():
    for name, params in cases.items():
        records = {engine: [] for engine in configs}
        for trial in range(ROUNDS):
            order = list(configs) if trial % 2 == 0 else list(reversed(configs))
            for engine in order:
                records[engine].append(measure(params, configs[engine], trial))
        checksums = {row["checksum"] for group in records.values() for row in group}
        assert len(checksums) == 1, checksums
        if params[0] == 0:
            assert checksums == {params[1] * (params[1] - 1) // 2}, checksums
        medians = {}
        for engine, group in records.items():
            row = {field: median(metric(r, field) for r in group)
                   for field in ("serial_ns", "parallel_ns", "parallel_p90_ns", "startup_ns", "idle_cpu_ns")}
            row["speedup"] = row["serial_ns"] / row["parallel_ns"]
            row["wins_vs_first"] = sum(a["parallel_ns"] < b["parallel_ns"]
                                        for a, b in zip(group, next(iter(records.values()))))
            medians[engine] = row
        report["cases"][policy + ":" + name] = {
            "input": params, "engines": configs, "checksum": checksums.pop(),
            "medians": medians, "records": records,
        }
        output.write_text(json.dumps(report, indent=2) + "\n")
        print(policy, name, {name: [r["parallel_ns"], r["parallel_p90_ns"], r["idle_cpu_ns"], r["wins_vs_first"]]
                             for name, r in medians.items()}, flush=True)
