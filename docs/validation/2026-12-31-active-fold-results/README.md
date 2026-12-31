# Fold results in active round completion slots

The baseline is `dbbf8d4`. Static folds with one chunk per lane now
resolve their slot array before publication. Workers write the result
and publish completion to the same cache line in an active team.
Partial admission maps physical workers to contiguous logical slots.
The owner joins every map before combining values in chunk order.

Scopes backed by the pool borrow its slots. The stack allocation belongs
to the handoff and offered-team paths that use it. The owner holds the
fold slots through the final combine. A fold called by the combine can
dispatch using independent storage.

## Baseline diagnosis

The instrumentation recorded entry, publication, callback starts and
ends, completion wait, and exit. Nine processes per case each supplied
11 traces. Every trace was checked against its checksum and the six
balanced ranges. The trace takes the last repetition of each sample.

In the i9-13900K 64K hot eight-round trace on CPUs `2,4,6,8,10,12`,
the CPU 8 worker had the longest callback in 786 of 792 rounds. Its
kernel took 2.256 µs median and the caller's took 0.577 µs. In rounds two
through eight the median wait after the last kernel returned was
0.118 µs. A separate one-second observation just after the trace had 100
busy ticks and zero idle ticks on CPU 8.

In the first same-binary run the original mask measured 61.532 µs
for the baseline, 59.304 µs for the duplicate, 75.369 µs for OpenMP,
and 47.265 µs for Rayon. A follow-up interleaved that mask with
`2,4,6,10,12,14` across 24 processes per engine and placement.
The baseline eight-round medians were 25.174 and 25.577 µs respectively.
OpenMP reported 27.044 and 27.417 µs. Rayon reported 33.579 and
32.802 µs. The archive retains the per-process CPU tick snapshots and
the separate same-binary control on each mask.

## Prototype trials

Resolving the slot pointer ahead of the callbacks and putting active
results beside the completion epochs reduced M5 Pro's median
resident 64K time from 1.388 to 1.329 µs in the first trial.
Polling four completion epochs together increased Thor's resident
time from 5.041 to 5.147 µs,
with the same-binary control at 5.048 µs.

Moving stack storage to the fallback paths produced a M5 Pro hot 4K
median of 702.5 ns, compared with 766 ns for the baseline and 758 ns
for the duplicate. Skipping the spin hint after a callback and
retaining the completion pointer measured 1,659 ns on Thor's hot 4K
row, compared with the baseline's 1,426.5 ns. The qualified worker
polls the next publication after storing its completion.
[Prototype patches and scripts](experiments.tar.gz)

## Qualified measurements

All engines use six lanes and the same native object. Every result is
checked. Serial and parallel samples alternate within each process.
Process order rotates and reverses, including a second copy of the
baseline binary. The primary matrix uses 20 processes per engine and
the extended matrix uses eight. Every process records 11 sample pairs.
The 4K and 64K checksums are 8386560 and 2147450880.

Linux uses CPUs `2,4,6,8,10,12` on i9 and `1,3,5,7,9,13` on
Jetson AGX Thor. M5 Pro uses system placement. The native comparisons
use GCC/libgomp 13.3.0 on Linux and Apple Clang with LLVM libomp 19.1.5
on macOS. Rayon 1.12.0 includes the caller among the compute lanes.
OpenMP uses active waiting for the hot eager rows and passive waiting
for the adaptive rows.

Each timing cell gives `serial_ns / parallel_ns / speedup`.

| Device | Case | Baseline | Candidate | OpenMP | Rayon |
|---|---|---:|---:|---:|---:|
| i9-13900K | 4K hot scope | 202 / 685 / 0.295× | 201.5 / 694 / 0.290× | 201.5 / 991.5 / 0.203× | 203 / 1,522 / 0.133× |
| Jetson AGX Thor | 4K hot scope | 1,556 / 1,363.5 / 1.141× | 1,556 / 1,398.5 / 1.113× | 1,555 / 2,567.5 / 0.606× | 1,555 / 3,521 / 0.442× |
| M5 Pro | 4K hot scope | 234 / 751 / 0.312× | 234 / 692 / 0.338× | 234 / 2,034 / 0.115× | 234 / 1,335.5 / 0.175× |
| i9-13900K | 64K hot single | 4,743.5 / 3,378 / 1.404× | 4,715.5 / 3,348 / 1.408× | 4,732.5 / 3,173.5 / 1.491× | 4,679 / 4,056.5 / 1.153× |
| Jetson AGX Thor | 64K hot single | 28,412 / 5,709.5 / 4.976× | 27,633 / 5,692 / 4.855× | 26,163.5 / 6,434.5 / 4.066× | 25,485 / 8,674 / 2.938× |
| M5 Pro | 64K hot single | 3,894.5 / 2,018.5 / 1.929× | 3,894.5 / 1,965.5 / 1.981× | 3,894 / 2,761 / 1.410× | 3,864 / 6,859 / 0.563× |
| i9-13900K | 64K hot eight rounds | 38,702 / 25,083.5 / 1.543× | 38,253.5 / 24,961 / 1.533× | 38,590 / 24,282 / 1.589× | 38,507.5 / 30,454.5 / 1.264× |
| Jetson AGX Thor | 64K hot eight rounds | 211,817 / 44,231.5 / 4.789× | 212,210 / 45,454 / 4.669× | 208,824.5 / 60,819.5 / 3.434× | 208,785.5 / 84,592.5 / 2.468× |
| M5 Pro | 64K hot eight rounds | 31,372.5 / 11,848.5 / 2.648× | 31,544.5 / 11,805 / 2.672× | 34,309.5 / 26,523 / 1.294× | 31,231.5 / 53,910.5 / 0.579× |
| i9-13900K | 64K resident | 5,750.5 / 3,060.5 / 1.879× | 5,729 / 3,012 / 1.902× | 5,772 / 2,995 / 1.927× | 5,737.5 / 4,027.5 / 1.425× |
| Jetson AGX Thor | 64K resident | 26,145.5 / 6,786 / 3.853× | 26,313 / 7,846.5 / 3.353× | 25,948.5 / 8,040.5 / 3.227× | 25,687 / 13,454 / 1.909× |
| M5 Pro | 64K resident | 4,164 / 1,389.5 / 2.997× | 4,155.5 / 1,330 / 3.124× | 4,190.5 / 2,124.5 / 1.972× | 4,117.5 / 6,592.5 / 0.625× |
| i9-13900K | 4K, 1 ms idle | 955 / 3,784.5 / 0.252× | 961 / 3,074 / 0.313× | 1,436.5 / 15,938 / 0.090× | 1,091.5 / 5,777 / 0.189× |
| Jetson AGX Thor | 4K, 1 ms idle | 1,819.5 / 5,152.5 / 0.353× | 1,764 / 4,556 / 0.387× | 1,972.5 / 20,759 / 0.095× | 1,940 / 14,963.5 / 0.130× |
| M5 Pro | 4K, 1 ms idle | 1,354.5 / 6,604 / 0.205× | 1,291.5 / 4,917 / 0.263× | 1,396 / 71,375 / 0.020× | 1,333 / 9,563 / 0.139× |
| i9-13900K | 64K, 1 ms idle | 19,845 / 17,036.5 / 1.165× | 19,259.5 / 16,830 / 1.144× | 23,516.5 / 22,688 / 1.037× | 19,222.5 / 13,908 / 1.382× |
| Jetson AGX Thor | 64K, 1 ms idle | 27,700 / 18,931.5 / 1.463× | 28,024 / 18,399 / 1.523× | 27,838 / 25,537 / 1.090× | 29,153.5 / 22,084 / 1.320× |
| M5 Pro | 64K, 1 ms idle | 14,250 / 21,333.5 / 0.668× | 11,791 / 19,562.5 / 0.603× | 12,916.5 / 65,895.5 / 0.196× | 15,562.5 / 42,770.5 / 0.364× |

M5 Pro's 4K hot paired time changed by
-8.0% in the primary
run and -5.8% in the repeat.
The corresponding identical-binary controls were
+0.4% and
-4.4%.

For the i9 eight-round case, the median times for parz, OpenMP, and
Rayon were 24.961, 24.282, 30.454 µs in the primary run,
24.066, 25.139, 32.128 µs in its repeat, and 24.692, 24.349, 30.523 µs on the
alternate mask. The archive retains process p90s and trial order.
The i9 adaptive eight-round paired change was
+10.4%
in the primary run and
-2.6%
in a separate repeat. The respective same-binary changes were
+13.7%
and -4.3%.

Thor's eight-round repeat measured
93.760, 108.788, 130.389 µs. The active 4K paired
change was +9.2% during that repeat. Further 24-process 4K runs
measured +1.8% on the original CPU set and +1.7% on
`1,3,4,8,12,13`, with same-binary changes of −7.4% and −1.5%.
The Thor large-scan repeat measured +1.3%
paired time against a -0.1% control.

OpenMP led the primary skewed 64K and compute samples on Thor and
M5 Pro. The skewed case on Thor measured 433.804 µs for parz and
421.568 µs for OpenMP. The M5 Pro diagnostic recorded about 458 µs
of kernel time per worker in the skewed case and a scope median of
471.333 µs. The archive includes the large-workload checksums,
individual samples, and per-worker trace on M5 Pro.

## Correctness and ordinary pool gates

Both Linux devices passed all 156 Debug and ReleaseSafe tests
and 152 root tests under ThreadSanitizer. M5 Pro passed 149 tests
in both build modes with seven skips and passed 101 single-threaded
root tests with 49 skips. ReleaseSafe WASI and Windows x86-64 GNU
test artifacts compiled. M5 Pro ThreadSanitizer received SIGSEGV
at startup in the root suite and the empty-test control.

Nested folds from the combine callback run under passive startup,
active startup, and adaptive on-demand startup. The active rollover
test covers noncontiguous physical admission and changes in logical width.
An i9 fixture with 33 background workers exercised the direct handoff
stack storage across repeated narrow and wide rounds.

The archived `Team(void)` size on all three devices changed from
8,448 bytes to 256. The fallback storage is allocated on the stack
of the scope that uses it. Pool-owned active storage reserves one
additional result slot for the caller.

The 1,000-node tree reports the following independent medians.

- i9-13900K measured 1,329 / 1,344 / 0.991×.
- Jetson AGX Thor measured 1,371 / 1,390 / 0.987×.
- M5 Pro measured 875 / 875 / 1.000×.

The initial i9 ordinary run showed increases of 8.5% in first scan
and about 92% in both micro cases. An interleaved 18-triplet control
measured candidate changes of +3.0%, +1.8%, and −0.4% for first scan,
plain micro, and error-union micro. Same-binary changes were +5.7%,
−0.3%, and +0.6%. The subsequent 12-pair run cleared first scan
and both micro cases.
Its tree time increased by 9.5% while the serial time increased by
9.2%. A separate triplet
control measured −2.1% for the candidate and −1.9% for
the second baseline. Both Linux devices passed the one-, two-, and
four-caller fair-sharing gates. The archive retains the original
ordinary runs and the triplet controls.

## Replay

Build the baseline, candidate and Rayon harness with the same native
kernel object.
[Native kernel instructions](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)

Place the candidate in `final`. Extract `build-native.sh` from the
experiment archive beside `qualify.sh` and `compare.py`. Run
`sh qualify.sh ZIG BASELINE NATIVE_OBJECT RAYON CPU_LIST`. Use an empty
CPU list on macOS. If libomp is outside the Homebrew prefix, set
`PARZ_OPENMP_LIB_DIR` to its library directory.
[Qualification script](qualify.sh) · [Comparison runner](compare.py)

- [Linux x86-64 traces, samples, and gates](i9.json.gz)
- [Linux AArch64 traces, samples, and gates](thor.json.gz)
- [macOS arm64 traces, samples, and gates](macos.json.gz)
