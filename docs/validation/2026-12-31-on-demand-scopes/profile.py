from pathlib import Path
from statistics import median
import json
import sys

root = Path.cwd()
sys.path.insert(0, str(root / "base/bench/compare"))
from run_flat import process

cpus = list(map(int, sys.argv[1].split(","))) if sys.argv[1] else []
path = Path("profile-run")
path.mkdir(exist_ok=True)
report = {}
for mode, name, passes in [
    ("active", "scan-4k-hot", 1),
    ("active", "scan-64k-hot", 1),
    ("active", "scan-64k-hot", 8),
    ("adaptive", "scan-4k-gap-1", 1),
    ("adaptive", "scan-4k-gap-1", 8),
    ("adaptive", "scan-64k-gap-1", 1),
    ("adaptive", "scan-64k-gap-1", 8),
]:
    records = []
    parts = []
    for trial in range(9):
        rec = process(root / "profile-bin", path, cpus, len(cpus) or 6, mode, name, "team", trial, scope_rounds=passes)
        log = path / f"{name}-team-{trial}.log"
        part, = [line for line in log.read_text().splitlines() if line.startswith("scope_parts ")]
        log.rename(path / f"{mode}-{name}-{passes}-{trial}.log")
        parts.append({k: int(v) for k, v in (item.split("=") for item in part.split()[1:])})
        records.append(rec)
    checksum, = {r["checksum"] for r in records}
    summary = {k: median(row[k] for row in parts) for k in parts[0]}
    report[f"{mode}:{name}:{passes}"] = {"checksum": checksum, "medians": summary, "parts": parts, "runs": records}
    print(mode, name, passes, summary, flush=True)
Path("profile.json").write_text(json.dumps(report, indent=2) + "\n")
