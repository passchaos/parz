# Standby workers for active scoped teams

The baseline is `c1d4b48`. An active, whole-pool scope reserves workers
that are still polling after a previous scope. Each worker advertises
standby before completing the previous assignment. The next owner
atomically takes those bits and offers the remaining assignments to
workers that have left standby. Claiming an offer also admits that
worker to the team.

At the startup deadline the owner withdraws any outstanding offers.
The admitted mask maps physical workers to contiguous logical lanes
before the first round. The owner joins the admitted workers before
releasing its scope storage and returning the reserved capacity.

## Measurement

Every timed round checks the result of the same native C kernel.
The active scope timer includes entry, the checked rounds, and exit.
The runner alternates serial and parallel samples and reverses process
order across successive trials. Each scope case uses 15 process
pairs with 11 measured samples per process. The comparisons with
OpenMP and caller-participating Rayon use 11 runs per engine.

The i9-13900K uses CPUs `2,4,6,8,10,12`. The Jetson AGX Thor uses
`1,3,5,7,9,13`. M5 Pro uses system placement. Linux uses GCC/libgomp
13.3.0, macOS uses Apple Clang 21 and LLVM libomp 19.1.5, and the
Rayon comparisons use rayon 1.12.0 and rayon-core 1.13.0. The 4K
and 64K scan checksums are 8386560 and 2147450880.

## Active scope entry through exit

Each cell gives `serial_ns / parallel_ns / speedup` per complete batch.

| Device | Scan | Rounds | Baseline | Standby handoff | Pairs won |
|---|---|---:|---:|---:|---:|
| i9-13900K | 4K | 1 | 251 / 2,003 / 0.13× | 248 / 1,712 / 0.14× | 15/15 |
| i9-13900K | 64K | 1 | 14,177 / 4,443 / 3.19× | 14,110 / 4,109 / 3.43× | 14/15 |
| i9-13900K | 4K | 8 | 1,899 / 5,287 / 0.36× | 1,874 / 4,837 / 0.39× | 15/15 |
| i9-13900K | 64K | 8 | 35,801 / 25,030 / 1.43× | 36,498 / 24,920 / 1.46× | 9/15 |
| Jetson AGX Thor | 4K | 1 | 1,556 / 4,855 / 0.32× | 1,556 / 3,597 / 0.43× | 15/15 |
| Jetson AGX Thor | 64K | 1 | 25,387 / 8,824 / 2.88× | 27,583 / 7,678 / 3.59× | 15/15 |
| Jetson AGX Thor | 4K | 8 | 12,447 / 11,965 / 1.04× | 12,449 / 10,790 / 1.15× | 15/15 |
| Jetson AGX Thor | 64K | 8 | 203,104 / 44,077 / 4.61× | 220,578 / 43,179 / 5.11× | 14/15 |
| M5 Pro | 4K | 1 | 384 / 1,865 / 0.21× | 384 / 1,250 / 0.31× | 14/15 |
| M5 Pro | 64K | 1 | 3,895 / 3,527 / 1.10× | 3,901 / 3,003 / 1.30× | 15/15 |
| M5 Pro | 4K | 8 | 1,825 / 2,752 / 0.66× | 1,825 / 2,562 / 0.71× | 14/15 |
| M5 Pro | 64K | 8 | 30,597 / 7,842 / 3.90× | 30,675 / 7,765 / 3.95× | 13/15 |

The M5 Pro 64K single-round median fell, while the median
of the process p90s increased from 4.074 to 4.961 µs.

## OpenMP and Rayon

| Device | Case | parz | OpenMP region | Rayon with caller |
|---|---|---:|---:|---:|
| i9-13900K | 64K, 1 hot round | 4,690 / 3,796 / 1.24× | 4,698 / 3,181 / 1.48× | 4,560 / 3,614 / 1.26× |
| i9-13900K | 64K, 8 hot rounds | 37,067 / 24,188 / 1.53× | 35,861 / 23,995 / 1.49× | 35,477 / 29,022 / 1.22× |
| i9-13900K | 4K, 1 round after 1 ms | 697 / 13,669 / 0.05× | 1,589 / 14,331 / 0.11× | 1,907 / 5,760 / 0.33× |
| Jetson AGX Thor | 64K, 1 hot round | 27,160 / 7,604 / 3.57× | 26,164 / 6,475 / 4.04× | 25,387 / 8,697 / 2.92× |
| Jetson AGX Thor | 64K, 8 hot rounds | 213,364 / 42,772 / 4.99× | 206,323 / 47,201 / 4.37× | 202,865 / 67,766 / 2.99× |
| Jetson AGX Thor | 4K, 1 round after 1 ms | 1,621 / 19,158 / 0.08× | 1,621 / 17,019 / 0.10× | 1,620 / 15,000 / 0.11× |
| M5 Pro | 64K, 1 hot round | 3,892 / 1,859 / 2.09× | 3,899 / 1,708 / 2.28× | 3,717 / 2,979 / 1.25× |
| M5 Pro | 64K, 8 hot rounds | 30,835 / 7,885 / 3.91× | 31,171 / 15,744 / 1.98× | 30,748 / 18,907 / 1.63× |
| M5 Pro | 4K, 1 round after 1 ms | 1,500 / 42,250 / 0.04× | 1,500 / 81,875 / 0.02× | 1,458 / 8,625 / 0.17× |

OpenMP has the lowest 64K single-round median on all three devices.
Rayon has the lowest 4K single-round median after idle on all three.

## Adaptive handoff trials

The first trial extended direct handoff to adaptive scopes and polled
briefly after scope exit. On Thor, the 4K single-round median after a
1 ms gap fell from 18.620 to 11.565 µs in 15 of 15 process pairs.
Median process CPU time during the gap rose from 43.037 to 344.900 µs.
The next trial omitted the exit spin. Its 4K median increased from
18.601 to 26.102 µs, with CPU time of 1.518 µs during the gap.
Both trials are archived with their paired samples and scheduler
patches.

## Apple Silicon polling trial

The `yield` experiment increased the median paired time of the resident
4K round by 9.5% with 8,192 repetitions per sample. With the standard
spin hint the paired change was +0.7% on the same case and +0.2% on
the resident 64K case with 2,048 repetitions. The identical-binary
control shifted by −0.2% and +0.1% respectively. Each row uses 18
process triples with all six process orders.

## Correctness and ordinary pool gates

Both Linux devices passed all 152 Debug and ReleaseSafe tests and
all 148 ThreadSanitizer root tests. The Linux benchmark executables
had identical `.text` before and after removing the Apple poll hint.
M5 Pro passed 145/152 tests in Debug and ReleaseSafe, with seven skips.
Its single-threaded root run passed 100 tests with 46 skips, and
ReleaseSafe WASI and Windows x86-64 GNU artifacts built successfully.
The macOS ThreadSanitizer executable received SIGSEGV at startup.
A single empty test reproduced the same failure.

The standby test withdraws a cold offer between two standby workers
and joins both admitted lanes. The scope tests also cover busy
callers, deadline fallback, capacity return on body error, and
identical result and error order across worker counts.

The 1,000-node recursive parity gate passed on all three devices.
Candidate `serial_ns / parallel_ns / speedup` was
`1069 / 1084 / 0.991×` on i9, `1333 / 1361 / 0.985×` on Thor, and
`875 / 875 / 1.000×` on M5 Pro. The first i9 ordinary-pool gate
showed increases of 6.64% on the tree and 9.50% on flat-1m by the
ratio of process medians. The 15-pair retest measured decreases
of 3.21% and 3.82%. The source-identical control measured shifts
of +0.26% and −1.63%. The archive retains both runs and the control.

The multi-caller benchmark's launcher and last caller share a CPU.
The old spin-only start barrier produced two i9 timing bands separated
by about 3.2 ms. The updated launcher uses a semaphore for readiness
and an event to release the callers. With the updated harness, i9
passed all three fair-sharing cases, with a maximum median increase of
0.71%. The Thor run under compiler and test load showed 44.12%
higher time at two callers. The 18-triplet fixed-core retest measured
median paired changes of +0.39%, +0.17%, and −0.13% for one, two, and
four callers. The same-binary control gave +0.46%, −0.12%, and
−0.08%. All runs are retained.

## Reproduce

Build the baseline and candidate from separate source trees with Zig
0.16.0 ReleaseFast. Link both binaries and Rayon against the native
object from the [same-kernel runner](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison).
Use the [paired scope fixture](../2026-12-31-scope/fixtures/scope_trials.py)
from the directory containing `base` and `build/flat-compare`, or
set `PARZ_SCOPE_BASE` to the baseline binary.

Run the three-engine comparison with `--engine team --engine
openmp_team --engine rayon_current_thread`, the CPU lists above,
and `--scope-rounds 1` and `8`. Hot rows use active waiting for parz
and OpenMP. The 1 ms rows use adaptive parz, passive OpenMP, and
Rayon's runtime-default waiting policy. The raw reports also retain
resident scans, compute and skewed workloads, and ordinary-pool and
standalone OpenMP results.

For the [resident control](resident.py), place the candidate at
`build/final-bin` and run the script from the same directory as the
scope fixture. Pass an empty CPU list on macOS. For the
[fair-sharing control](callers-triples.py), build
`bench/multi_caller.zig` with the current start barrier against both
parz revisions as `fair-base` and `fair-candidate`. Pass the Thor CPU
list and use the same six-core placement for both executables.

- [Linux x86-64 raw data](i9.json.gz)
- [Linux AArch64 raw data](thor.json.gz)
- [macOS arm64 raw data](macos.json.gz)
- Adaptive trial patches [with exit polling](adaptive-v1.patch) and
  [with immediate parking](adaptive-v2.patch)
