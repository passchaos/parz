# Pool-owned rounds for adaptive scopes

An adaptive scope with on-demand startup reserves an idle pool and
publishes its rounds through pool-owned storage. When workers are
parked, the caller and workers take unclaimed slots. A worker that
arrives after the last slot was claimed can poll for the next round.
When all workers are polling, the owner publishes a fixed-lane round.
The caller observes each worker's completion before it combines results
or reuses the command and its context. Scope exit releases the scheduler
reservation independently of worker retirement.

## Measurement

The baseline is `3c86977`. All engines use six lanes and the same
native kernel object. The 4K and 64K checksums are 8386560 and
2147450880. Each process alternates the checked serial and parallel
samples. Process order rotates and reverses, including a second copy
of the baseline binary. The main run uses 20 processes per engine
with 11 recorded samples per process. The 50 ms gap uses eight
processes per engine.

The i9-13900K uses CPUs `2,4,6,8,10,12`, and Jetson AGX Thor uses
`1,3,5,7,9,13`. M5 Pro uses system placement. Linux uses GCC and
libgomp 13.3.0. macOS uses Apple Clang and LLVM libomp 19.1.5.
The comparison uses caller-participating Rayon 1.12.0. OpenMP uses
passive waiting in the adaptive rows and active waiting in the eager
rows.

## Baseline diagnostics

The instrumented build records scope entry and exit and every chunk's
range, physical worker, start, and end time. There are 99 checked
traces per case and device. The 64K scan after 1 ms idle reported
these intervals in nanoseconds.

| Device | Entry to first background chunk | Body end to scope exit |
|---|---:|---:|
| i9-13900K | 9,129 | 2,141 |
| Jetson AGX Thor | 9,870 | 13,084 |
| M5 Pro | 18,417 | 1,833 |

Every Thor and M5 Pro 4K trace after 1 ms idle ran all six chunks on
the caller. On i9 the caller ran all six in 53 of 99 samples.

## Prototype trials

The first pool-owned ticket prototype reduced Thor's 64K single-round
time after 1 ms idle from 32.861 to 17.019 µs. Its eight-round time
rose from 67.954 to 124.093 µs as workers returned to the scheduler
between rounds.

Bounded polling recovered much of the eight-round time. Always
claiming a ticket cost 4.705 µs per resident 64K round on i9, compared
with 2.796 µs on the baseline. Waking two workers at publication
increased the Thor 4K idle median from 3.936 to 5.676 µs.

Fixed-lane publication removed the contended claim in warm rounds.
Allowing late workers to enroll improved the Thor eight-round median
from 84.357 µs with the first fixed-lane prototype to 51.338 µs.
The same-binary control measured 66.872 µs. Relaying to all parked
workers measured 53.553 µs on the i9 eight-round case, compared with
43.740 µs with the limit based on the number of unclaimed slots.

The combination of bounded polling before the caller parks and fold
results stored beside their completion epochs measured 19.940 µs on
i9 and 16.004 µs on Thor for a cold 64K round after 1 ms idle. The
corresponding Rayon times were 21.062 and 18.829 µs. The prototype
builds, sample order, p90s, and timings are included with the raw data.
[Prototype patches and launch scripts](experiments.tar.gz)

## Qualified adaptive rounds

Each timing cell gives `serial_ns / parallel_ns / speedup`.

| Device | Adaptive scope | Baseline | Pool-owned rounds | OpenMP | Rayon |
|---|---|---:|---:|---:|---:|
| i9-13900K | 4K, 1 ms idle | 2,781.5 / 7,916.5 / 0.351× | 2,558.5 / 7,025.5 / 0.364× | 2,493.5 / 19,565.5 / 0.127× | 2,479.5 / 6,473 / 0.383× |
| Jetson AGX Thor | 4K, 1 ms idle | 1,621 / 3,921.5 / 0.413× | 1,621 / 4,004.5 / 0.405× | 1,621 / 17,190.5 / 0.094× | 1,620 / 14,218 / 0.114× |
| M5 Pro | 4K, 1 ms idle | 520.5 / 3,021 / 0.172× | 500 / 2,458 / 0.203× | 542 / 79,749.5 / 0.007× | 500 / 5,709 / 0.088× |
| i9-13900K | 64K, 1 ms idle | 41,739 / 32,518.5 / 1.284× | 39,957.5 / 23,733.5 / 1.684× | 42,522.5 / 28,602.5 / 1.487× | 41,746 / 25,070 / 1.665× |
| Jetson AGX Thor | 64K, 1 ms idle | 28,231.5 / 33,611 / 0.840× | 28,051 / 16,416.5 / 1.709× | 31,926.5 / 21,060.5 / 1.516× | 29,939.5 / 18,903 / 1.584× |
| M5 Pro | 64K, 1 ms idle | 5,583 / 9,187.5 / 0.608× | 5,542 / 8,083 / 0.686× | 5,459 / 75,229.5 / 0.073× | 5,542 / 29,771 / 0.186× |
| i9-13900K | 64K × 8, 1 ms idle | 140,740.5 / 43,583 / 3.229× | 141,367 / 38,301 / 3.691× | 142,074.5 / 116,894.5 / 1.215× | 139,282 / 47,846.5 / 2.911× |
| Jetson AGX Thor | 64K × 8, 1 ms idle | 211,246.5 / 67,681 / 3.121× | 211,376 / 52,014 / 4.064× | 233,404 / 204,289.5 / 1.143× | 205,996.5 / 77,880 / 2.645× |
| M5 Pro | 64K × 8, 1 ms idle | 32,896 / 43,666.5 / 0.753× | 33,000 / 30,000 / 1.100× | 32,958 / 718,250 / 0.046× | 33,041.5 / 90,875 / 0.364× |
| i9-13900K | 64K resident | 15,403.5 / 2,229 / 6.910× | 16,225.5 / 2,484.5 / 6.531× | 15,950 / 14,594 / 1.093× | 16,030 / 3,378.5 / 4.745× |
| Jetson AGX Thor | 64K resident | 26,630.5 / 4,971.5 / 5.357× | 26,544.5 / 5,204 / 5.101× | 27,728 / 26,676.5 / 1.039× | 25,455.5 / 8,524 / 2.986× |
| M5 Pro | 64K resident | 4,022.5 / 1,505 / 2.673× | 4,029 / 1,542 / 2.613× | 4,001.5 / 46,399.5 / 0.086× | 4,014 / 5,004 / 0.802× |
| i9-13900K | 4K hot scopes | 335.5 / 5,004 / 0.067× | 343.5 / 1,803.5 / 0.190× | 434.5 / 18,390 / 0.024× | 707 / 2,960 / 0.239× |
| Jetson AGX Thor | 4K hot scopes | 1,556 / 14,438 / 0.108× | 1,556 / 1,513.5 / 1.028× | 1,556 / 24,945.5 / 0.062× | 1,555 / 3,467 / 0.449× |
| M5 Pro | 4K hot scopes | 234 / 5,640.5 / 0.041× | 235.5 / 956.5 / 0.246× | 234 / 45,020.5 / 0.005× | 242 / 1,327 / 0.182× |
| i9-13900K | 64K, 50 ms idle | 54,852 / 50,590 / 1.084× | 61,976.5 / 46,662.5 / 1.328× | 61,399.5 / 54,970.5 / 1.117× | 52,570 / 49,546.5 / 1.061× |
| Jetson AGX Thor | 64K, 50 ms idle | 30,228 / 38,778.5 / 0.780× | 30,588.5 / 25,384.5 / 1.205× | 29,324.5 / 36,014.5 / 0.814× | 30,856.5 / 34,551 / 0.893× |
| M5 Pro | 64K, 50 ms idle | 8,646 / 20,687.5 / 0.418× | 8,896 / 18,270.5 / 0.487× | 7,604.5 / 87,562.5 / 0.087× | 7,520.5 / 33,958 / 0.221× |

In the primary 64K scan after 1 ms idle, paired median time fell
by 21.2% on i9, 51.0% on Thor, and 10.5% on M5 Pro. The same-binary
changes were +1.5%, −2.3%, and −0.5%. All three primary medians beat
both competitors. In the repeat, i9 measured 22.482 µs against
Rayon's 21.494 µs, with median process p90s of 26.977 and 30.625 µs.
Thor and M5 Pro retained their median leads.

Rayon also led the primary i9 4K idle comparison at 6.473 µs, with
parz at 7.026 µs. In the repeat parz measured 5.903 µs and Rayon
measured 7.375 µs. Thor's 4K idle paired time moved by +0.9% in
the primary run and +0.4% in the repeat.

The i9 resident 64K paired median changed by +11.1% in the primary
run and −1.8% in the repeat. Its median process p90s in the repeat
were 2.943 µs for the candidate and 9.069 µs for the baseline.
The M5 Pro paired changes were +2.5% and +1.6%. Thor recorded +4.6% in the repeat.

Workers can keep polling briefly after scope exit. For the M5 Pro
eight-round row, the median process CPU time recorded during each
subsequent 1 ms idle interval increased from 7 to 48 µs. The
raw samples retain idle CPU and wall time for all engines.

The eager active rows are included in the archive. i9's 64K
eight-round active case measured 47.948 µs for parz, 44.004 µs for
OpenMP, and 32.821 µs for Rayon in this run.

## Correctness and ordinary pool gates

Both Linux devices passed all 156 tests in Debug and ReleaseSafe and
all 152 root tests under ThreadSanitizer. M5 Pro passed 149 tests in
both build modes with seven skips, passed 101 single-threaded root
tests with 49 skips, and built the ReleaseSafe WASI and Windows
x86-64 GNU test artifacts. The M5 Pro ThreadSanitizer run and a
separate empty-test control both received SIGSEGV at startup.

The tests cover ordered results and errors across worker counts,
zero-worker fallback, stale completion epochs at rollover, repeated
scope reuse, and capacity return while a peer has queued work.

The 1,000-node tree parity gate passed on all three devices. Candidate
times and speedups were 1,691 ns / 1,635 ns / 0.986× on i9,
1,352 ns / 1,389 ns / 0.980× on Thor, and 875 ns / 875 ns / 1.000×
on M5 Pro. The reported times and speedups are independent medians.
Both Linux devices also passed the ordinary flat and microbenchmark
gates and the 1-, 2-, and 4-caller fair-sharing cases.

## Replay

Build the baseline and candidate with Zig 0.16.0 ReleaseFast and link
both to the same native C object used by the Rayon binary.
[Native kernel runner](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)

Place the candidate source in `final` and unpack
`build-native.sh` from the experiment archive beside
`qualify.sh` and `compare-adaptive.py`. Run
`sh qualify.sh ZIG BASELINE NATIVE_OBJECT RAYON CPU_LIST`.
Pass an empty CPU list on macOS and set `PARZ_OPENMP_LIB_DIR` to
the libomp directory if it differs from the Homebrew path. The experiment archive includes
incremental patches starting at `pool-owned-tickets.patch` and the
separate baseline `diagnostic.patch`.
[Qualification script](qualify.sh) · [Comparison runner](compare-adaptive.py)

- [Linux x86-64 traces, samples, and gates](i9.json.gz)
- [Linux AArch64 traces, samples, and gates](thor.json.gz)
- [macOS arm64 traces, samples, and gates](macos.json.gz)
