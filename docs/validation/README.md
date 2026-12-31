# Validation evidence index

Each directory is a self-contained report with a `README.md`, machine-readable
summaries where applicable, and raw logs, patches, or assembly snapshots. The
reports describe the code state and host at measurement time; re-run the
benchmarks to verify a claim on another machine.

- Caller execution for cold fixed spans on M5 Pro, with burst and heavy
  controls, Linux standby trials, and three-device verification.
  [2026-12-31 cold owner spans](2026-12-31-cold-owner-spans/README.md)
- Cold adaptive scopes, measured wake phases, and Linux wake fanout with
  same-kernel OpenMP and Rayon controls on all three devices.
  [2026-12-31 adaptive wake width](2026-12-31-adaptive-wake-width/README.md)
- Active scope latency, resident controls, and OpenMP/Rayon comparisons
  on three devices.
  [2026-12-31 pool-owned rounds](2026-12-31-pooled-active-rounds/README.md)
- The first round after idle, the eager hot path, and same-kernel
  comparisons with OpenMP and Rayon on three devices.
  [2026-12-31 on-demand admission for adaptive scopes](2026-12-31-on-demand-scopes/README.md)
- [2026-12-31 standby workers for active scopes](2026-12-31-team-standby/README.md)
  covers short batches against OpenMP and Rayon, resident rounds, and the
  adaptive handoff latency and idle CPU tradeoff on three devices.
- Busy admission, narrow rounds, adaptive wait, and real Veyra workloads
  on three devices. [2026-12-31 scoped dispatch latency](2026-12-31-team-latency/README.md)
- [2026-12-31 scoped teams and OpenMP](2026-12-31-openmp/README.md)
  covers the audit fixes, active and passive wait policies, fixed Linux
  CPU subsets, macOS QoS, and the Veyra case.
- [2026-11-18 pacing depth and serial tick](2026-11-18-pacing-depth/README.md):
  local-depth pacing gate, next-tick self-share, zero-lane pacing disable,
  small-tree parity restoration and large-tree gains.
- [2026-11-18 adaptive scheduler and cold-path optimization](2026-11-18-adaptive-scheduler/README.md):
  work-aware lane planning, lock-free caller/execute-state paths, adaptive
  heartbeat default, topology policies and E/P/core/sync gates.
- [2026-11-11 cumulative optimization validation](2026-11-11-final/README.md):
  semantic modules, static heartbeat entry, capacity-pressure wake tests and
  retained cumulative performance signals. This goal remains in progress.

## Scheduler and recursive fork/join

- [2026-11-11 scheduler controls](2026-11-11-scheduler-controls/README.md):
  default priority bitmap, idle metadata shortcut, optional power/fairness
  policies, E/P-core and cold/caller comparisons plus rejected candidates.

- [2026-11-11 benchmark gates](2026-11-11-benchmark-gates/README.md): paired
  primary benchmarks, symmetric 2D timing, default small-tree check and
  unchanged-core noise calibration.

| Report | Subject |
|---|---|
| [boundaries](2026-11-07-boundaries/README.md) | Balanced nonempty chunks, `min_chunk`, overflow-safe planning, saturating cancellation blocks |
| [cancellation-exit](2026-11-07-cancellation-exit/README.md) | Cancellation at the last successful callback and before successful reduction |
| [cold-paths](2026-11-07-cold-paths/README.md) | Rejected branch-hint and explicit-outlining experiments |
| [comparison-grain](2026-11-07-comparison-grain/README.md) | Cross-implementation recursive grain comparison |
| [future-init](2026-11-07-future-init/README.md) | Direct `initFork` initialization without a pending constructor |
| [future-storage](2026-11-07-future-storage/README.md) | Three storage-layout trials that emitted identical code |
| [join-simplification](2026-11-07-join-simplification/README.md) | Simplified `tryJoin`; removed pending specialization; rejected register-return experiments |
| [local-forward-links](2026-11-07-local-forward-links/README.md) | Rejected local-link assertion, alignment, and outlining experiments |
| [owner-tail](2026-11-07-owner-tail/README.md) | Nested tasks share the worker's local tail; reclaimed parents publish descendants |
| [recursive-grain](2026-11-07-recursive-grain/README.md) | 2047-node grain cutoff and small-tree parity |
| [serial-lane](2026-11-07-serial-lane/README.md) | Serial fallback context index, `kickstart`, and context destruction |
| [task-call](2026-11-07-task-call/README.md) | Rejected reuse of the calling `Task` |
| [worker-layout](2026-11-07-worker-layout/README.md) | Rejected padding experiments and the `check-worker-layout` diagnostic |
| [worker-limits](2026-11-07-worker-limits/README.md) | One future per lane and `max_workers` enforcement including the caller |

## Flat loops and folds

- Strided batch claims, skew controls, and six-lane OpenMP/Rayon
  comparisons on i9-13900K, Jetson AGX Thor, and M5 Pro.
  [2026-12-31 dynamic chunk claims](2026-12-31-dynamic-claims/README.md)
- [2026-11-11 flat controls](2026-11-11-flat-controls/README.md): explicit
  cost estimates, borrowed Worker contexts, reusable strict dispatch scratch,
  complete correctness gates and paired E/P-core regression controls.

| Report | Subject |
|---|---|
| [compute-grain](2026-11-07-compute-grain/README.md) | Dynamic compute grain tuning, stack-budget control, cross-library results |
| [infallible-value-dispatch](2026-11-07-infallible-value-dispatch/README.md) | Plain-value chunk results for uncancelled infallible folds |
| [range-fold](2026-11-07-range-fold/README.md) | Ordered range folds and SIMD flat reduction |
| [static-schedule](2026-11-07-static-schedule/README.md) | Opt-in contiguous static scheduling |

## Synchronization

- [2026-11-11 sync and arena](2026-11-11-sync-arena/README.md): uncounted
  stack, specialized sparse consumer sets, lazy NUMA arenas and retained
  rejection evidence for counterproductive default wake/backoff changes.

| Report | Subject |
|---|---|
| [cached-spsc](2026-11-07-cached-spsc/README.md) | Cached peer positions and cache-line-separated SPSC layout |
| [observer-accounting](2026-11-07-observer-accounting/README.md) | SPSC concurrent length observation order and capacity clamp |
| [spsc-batch](2026-11-07-spsc-batch/README.md) | SPSC slice transfers and publication amortization |
| [mpsc-batch](2026-11-07-mpsc-batch/README.md) | MPSC prefix reservation, publication, and tiny-queue fallback |
| [sharded-mpsc-batch](2026-11-07-sharded-mpsc-batch/README.md) | Sharded MPSC per-producer FIFO batch transfers |
| [blocking-batch](2026-11-07-blocking-batch/README.md) | BlockingQueue scalar vs. slice transfers, partial progress, cancellation |
| [treiber-batch](2026-11-07-treiber-batch/README.md) | TreiberStack slice publication and removal |
| [coordination-batch](2026-11-07-coordination-batch/README.md) | Batched semaphore and wait-group coordination |

## Platform and integration

| Report | Subject |
|---|---|
| [numa-allocator](2026-11-07-numa-allocator/README.md) | Linux VMA policies, fallback, required-policy failures, allocator lifetime |
| [spectra-integration-trial](2026-11-07-spectra-integration-trial/README.md) | Rejected Spectra ICC scheduler migration |
