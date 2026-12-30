# Architecture

`parz` has two independent layers:

- the scheduler and flat-parallel APIs (`core.zig`, `job.zig`, `parallel.zig`,
  `cancel.zig`, `affinity.zig`);
- the standalone synchronization module (`sync/`).

`numa.zig` is an optional allocator and is independent of both.

## Scheduler lineage

The scheduler core is derived from [judofyr/spice](https://github.com/judofyr/spice)
(0BSD, Copyright (c) 2024 Magnus Holm). The project-specific additions are the
flat loop/fold APIs, deterministic ordered combination, per-worker context,
bounded execute states, caller-slot accounting, cancellation, Linux affinity,
and the synchronization module.

The property worth preserving from Spice is simple: adding parallelism to a
small workload must not make it meaningfully slower. That is why the scheduler
does not adopt a composable Rayon-style iterator algebra and why flat APIs take
direct callbacks.

## Source layout

| File | Responsibility |
|---|---|
| `src/root.zig` | Public surface and module re-exports |
| `src/core.zig` | Coherent owner-local `Worker`, `Task`, `Future` protocol and compatible pool/options exports |
| `src/scheduler/pool.zig` | Pool lifecycle, caller slots, shared-job publication, execute states |
| `src/scheduler/heartbeat.zig` | Adaptive pacing, demand wake, idle backoff and optional parking |
| `src/scheduler/pool_options.zig`, `context.zig` | Resource policy and context lifetime |
| `src/scheduler/ready_owners.zig` | Bounded shared-owner priority bitmap and optional rotation |
| `src/job.zig` | Intrusive local/shared job list and tagged job state |
| `src/parallel.zig` | Compatible flat callback API exports |
| `src/parallel/index.zig`, `range.zig`, `fold.zig` | Direct index/grid callbacks, range callbacks and ordered folds |
| `src/parallel/types.zig`, `planning.zig` | Options, balanced chunks and saturating work planning |
| `src/parallel/dispatch.zig`, `scratch.zig` | Bounded lane/result storage and reusable caller scratch |
| `src/parallel/serial.zig`, `executor.zig` | Serial fallback and explicit lane-context reuse |
| `src/parallel/cancellation.zig` | Flat callback and reduction cancellation checkpoints |
| `src/cancel.zig` | `CancelToken` |
| `src/affinity.zig` | Linux CPU pinning and NUMA placement helpers |
| `src/sync.zig` | Re-exports for the standalone sync module |
| `src/sync/*.zig` | Queue, stack, semaphore, and wait-group implementations |
| `src/numa.zig` | Optional NUMA-aware allocator |

Unit tests live beside the implementation that owns their contract. Public
exports preserve their names and instantiate each module's tests. Cross-module
scheduler methods marked internal exist for the Worker/Future protocol; callers
enter through `Worker.begin`, `Task.call` and Future joins. Moving heartbeat to a
module retains a statically typed `Heartbeat(Pool).run(*Pool)` thread entry.
A direct generic entry regressed the medium-tree comparison and was withdrawn.
Worker, Task and Future stay together in `core.zig`: the initial attempt to
separate those hot types was withdrawn after cumulative cold-scan regressions.

## Local-first scheduling

Shared owners are indexed in an init-time bounded bitmap. Default job pickup
preserves registered-worker index priority while avoiding a scan of inactive
or empty workers. Optional `Options.fair_shared_owners` rotates owners in
publication order; reclamation removes empty owners from both representations.
The bitmap/list are protected by the pool mutex and updated only when jobs
become shared or are removed. Local fork remains plain stores.

Ready work can also wait for an execution state. A mutex-protected pressure
bit records that exhaustion; each returned state then notifies an idle worker
while ready work remains. Emptying the ready set clears the bit. Normal joins
keep the original path without extra notifications. Multiple states returned
before a worker resumes require multiple notifications, which is covered by
blocked-peer tests and an intentionally failing transition-only control.

Default heartbeats use adaptive pacing. The heartbeat thread waits on a
timeout event; a lane with enough excess local work requests pacing through an
out-of-line tick slow path, which wakes a backed-off wait immediately. Idle
waits double up to `max_idle_heartbeat_interval_ns` (1 ms default). A tri-state
worker flag encodes `idle`, `pacing` and `share`, so pools without adaptive
pacing keep the original single-load `Task.call` fast path. `share_batch`
bounds jobs offered per tick. `skip_idle_heartbeat_metadata` and complete
parking through `park_idle_heartbeat` remain explicit alternatives. Flat calls
kickstart work directly; a held normal caller keeps pacing active, and
`idle_heartbeat_grace_ns` retains parking across short idle gaps.

Pacing is gated by the owner's queued local depth (`pacing_min_depth`, four
jobs). Waking an idle lane costs several microseconds, so a recursive tree that
never queues four jobs runs through its local list at serial cost instead of
paying a worker wake-up. Once the threshold is met, the owner also flags its
own lane for sharing, so the batch leaves on the next `Task.call` instead of
waiting for the heartbeat round trip; the heartbeat still paces lanes that do
not tick, for example while running a long serial leaf. Pools with no
background lanes disable pacing entirely, which keeps the single-threaded,
WASM and thread-spawn-failure fallbacks on the one-load tick path. The depth
gate only suppresses demand-driven wake-ups from an idle pool: during a warm
burst the heartbeat's periodic flags can still share a small tree, which is
cheap because the lanes are already awake.

Each worker owns a truly local intrusive job list:

- `fork` appends to the owner's local list with plain stores: no atomics, no
  locks, no allocation.
- Work leaves the local list only through:
  - a heartbeat firing, or
  - an explicit `kickstart` from a flat loop.
- The heartbeat only sets a per-worker state byte. The owner checks that state
  at the next `Task.call`; `idle` returns after one atomic load, while pacing
  and sharing run in an out-of-line slow path.
- A heartbeat shares at most `share_batch` jobs and retains the owner's local
  tail, so the owner always keeps work to run even if every idle worker picks
  something up.
- Idle workers consume jobs from shared lists. They do not steal from another
  worker's local list. Work stealing is intentionally out of scope.
- A share batch that can occupy every idle lane wakes them with one condition
  broadcast; smaller batches keep one signal per job so lanes without work are
  not woken.

Tiny workloads usually finish before the first heartbeat and stay on the
caller. Recursive algorithms should also stop creating `Future`s below a useful
grain size and call a serial kernel directly for those subtrees. Heartbeat
pacing avoids worker wake-ups, but it cannot remove local Future bookkeeping.
The tree gate uses a 2047-node leaf bound and keeps 1000-node traversal at
serial parity while retaining parallelism above that bound. A ten-thousand-node
tree with only three fork levels also stays at serial parity because it never
reaches the pacing depth; deeper trees cross the threshold during their descent
and keep the full sharing path.

## Fork/join protocol

`Future(Ctx, Input, Output)` embeds a `Job` and a payload buffer. The input and
output never coexist: the input is consumed before a background handler writes
the output, and local execution copies the input before overwriting it.

`join` has one mandatory fallback:

- `tryJoin` returns `true` when another lane executed the job and `result()` is
  valid.
- `tryJoin` returns `false` when the job is still local, pending, or was
  reclaimed. The caller must then execute it.
- `join` materializes this as `?Output`: `null` means "caller must run it".
- `joinOrCall` packages the common case.

Every code path must preserve the fallback. It is what makes zero-worker,
single-threaded, WASM, exhausted-execute-state, and spawn-failure
configurations safe.

Additional rules:

- A `Future` is single-use. Reinitialize it with `.{}` before forking again;
  `join`/`tryJoin` intentionally leave the embedded job unlinked without
  resetting it so the local join path stays cheap.
- `initFork` initializes unused caller-owned storage, including `undefined`
  storage or a previously joined slot. Keep its address stable until joined; do
  not copy or return an enqueued `Future` by value.
- A `Future` must be joined on the worker that forked it. Nested tasks on that
  worker share its local tail. Join every fork before propagating an error that
  could unwind its storage.
- `fork` must be followed by `join`/`tryJoin`/`joinOrCall`; do not drop a
  forked future.
- `Task.call` is the only legal way to invoke a recursive parallel function;
  direct calls bypass heartbeat checks and the caller-fallback protocol.

Nested `Task` values use their worker's current local tail. Reclaiming a shared
parent future therefore preserves access to newly forked descendant jobs. The
retained local tail also permits a local join without atomic state checks.
See [the owner-tail validation report](validation/2026-11-07-owner-tail/README.md).

## Caller slots and worker lifecycle

- Call `start` at the pool's final address and publish it to other threads
  after startup returns. Caller threads then claim one of a fixed number of
  slots. Flat calls with no slot, including before `start`, use a temporary
  serial lane.
- The caller executes its own flat lane immediately before waiting for
  background lanes.
- Caller slot claim and release use atomics in the default mode. Parking
  demand takes the pool mutex on a recursive claim. Flat dispatch takes the
  mutex when it publishes futures through `kickstart`.
- `Pool.parallelWorkerCount()` is `spawned_background + 1` and is the lane
  budget used by flat planning.
- `deinit` requires all caller slots released and no active flat call.
- A worker never executes user code while the pool mutex is held. The mutex
  protects shared lists and ready-owner publication only.

## Execute states

Out-of-line execution needs a small state object to carry the completion event.
`max_execute_states` bounds these objects. When the pool is exhausted:

- work is not handed to another lane;
- it stays local;
- `join` returns `null` or `tryJoin` returns `false`, and the caller executes it.

This keeps the fallback total without allocating in the hot path. The free
list has its own spinlock: joins push completed states without taking the pool
mutex, and only actual state exhaustion locks the pool to notify an idle
worker.

## Flat call model

A flat call (`parallelFor`, `parallelForRange`, folds) does the following:

1. Return immediately for empty input.
2. Plan balanced chunks and cap usable lanes by grain, the lane budget and
   the estimated work. Under the item or work floor, or with one useful lane,
   use the direct serial path unless chunked execution was requested explicitly.
3. Use the supplied worker or claim a caller slot. If none is available, run
   the serial path. Borrowed workers are never released by the flat call.
4. Dispatch one future per lane, then join every lane before ordered
   reduction.
5. Check cancellation before successful completion.

Dispatch storage uses a 4 KiB stack fallback buffer. Larger calls first try a
pool-owned scratch object (`dispatch_scratch_count` x `dispatch_scratch_bytes`,
two 64 KiB objects by default); if every object is busy or the call is larger
than one object, overflow goes to the pool's allocator. Optional caller-owned
`ParallelScratch` remains strict: an undersized explicit scratch returns
OutOfMemory. Nested use takes a separate bounded stack fallback. No per-item
allocation occurs. See the [parallel API guide](parallel-api.md) for capacity
and ownership rules.

### Chunk planning

`min_chunk`, `max_chunks`, and `chunks_per_worker` determine the chunk count.
Chunks are contiguous, nonempty, balanced (lengths differ by at most one), and
respect `min_chunk` unless the whole input is smaller. Range planning supports
counts up to `maxInt(usize)` without overflowing `index * size` intermediates.

### Dynamic and static lanes

- **Dynamic** is the default. Lanes claim disjoint chunk indices from a shared
  atomic cursor, so fast lanes take more work. This is preferable for irregular
  callbacks and heterogeneous CPUs.
- **Static** assigns each dispatch lane one contiguous span of chunk indices.
  It removes cursor contention and improves locality for uniform work. A
  future may execute on any available worker, so static is a
  partition/locality guarantee, not worker-affinity or context-index binding.
  No work is redistributed from a slow static span after execution begins.

### Scoped teams

A team uses the regular local job list and one kickstart to offer startup
jobs within the worker and execution-state capacity available at publication.
Ready jobs already queued count against that capacity. Each worker keeps its
existing context. When the offered jobs enter the team or the admission
deadline passes, the caller seals membership and withdraws unclaimed jobs.
An admitted lane stays in the scope until its owner finishes the body.
Pool jobs on other callers can use workers outside the team.

Each flat call publishes a command beside an atomic word carrying its
generation and participation information. Full-width rounds use each
worker's admitted index. Narrower rounds wait for only the participating
slots. A passive two-lane round can wake one waiter and let that worker
claim the background slot. Wider passive rounds use a broadcast.

Participating workers release a per-slot completion word after running
their assigned ranges or dynamic claims. The leader acquires those
completions before consuming ordered results or reusing the command
storage. Two alternating full-team fences ensure all workers observe a
fresh generation before the counter wraps, including workers that skipped
earlier rounds.

Active workers poll between rounds. Passive workers wait through the pool's
I/O backend. Adaptive workers poll for a bounded interval and mark their
intent to park in the publication word. The next publisher checks that
mark while publishing the command and wakes parked workers. In such a
round the leader can also run slots that a worker has yet to claim. The
scope joins its futures before freeing its caller-stack storage.

An uncancelled, infallible static fold with one small result per lane can
write each value beside its completion word. This keeps writes from
different lanes on separate cache lines and avoids allocating a result
array. An explicit scratch buffer, larger results, or a nested fold during
combination use the regular dispatch storage.

### Determinism

Results are stored by chunk index. Ordered combination happens after all lanes
join, so output does not depend on which worker ran which chunk. Errors are
selected by chunk index, not completion order. Floating-point addition can
still change with chunk boundaries because it is not associative.

### `max_workers`

`ParallelOptions.max_workers` caps simultaneous lanes for that call, including
the caller. A value of 1 keeps chunk callbacks on the caller. Each lane still
claims chunks dynamically unless static scheduling is selected. Chunk results
and errors retain chunk-index ordering.

## Cancellation

Cancellation is cooperative and uses a single atomic flag. Nonempty flat calls
check it at chunk entry/exit, every 4096 items in index loops, and before
successful completion. A cancelled call joins all started lane futures before
returning, so caller-owned input and scratch storage can be released after the
call unwinds.

A callback error takes precedence over cancellation observed at that callback's
exit; chunk errors are selected in chunk-index order. Cancellation from a final
successful callback or ordered reduction is observed before successful
completion. Long range callbacks can check their token during their own work.
See [docs/parallel-api.md](parallel-api.md) for the full ordering rules.

## Design invariants

- `fork` only appends to the owner's local list with plain stores: no atomics,
  no locks.
- Work leaves a local list only through heartbeat or explicit `kickstart`.
- `join` returning `null` means "caller must run it"; every code path preserves
  that fallback.
- Results are combined in chunk-index order so output does not depend on
  scheduling.
- Error selection is by chunk index, not completion order.
- Per-worker context is owned by the lane and must not be shared.
- `deinit` requires all caller slots released and no active flat call.
- Core depends only on `std`; the scheduler and `sync` remain independent.
- Single-threaded and WASM targets compile and fall back to serial.
- No hidden allocations in hot paths.

## Implementation notes

The current implementation keeps several deliberately conservative choices.
Each was checked against fixed-CPU measurements and the alternatives were
rejected:

- **Compact worker layout.** Padding experiments did not establish a stable
  benefit. `zig build check-worker-layout` reports actual field offsets, worker
  size, and worker/context alignment for future layout work. See
  [worker layout](validation/2026-11-07-worker-layout/README.md).
- **Byte-array `Future` payload.** Three storage trials emitted identical
  executable code, so the byte-array payload remains. See
  [Future storage](validation/2026-11-07-future-storage/README.md).
- **Direct `initFork` initialization.** `initFork` bypasses the pending-value
  constructor when forking immediately. See
  [direct initialization evidence](validation/2026-11-07-future-init/README.md).
- **Automatic inlining for cold paths.** Branch hints emitted identical code and
  explicit outlining regressed the P-core large-tree control. See
  [cold-path layout trials](validation/2026-11-07-cold-paths/README.md).
- **Adaptive heartbeat.** Timeout waits plus demand wakes cut idle wake-ups and
  improve medium/large recursive trees while the tri-state fast path keeps
  small-callback overhead unchanged. See
  [adaptive scheduler validation](validation/2026-11-18-adaptive-scheduler/README.md).
- **Simplified local join.** The obsolete pending-future specialization and
  repeated local-tail checks were removed. See
  [join simplification](validation/2026-11-07-join-simplification/README.md).
- **Owner local tail.** Nested `Task` values use their worker's current local
  tail, so reclaiming a shared parent future preserves descendant forks. See
  [owner-tail validation](validation/2026-11-07-owner-tail/README.md).

## Known limits

- No work stealing.
- Linux worker pinning captures the allowed CPU set during `Pool.init` and
  selects one allowed sibling per physical core. Automatic worker count
  reserves one selected CPU for the caller; explicit counts are capped by the
  selected CPU list. The caller keeps its existing affinity.
- `Options.numa_node` and `Options.auto_numa` set the background workers' thread
  policy. `NumaAllocator` sets policy on each Linux allocation before first
  touch; pass its allocator to `Pool.init` to cover metadata and per-worker
  arenas.
- `deinit` requires all caller slots to be released and no flat-parallel call
  to be active.
- `Options.prefer_performance_cores` orders CPUs within each tier by scheduler
  capacity or reported maximum frequency. `Options.use_smt_siblings` appends
  siblings after every physical core has one logical CPU. `Pool.workerPlacement`
  reports the requested and applied CPU and NUMA settings at startup.
