# parz comparison benchmark

This directory contains a reproducible comparison between `parz`, [spice],
[Rayon], and an OpenMP C baseline.

The harness is deliberately separate from `zig build bench`: it needs an
external spice checkout, Cargo/Rayon, and a GCC with OpenMP.

## Workloads

| Name | Input | What it measures |
|---|---|---|
| tree | 1K / 100K / 10M nodes | fork/join scheduling and caller fallback |
| flat | 16M `u64` values | memory-bandwidth-bound parallel sum |
| compute | 1M items, 64-round LCG | CPU-bound fold |

Each executable alternates which path runs first, checks every serial and
parallel pair, and reports median `serial_ns`, `parallel_ns`, and `speedup`.
The runner rotates implementations across process rounds and reports medians
of those process medians.

## Dependencies

- Zig 0.16
- Rust and Cargo (for Rayon)
- GCC with OpenMP (`-fopenmp`)
- A [spice] checkout (optional; clone it yourself, for example
  `git clone https://github.com/judofyr/spice /tmp/spice`)

## Run

```sh
SPICE_DIR=/tmp/spice python3 bench/compare/run_compare.py --rounds 5 --lanes 32
```

Useful options:

```sh
--cpus 0-15          # pin the whole process with taskset
--no-build           # reuse the already-built binaries
--json results.json  # save raw samples
--gate               # fail on catastrophic parz regressions
```

The runner builds:

- `zig build bench-compare -Doptimize=ReleaseFast [-Dspice-dir=...]`
- `cargo build --release` in `bench/compare/rayon-bench`
- `gcc -O3 -march=native -fno-tree-vectorize -fopenmp omp_bench.c`

If `cargo`, `gcc`, or the spice checkout is missing, that implementation is
skipped with a warning.

Set `PARZ_OPENMP_CC`, `PARZ_OPENMP_CFLAGS`, and `PARZ_OPENMP_LDFLAGS` to select
a native OpenMP toolchain. On macOS, point Clang at the libomp headers and
runtime and supply `-Xclang -fopenmp` among its compiler flags.

## Fairness notes

- Spice has no flat-loop API. Its `flat` and `compute` numbers use a recursive
  range fork/join with 4096/1024-element leaves; treat them as an adaptation,
  not a native spice feature.
- Parz's tree uses its documented remaining-depth grain cutoff: subtrees of
  at most 2047 nodes run through the direct serial kernel. Uncut and
  error-union variants remain available as separate diagnostics.
- Parz's flat sum uses `parallelFoldRangeInfallible` with a portable
  `@Vector(8, u64)` chunk kernel. `flat-element` retains the ordinary
  per-element infallible fold as a code-generation diagnostic.
- Parz's known-uniform flat workload opts into contiguous static chunk spans.
  Compute uses dynamic scheduling with 128 chunks per lane to absorb wake and
  frequency skew. Pass `dynamic` or `static` after the call-cap argument to
  override the schedule; the public library defaults remain dynamic and 16.
- OpenMP's tree uses `#pragma omp task` with a depth cutoff of 8. Its flat and
  compute loops use `parallel for reduction(static)`.
- GCC is compiled with `-fno-tree-vectorize` for the compute workload so its
  serial baseline stays scalar like Zig/Rust. Without that flag GCC can
  vectorize independent LCG iterations.
- Absolute numbers are sensitive to CPU topology (P/E cores), frequency
  scaling, and other load on the machine. Use `--cpus` and an otherwise idle
  host for publishable numbers.
- The checksum gate is part of every process: a mismatch exits non-zero and the
  runner stops. `--gate` is a conservative regression smoke test. Broad
  parallel and compute floors scale down below the historical 32-lane ceiling,
  so they do not require more speedup than an explicit small lane count can
  provide.

[spice]: https://github.com/judofyr/spice
[Rayon]: https://github.com/rayon-rs/rayon

The parz executable accepts a per-call lane cap after its tuning arguments.
The cap includes the caller; 0 keeps all pool lanes available:

```sh
taskset -c 0,2,4,6,8,10,12,14 zig-out/bin/compare-parz \
    compute 1000000 8 1024 16 heartbeat 10000 2
```

Every measured parz checksum is validated, including samples on either side
of the reported median.

## Same-kernel OpenMP and Rayon comparison

`run_flat.py` builds one native C kernel and calls it from ordinary parz
dispatch, `parz.withTeam`, OpenMP `parallel for`, and a single persistent
OpenMP region. The schedulers use identical chunk boundaries and call the
same kernel on every slice. The persistent OpenMP region keeps static spans
per lane and uses native worksharing for dynamic schedules.

```sh
python3 bench/compare/run_flat.py /tmp/parz-active --cpus 2,4,6,8,10,12
python3 bench/compare/run_flat.py /tmp/parz-passive --cpus 2,4,6,8,10,12 \
    --binary /tmp/parz-active/flat-compare --wait passive
```

`--wait adaptive` uses parz's bounded polling and compares it with passive
OpenMP. The JSON report records both wait settings.

Add Rayon with explicit engine selections. Cargo builds the locked Rayon
version against the same C object as parz and OpenMP.

```sh
python3 bench/compare/run_flat.py /tmp/parz-rayon --cpus 2,4,6,8,10,12 \
    --engine team --engine openmp_team --engine rayon --engine rayon_current_thread
```

`rayon` calls `ThreadPool::install` from outside the pool.
`rayon_current_thread` uses `ThreadPoolBuilder::use_current_thread` so the
caller participates directly. Both warm their pools before measuring.
Rayon uses its built-in waiting policy. The dynamic case sets
`with_max_len(1)` so idle workers can steal the small chunks in the heavy
prefix. For Rayon, `startup_ns` times one no-op entry into the warm pool.
When reusing `--binary`, keep its `flat_omp.o` beside it or supply a
`--rayon-binary` linked with the same object.

Set `--lanes` to the length of your Linux CPU list. Successful pinned runs
verify worker placement and the OpenMP thread count. On macOS, omit
`--cpus` and build with Clang and an LLVM libomp installation.

```sh
export PARZ_OPENMP_CC=clang
export PARZ_OPENMP_CFLAGS='-O3 -mcpu=native -Xclang -fopenmp -I/path/to/libomp/include'
export PARZ_OPENMP_LDFLAGS='-L/path/to/libomp/lib -lomp -rpath /path/to/libomp/lib'
python3 bench/compare/run_flat.py /tmp/parz-mac --wait active
```

Pass `--case` more than once to select rows. Use `--qos-clamp utility` on
macOS to apply a task-wide QoS clamp to all engines. Measurements on macOS
use system CPU placement.

The runner verifies every kernel result, alternates the serial and parallel
paths, and reverses engine order each outer round. It preserves each
process log and sample in the JSON report. Scope admission is reported
separately as `startup_ns`. The gap cases report process CPU time and elapsed
time during 1 ms and 50 ms inter-call waits. The single-call
case measures each invocation separately. Hot rows use per-sample batches
to reduce clock overhead, so their p90 refers to the per-call average of
each batch.

The [three-device comparison](../../docs/validation/2026-12-31-openmp-rayon/)
includes runtime source links, paired timings, and the adaptive completion
trials.

Pass `--scope-rounds 1`, `2`, `4`, or `8` to measure a whole batch.
`team` enters and exits one `withTeam` per batch. `openmp_team` enters
and exits one native parallel region, using a combined `parallel for`
for a single round. Both Rayon engines execute the batch in a single
`ThreadPool::install`. `pool` and `openmp` issue one standalone
dispatch per round. Every round checks the same result.

```sh
python3 bench/compare/run_flat.py /tmp/parz-scope --cpus 2,4,6,8,10,12 \
    --scope-rounds 4 --case scan-64k-hot --case scan-64k-gap-1 \
    --engine team --engine pool --engine openmp_team --engine openmp \
    --engine rayon_current_thread --engine rayon
```

Pool creation and any inter-batch idle interval are outside the timer.
`serial_ns`, `parallel_ns`, and p90 are per complete batch with
`--scope-rounds`. The [short-batch measurements](../../docs/validation/2026-12-31-scope/)
include hot and 1 ms idle cases on the three devices.

Pass `--team-startup on_demand --wait adaptive` to time the on-demand
startup policy. This changes the parz team only. The same input, lane
budget, partition boundaries, and checksums apply to all engines.

```sh
python3 bench/compare/run_flat.py /tmp/parz-on-demand --cpus 2,4,6,8,10,12 \
    --wait adaptive --team-startup on_demand --scope-rounds 1 \
    --case scan-4k-gap-1 --case scan-64k-gap-1 \
    --engine team --engine openmp_team --engine rayon_current_thread
```
