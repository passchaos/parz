# Wake fanout for fixed spans after idle

The baseline is cb77d3b. An on-demand adaptive round starts with a
single notification when it has no matching observation. On Linux,
the scope owner samples its fixed span when there are no enrolled
workers and the round has two to eight background slots. The owner
can wake those slots in a single count-limited futex call on a later
round with the same callback, input count, chunk count, and width if
the sampled span took at least 2.5 µs. The sample refreshes every
eight matching cold rounds. The reservation owner holds the observation.
The workers claim the same ordered result slots and use their own
contexts.

## Phase diagnostics

Each diagnostic case recorded twelve processes per engine and eleven
checked rounds per process. The probe records the reservation,
publication, initial wake, first return from the futex wait, relay,
each checked native callback, and scope exit. The diagnostic binary
touches the pages of its trace buffers before timing. The original
i9 trace charged about 2 µs of first-write work to the reservation.
The first M5 Pro pass also exposed equal adjacent timestamps in the
4K kernel. The parser accepts those timestamps and checks the exact
partitions.

The following medians come from the 64K scan after 1 ms idle, in µs.

| Device | Reserve | Publish | First futex return | First background callback | Relay | Close |
|---|---:|---:|---:|---:|---:|---:|
| i9-13900K | 0.170 | 0.076 | 8.576 | 11.569 | 2.200 | 0.080 |
| Jetson AGX Thor | 0.315 | 0.195 | 10.880 | 18.158 | 6.315 | 0.260 |
| M5 Pro | 0.208 | 0.041 | 6.625 | 10.416 | 2.958 | 0.083 |

The first futex return and first background callback are measured
from the start of the sample. The other columns record the duration
of their phase. Medians are independent since some rounds finish on
the caller. In the initial uninstrumented i9 comparison after 1 ms
idle, the two copies of the baseline measured 13.996 and 15.251 µs.
Rayon measured 14.866 µs. The resident versions measured 16.296,
15.989, and 13.641 µs respectively.

## Wake policies screened

The first screen compared one, two, or all initial wakes with no
relay, a two-worker notification with the relay, and a relay after
the first worker's callback. Waking all at once shortened the 64K
single-round median from 16.019 to 12.665 µs on i9 and from 17.380
to 15.464 µs on Thor. The respective 4K medians increased from
4.762 to 6.480 µs and from 3.722 to 7.950 µs. On M5 Pro, the 4K
median increased from 1.792 to 5.105 µs.

Deferring the relay until the first callback returned raised the
skewed 64K time by more than 2× in the paired comparisons on all
three hosts. In a dynamic round, that callback can keep claiming
chunks until it drains the cursor.

The second screen compared suppressing the relay when the owner
reaches the tail, an owner-triggered wake after a long span, and
sampling every eligible round. Sampling every round reduced the
paired 64K single-round time by 9.1% on i9 and 22.6% on Thor. It
increased the corresponding i9 4K time by 10.0%. The final version
reuses the observation between samples.
[Prototype and probe scripts](experiments.tar.gz)

## Fixed-input comparisons

Six lanes run the same native kernel object per device. Linux
uses CPUs 2,4,6,8,10,12 on i9 and 1,3,5,7,9,13 on Thor. M5 Pro
uses system placement. Each process alternates checked serial and
parallel samples. Process order rotates and reverses, including
an identical-binary baseline control. The primary run uses 20
processes per engine with eleven recorded pairs per process.

Each cell gives serial_ns / parallel_ns / speedup.

| Device | Scan after 1 ms | Baseline | Parz | OpenMP | Rayon |
| --- | --- | ---: | ---: | ---: | ---: |
| i9-13900K | 4K, one round | 1,013.5 / 2,611.5 / 0.388× | 1,290.5 / 2,319 / 0.556× | 1,366.5 / 14,685 / 0.093× | 1,325.5 / 4,810.5 / 0.276× |
| Jetson AGX Thor | 4K, one round | 1,634.5 / 3,754.5 / 0.435× | 1,639.5 / 3,893 / 0.421× | 1,621 / 17,218 / 0.094× | 1,621 / 14,440 / 0.112× |
| M5 Pro | 4K, one round | 666 / 3,437 / 0.194× | 646 / 3,395.5 / 0.190× | 729.5 / 63,542 / 0.011× | 666.5 / 5,604.5 / 0.119× |
| i9-13900K | 16K, one round | 10,899.5 / 12,837.5 / 0.849× | 10,229 / 10,518 / 0.973× | 11,457 / 21,222.5 / 0.540× | 10,512 / 13,867 / 0.758× |
| Jetson AGX Thor | 16K, one round | 6,357 / 10,103 / 0.629× | 6,352.5 / 9,936 / 0.639× | 6,500.5 / 17,865.5 / 0.364× | 6,361 / 16,143.5 / 0.394× |
| M5 Pro | 16K, one round | 1,604.5 / 4,188 / 0.383× | 1,604.5 / 3,771 / 0.425× | 1,604 / 59,833.5 / 0.027× | 1,542 / 6,812.5 / 0.226× |
| i9-13900K | 64K, one round | 25,368 / 17,515.5 / 1.448× | 20,477 / 16,037.5 / 1.277× | 24,138.5 / 23,000 / 1.050× | 25,733 / 17,476.5 / 1.472× |
| Jetson AGX Thor | 64K, one round | 27,459 / 16,241.5 / 1.691× | 28,736.5 / 14,097.5 / 2.038× | 31,283.5 / 21,158 / 1.479× | 29,848.5 / 19,066 / 1.566× |
| M5 Pro | 64K, one round | 5,396 / 8,104 / 0.666× | 5,541.5 / 8,062 / 0.687× | 5,521 / 55,833 / 0.099× | 5,417 / 17,167 / 0.316× |
| i9-13900K | 64K, resident | 22,889.5 / 18,785.5 / 1.218× | 20,637.5 / 18,014 / 1.146× | 21,481 / 22,309.5 / 0.963× | 21,914.5 / 18,611 / 1.178× |
| Jetson AGX Thor | 64K, resident | 27,714 / 15,468.5 / 1.792× | 28,496.5 / 13,325 / 2.139× | 31,704.5 / 19,968.5 / 1.588× | 29,580 / 18,981.5 / 1.558× |
| M5 Pro | 64K, resident | 5,771 / 8,208.5 / 0.703× | 5,812.5 / 8,833.5 / 0.658× | 5,854 / 43,479 / 0.135× | 5,958 / 27,604 / 0.216× |
| i9-13900K | 64K, eight rounds | 144,554 / 43,448.5 / 3.327× | 143,504 / 46,517 / 3.085× | 156,594.5 / 121,195.5 / 1.292× | 144,747 / 57,295.5 / 2.526× |
| Jetson AGX Thor | 64K, eight rounds | 212,691.5 / 51,890 / 4.099× | 210,432 / 50,636.5 / 4.156× | 224,955 / 222,316.5 / 1.012× | 207,700.5 / 81,753 / 2.541× |
| M5 Pro | 64K, eight rounds | 32,833 / 27,687.5 / 1.186× | 32,750 / 27,896 / 1.174× | 32,812.5 / 601,187.5 / 0.055× | 32,812.5 / 88,187.5 / 0.372× |

## Replication and remaining variation

On i9, the original-placement repeat measured 15.992 µs for parz,
24.739 µs for OpenMP, and 17.616 µs for Rayon on the 64K single
round after 1 ms idle. On CPUs 2,4,6,10,12,14, those medians were
17.842, 26.750, and 21.111 µs. The candidate's paired change from
the baseline was −20.9% and −18.8% in the respective repeats. The
duplicates changed by +0.1% and −1.0%. After a 50 ms gap, i9
measured 33.929 µs for parz, 78.803 µs for OpenMP, and 44.529 µs
for Rayon in the eight-process comparison.

In the original-placement repeat, median process CPU time in the
1 ms gap immediately following a parallel sample rose from
120.660 µs to 154.257 µs. The identical-binary control recorded
127.582 µs and Rayon 71.046 µs. This measurement selects the
gaps that follow a preceding parallel pass.

The Thor repeat measured 16.477 µs for parz, 28.853 µs for OpenMP,
and 21.792 µs for Rayon. Its 64K single-round p90 moved from
24.608 µs to 18.190 µs. The eight-round median fell from 52.149 µs
to 51.089 µs, and its p90 rose from 64.654 µs to 78.303 µs. The
identical-binary eight-round p90 was 67.113 µs and Rayon's was
85.521 µs. The p90 values are medians of process p90s. The Thor repeat
used 350.524 µs of process CPU time in the gap following a parallel
sample, compared with 289.343 µs for the baseline and 285.083 µs for
its duplicate. Thor's 50 ms gap comparison measured 28.889 µs for
parz, 46.802 µs for OpenMP, and 40.159 µs for Rayon.

The eager 64K eight-round control on Thor measured 60.777 µs for
parz and 51.516 µs for OpenMP. Its paired changes to the baseline
were −0.9% for the candidate and −1.6% for the duplicate.

M5 Pro's primary 64K result was 8.062 µs for parz and 17.167 µs for
Rayon. The next run measured 17.000 and 13.084 µs. That repeat's
two copies of the old parz binary measured 15.979 and 16.209 µs.
Rayon also led that repeat's 4K row, then dropped behind parz in
the separate 4K control. That control also put the candidate's
eager 4K paired change at +0.7% and the duplicate at +0.6%.
The archive retains both orders and
their sample distributions.

## Correctness and ordinary-pool gates

Both Linux hosts passed 157 tests in Debug and ReleaseSafe, and 153
root tests under ThreadSanitizer. M5 Pro passed 149 tests in both
build modes with eight skips. The root and empty-test ThreadSanitizer
processes both received SIGSEGV at startup on M5 Pro. Its
single-threaded root run passed 101 tests with 50 skips. The
ReleaseSafe WASI and Windows x86-64 GNU artifacts compiled.

The wake observation test exercises a matching partition, timed
refresh, and a different chunk count. It checks that the caller
runs each slot once when the workers claim none. The scoped-team tests
exercise ordered reductions and error selection with zero to four
background workers and repeated widths.

The i9 ordinary first scan increased 6.09% in the initial gate.
The 18-triplet repeat measured −5.4% for the candidate and −0.6%
for the identical-binary control in paired time. The 1,000-node
tree passed its parity gate with the following candidate medians of
serial_ns / parallel_ns / speedup.

- i9-13900K measured 1,618 / 1,648 / 0.965×.
- Jetson AGX Thor measured 1,342 / 1,361 / 0.986×.
- M5 Pro measured 875 / 875 / 1.000×.

## Replay

Extract the experiment archive beside source copies named base
and final. Link the baseline, candidate, and Rayon to the same native
kernel object on the device.
[Native kernel build instructions](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)

```sh
sh build-native.sh "$ZIG" base base-bin "$NATIVE_OBJECT" "$RAYON" "$CPUS"
sh qualify.sh "$ZIG" "$PWD/base-bin" "$NATIVE_OBJECT" "$RAYON" "$CPUS"
sh repeat.sh "$PWD/base-bin" "$RAYON" "$CPUS" repeat
```

Use an empty CPU list on macOS. Set PARZ_OPENMP_LIB_DIR if libomp
is outside the Homebrew prefix. The prototype generators read base.
For the phase diagnostics, copy the baseline sources to probe, run
instrument.py and prefault.py, then run profile.sh with the Zig path
and CPU list. Set PARZ_OPENMP_ROOT to the libomp installation
prefix for profiling on macOS.

- [i9 raw timing, traces, and tests](i9.json.gz)
- [Thor raw timing, traces, and tests](thor.json.gz)
- [M5 Pro raw timing, traces, and tests](macos.json.gz)
