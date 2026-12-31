# On-demand admission for adaptive scopes

The baseline is `209d74f`. An adaptive scope with `.startup = .on_demand`
can reserve the whole idle pool and enter its body before the workers
have arrived. The first parallel round publishes the command before
waking one worker. A worker that takes a slot while another slot is
available can wake the remaining workers once. The caller executes
unclaimed slots in the current generation. Each callback uses the
running worker's context.

The scope retains its granted logical width. Explicit work that uses
fewer lanes still follows the requested partition plan. Scope exit
withdraws unclaimed assignments and joins the workers that took an
assignment. A generation fence waits for those workers and resets the
epochs of the other logical slots before generations repeat.

## Measurement

All engines call the same C object with six compute lanes and
identical partitions. The timer covers scope entry, every checked
round, and exit. Serial and parallel samples alternate inside each
process. Process order rotates and reverses across trials.

i9-13900K uses CPUs `2,4,6,8,10,12`, Jetson AGX Thor uses
`1,3,5,7,9,13`, and M5 Pro uses system placement. Linux uses GCC/libgomp
13.3.0. macOS uses Apple Clang 21 and LLVM libomp 19.1.5. Rayon 1.12.0
uses its caller-participating pool and default wait policy. OpenMP
uses passive waiting in the adaptive comparisons and active waiting in
the hot comparisons. Each primary case runs 15 processes per engine
with 11 measured samples per process. The 50 ms, 16M, and skew
cases use nine processes. The checksums for 4K and 64K are 8386560
and 2147450880.

## Admission diagnostics

On the instrumented baseline, the 4K scan after a 1 ms gap spent
27.833 µs in admission on i9, 15.986 µs on Thor, and 31.381 µs on
M5 Pro. The measured round bodies took 2.254, 1.658, and 4.833 µs.
Each number is a median of nine process averages. The instrumented
build reads the clock at scope entry, body entry, and body exit.

The first overlap trial woke all workers before the body. It improved
the 4K gap on i9 and M5 Pro and raised the Thor median from 19.491
to 21.685 µs. Deferring startup to the first parallel round and
waking one worker reduced that Thor median to 3.935 µs in the prototype.
The instrumentation and the prototypes apply to the baseline.
[Instrumentation patch](profile.patch) · [Profiling runner](profile.py) ·
[Overlap patch](overlap.patch) · [Relay patch](relay.patch)

## Eager hot path isolation

The first implementation checked for on-demand admission on every
round. In the M5 Pro long runs, its paired median time rose by 9.7% in
the 4K single-round case and 9.5% in the 64K single-round case. The
identical-binary control shifted by +4.3% and +0.7% respectively.

The final implementation checks for deferred admission inside
adaptive command publication. A separate run used 24 process
quadruplets with every possible order. For the final build, paired
median time changed by −15.3% for 4K single-round scopes, −11.6% for
64K single-round scopes, and +2.3% for resident 64K. The corresponding
identical-binary changes were −1.3%, −0.8%, and +1.5%. The same run
compared on-demand startup before and after the change. Its paired
median time changed by −9.9% for the 4K single round after a 1 ms
gap and −2.0% for the 64K eight-round case after the same gap.

## First 4K round after 1 ms idle

Each timing cell gives `serial_ns / parallel_ns / speedup`.

| Device | Baseline eager | Current eager | On-demand | OpenMP region | Rayon with caller |
|---|---:|---:|---:|---:|---:|
| i9-13900K | 1,501 / 17,591 / 0.09× | 1,539 / 17,462 / 0.09× | **1,238 / 3,657 / 0.34×** | 1,381 / 19,696 / 0.07× | 1,163 / 5,262 / 0.22× |
| Jetson AGX Thor | 1,639 / 20,074 / 0.08× | 1,648 / 20,139 / 0.08× | **1,629 / 4,055 / 0.40×** | 1,777 / 23,760 / 0.07× | 1,629 / 14,796 / 0.11× |
| M5 Pro | 1,250 / 99,209 / 0.01× | 1,166 / 92,250 / 0.01× | **1,167 / 6,167 / 0.19×** | 1,083 / 60,000 / 0.02× | 1,083 / 7,834 / 0.14× |

On-demand beat both competitors in 12 of 15 i9 trials and all 15
trials on Thor and M5 Pro. The median of the process p90s for
on-demand, OpenMP, and Rayon respectively was 6.422 / 250.874 /
10.822 µs on i9, 4.731 / 28.092 / 17.768 µs on Thor, and 7.417 /
71.250 / 20.167 µs on M5 Pro. The separate serial baseline was
faster than forced parallel dispatch on all three devices.

## Longer batches after 1 ms idle

| Device | Scan | Rounds | Current eager | On-demand | OpenMP region | Rayon with caller |
|---|---|---:|---:|---:|---:|---:|
| i9-13900K | 64K | 1 | 24,012 / 21,908 / 1.10× | 26,382 / 23,122 / 1.14× | 26,398 / 26,755 / 0.99× | **18,180 / 17,787 / 1.02×** |
| Jetson AGX Thor | 64K | 1 | 29,268 / 25,204 / 1.16× | 29,093 / 33,898 / 0.86× | 28,990 / 27,426 / 1.06× | **30,732 / 21,167 / 1.45×** |
| M5 Pro | 64K | 1 | 10,750 / 92,667 / 0.12× | **9,875 / 18,958 / 0.52×** | 9,958 / 63,375 / 0.16× | 9,833 / 37,375 / 0.26× |
| i9-13900K | 4K | 8 | 2,427 / 24,924 / 0.10× | **3,007 / 11,791 / 0.26×** | 2,895 / 98,779 / 0.03× | 2,372 / 14,884 / 0.16× |
| Jetson AGX Thor | 4K | 8 | **12,547 / 26,370 / 0.48×** | 12,528 / 36,732 / 0.34× | 12,556 / 208,696 / 0.06× | 12,510 / 38,842 / 0.32× |
| M5 Pro | 4K | 8 | 4,334 / 355,500 / 0.01× | **4,166 / 12,333 / 0.34×** | 4,541 / 609,875 / 0.01× | 4,500 / 41,083 / 0.11× |
| i9-13900K | 64K | 8 | 124,245 / 63,613 / 1.95× | 126,618 / 59,228 / 2.14× | 128,628 / 113,410 / 1.13× | **123,630 / 54,693 / 2.26×** |
| Jetson AGX Thor | 64K | 8 | 219,807 / 257,038 / 0.86× | **217,658 / 91,555 / 2.38×** | 217,910 / 636,643 / 0.34× | 212,501 / 104,028 / 2.04× |
| M5 Pro | 64K | 8 | 69,750 / 373,000 / 0.19× | **64,500 / 50,250 / 1.28×** | 66,625 / 597,750 / 0.11× | 68,917 / 152,875 / 0.45× |

The default startup policy is eager. On Thor it was 1.34× faster than
on-demand for a single 64K round after idle and 1.39× faster for eight
4K rounds. The 64K eight-round Thor trials had time bands visible in
the p90s. Eager and on-demand each beat the baseline in 9 of 15 trials,
with median process p90s of 1,806.262 and 191.529 µs respectively.

## Active 64K scopes

| Device | Rounds | Baseline eager | Current eager | OpenMP region | Rayon with caller |
|---|---:|---:|---:|---:|---:|
| i9-13900K | 1 | 4,457 / 3,904 / 1.14× | 4,473 / 3,949 / 1.13× | **4,490 / 3,357 / 1.34×** | 4,401 / 3,711 / 1.19× |
| Jetson AGX Thor | 1 | 25,465 / 7,640 / 3.33× | 25,715 / 7,795 / 3.30× | **25,875 / 6,437 / 4.02×** | 25,405 / 8,812 / 2.88× |
| M5 Pro | 1 | 3,921 / 3,244 / 1.21× | **3,951 / 2,864 / 1.38×** | 3,935 / 3,538 / 1.11× | 3,916 / 11,043 / 0.35× |
| i9-13900K | 8 | 38,803 / 25,223 / 1.54× | 38,587 / 26,248 / 1.47× | **38,944 / 24,582 / 1.58×** | 38,381 / 31,225 / 1.23× |
| Jetson AGX Thor | 8 | 205,868 / 42,779 / 4.81× | **203,306 / 43,011 / 4.73×** | 205,526 / 47,808 / 4.30× | 203,022 / 68,416 / 2.97× |
| M5 Pro | 8 | 31,387 / 14,387 / 2.18× | **31,345 / 13,704 / 2.29×** | 31,298 / 27,340 / 1.14× | 31,376 / 77,725 / 0.40× |

OpenMP leads the 64K hot single-round case on both Linux devices.
The eager single-round paired changes versus the baseline were
+0.6% on i9, +0.7% on Thor, and −15.2% on M5 Pro. Resident 64K
medians were within 2.5% of the baseline on all devices. The M5 Pro
eight-round median decreased and its median process p90 increased
from 18.572 to 19.298 µs.

## Correctness and ordinary pool gates

The scope tests cover ordered values and errors with zero through four
background workers, busy admission, error and optional-null returns,
and stale completion epochs at generation rollover. Both Linux devices
passed all 153 tests in Debug and ReleaseSafe and all 149 root tests
under ThreadSanitizer. M5 Pro passed 146 tests in both build modes with
seven skips, passed 100 single-threaded root tests with 47 skips, and
built the ReleaseSafe WASI and Windows x86-64 GNU test artifacts.
The macOS ThreadSanitizer executable and an empty-test control received
SIGSEGV at startup.

The 1,000-node recursive parity gate passed on all three devices.
The candidate medians for serial time, parallel time, and per-process
speedup were 1,596 ns / 1,620 ns / 0.985× on i9,
1,352 ns / 1,379 ns / 0.986× on Thor, and 959 ns / 1,041 ns / 0.978×
on M5 Pro. The two time columns and the speedup are aggregated
independently across processes.

The final Linux ordinary pool runs passed the tree, first scan,
microbenchmarks, and million-element flat loop. The earlier
dispatch-check build had a 13.42% increase in the Thor flat loop,
with identical baseline and candidate `.text` hashes. The final
pair reported +0.82% on that case. Both runs are archived.
The 1-, 2-, and 4-caller fair-sharing cases passed on both Linux devices.
Their largest median increases were +2.89% on i9 and +0.73% on Thor.

## Replay

Build `209d74f` as `build/flat-compare` and the candidate as
`build/demand-bin`, both with Zig 0.16.0 ReleaseFast. Link both and
Rayon to the same native kernel object.
[Native kernel runner](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)

Place the candidate source tree in `final`, and pass the CPU list
and the path to the Rayon executable to `qualify.py`. Use an empty
CPU list on macOS. The qualification retains the old and current
eager paths alongside on-demand startup and both competitors.
The active rows use eager startup. [Qualification runner](qualify.py)

To repeat the M5 Pro isolation, apply the dispatch-check patch to
the final source and build it as `../proof/build/demand-bin`.
Place the baseline at `../proof/build/flat-compare`, the final source
in `final`, and the final binary at `publish-bin`. Run
`python3 compare-publish.py ''` from that directory.
[Dispatch-check patch](dispatch-check.patch) · [Isolation runner](compare-publish.py)

- [Linux x86-64 raw samples and logs](i9.json.gz)
- [Linux AArch64 raw samples and logs](thor.json.gz)
- [macOS arm64 raw samples and logs](macos.json.gz)
