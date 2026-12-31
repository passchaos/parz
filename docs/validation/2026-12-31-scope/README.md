# Short parallel scopes against OpenMP and Rayon

This measures entry, execution, and exit on warm thread pools. The parz
scheduler baseline is `9218c5e`. Each timed batch verifies every round
against the same C kernel's serial checksum. Thread creation and the
inter-batch sleep are outside the timer. The [runner](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)
describes each engine's batching semantics.

Linux uses GCC 13.3 libgomp and pins the six lanes to CPUs
`2,4,6,8,10,12` on i9 and `2,3,4,5,6,7` on Jetson. macOS uses
LLVM 19.1.5 libomp and system placement. Rayon 1.12.0 runs with its
runtime-default waiting policy. Hot rows use parz and OpenMP active
waiting. Gap rows wait 1 ms between batches and compare adaptive parz
with passive OpenMP. Each row has nine interleaved process runs of
eleven alternating serial and parallel samples per engine. The
checksums for 4K and 64K are 8386560 and 2147450880.

Each timing cell gives `serial_ns / parallel_ns / speedup` for a whole
batch. The raw reports retain p90, idle CPU time and the ordinary pool,
separate OpenMP parallel regions, and external Rayon install controls.

| Device | 64K case | parz team | One OpenMP region | Rayon with caller |
|---|---|---:|---:|---:|
| i9-13900K | hot, 1 rounds | 5,767 / 10,295 / 0.56× | 5,758 / 1,882 / 3.06× | 5,748 / 2,804 / 2.05× |
| i9-13900K | hot, 8 rounds | 38,502 / 19,851 / 1.94× | 39,233 / 13,009 / 3.02× | 38,061 / 19,855 / 1.92× |
| i9-13900K | gap, 1 rounds | 9,776 / 25,339 / 0.39× | 10,418 / 21,583 / 0.48× | 10,283 / 12,931 / 0.80× |
| i9-13900K | gap, 8 rounds | 49,497 / 46,711 / 1.06× | 48,775 / 90,877 / 0.54× | 49,395 / 35,194 / 1.40× |
| Jetson AGX Thor | hot, 1 rounds | 25,490 / 30,147 / 0.85× | 25,723 / 6,299 / 4.08× | 25,484 / 8,625 / 2.95× |
| Jetson AGX Thor | hot, 8 rounds | 203,972 / 64,821 / 3.15× | 206,720 / 47,658 / 4.34× | 205,875 / 67,029 / 3.07× |
| Jetson AGX Thor | gap, 1 rounds | 29,047 / 30,500 / 0.95× | 29,888 / 20,500 / 1.46× | 29,768 / 18,584 / 1.60× |
| Jetson AGX Thor | gap, 8 rounds | 213,980 / 65,148 / 3.28× | 224,823 / 198,351 / 1.13× | 212,879 / 77,287 / 2.75× |
| M5 Pro | hot, 1 rounds | 3,746 / 17,449 / 0.21× | 3,897 / 1,677 / 2.32× | 3,701 / 2,781 / 1.33× |
| M5 Pro | hot, 8 rounds | 30,847 / 28,616 / 1.08× | 31,149 / 16,130 / 1.93× | 30,876 / 40,378 / 0.76× |
| M5 Pro | gap, 1 rounds | 10,625 / 92,708 / 0.11× | 11,417 / 60,417 / 0.19× | 10,334 / 34,542 / 0.30× |
| M5 Pro | gap, 8 rounds | 72,625 / 354,416 / 0.20× | 73,875 / 575,625 / 0.13× | 71,625 / 130,417 / 0.55× |

The active parz team takes more time to enter and exit across these
short hot batches than the better of the two competing engines. The
resident team measurements in the
[previous report](../2026-12-31-openmp-rayon/) time individual rounds
after admission and show a different ordering. The 1 ms gaps also
expose variability in wake-up costs and differ from hot batches in
idle CPU time.

- [Linux x86-64 samples](i9.json.gz)
- [Linux AArch64 samples](thor.json.gz)
- [macOS arm64 samples](macos.json.gz)

## Polling at entry and exit

Instrumenting the active 64K single-round batch separates admission,
execution and join. Each process averages the three intervals over its
batches. The table uses the median of nine process averages. The
timestamps add work to the measured path.

| Device | Admission ns | Body ns | Exit ns |
|---|---:|---:|---:|
| i9-13900K | 7,817 | 1,592 | 899 |
| Jetson AGX Thor | 21,162 | 5,292 | 4,522 |
| M5 Pro | 21,962 | 1,737 | 2,186 |

Active and adaptive scopes use bounded polling while waiting for
admission and before joining a fully admitted team. Timed admission
uses the original absolute deadline. At exit the owner spends one
polling budget across all offered futures. Scope setup initializes only
the epochs needed for the offered logical lanes.

The confirmation uses 15 interleaved process pairs with the same
kernel, busy-wait policy, placement, partitions and checksum. Each cell
gives `serial_ns / parallel_ns / speedup` per complete batch.

| Device | Case | Baseline | Bounded polling | Pairs won |
|---|---|---:|---:|---:|
| i9-13900K | Hot 64K, 1 round | 5,818 / 10,177 / 0.57× | 5,795 / 6,178 / 0.94× | 15/15 |
| i9-13900K | Hot 64K, 8 rounds | 46,496 / 19,824 / 2.35× | 45,874 / 15,564 / 2.95× | 15/15 |
| i9-13900K | 64K after 1 ms, 1 round | 7,236 / 22,908 / 0.32× | 7,528 / 20,718 / 0.36× | 14/15 |
| Jetson AGX Thor | Hot 64K, 1 round | 25,725 / 30,713 / 0.84× | 25,652 / 23,100 / 1.11× | 15/15 |
| Jetson AGX Thor | Hot 64K, 8 rounds | 203,133 / 115,443 / 1.76× | 203,480 / 90,424 / 2.25× | 12/15 |
| Jetson AGX Thor | 64K after 1 ms, 1 round | 28,916 / 30,879 / 0.94× | 28,843 / 22,806 / 1.26× | 15/15 |
| M5 Pro | Hot 64K, 1 round | 3,982 / 67,437 / 0.06× | 3,947 / 33,394 / 0.12× | 15/15 |
| M5 Pro | Hot 64K, 8 rounds | 31,210 / 60,487 / 0.52× | 30,899 / 32,909 / 0.94× | 15/15 |
| M5 Pro | 64K after 1 ms, 1 round | 6,000 / 50,500 / 0.12× | 6,041 / 29,542 / 0.20× | 14/15 |

The largest median increase in the confirmation's resident controls
was 1.7% in the i9 adaptive 64K gap. An exploratory Jetson 16M scan had
a large median and p90 swing. The 15-pair check measured 1.156 ms
before and 1.153 ms after, with p90 of 1.171 and 1.169 ms.

Linux Debug and ReleaseSafe both passed 149 tests on each host.
ThreadSanitizer passed all 145 root tests on both. macOS Debug and
ReleaseSafe passed 142 tests with seven skips. The single-threaded run
passed 98 tests with 45 skips. ReleaseSafe test artifacts built for
Windows x86-64 GNU and WASI. The thousand-node tree paired speedups
were 0.986× on i9, 0.980× on Jetson, and 1.000× on M5 Pro. The
Linux ordinary-pool gates also covered first-scan, flat-1m and micro
dispatch.

The ordinary benchmark executables have the same `.text` hashes
before and after on each Linux host. All ordinary pool gate ratios
passed.

## Retest against both runtimes

GCC can specialize the resident OpenMP serial call even when the
kernel is marked `noinline`. The runner now also suppresses that
specialization with GCC's `noipa`. Each compiler's resulting object
has one `flat_kernel` symbol. Disassembly of the baseline object
placed the clone in the resident serial leg. The short-scope C
parallel paths called the shared kernel entry.

The new same-process-order comparison uses the bounded-polling
implementation with nine runs per engine. The engines, wait modes,
input, and units match the baseline above.

| Device | 64K case | parz team | One OpenMP region | Rayon with caller |
|---|---|---:|---:|---:|
| i9-13900K | Hot, 1 round | 5,604 / 6,094 / 0.92× | 5,664 / 1,774 / 3.19× | 5,649 / 2,597 / 2.18× |
| i9-13900K | 1 ms gap, 1 round | 10,052 / 18,346 / 0.55× | 17,017 / 14,737 / 1.15× | 8,038 / 9,409 / 0.85× |
| i9-13900K | 1 ms gap, 8 rounds | 43,850 / 24,508 / 1.79× | 40,819 / 74,623 / 0.55× | 47,893 / 29,853 / 1.60× |
| Jetson AGX Thor | Hot, 1 round | 25,508 / 23,868 / 1.07× | 25,863 / 6,359 / 4.07× | 25,730 / 9,028 / 2.85× |
| Jetson AGX Thor | 1 ms gap, 1 round | 28,500 / 26,380 / 1.08× | 27,295 / 27,195 / 1.00× | 29,258 / 20,240 / 1.45× |
| Jetson AGX Thor | 1 ms gap, 8 rounds | 214,407 / 60,389 / 3.55× | 211,138 / 222,990 / 0.95× | 209,351 / 86,028 / 2.43× |
| M5 Pro | Hot, 1 round | 3,866 / 21,397 / 0.18× | 3,895 / 3,020 / 1.29× | 3,855 / 6,154 / 0.63× |
| M5 Pro | 1 ms gap, 1 round | 5,791 / 30,667 / 0.19× | 5,458 / 58,083 / 0.09× | 5,500 / 34,833 / 0.16× |
| M5 Pro | 1 ms gap, 8 rounds | 32,458 / 52,875 / 0.61× | 32,459 / 466,917 / 0.07× | 32,542 / 60,792 / 0.54× |

OpenMP still has the shortest hot single-round scope on all three
devices. After a 1 ms gap, parz has the lowest 64K eight-round median
on all three. The Jetson hot runs show pronounced outliers and
process-to-process differences. Those samples are preserved.

## Overlapping admission and round one

An experimental variant starts the caller with the offered logical
width and uses ticket claims while workers join. The caller can
process unclaimed slots during wake-up. The following table compares
parallel latency in ns to the bounded-polling version in nine runs
per build.

| Device | Hot 4K single round | Hot 64K single round | 64K single round after 1 ms |
|---|---:|---:|---:|
| i9-13900K | 4,624 → 3,624 | 5,663 → 4,787 | 21,490 → 14,834 |
| Jetson AGX Thor | 53,294 → 21,814 | 28,545 → 25,132 | 55,702 → 28,444 |
| M5 Pro | 36,036 → 4,072 | 22,534 → 14,788 | 29,416 → 11,166 |

The experiment reports offered width before physical admission. A
production implementation would need to preserve the scope's context
ownership and verify cleanup of unstarted jobs, rollover, and
competing callers. The remaining hot-scope gap makes worker
handoff through the ready queue a separate target.

## Reproduce the admission trials

Build the baseline at `4260a06` in `base` and use its runner to create
`build/flat-compare` and the native kernel object in `build`. Run the
fixture scripts from the directory containing those two subdirectories.
Build candidate executables from the same `flat.zig` and
`build/flat_omp.o` using Zig ReleaseFast and the candidate core.

- Apply [profile.patch](fixtures/profile.patch) to the baseline benchmark
  entry to build `profile-bin`. Run [profile.py](fixtures/profile.py)
  with the comma-separated CPU list or an empty argument on macOS.
- Run [scope_trials.py](fixtures/scope_trials.py) with the CPU list,
  candidate executable, output label, and process-pair count. The
  exploratory [polling patch](fixtures/spin.patch) applies to the baseline.
- Apply the [overlap patch](fixtures/overlap.patch) to the bounded-polling
  source and the [harness patch](fixtures/overlap-harness.patch) to the
  benchmark. Set `PARZ_SCOPE_BASE` to the bounded-polling binary and use
  the same trial script.
- Use the current runner with `--scope-rounds 1` and `8` for the
  three-way retest. Select `team`, `openmp_team`, and
  `rayon_current_thread`, using the same placement and cases.

The raw records contain the phase timings, trials, confirmation,
three-way retest and ordinary pool gates.

- [Linux x86-64 admission trials](i9-admission.json.gz)
- [Linux AArch64 admission trials](thor-admission.json.gz)
- [macOS arm64 admission trials](macos-admission.json.gz)
