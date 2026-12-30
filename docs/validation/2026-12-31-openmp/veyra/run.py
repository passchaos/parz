import argparse
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--cpus")
    parser.add_argument("--rounds", type=int, default=9)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    cpus = [int(cpu) for cpu in args.cpus.split(",")] if args.cpus else []
    lanes = len(cpus) or 6
    env = {k: v for k, v in os.environ.items() if not k.startswith(("OMP_", "KMP_", "GOMP_"))}
    omp = dict(env, OMP_WAIT_POLICY="ACTIVE", OMP_DYNAMIC="FALSE")
    command = []
    if cpus:
        places = ",".join(f"{{{cpu}}}" for cpu in cpus[-1:] + cpus[:-1])
        omp.update(OMP_PLACES=places, OMP_PROC_BIND="close")
        command += ["taskset", "-c", args.cpus]
    command.append(str(args.binary.resolve()))
    report = {"machine": platform.platform(), "cpus": cpus, "lanes": lanes, "cases": {}}
    engines = ("pool", "team", "openmp")
    fields = ("serial_ns", "parallel_ns", "parallel_p90_ns", "startup_ns")
    for blocks, reps in ((96, 8), (384, 4)):
        runs = {engine: [] for engine in engines}
        for trial in range(args.rounds):
            order = engines if trial % 2 == 0 else engines[::-1]
            for engine in order:
                result = subprocess.run([*command, engine, str(blocks), str(lanes),
                                         str(cpus[-1] if cpus else -1), str(trial), str(reps)],
                                        env=omp if engine == "openmp" else env, capture_output=True,
                                        text=True, timeout=60)
                log = args.output / f"{blocks}-{engine}-{trial}.log"
                log.write_text(result.stdout + result.stderr)
                result.check_returncode()
                lines = result.stderr.splitlines()
                row = dict(item.split("=") for item in lines[-1].split())
                runs[engine].append({
                    "round": trial,
                    "checksum": int(row["checksum"]),
                    **{k: int(row[k]) for k in fields},
                    "samples": [dict((k, int(v)) for k, v in (part.split("=") for part in line.split()))
                                for line in lines if line.startswith("sample=")],
                })
        checksums = {row["checksum"] for group in runs.values() for row in group}
        if len(checksums) != 1:
            raise SystemExit("Checksum mismatch")
        summary = {e: {k: statistics.median(run[k] for run in group) for k in fields}
                   for e, group in runs.items()}
        for values in summary.values():
            values["speedup"] = values["serial_ns"] / values["parallel_ns"]
        report["cases"][blocks] = {"checksum": checksums.pop(), "repetitions": reps, "medians": summary, "runs": runs}
        print(blocks, json.dumps(summary), flush=True)
        (args.output / "summary.json").write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
