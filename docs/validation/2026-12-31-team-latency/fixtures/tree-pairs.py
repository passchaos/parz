from pathlib import Path
import json
from statistics import median
import subprocess

engines = ("base", "final")
rows = {engine: [] for engine in engines}
for trial in range(9):
    for engine in engines if trial % 2 == 0 else engines[::-1]:
        result = subprocess.run([f"./tree-{engine}", "1000", "heartbeat", "measure"], text=True, capture_output=True, timeout=60)
        if result.returncode:
            raise SystemExit(result.stderr)
        lines = result.stderr.strip().splitlines()
        assert any("checksum=1000" in line for line in lines)
        times, = (line for line in lines if "statistic=median" in line)
        row = dict(item.split("=", 1) for item in times.split()[1:])
        rows[engine].append({key: float(row[key]) for key in ("serial_ns", "parallel_ns", "speedup")})
summary = {engine: {key: median(record[key] for record in group)
                    for key in ("serial_ns", "parallel_ns", "speedup")} for engine, group in rows.items()}
print(summary, flush=True)
Path("tree-results.json").write_text(json.dumps({"summary": summary, "samples": rows}, indent=2) + "\n")
assert summary["final"]["speedup"] >= 0.90
