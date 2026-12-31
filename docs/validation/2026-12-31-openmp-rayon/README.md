# Flat dispatch against native OpenMP and Rayon

The baseline scheduler is `0526590`. The same-kernel runner is `8f21719`.
Every engine calls the same optimized C object on the same array. Static
cases use the same balanced input spans, and the skewed case gives every
engine the same fine-grained chunks. The runner alternates serial and
parallel within each process and reverses engine order on alternate
process runs. It verifies each result against the serial checksum and
checks agreement across engines before reporting timings.

All runs use six compute lanes. Linux runs pin the caller and workers to
the same physical CPUs per engine. macOS uses system placement. The
OpenMP baseline is native GCC 13.3 libgomp on Linux and LLVM 19.1.5 libomp
on macOS. Rayon uses 1.12.0 with rayon-core 1.13.0. Active OpenMP is used
for the hot baseline. The gap baseline uses adaptive parz, passive
OpenMP, and Rayon's runtime-default sleep policy. Gap comparisons include
dispatch after the wait, with the gap itself excluded from call time.
The resident-region timings exclude region entry and exit. The burst
controls with 4 and 24 rounds also run inside an admitted scope.

| Device | Target | Logical CPUs |
|---|---|---|
| i9-13900K | Linux x86_64 | 2, 4, 6, 8, 10, 12 |
| Jetson AGX Thor | Linux AArch64 | 2, 3, 4, 5, 6, 7 |
| Apple M5 Pro | macOS arm64 | System placement |

## Scheduling and waiting

GCC libgomp reuses worker threads and hands work to the team at parallel
region entry and exit. On Linux its barrier wait spins for a budget set
by `OMP_WAIT_POLICY` and `GOMP_SPINCOUNT`, then uses futex. Explicit static
worksharing computes local ranges. Dynamic and guided use shared work
claims. [Team](https://github.com/gcc-mirror/gcc/blob/releases/gcc-13.3.0/libgomp/team.c) · [Worksharing](https://github.com/gcc-mirror/gcc/blob/releases/gcc-13.3.0/libgomp/loop.c) · [Wait](https://github.com/gcc-mirror/gcc/blob/releases/gcc-13.3.0/libgomp/config/linux/wait.h)

LLVM libomp reuses hot teams and synchronizes region entry and exit with
fork and join barriers. Its waiting implementation uses
`OMP_WAIT_POLICY` and `KMP_BLOCKTIME` to choose when to suspend. A
persistent OpenMP region amortizes team entry across worksharing rounds.
[Team](https://github.com/llvm/llvm-project/blob/llvmorg-19.1.5/openmp/runtime/src/kmp_runtime.cpp) · [Barrier](https://github.com/llvm/llvm-project/blob/llvmorg-19.1.5/openmp/runtime/src/kmp_barrier.cpp) · [Wait](https://github.com/llvm/llvm-project/blob/llvmorg-19.1.5/openmp/runtime/src/kmp_wait_release.h) · [Settings](https://github.com/llvm/llvm-project/blob/llvmorg-19.1.5/openmp/runtime/src/kmp_settings.cpp)

Rayon keeps local deques, steals from other workers and accepts external
jobs through an injection queue. `join_context` publishes the second
closure as a stack job, runs the first locally, and can execute the
second locally or help with other jobs while waiting for it. Idle workers
search for work before sleeping. The sleep state tracks jobs and
available workers so publications can notify a bounded number of
sleepers. Indexed iterators split based on length and whether work
migrated. Calling `install` from an outside thread injects a job and
waits. With `use_current_thread`, that thread is already a worker, so the
call proceeds directly. [Join](https://github.com/rayon-rs/rayon/blob/7af20d7692d5decbcb4adcaa079cd607e3e50814/rayon-core/src/join/mod.rs#L115) · [Registry](https://github.com/rayon-rs/rayon/blob/7af20d7692d5decbcb4adcaa079cd607e3e50814/rayon-core/src/registry.rs#L496) · [Sleep](https://github.com/rayon-rs/rayon/blob/7af20d7692d5decbcb4adcaa079cd607e3e50814/rayon-core/src/sleep/mod.rs) · [Iterator splitting](https://github.com/rayon-rs/rayon/blob/c9ced185ae3508246a9eb70c8407a1199bb1b77f/src/iter/plumbing/mod.rs)

parz admits existing pool workers to a scope, publishes flat rounds by
generation and uses one completion slot per logical lane. Static rounds
assign contiguous spans. Dynamic rounds claim chunks from a cursor.
A parked adaptive round gives the caller and waking workers the same
set of unclaimed slots. The caller can execute available slots locally,
then wait for slots a worker has already started.
[Team](../../../src/parallel/team.zig) · [Flat dispatch](../../../src/parallel/dispatch.zig)

## Baseline

Each timing cell shows `serial_ns / parallel_ns / speedup`. Each case has
nine interleaved process rounds. Scan checksums are 8386560 for 4K and
2147450880 for 64K.

| Device | Hot scan | parz active scope | Resident OpenMP | Rayon with caller | parz wins vs OpenMP / Rayon |
|---|---:|---:|---:|---:|---:|
| i9-13900K | 4K | 193 / 441 / 0.44× | 191 / 611 / 0.31× | 189 / 1,163 / 0.16× | 9 / 9 of 9 |
| i9-13900K | 64K | 4,228 / 1,088 / 3.89× | 4,232 / 1,235 / 3.43× | 4,227 / 2,163 / 1.95× | 9 / 9 of 9 |
| Jetson AGX Thor | 4K | 1,555 / 965 / 1.61× | 1,555 / 1,643 / 0.95× | 1,555 / 3,801 / 0.41× | 9 / 9 of 9 |
| Jetson AGX Thor | 64K | 25,798 / 4,883 / 5.28× | 26,037 / 5,800 / 4.49× | 25,504 / 8,656 / 2.95× | 9 / 9 of 9 |
| Apple M5 Pro | 4K | 235 / 489 / 0.48× | 234 / 1,362 / 0.17× | 241 / 1,412 / 0.17× | 9 / 9 of 9 |
| Apple M5 Pro | 64K | 3,906 / 1,269 / 3.08× | 3,904 / 2,326 / 1.68× | 3,881 / 7,348 / 0.53× | 9 / 9 of 9 |

| Device | 64K after 1 ms | Ordinary parz pool | parz adaptive scope | Resident OpenMP passive | Rayon with caller |
|---|---:|---:|---:|---:|---:|
| i9-13900K | scan | 5,343 / 7,853 / 0.68× | 5,546 / 22,535 / 0.25× | 5,436 / 19,312 / 0.28× | 4,379 / 7,587 / 0.58× |
| Jetson AGX Thor | scan | 28,037 / 20,380 / 1.38× | 29,056 / 16,185 / 1.80× | 29,658 / 19,075 / 1.55× | 29,130 / 18,546 / 1.57× |
| Apple M5 Pro | scan | 5,041 / 15,959 / 0.32× | 4,916 / 9,417 / 0.52× | 5,000 / 27,292 / 0.18× | 4,958 / 18,583 / 0.27× |

The baseline i9 gap result had a 22.54 µs adaptive median and a 7.59 µs
participating Rayon median. The relative ordering varied between
sessions. The 4K baseline after a 1 ms gap also put participating Rayon
ahead on macOS, with 2.83 µs versus 4.54 µs. Ordinary pool dispatch and
external Rayon injection are available in the raw data. For example,
the macOS 4K hot median was 3.93 µs through the ordinary parz pool and
15.37 µs through an external Rayon `install`.

On `scan-16m` and `compute-1m` the runtime differences are much smaller.
For example the macOS scan took 675 µs for the active parz scope and
665 µs with participating Rayon, and i9 compute took 7.64 ms for parz
and 7.64 ms for resident OpenMP. In the 64K skewed case parz uses dynamic
chunk claims, OpenMP uses `schedule(dynamic, 1)`, and Rayon sets
`with_max_len(1)` on the indexed chunk iterator. With six lanes, parz's
paired wins versus participating Rayon were 9/9 on each host. The
benchmark's skew pattern is a heavy prefix with a fixed cost profile.

## Completion after an adaptive wake

The adopted candidate gives the owner a short polling budget after it
runs its own and any unclaimed slots. A worker completing an assisted
slot publishes the result with a release operation on that slot's epoch.
The owner registers its futex wait in the same word. A worker issues
the wake only when it clears a registered waiter. This covers both
orders of the race between completion and registration.

The confirmation uses the regular entry point with no work estimate. It
uses 15 process pairs per device, 11 recorded samples per process, and
the same C object as the baseline and competing runtimes. The labels
below refer to the original and adopted parz implementation.

| Device | Baseline 64K after 1 ms | Adopted 64K after 1 ms | Resident OpenMP passive | Rayon with caller | Adopted wins vs baseline / OpenMP / Rayon |
|---|---:|---:|---:|---:|---:|
| i9-13900K | 6,085 / 7,087 / 0.86× | 6,502 / 6,538 / 0.99× | 6,641 / 17,242 / 0.39× | 6,744 / 7,667 / 0.88× | 10 / 14 / 13 of 15 |
| Jetson AGX Thor | 26,257 / 18,943 / 1.39× | 26,304 / 16,971 / 1.55× | 26,201 / 22,359 / 1.17× | 26,544 / 22,518 / 1.18× | 10 / 15 / 15 of 15 |
| Apple M5 Pro | 5,208 / 10,125 / 0.51× | 5,084 / 8,042 / 0.63× | 5,208 / 25,875 / 0.20× | 5,042 / 18,500 / 0.27× | 13 / 15 / 15 of 15 |

| Device | Baseline p90 | Adopted p90 | OpenMP p90 | Rayon p90 | Adopted idle CPU | OpenMP idle CPU | Rayon idle CPU |
|---|---:|---:|---:|---:|---:|---:|---:|
| i9-13900K | 9.60 µs | 16.76 µs | 19.22 µs | 21.07 µs | 95.86 µs | 4.23 µs | 22.13 µs |
| Jetson AGX Thor | 21.28 µs | 20.39 µs | 30.32 µs | 24.06 µs | 120.14 µs | 6.78 µs | 24.13 µs |
| Apple M5 Pro | 28.71 µs | 9.29 µs | 30.46 µs | 46.83 µs | 180.00 µs | 21.00 µs | 19.00 µs |

The p90 column is the median of each process's p90. Idle CPU is
process-wide CPU time during the 1 ms gap after parallel work. The
64K median improved on all three devices. The i9 p90 rose with the
regular harness. The earlier nine-pair prototype trial moved the i9
p90 from 27.84 to 19.01 µs. The raw process samples preserve both
observations. After a 50 ms gap the median moved 21.41 → 22.03 µs on
i9, 28.04 → 28.52 µs on Jetson, and 13.75 → 13.04 µs on M5 Pro.

In the adopted 4K gap case, participating Rayon still has the lower
macOS median at 4.13 µs versus 5.13 µs for parz. Its p90 is 13.42 µs
versus 6.46 µs for parz. These rows force chunked execution. With real
cost estimates, parz applications can use the existing
`estimated_work_ns` and work floor to run very small inputs serially.

The active hot 4K and 64K medians changed by at most 2.4%. The largest
increase among the 128K compute, 64K skew, and 16M scan controls was
2.6% in the i9 compute case. The initial macOS adaptive hot 4K medians
were 292 and 559 ns despite nearly even paired wins. A 25-round retest
gave 285 and 272 ns with system placement and 640 and 657 ns with a
utility QoS clamp. The identical-binary control in the same retest gave
285 and 283 ns with system placement and 640 and 671 ns with the clamp.
The raw data includes both placement policies and the corresponding
64K retests.

## Earlier trials

| Source patch | Result |
|---|---|
| [estimate](trials/estimate.patch) | Delaying publication until after the owner's first slice raised the i9 128K compute median from 1.28 to 2.31 ms. Tested on i9 and macOS. |
| [hint](trials/hint.patch) | A single wake for a medium-work estimate raised the Jetson 64K 1 ms gap median from 16.52 to 23.73 µs. |
| [cold](trials/cold.patch) | Zero-wake ticket dispatch for small, parked rounds reduced 4K gap times. The i9 64K four-call burst rose from 3.85 to 5.87 µs per call. |
| [local-round](trials/local-round.patch) | Executing the same slots locally without publishing reduced 4K gap times. The i9 64K 24-call burst rose from 3.82 to 4.54 µs per call. |
| [tiny](trials/tiny.patch) | Narrowing the local path to work estimated at 4 µs or less again reduced 4K gap times, with a mixed result on 64K controls. Its benefit requires an explicit estimate with a relaxed lane-work floor. |
| [completion](trials/completion.patch) | Bounded polling and conditional completion wake reduced the 64K 1 ms gap on all three devices and kept the ordinary pool controls within their gates. |

For the estimate-based trials, the archived harness patch sets
`estimated_work_ns` from `PARZ_COMPARE_WORK_NS` and disables the
per-lane work floor. The trial JSON includes the chosen values.
[Harness patch](trials/flat-hint.patch)

## Verification

The adaptive completion test uses a real worker and requires it to wait
for the owner's completion-epoch registration before returning. The
scheduler suite also covers deterministic results and error order at
zero through four background workers, generation rollover, and local
execution of every unclaimed slot.

| Target | Debug | ReleaseSafe | Root TSan |
|---|---:|---:|---|
| Linux x86_64 | 149/149 | 149/149 | 145/145 |
| Linux AArch64 | 149/149 | 149/149 | 145/145 |
| macOS arm64 | 142 pass, 7 skip | 142 pass, 7 skip | SIGSEGV at startup with Zig 0.16 |

The single-threaded native run passed 98 tests with 45 skips. ReleaseSafe
test artifacts built for Windows x86_64 GNU and WASI. The runtime
measurements cover Linux and macOS.

Both Linux hosts passed the nine-pair ordinary pool gate for the
thousand-node tree, first 64K scan, micro dispatch and 1M flat loop.
Baseline and candidate have identical `.text` hashes for each ordinary
benchmark on each host. The largest measured increase across these
controls was 1.95%.

| Thousand-node tree | Serial ns | Parallel ns | Paired speedup |
|---|---:|---:|---:|
| i9-13900K | 1,020 | 1,038 | 0.986× |
| Jetson AGX Thor | 1,334 | 1,361 | 0.986× |
| Apple M5 Pro | 916 | 917 | 0.964× |

## Reproduce

Build the baseline in a worktree at `8f21719`. The following example uses
Linux x86_64. For macOS, omit `--cpus` and use Clang and libomp with the
flags in the [benchmark README](../../../bench/compare/README.md).

```sh
repo=$PWD
base=$(mktemp -d)/parz-baseline
git worktree add --detach "$base" 8f21719
cpus=2,4,6,8,10,12

python3 "$base/bench/compare/run_flat.py" "$base/hot" \
    --cpus "$cpus" --wait active --rounds 9 \
    --case scan-4k-hot --case scan-64k-hot --case scan-16m \
    --case compute-1m --case skew-64k \
    --engine pool --engine team --engine openmp --engine openmp_team \
    --engine rayon --engine rayon_current_thread

python3 "$base/bench/compare/run_flat.py" "$base/gap" \
    --cpus "$cpus" --wait adaptive --rounds 9 \
    --binary "$base/hot/flat-compare" \
    --rayon-binary "$base/hot/rayon-target/release/rayon-flat" \
    --case scan-4k-gap-1 --case scan-64k-gap-1 --case scan-64k-gap \
    --engine pool --engine team --engine openmp_team \
    --engine rayon --engine rayon_current_thread

out=$(mktemp -d)
omp_dir=$(dirname "$(gcc -print-file-name=libgomp.so)")
zig build-exe -lc -OReleaseFast --dep parz "-Mroot=$base/bench/compare/flat.zig" \
    -OReleaseFast "-Mparz=$repo/src/root.zig" \
    "$base/hot/flat_omp.o" "-L$omp_dir" -lgomp "-femit-bin=$out/verified-bin"
cd "$out"
python3 "$repo/docs/validation/2026-12-31-openmp-rayon/trials/confirm.py" \
    "$base" "$out/verified-bin" "$cpus"
```

The trial patches apply to the same baseline. For `estimate`, use
[trial.py](trials/trial.py) with the original `flat.zig`. For `hint`,
apply [flat-hint.patch](trials/flat-hint.patch) to the benchmark
entry, build both revisions using that entry, name the baseline binary
`hint-base-bin`, and use [hint_trial.py](trials/hint_trial.py).
The `cold`, `local-round`, `tiny`, and `completion` trials use
[cold_trial.py](trials/cold_trial.py) with those same harness settings.
Pass the baseline directory, candidate binary, CPU list, and variant
name to each script. Pass an extra `thor` argument on Jetson for the
estimated-work trials. The macOS placement control uses
[mac_controls.py](trials/mac_controls.py) with baseline directory
`macos-baseline` and binary `verified-bin` in its working directory.

## Raw data

The compressed JSON includes all process samples, timing policies and
checksums. It includes the baseline, all completed trials, the final
confirmation and the ordinary pool gate. The macOS file additionally
includes the placement controls and the thousand-node tree retest.

- [Linux x86_64](i9.json.gz)
- [Linux AArch64](thor.json.gz)
- [macOS arm64](macos.json.gz)
