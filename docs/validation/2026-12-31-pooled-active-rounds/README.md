# Pool-owned rounds for active scoped teams

The baseline is `20c34d9`. When an active scope reserves an idle pool
with two to 32 background workers, the pool publishes a generation
with the admitted worker bitmap and logical round width. The owner
observes a release acknowledgment from each participating worker
before it can reuse the command or its context.

Scope exit releases the reservation. A worker can poll the pool-owned
word for the next scope or return to the scheduler when work is ready
or the polling budget expires. Admission handles parked workers and
withdraws the credit for lanes that miss the startup deadline. The
completion slots are allocated during `Pool.init` and bounded by the
worker and execution-state budgets.

## Measurement

All engines call the same native C object and check every result.
The timer for a scoped batch covers entry, all checked rounds, and
exit. Resident rows keep the team open across samples. Process order
rotates and reverses, and serial and parallel samples alternate within
each process. The main matrix uses 20 processes per engine and includes
a second copy of the baseline binary. The extended matrix uses eight
processes per engine. Each process measures 11 samples.

The i9-13900K uses CPUs `2,4,6,8,10,12`, and Jetson AGX Thor uses
`1,3,5,7,9,13`. M5 Pro uses system placement. The comparisons use
GCC/libgomp 13.3.0 on Linux, Apple Clang 21 with LLVM libomp 19.1.5
on macOS, and caller-participating Rayon 1.12.0. OpenMP uses active
waiting for the hot rows and passive waiting for the idle rows.

## Prototype trials

Each pilot uses 12 interleaved processes per engine and a second
baseline binary. The first prototype confirmed each completed round
on the same bitmap used to deliver the command. It cut the M5 Pro
long 64K single-round paired median by 22.3%, while its resident 64K
paired time increased by 16.9%. The identical-binary controls moved
by −0.6% and −0.4% respectively. [Shared bitmap patch](mask.patch)

Independent per-worker confirmation recovered the resident path. The
next version put admission and round publication in the same word.
It measured 5.812 µs for the standard 64K hot single round on Thor,
with OpenMP at 6.460 µs. Its resident 64K paired time on that device
changed by −0.7%. [Independent confirmation patch](epoch.patch) ·
[Combined word patch](word.patch)

An atomic free-state count lets admission observe available capacity
under the pool mutex. The pool mutex also protects the reserved count.
The freelist keeps its own lock. In the direct comparison against the
combined-word build with its extra locks, Thor's 4K long single round
went from 1.704 to 1.329 µs, and M5 Pro's went from 1.024 to 0.769 µs.
[Atomic count before the final storage changes](count.patch)

A follow-up on M5 Pro placed ordered fold results beside the
pool-owned completion epochs. Its resident 64K paired change was
−0.7%, with −1.6% for a second copy of the candidate baseline. Its
64K hot single-round paired time increased by 19.0%. The production
build uses separate fold-result and confirmation storage.
[Fold-result slot patch](result-slots.patch)

## Standard hot single rounds

Each entry gives `serial_ns / parallel_ns / speedup`. The 4K scan
uses 128 repetitions per sample and checksum `8386560`. The 64K scan
uses 24 repetitions and checksum `2147450880`.

| Device | Scan | Baseline parz | Pool-owned rounds | OpenMP | Rayon with caller |
|---|---|---:|---:|---:|---:|
| i9-13900K | 4K | 236 / 1,209 / 0.20× | **236 / 791.5 / 0.30×** | 237 / 1,112 / 0.21× | 268.5 / 1,784.5 / 0.15× |
| Jetson AGX Thor | 4K | 1,557 / 3,543.5 / 0.44× | **1,557 / 1,451.5 / 1.07×** | 1,556 / 2,530.5 / 0.61× | 1,556 / 3,479.5 / 0.45× |
| M5 Pro | 4K | 234 / 1,897.5 / 0.12× | **234 / 780 / 0.30×** | 235 / 2,479.5 / 0.09× | 234 / 1,373 / 0.17× |
| i9-13900K | 64K | 5,901 / 4,129 / 1.43× | 5,903.5 / 3,375.5 / 1.75× | **5,900.5 / 3,218 / 1.83×** | 5,900 / 4,208.5 / 1.40× |
| Jetson AGX Thor | 64K | 27,484.5 / 7,541.5 / 3.64× | **27,507 / 5,668.5 / 4.85×** | 26,503.5 / 6,421 / 4.13× | 25,563.5 / 8,671.5 / 2.95× |
| M5 Pro | 64K | 3,899 / 3,200.5 / 1.22× | **3,904.5 / 2,174 / 1.80×** | 3,905 / 3,144.5 / 1.24× | 3,858 / 6,781.5 / 0.57× |

The paired median 64K time decreased by 18.0% on i9, 24.1% on Thor,
and 32.4% on M5 Pro. The same-binary control moved by +1.0%, +0.6%,
and +1.1%, respectively. With 512 repetitions per sample, i9 measured
3.272 µs versus OpenMP at 3.304 µs. Its median process p90 was 3.481 µs
versus OpenMP at 3.422 µs.

On the 64K eight-round case, the new parz medians were 25.444 µs on
i9, 41.067 µs on Thor, and 7.834 µs on M5 Pro. OpenMP led the i9
case at 22.150 µs. Thor and M5 Pro had the lowest parallel medians
with parz.

## Repeated controls

The 24-process i9 repeat of the standard 64K hot single round measured
3.200 µs for parz, 3.224 µs for OpenMP, and 3.696 µs for Rayon. The
same-binary control shifted by +1.9% on the paired median. The primary
matrix and repeat put parz on either side of OpenMP.

For i9 resident 4K, the primary and repeat paired medians changed
by +6.5% and +3.2%. The repeat's same-binary control was +1.5%.
For M5 Pro resident 64K, the paired changes were +7.2% and +6.3%.
The repeat reported 821 ns on the baseline, 873.5 ns on the candidate,
and 822.5 ns on a second copy of the baseline. OpenMP and Rayon
reported 1,410 and 2,543.5 ns in that repeat.

The i9 4K on-demand case after 1 ms idle measured 4.404 µs for parz
and 3.783 µs for Rayon in the primary matrix. The repeat measured
3.639 and 4.491 µs respectively. The candidate's paired change to
baseline fell from +15.7% in the primary run to +1.4% in the repeat.
On the 64K on-demand idle repeat, Rayon led on i9 at 15.242 µs and
Thor at 18.871 µs. The parz medians were 19.081 and 32.274 µs.
On M5 Pro the parz on-demand median was 21.792 µs, with Rayon at
36.271 µs and OpenMP at 67.917 µs.

In the extended matrix, OpenMP led the 64K skewed and 1M compute
medians on both Linux devices. It also led the i9 16M resident scan.
The archived results include the kernel checksums, p90s, and original
sample order for those rows.

## Correctness and ordinary pool gates

The new fence test admits two noncontiguous physical lanes, runs
narrow and wide rounds, and forces alternating generation fences
with stale completion epochs. The team suite covers results and
error order across worker counts, zero workers, busy peers, timeout,
nested calls, and capacity return.

The WASI build exposed the native-only 64-bit atomics during semantic
analysis. The compile-time guard selects the supported paths. The
original and corrected native benchmark text sections matched
byte-for-byte on all three devices.

The final Linux builds passed all 155 Debug and ReleaseSafe tests and
151 ThreadSanitizer root tests per device. M5 Pro passed 148 Debug and
ReleaseSafe tests with seven skips, passed 101 single-threaded root
tests with 48 skips, and built the ReleaseSafe WASI and Windows
x86-64 GNU artifacts. Its ThreadSanitizer run and an empty-test
control both received SIGSEGV at startup.

The 1,000-node tree parity gate passed on all three devices. The
candidate `serial_ns / parallel_ns / speedup` was
1,574 / 1,665 / 0.966× on i9, 1,342 / 1,361 / 0.980× on Thor,
and 1,417 / 1,458 / 0.975× on M5 Pro. Each column is the
median across processes.

The first i9 fair-sharing run for two callers showed +7.17%.
An 18-triplet repeat with all six orders measured −1.35% paired time
for the candidate and +0.25% for the identical-binary control.
Both runs are archived. The other i9 fair-sharing cases and the three
Thor cases met the gate in the original runs.

## Replay

Build the baseline and candidate with Zig 0.16.0 ReleaseFast.
Reuse the same native kernel object in both Zig builds and Rayon.
[Same-kernel runner](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)

Run `python3 compare-rounds.py SOURCE BASE CANDIDATE RAYON OUTPUT`,
with `--cpus` set to the listed CPUs on Linux. Each `--case` takes
`case:rounds:repetitions` and accepts an optional wait policy and
startup policy, as in `scan-4k-gap-1:1:1:adaptive:on_demand`.
`--control` includes the same-binary control. The prototype patches
apply to the candidate source. [Comparison script](compare-rounds.py)

- [Linux x86-64 raw data and logs](i9.json.gz)
- [Linux AArch64 raw data and logs](thor.json.gz)
- [macOS arm64 raw data and logs](macos.json.gz)
