# Scoped admission, narrow dispatch, and waiting costs

The ordinary pool and scoped-team baseline is `7f1b50d`. The capacity
change is `2292256`. The scope changes add single-waiter wakeup for
two-lane passive rounds and bounded polling with caller participation
after a park. Passive waiting is the default.

The [fixtures](fixtures/) check each result, alternate serial and
parallel timing order, and reverse the process order on alternate
trials. The common C kernel uses GCC/libgomp on Linux and Clang/libomp
on macOS. Native Zig builds use 0.16.0 ReleaseFast. Linux runs pin
one logical CPU per physical core. macOS uses system placement.
Tables report the median of process medians. The p90 columns report
the median of the per-process p90s.

## Busy admission

A six-lane pool holds one worker on another caller. The scope
requests six lanes and folds 4,096 integers. The checksum is
`8386560`. The table compares the original and capacity-bounded
admission implementations over nine process pairs and thirteen samples
per process. Times are in µs and include thread scheduling.

| Device | Admission before → after | Scope before → after | Scope wins |
|---|---:|---:|---:|
| i9-13900K | 2061.22 → 7.47 | 2077.48 → 17.98 | 9/9 |
| Jetson AGX Thor | 2072.16 → 16.55 | 2095.96 → 37.68 | 9/9 |
| Apple M5 Pro | 2259.12 → 16.00 | 2279.88 → 46.08 | 9/9 |

The candidate admitted five lanes in all 117 samples on each device.
The baseline also admitted five in 115 of the 117 i9 samples and in
all samples on the other two devices.
The final macOS retest used 21 process pairs. With an uncontended pool
both revisions admitted all six lanes in all 273 samples per policy.
The back-to-back active scope took 26.71 → 25.75 µs and the passive
scope took 46.38 → 34.58 µs, including the two-lane fold and shutdown.

## Narrow rounds

The same admitted six-lane team runs a capped two-lane static scan.
Both implementations use the same 4K input and chunks. The new
publication uses one wake and one background completion. The wide
round controls use the same binaries. Each timing cell shows
`serial_ns / parallel_ns / speedup`.

| Device | Two-lane passive before | Two-lane passive after | Pair wins | Full 64K active before | Full 64K active after |
|---|---:|---:|---:|---:|---:|
| i9-13900K | 190 / 3,429 / 0.06× | 190 / 3,012 / 0.06× | 8/9 | 4,323 / 1,280 / 3.38× | 4,324 / 1,290 / 3.35× |
| Jetson AGX Thor | 1,555 / 12,821 / 0.12× | 1,556 / 8,508 / 0.18× | 9/9 | 25,851 / 4,870 / 5.31× | 25,900 / 4,856 / 5.33× |
| Apple M5 Pro | 233 / 15,109 / 0.02× | 232 / 4,167 / 0.06× | 9/9 | 4,368 / 1,133 / 3.86× | 3,906 / 1,203 / 3.25× |

The all-ticket prototype improved the three-lane Jetson case, while
an early i9 run increased its median from 3,052 to 3,486 ns. The
adopted implementation wakes one waiter for a two-lane round and uses
fixed worker indices in wider rounds. It skips nonparticipating
completion slots at every width. A direct retest of the combined
implementation won the two-lane case in 9/9 i9, 8/9 Jetson, and
9/9 macOS process pairs.

One direct macOS comparison measured 1.138 → 1.267 µs for the
active 64K full-width round. In a 21-pair confirmation with system
placement, it measured 1.187 → 1.243 µs with 11/21 candidate wins
and p90 of 1.425 → 1.305 µs. With the utility QoS clamp the median
was 1.276 → 1.296 µs. The report archives the identical-binary
control and the outlined publication candidate. That candidate
increased the adaptive 64K median on macOS from 2.368 to 3.223 µs.

## Persistent OpenMP

Both six-lane regions call the same native kernel with identical
partitions. Active-policy hot batches use 128 invocations for 4K and
24 for 64K per sample. Checksums are `8386560` and `2147450880`.

| Device | Input | parz team timing | OpenMP region timing | parz paired wins |
|---|---:|---:|---:|---:|
| i9-13900K | 4K | 187 / 422 / 0.44× | 189 / 618 / 0.31× | 9/9 |
| i9-13900K | 64K | 4,227 / 1,110 / 3.81× | 4,228 / 1,230 / 3.44× | 9/9 |
| Jetson AGX Thor | 4K | 1,555 / 987 / 1.58× | 1,555 / 1,668 / 0.93× | 9/9 |
| Jetson AGX Thor | 64K | 25,650 / 4,875 / 5.26× | 25,817 / 5,610 / 4.60× | 9/9 |
| Apple M5 Pro | 4K | 234 / 217 / 1.08× | 235 / 1,206 / 0.19× | 9/9 |
| Apple M5 Pro | 64K | 3,927 / 840 / 4.67× | 3,904 / 1,394 / 2.80× | 8/9 |

The persistent runtime and parz are within 2% of each other on the
active 16M scan on all three devices. In passive 1M compute, OpenMP
is faster on i9 and Jetson. The raw records also include the ordinary
pool and the OpenMP `parallel for` baseline.

## Waiting between rounds

The 64K scan inserts a 50 ms gap before every timed invocation. Call
latencies are median / p90 in µs. CPU time is total process time, in
ms, during a gap immediately following a parallel invocation. Active
CPU time comes from the active matrix run on the same device. The
other policies share the same binary and
alternate process order.

| Device | Passive call | Adaptive call | Persistent OpenMP passive call | Adaptive idle CPU | Active idle CPU |
|---|---:|---:|---:|---:|---:|
| i9-13900K | 157.39 / 195.95 | 22.56 / 34.91 | 156.57 / 188.89 | 0.275 | 250.0 |
| Jetson AGX Thor | 31.46 / 134.69 | 33.66 / 36.40 | 41.03 / 658.21 | 0.379 | 249.9 |
| Apple M5 Pro | 33.25 / 44.96 | 15.58 / 22.96 | 50.62 / 66.00 | 0.224 | 265.4 |

In a separate, quieter Jetson trial the 50 ms passive and adaptive
p90s were 26.43 and 23.28 µs. The matched final run in the table has a
larger tail spread, and its adaptive median is 2.19 µs higher.

In the polling-only trial, late worker starts extended the leader's
wait. The adopted protocol lets the leader claim and run available
slots and wait for the slots already started by workers.

On Jetson, reducing the Arm spin budget from 4,096 to 512 lowered
the process CPU time after a 1 ms gap from 332 to 65 µs. The 64K hot
p90 increased from 5.71 to 7.54 µs. The measured 50 ms p90 changed
from 25.25 to 26.31 µs. The adopted budget favors hot latency.

## Veyra forward and adjoint BSR products

The [Veyra fixture](fixtures/#veyra) uses the downstream library's
kernels and both correction buffers. It checks all four buffers byte
for byte and verifies their hash after each timed sample. The six-lane
hot rows compare active parz scopes with active static OpenMP using
the same downstream lane callback in OpenMP `parallel for`.

| Device | Block rows | parz team timing | OpenMP timing | parz paired wins |
|---|---:|---:|---:|---:|
| i9-13900K | 96 | 49,617 / 8,177 / 6.07× | 49,484 / 9,227 / 5.36× | 9/9 |
| i9-13900K | 384 | 207,165 / 28,109 / 7.37× | 204,395 / 28,749 / 7.11× | 6/9 |
| Jetson AGX Thor | 96 | 139,652 / 13,195 / 10.58× | 139,636 / 14,585 / 9.57× | 9/9 |
| Jetson AGX Thor | 384 | 557,992 / 42,273 / 13.20× | 557,536 / 43,833 / 12.72× | 9/9 |
| Apple M5 Pro | 96 | 33,666 / 3,427 / 9.82× | 33,697 / 4,130 / 8.16× | 7/9 |
| Apple M5 Pro | 384 | 135,083 / 10,541 / 12.82× | 135,458 / 11,416 / 11.87× | 7/9 |

The 5 ms gap Veyra retest reduced the adaptive median versus the
passive scope on all three devices. The ordinary pool was faster
on the i9. On M5 Pro the adaptive p90 was 109.58 µs and the passive
p90 was 96.96 µs. The active scope used roughly 20–30 ms of process
CPU during each 5 ms gap.

## Correctness and ordinary pool gates

The scope tests cover zero workers, deterministic reduction and error
order across worker counts, alternating round widths, generation
wrap, and an owner that runs every slot after a parked wake. Both
Linux hosts passed 148 Debug and ReleaseSafe tests and 144 root
ThreadSanitizer tests. macOS passed 141 tests in each native build
with seven skips. The Zig 0.16 macOS TSan executable terminates at
startup with SIGSEGV, also reproduced with a trivial control.

The single-threaded root run passed 98 tests with 44 skips. Windows
x86_64 GNU and single-threaded WASI builds succeeded. Executing a
WASI scoped fold verified one lane and checksum 8128. The imx
WebP build at `7c63f2d` passed 338 tests with 21 skips against
the current parz checkout.

| Thousand-node tree | Serial ns | Parallel ns | Paired speedup |
|---|---:|---:|---:|
| i9-13900K | 1,134 | 1,149 | 0.987× |
| Jetson AGX Thor | 1,352 | 1,371 | 0.981× |
| Apple M5 Pro | 875 | 875 | 1.000× |

Early admission layouts exceeded the 5% ordinary-path threshold
in individual runs. An identical-binary i9 control also reported a
5.02% shift on the small tree. The final free-list layout and
admission-only ready-list scan passed the ordinary cases on both
Linux hosts. The largest increase across the final measured ordinary
cases was 2.07%.

## Raw data

- [Linux x86_64](i9.json.gz)
- [Linux aarch64](thor.json.gz)
- [macOS arm64](macos.json.gz)
- [Fixture instructions](fixtures/)
- [Trial patches](trials/)
