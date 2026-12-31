# Fixed-span dispatch on the caller after idle

The baseline is `3d83c05`. On macOS, an on-demand adaptive team can keep a
fixed-span round on the caller when it has observed a short owner span for
the same callback, input size, partition, and lane width. A new or expired
observation comes from a published round. The caller starts at the highest
slot and publishes the remaining low slots if the measured work exceeds
its budget and at least two slots remain. The result slots and their consumption order follow the
original partition.

The local work budget is 16 µs, scaled by the fraction of slots executed.
Cold starts less than 200 µs apart use the published path. When this
happens with a matching observation, the owner gives subsequent matching
cold rounds a 32-decision grace period to start workers for a burst.
The observation refreshes every eight matching cold rounds. The worker
presence check bypasses the clock when workers are already polling.

## Callback ownership

Each M5 Pro trace recorded 12 processes and 11 checked rounds per process
after 1 ms idle. The probe warmed its trace buffers and checked each
callback's input span, thread identity, and timestamps. The 4K scan ran
all six slots on the caller in 132 of 132 rounds. The 64K scan ran five
slots on the caller and one on a worker in 116 of 132 rounds.
The worker's first callback started 6.792 µs from scope entry at the
median of the rounds with worker participation. The five-slot caller
rounds took 9.604 µs at the median, compared with 7.730 µs for the
all-caller rounds. These split trace medians describe worker
participation within the baseline.

## Strategies screened

The first screen used 14 processes per engine and per variant. M5 Pro's
4,000 and 8,000 ns prefix variants increased the paired 16K compute
time by 41.4% and 41.9%. A version that cached heavy shapes recovered the
compute path and increased repeated hot 64K time by 37.4%.
The diagnostic that ran every empty-team fixed round on the caller
increased the same compute time to 2.965× baseline.

The common Linux prefix reduced paired cold 4K time by 31.6% on i9
and 44.6% on Thor. Cold 64K increased by 56.5% and 51.3%.
The 16K compute increases were 79.6% and 85.0%.

The second M5 Pro screen added a 200 µs gap check and a remembered
cheap or expensive span. The variant with the 16 µs local budget
reduced paired cold 64K time by 18.3%. The eight-round batch still
increased by 18.9%. Tracking short gaps on a matching observation
brought the eight-round result within −1.4% of baseline while retaining
a 22.5% cold 64K reduction in the third screen. Each screen retains the
identical-binary control and all process samples.
[Prototype generators and probe sources](experiments.tar.gz)

## Paired measurements

The six lanes on M5 Pro use system placement. i9 uses CPUs
`2,4,6,8,10,12` and Thor uses `1,3,5,7,9,13`. Each device uses the
same native kernel object for parz, OpenMP, and Rayon. The runner
alternates serial and parallel samples within each process, checks the
checksum, then rotates and reverses process order for the next trial.
OpenMP uses passive wait in the adaptive rows and active wait in the
eager row. Rayon participates on the calling thread.

The main M5 Pro run has 20 processes per engine, with 11 recorded
pairs per process. Each entry is `serial_ns / parallel_ns / speedup`.

| Case | Baseline | Parz | OpenMP | Rayon |
| --- | ---: | ---: | ---: | ---: |
| 4K scan, one round after 1 ms | 916 / 4,520.5 / 0.203× | 979 / 3,062.5 / 0.320× | 1,083 / 67,542 / 0.016× | 958 / 7,791.5 / 0.123× |
| 64K scan, one round after 1 ms | 7,916.5 / 13,541.5 / 0.585× | 7,854.5 / 11,771 / 0.667× | 8,229.5 / 70,854.5 / 0.116× | 7,792 / 33,896 / 0.230× |
| 64K scan, resident after 1 ms | 7,208.5 / 11,520.5 / 0.626× | 7,395.5 / 10,645.5 / 0.695× | 7,770.5 / 42,999.5 / 0.181× | 7,479 / 29,729.5 / 0.252× |
| 64K scan, eight rounds after 1 ms | 41,583 / 39,375 / 1.056× | 41,583 / 40,145.5 / 1.036× | 41,188 / 855,021 / 0.048× | 40,896 / 136,020.5 / 0.301× |
| 16K scan, one round after 1 ms | 2,416.5 / 7,854.5 / 0.308× | 2,437.5 / 5,791 / 0.421× | 2,791.5 / 77,645.5 / 0.036× | 2,312 / 10,249.5 / 0.226× |
| 256K scan, one round after 1 ms | 29,249.5 / 29,312.5 / 0.998× | 29,896 / 29,437.5 / 1.016× | 29,354.5 / 79,000 / 0.372× | 29,188 / 43,666.5 / 0.668× |
| 16K compute, one round after 1 ms | 1,086,875 / 283,083 / 3.839× | 1,089,833.5 / 268,562.5 / 4.058× | 1,090,229.5 / 310,354 / 3.513× | 1,100,083.5 / 330,312.5 / 3.330× |
| 64K skew, fixed spans | 2,969,270.5 / 2,824,458 / 1.051× | 2,942,187.5 / 2,821,833.5 / 1.043× | 2,952,083.5 / 2,805,479 / 1.052× | 2,967,541.5 / 2,827,916.5 / 1.049× |
| 64K scan, repeated adaptive scopes | 4,270.5 / 1,800 / 2.373× | 4,167.5 / 1,802.5 / 2.312× | 4,324 / 63,226.5 / 0.068× | 4,311 / 4,996 / 0.863× |
| 4K scan, repeated eager scopes | 249 / 761.5 / 0.327× | 249 / 744 / 0.335× | 249 / 2,481.5 / 0.100× | 249 / 1,412 / 0.176× |

The paired time for the 4K scan fell 33.4% in the main run and 43.5% in
the 24-process repeat. The 64K single-round time fell 9.1% and 12.4%.
The identical-binary control changed by +3.6% and +3.2% for 4K, and
−4.8% and −2.3% for 64K. The median of the process p90s for the 64K
single round moved from 15.896 to 15.292 µs in the main run and from
13.875 to 12.854 µs in the repeat.

The eight-round paired changes were −1.7% and +1.2%. The hot 64K
paired changes were −2.8% and +0.3%. The first production rewrite
raised hot time by 11.0% and 12.2% in two runs. The outlined and
token-reuse builds changed the 128-repeat hot row by
+10.2% and +10.1% in the same 20-process comparison. The retained
build has the same Mach-O text hash as the selected burst prototype.
The fixed-span skew control still favors OpenMP by 16.4 µs at the
parallel median.

After 50 ms idle, parz measured 1,167 / 3,541.5 / 0.330× for
4K and 7,875 / 12,562.5 / 0.627× for 64K. The 4K paired change
was −31.4%, with +6.1% for the same-binary control. The respective
64K changes were −5.0% and −2.3%. This comparison used 10 processes
per engine.

## Correctness and 1,000-node tree

The macOS build passed 150 tests with eight skips in Debug and
ReleaseSafe. The Linux builds passed 157 tests with one skip in both
modes. The macOS test controls the clock and checks scope dispatch
across two through six logical lanes, including a sampled span, a
round wholly executed on the caller, a short-gap restart, and a round
that publishes the unexecuted slots. The existing ordered reduction
and error selection test exercises zero through four background workers.

Both Linux devices passed 153 root tests under ThreadSanitizer, with
one skip. On macOS the ThreadSanitizer build of the root suite and the
empty-test control received SIGSEGV at startup. The macOS
single-threaded suite passed 101 tests with 51 skips. ReleaseSafe WASI
and Windows x86-64 GNU artifacts compiled.

The native comparison executables have matching baseline and candidate
text hashes on both Linux devices. The initial i9 ordinary-pool gate
recorded +5.5% on the million-item loop and +10.1% on the 1,000-node
tree. With 18 interleaved triplets, the paired changes were +0.5%
and +2.4%. The identical-binary control moved by −0.2% and +1.3%.
The ordinary-pool binaries used in the i9 triplets also have matching
text hashes.

Thor's plain microbenchmark initially showed +25.5% by the ratio of
process medians. The median of the matched process ratios was +0.25%,
and the two microbenchmark executables had matching text hashes.
The 18-triplet repeat measured a paired change of −0.07%, with
−0.01% for its identical-binary control.

The 1,000-node recursive gate passed on all three devices. The
candidate medians of `serial_ns / parallel_ns / speedup` were
917 / 958 / 0.959× on M5 Pro, 1,622 / 1,622 / 0.980× in the i9
controlled repeat, and 1,352 / 1,371 / 0.986× on Thor.

## Linux active standby trial

The 262,144-poll trial improved i9 active startup after a 1 ms gap.
On the original CPU mask, the eight-round 64K scan measured
57,001 / 29,430 / 1.937× versus 54,249.5 / 33,052.5 / 1.641× for OpenMP
and 55,765 / 53,484 / 1.043× for Rayon. Its mean process CPU time in
the gaps following parallel work was 5.21 ms, up from 0.40 ms and
close to OpenMP at 5.39 ms. On the alternate mask
`2,4,6,10,12,14`, parz measured 136,049 / 25,726 / 5.288× for the same case.

Thor's initial 64K eight-round screen measured
212,772.5 / 39,690 / 5.361×. Baseline and OpenMP medians were 48,495.5
and 48,519 ns. A timed Arm event-wait prototype measured
211,203 / 39,876 / 5.296× in a separate screen. During the pinned
replication Thor reported Linux load averages of 27.70 and 31.57
on 14 CPUs, and the active eight-round timings moved to milliseconds
even for the baseline duplicate. The archive retains those runs as
evidence under scheduler contention. The standby trial also exposed
a shared-pool dependency: the recursive heartbeat counts parked
workers when deciding whether to offer work, so an extended standby
window can defer that offer. These experiments are recorded with the
cold-round validation.

## Replay and raw records

Prepare source copies named `base` at `3d83c05` and `final` at the commit
containing this report. Include `src`, `bench`, `scripts`, `test`, and the
Zig build files. Extract the experiment archive beside these copies. Link
the compared binaries to the same native kernel object on each device.
[Native build instructions](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)

```sh
sh build-native.sh "$ZIG" base base-bin "$NATIVE_OBJECT" "$RAYON" "$CPUS"
sh verify-caller-first.sh "$ZIG" "$PWD/base-bin" "$NATIVE_OBJECT" "$RAYON" "$CPUS"
```

Pass an empty CPU list on macOS and set `PARZ_OPENMP_LIB_DIR` when libomp
is outside its default path. For the probe, copy `base` to `probe` before
extracting the archive, then run `sh profile-replay.sh "$ZIG" ""`. Set
`PARZ_OPENMP_ROOT` to the libomp installation prefix where applicable.
The prototype generators read `base`. The outlined and inline trials
use the corresponding patch on a copy of that source tree.

- [M5 Pro checksums, sample order, traces, and test results](macos.json.gz)
- [i9-13900K checksums, samples, and test results](i9.json.gz)
- [Jetson AGX Thor checksums, samples, and test results](thor.json.gz)
