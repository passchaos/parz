#!/usr/bin/env python3
"""Compare flat dispatch with identical native kernels and retain every sample."""
import argparse
import json
import os
from pathlib import Path
import platform
import shlex
import statistics
import subprocess


HERE = Path(__file__).resolve().parent
CASES = {
    # kind, count, repetitions per sample, idle ms, chunks per lane, schedule
    "scan-4k-hot": (0, 4096, 128, 0, 1, "static"),
    "scan-4k-gap-1": (0, 4096, 1, 1, 1, "static"),
    "scan-64k-hot": (0, 65536, 24, 0, 1, "static"),
    "scan-64k-single": (0, 65536, 1, 0, 1, "static"),
    "scan-64k-gap-1": (0, 65536, 1, 1, 1, "static"),
    "scan-64k-gap": (0, 65536, 1, 50, 1, "static"),
    "scan-16m": (0, 16000003, 1, 0, 1, "static"),
    "compute-1m": (1, 1000000, 1, 0, 1, "static"),
    "skew-64k": (2, 65536, 1, 0, 16, "dynamic"),
}
ENGINES = ("pool", "openmp", "team", "openmp_team")
RAYON_ENGINES = ("rayon", "rayon_current_thread")
TIMINGS = ("serial_ns", "parallel_ns", "parallel_p90_ns", "startup_ns")


def build_rayon(output, obj, ldflags):
    cargo = shlex.split(os.environ.get("PARZ_BENCH_CARGO", "cargo"))
    target = output / "rayon-target"
    linker = ["-C", f"link-arg={obj}"]
    flags = iter(ldflags)
    for flag in flags:
        if flag == "-rpath":
            flag = f"-Wl,-rpath,{next(flags)}"
        linker.extend(("-C", f"link-arg={flag}"))
    if platform.system() == "Linux":
        # The AArch64 C object can refer to the dynamic loader's stack guard.
        # Resolve libc and its loader after the object, including under as-needed.
        linker.extend(("-C", "link-arg=-lc"))
    subprocess.run([
        *cargo, "rustc", "--release", "--locked",
        "--manifest-path", HERE / "rayon-bench/Cargo.toml", "--target-dir", target,
        "--features", "flat", "--bin", "rayon-flat", "--", "-C", "target-cpu=native", *linker,
    ], check=True)
    return target / "release/rayon-flat"


def build(output, native_binary, rayon_binary, use_rayon):
    cc = shlex.split(os.environ.get("PARZ_OPENMP_CC", "gcc"))
    cflags = shlex.split(os.environ.get("PARZ_OPENMP_CFLAGS", "-O3 -march=native -fopenmp"))
    runtime_flags = os.environ.get("PARZ_OPENMP_LDFLAGS")
    if runtime_flags is None:
        gomp = subprocess.check_output([*cc, "-print-file-name=libgomp.so"], text=True).strip()
        ldflags = [f"-L{Path(gomp).parent}", "-lgomp"]
    else:
        ldflags = shlex.split(runtime_flags)
    if native_binary is None:
        zig = shlex.split(os.environ.get("PARZ_BENCH_ZIG", "zig"))
        obj = output / "flat_omp.o"
        native_binary = output / "flat-compare"
        subprocess.run([*cc, *cflags, "-c", HERE / "flat_omp.c", "-o", obj], check=True)
        subprocess.run([
            *zig, "build-exe", "-lc",
            "-OReleaseFast", "--dep", "parz", f"-Mroot={HERE / 'flat.zig'}",
            "-OReleaseFast", f"-Mparz={HERE.parents[1] / 'src/root.zig'}",
            obj, *ldflags, f"-femit-bin={native_binary}",
        ], check=True)
    else:
        obj = native_binary.with_name("flat_omp.o")
    if use_rayon and rayon_binary is None:
        rayon_binary = build_rayon(output, obj, ldflags)
    return native_binary, rayon_binary


def process(binary, output, cpus, lanes, policy, name, engine, trial, qos_clamp=None, scope_rounds=0,
            team_startup="eager"):
    kind, count, repetitions, idle_ms, chunks, schedule = CASES[name]
    env = {k: v for k, v in os.environ.items() if not k.startswith(("OMP_", "KMP_", "GOMP_"))}
    if engine.startswith("openmp"):
        omp_policy = "passive" if policy == "adaptive" else policy
        env.update(OMP_DYNAMIC="FALSE", OMP_WAIT_POLICY=omp_policy.upper())
        if cpus:
            env.update(
                OMP_PLACES=",".join(f"{{{cpu}}}" for cpu in cpus[-1:] + cpus[:-1]),
                OMP_PROC_BIND="close",
            )
    if engine in RAYON_ENGINES:
        env["PARZ_COMPARE_CPUS"] = ",".join(map(str, cpus))
    if cpus:
        prefix = ["taskset", "-c", ",".join(map(str, cpus))]
    elif qos_clamp:
        prefix = ["taskpolicy", "-c", qos_clamp]
    else:
        prefix = []
    cmd = [*prefix, str(binary), engine, policy, *map(str, (
        kind, count, lanes, cpus[-1] if cpus else -1, repetitions, idle_ms, chunks, trial, schedule,
    ))]
    if scope_rounds or (engine == "team" and team_startup != "eager"):
        cmd.append(str(scope_rounds))
    if engine == "team" and team_startup != "eager":
        cmd.append(team_startup)
    result = subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=120)
    log = output / f"{name}-{engine}-{trial}.log"
    log.write_text(result.stdout + result.stderr)
    if result.returncode:
        raise SystemExit(f"{engine} exited {result.returncode}: {log}")

    lines = result.stderr.strip().splitlines()
    summary = dict(item.split("=", 1) for item in lines[-1].split())
    samples = [dict((k, int(v)) for k, v in (item.split("=") for item in line.split()))
               for line in lines if line.startswith("sample=")]
    return {
        "round": trial,
        "engine": engine,
        "checksum": int(summary["checksum"]),
        **{key: int(summary[key]) for key in TIMINGS},
        "samples": samples,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--binary", type=Path, help="use an existing native build")
    parser.add_argument("--rayon-binary", type=Path, help="use Rayon linked to the same native kernel object")
    parser.add_argument("--cpus", type=lambda text: [int(v) for v in text.split(",")])
    parser.add_argument("--qos-clamp", choices=("utility", "background"), help="apply a macOS taskpolicy clamp")
    parser.add_argument("--lanes", type=int, default=6)
    parser.add_argument("--rounds", type=int, default=7)
    parser.add_argument("--scope-rounds", type=int, choices=(1, 2, 4, 8),
                        help="include scope entry and exit around this many rounds per timed batch")
    parser.add_argument("--wait", default="active", choices=("active", "passive", "adaptive"))
    parser.add_argument("--team-startup", default="eager", choices=("eager", "on_demand"),
                        help="choose when an adaptive parz scope admits its background workers")
    parser.add_argument("--case", action="append", choices=CASES)
    parser.add_argument("--engine", action="append", choices=ENGINES + RAYON_ENGINES)
    args = parser.parse_args()
    if args.rounds < 1 or not 1 <= args.lanes <= 64:
        parser.error("require at least one round and 1–64 lanes")
    cpus = args.cpus or []
    if cpus and (len(cpus) != args.lanes or cpus != sorted(set(cpus))):
        parser.error("--cpus requires one distinct CPU per lane in ascending order")
    if args.qos_clamp and platform.system() != "Darwin":
        parser.error("--qos-clamp requires macOS")
    if cpus and platform.system() != "Linux":
        parser.error("--cpus requires Linux")
    engines = list(dict.fromkeys(args.engine or ENGINES))
    if len(engines) < 2:
        parser.error("select at least two engines for a comparison")
    if args.team_startup == "on_demand" and ("team" not in engines or args.wait != "adaptive"):
        parser.error("--team-startup on_demand requires --engine team and --wait adaptive")
    use_rayon = any(engine in RAYON_ENGINES for engine in engines)
    binary = args.binary.resolve() if args.binary else None
    rayon_binary = args.rayon_binary.resolve() if args.rayon_binary else None
    if use_rayon and binary and not rayon_binary and not binary.with_name("flat_omp.o").is_file():
        parser.error("provide the native build's flat_omp.o beside --binary or pass --rayon-binary")

    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    if binary is None or (use_rayon and rayon_binary is None):
        binary, rayon_binary = build(output, binary, rayon_binary, use_rayon)
    report = {
        "machine": platform.platform(),
        "cpus": cpus,
        "qos_clamp": args.qos_clamp,
        "lanes": args.lanes,
        "rounds": args.rounds,
        "wait": args.wait,
        "openmp_wait": "passive" if args.wait == "adaptive" else args.wait,
        "cases": {},
    }
    if use_rayon:
        report["rayon_wait"] = "runtime default"
    if args.scope_rounds:
        report["scope_rounds"] = args.scope_rounds
    if "team" in engines:
        report["team_startup"] = args.team_startup
    for case in args.case or CASES:
        runs = {engine: [] for engine in engines}
        for trial in range(args.rounds):
            order = engines if trial % 2 == 0 else engines[::-1]
            for engine in order:
                selected = rayon_binary if engine in RAYON_ENGINES else binary
                runs[engine].append(process(
                    selected, output, cpus, args.lanes, args.wait, case, engine, trial,
                    args.qos_clamp, args.scope_rounds, args.team_startup,
                ))
        checksums = {row["checksum"] for group in runs.values() for row in group}
        if len(checksums) != 1:
            raise SystemExit(f"{case}: cross-engine checksum mismatch")
        medians = {}
        for engine, group in runs.items():
            row = {key: statistics.median(run[key] for run in group) for key in TIMINGS}
            row["speedup"] = row["serial_ns"] / row["parallel_ns"]
            if args.scope_rounds and engine != engines[0]:
                row["wins_vs_first"] = sum(
                    run["parallel_ns"] < first["parallel_ns"]
                    for run, first in zip(group, runs[engines[0]])
                )
            if CASES[case][3] != 0:
                idle_cpu = [sample["parallel_idle_cpu_ns"] for run in group for sample in run["samples"]]
                idle_wall = [sample["parallel_idle_wall_ns"] for run in group for sample in run["samples"]]
                row["idle_cpu_ns"] = statistics.median(idle_cpu)
                row["idle_wall_ns"] = statistics.median(idle_wall)
            medians[engine] = row
        report["cases"][case] = {
            "input": CASES[case],
            "checksum": checksums.pop(),
            "medians": medians,
            "runs": runs,
        }
        print(case, json.dumps(medians), flush=True)
        (output / "summary.json").write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
