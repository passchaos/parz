# Scoped teams and the December 31 audit

## Audit fixes

| Finding | Resolution |
|---|---|
| A final `WaitGroup.doneMany` could still access synchronization state after `wait` returned | Publish completion after the final notification and unlock. Preserve the atomic subtraction on the non-final path. |
| Linux NUMA masks omitted the kernel's extra boundary bit | Pass a corrected `maxnode` for VMA and worker placement. The Linux regression reads the VMA policy back from the kernel. Both hosts have a single NUMA node. |
| Serial range folds missed cancellation during the final combine | Check cancellation after final reduction, including serial and exhausted-caller fallbacks. |
| Busy explicit scratch could bypass a free pool buffer and fit checks could overestimate allocation | Try bounded stack space, fitting pool leases, then the fallback allocator. An acquired explicit buffer keeps its strict capacity contract. |
| Idle heartbeat metadata could see a false caller flag during slot handoff | Read the activity count directly and publish the free slot after updating its accounting. |
| Few usable chunks could force a larger request serially | Reduce the lane budget to available chunks before selecting serial execution. Add a total-work hint for sub-nanosecond per-item kernels. |
| Linux hybrid CPU preference and placement were hard to verify | Read scheduler capacity or maximum CPU frequency, tier SMT siblings after primary threads, and record the result of pinning and memory preference calls. |
| Ordinary WASI tests failed to compile with atomic wait instructions | Disable background worker paths in WASI and provide a single-threaded test build and a complete fold example. |
| Paired comparator documentation and implementation disagreed | Alternate inner serial and parallel order, verify each result, report medians, and skip stale binaries from failed builds. |
| Consecutive flat calls repeatedly published jobs through the pool | Add `withTeam` to reuse a bounded set of workers. Keep chunk-index result and error order, lane-owned contexts, and serial fallback. |

The interface guide records pool address and caller ownership, the meaning of
zero in each lane limit, scratch capacity, cooperative cancellation, and callback
side effects. The sync guide records mutex behavior for `try*` and points
close-and-drain callers to `std.Io.Queue`.

## Measurement method

The [same-kernel harness](../../../bench/compare/README.md#same-kernel-openmp-comparison)
uses Zig 0.16.0 ReleaseFast and a single native C object per machine. All
engines call the same kernel with the same input and chunk boundaries. The
baseline includes both OpenMP `parallel for` and a persistent OpenMP region.
Linux uses GCC/libgomp 13.3.0. macOS uses Apple Clang 21 and LLVM libomp 19.1.5.
Linux CPUs are fixed and placement is verified. macOS data uses system
placement, including the QoS-clamped runs.

The principal matrix uses six lanes, seven process rounds, and eleven
measured serial/parallel pairs per process after warmup. Tables show the
median of the process medians. The p90 column is the median of the per-process
p90s. Hot batches measure throughput per call. The single-call rows time
each invocation separately. The gap rows insert 50 ms before each timed
interval and measure process CPU consumption during that gap.

Admission and scope exit are outside the hot timings. The samples include
admission time separately. The OpenMP runtime is warmed before measurement,
and the parz pool already has its background threads.

## 64K scan

Each timing cell shows `serial_ns / parallel_ns / speedup`. The checksum is
`2147450880`. The rightmost column counts paired process rounds where parz
took less time than the persistent OpenMP region.

| Device | Wait policy | parz pool | parz team | OpenMP parallel for | OpenMP region | Team wins |
|---|---|---:|---:|---:|---:|---:|
| i9-13900K | ACTIVE | 4,375 / 5,048 / 0.87× | 4,443 / 1,323 / 3.36× | 4,383 / 1,545 / 2.84× | 4,405 / 1,379 / 3.19× | 7/7 |
| i9-13900K | PASSIVE | 4,714 / 5,106 / 0.92× | 4,722 / 3,882 / 1.22× | 4,706 / 5,378 / 0.88× | 4,719 / 5,198 / 0.91× | 7/7 |
| Jetson AGX Thor | ACTIVE | 25,591 / 20,392 / 1.25× | 25,689 / 4,897 / 5.25× | 25,824 / 6,285 / 4.11× | 25,781 / 5,806 / 4.44× | 7/7 |
| Jetson AGX Thor | PASSIVE | 25,504 / 20,096 / 1.27× | 28,079 / 15,532 / 1.81× | 28,359 / 26,732 / 1.06× | 27,845 / 24,614 / 1.13× | 7/7 |
| Apple M5 Pro | ACTIVE | 3,906 / 16,345 / 0.24× | 3,908 / 1,190 / 3.28× | 3,930 / 3,210 / 1.22× | 3,906 / 2,348 / 1.66× | 7/7 |
| Apple M5 Pro | PASSIVE | 3,902 / 15,493 / 0.25× | 3,901 / 14,939 / 0.26× | 3,902 / 55,425 / 0.07× | 3,904 / 40,105 / 0.10× | 7/7 |

Single-invocation measurements within warmed active scopes use the same
input. Times are in ns.

| Device | Pool median | Team median | Team p90 | OpenMP region median | OpenMP region p90 |
|---|---:|---:|---:|---:|---:|
| i9-13900K | 5,637 | 1,216 | 1,370 | 1,257 | 1,398 |
| Jetson AGX Thor | 19,833 | 4,936 | 5,148 | 5,815 | 6,093 |
| Apple M5 Pro | 15,209 | 1,250 | 1,333 | 2,542 | 2,625 |

## Inter-call gaps

Each latency cell shows median / p90 in µs. The CPU columns show process
CPU time in ms accumulated while the leader waits about 50 ms before the
call. Active polling occupies approximately five cores at this team size.

| Device | Wait policy | Pool latency | Team latency | OpenMP region latency | Team idle CPU | OpenMP region idle CPU |
|---|---|---:|---:|---:|---:|---:|
| i9-13900K | ACTIVE | 25.46 / 29.84 | 9.08 / 11.09 | 9.03 / 12.63 | 250.007 | 250.006 |
| i9-13900K | PASSIVE | 26.77 / 38.84 | 153.21 / 223.61 | 168.24 / 201.17 | 0.034 | 0.035 |
| Jetson AGX Thor | ACTIVE | 28.85 / 44.40 | 8.55 / 9.22 | 10.42 / 11.29 | 255.833 | 257.552 |
| Jetson AGX Thor | PASSIVE | 28.21 / 31.26 | 30.02 / 1918.81 | 34.33 / 77.19 | 0.008 | 0.011 |
| Apple M5 Pro | ACTIVE | 27.04 / 43.21 | 5.08 / 8.42 | 8.29 / 20.29 | 263.666 | 266.138 |
| Apple M5 Pro | PASSIVE | 29.12 / 43.79 | 40.88 / 48.00 | 53.83 / 75.00 | 0.009 | 0.026 |

## Topology and QoS

The table gives active-team median dispatch time in ns for parz / OpenMP
persistent region. Each topology sweep uses five process rounds. The
main six-lane rows use seven.

| Device | Placement or QoS | Lanes | 4K hot | 64K hot |
|---|---|---:|---:|---:|
| i9-13900K | P cores 2,4,6,8,10,12 | 6 | 407 / 602 | 1,323 / 1,379 |
| i9-13900K | E cores 24,25,26,27,28,29 | 6 | 455 / 706 | 2,356 / 2,624 |
| i9-13900K | SMT pairs 2,3,4,5,6,7 | 6 | 412 / 448 | 1,726 / 1,701 |
| Jetson AGX Thor | fixed CPUs 6,7 | 2 | 1,243 / 1,430 | 13,142 / 13,456 |
| Jetson AGX Thor | fixed CPUs 4,5,6,7 | 4 | 1,048 / 1,536 | 6,919 / 7,623 |
| Jetson AGX Thor | fixed CPUs 2,3,4,5,6,7 | 6 | 1,097 / 1,936 | 4,897 / 5,806 |
| Jetson AGX Thor | fixed CPUs 0,1,2,3,4,5,6,7 | 8 | 949 / 1,866 | 3,848 / 5,040 |
| Apple M5 Pro | system QoS | 2 | 324 / 611 | 2,133 / 2,361 |
| Apple M5 Pro | system QoS | 4 | 222 / 991 | 1,151 / 1,546 |
| Apple M5 Pro | system QoS | 6 | 469 / 1,682 | 1,190 / 2,348 |
| Apple M5 Pro | system QoS | 8 | 477 / 2,202 | 973 / 2,973 |
| Apple M5 Pro | system QoS | 12 | 578 / 2,721 | 932 / 3,387 |
| Apple M5 Pro | utility clamp | 6 | 269 / 898 | 1,786 / 2,314 |

## Veyra and imx

Veyra measures its existing forward and adjoint BSR products on identical
synthetic matrices, including correction buffers. The OpenMP column uses
active static `parallel for` with the Veyra lane callback. The trace uses
a temporary copy of the downstream source. [Fixture](veyra/README.md)

| Device | Block rows | Team timing | OpenMP timing | Team p90 ns | OpenMP p90 ns |
|---|---:|---:|---:|---:|---:|
| i9-13900K | 96 | 62,960 / 7,017 / 8.97× | 63,289 / 8,310 / 7.62× | 7,184 | 8,580 |
| i9-13900K | 384 | 197,248 / 25,413 / 7.76× | 197,370 / 26,290 / 7.51× | 26,304 | 27,053 |
| Jetson AGX Thor | 96 | 140,240 / 13,652 / 10.27× | 139,932 / 14,818 / 9.44× | 20,164 | 26,260 |
| Jetson AGX Thor | 384 | 567,793 / 42,794 / 13.27× | 567,782 / 44,148 / 12.86× | 245,499 | 359,734 |
| Apple M5 Pro | 96 | 36,479 / 5,817 / 6.27× | 45,052 / 8,875 / 5.08× | 6,958 | 11,015 |
| Apple M5 Pro | 384 | 181,041 / 18,145 / 9.98× | 158,729 / 20,895 / 7.60× | 21,354 | 23,843 |

The imx WebP test at `7c63f2d` compares the encoded bytes for serial and
parallel conversion of a 2048×2048 RGBA frame. The focused macOS
ReleaseSafe run passed 32 tests.

## Performance limits observed

With six lanes and active waiting, team admission for the 64K hot case
took 15.2 µs on the i9, 28.5 µs on Jetson, and 38.9 µs on M5 Pro.
The warmed OpenMP regions took 1.0, 2.3, and 3.1 µs respectively.
Use a scope to amortize admission across repeated calls. The pool remains
available for sporadic calls and capacity sharing. The flat-only benchmark
uses an owned caller and disables the recursive heartbeat in both parz modes.

The final active team is within 5% of the faster OpenMP mode on 16M scans
and the 1M compute case on all devices. Jetson's passive compute and skew
medians are 7.3% and 20.8% above the faster OpenMP mode. The passive 50 ms
gap also has a 1.92 ms team p90 on that host. The ordinary pool has a
31.26 µs p90 on the same gap. On the i9 SMT set, the persistent OpenMP
region takes 1,701 ns for the 64K hot scan and the parz team takes 1,726 ns.
On the physical P cores the parz team takes 1,323 ns.

The optimized scope keeps the published command with its generation and
stores small static fold values beside each completion. The trials preserve
individual samples for the accepted layout. Two passive-wait candidates
were withdrawn after interleaved measurements. Conditional futex wakeups
slowed the i9 64K median from 3,635 to 3,698 ns. An aggregate completion
counter slowed the M5 Pro 64K median from 19,343 to 22,739 ns.
[Trial patches and runner](trials/)

## Correctness and regression gates

The scheduler revision is `0489af0`. Both Linux hosts passed 146 tests each
in Debug and ReleaseSafe and 142 root tests under ThreadSanitizer. macOS
passed 139 tests in each native build with seven skips. The single-threaded
macOS build passed 97 tests with 43 skips. The macOS Zig 0.16 TSan runtime
terminates before test execution with SIGSEGV, including in a minimal
standalone test.

The Windows x86_64 GNU and ordinary WASI test builds passed. A
single-threaded WASI executable ran a scoped fold using one lane and checksum
8128. The packaged fold example printed `total=33550336`.

| Thousand-node tree | Serial ns | Parallel ns | Median paired speedup |
|---|---:|---:|---:|
| Linux x86_64, fixed CPUs | 1,091 | 1,100 | 0.991× |
| Linux aarch64, fixed CPUs | 1,324 | 1,361 | 0.974× |
| macOS arm64, system placement | 917 | 1,000 | 0.917× |

The multi-caller comparison uses the ordinary pool at `2506d7b` as its
baseline and tests one, two, and four callers. On Jetson the first final
run flagged 7.14% higher one-caller elapsed time. A nine-round retest on
the same CPUs measured +0.21% with one caller and −0.38% with two.
The identical-binary control measured +0.12% and −0.04% respectively.
The retest's per-call p95 was 61.34 / 62.98 µs (candidate / baseline)
with one caller and 100.23 / 98.63 µs with two. The initial run and both
controls are included in the raw records.

## Raw records

- [Linux x86_64](x86_64.json.gz)
- [Linux aarch64](aarch64.json.gz)
- [macOS arm64](macos-arm64.json.gz)
- [Interleaved optimization trials](trials/samples.json.gz)
