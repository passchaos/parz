# Parallel API

The flat APIs run direct callbacks over planned chunks. They intentionally do
not build a composable iterator. Every chunk owns a disjoint range and results
are combined in chunk-index order.

## Entry points

| API | Shape |
|---|---|
| `parallelFor(pool, shared, count, options, run)` | `run(worker, shared, index)` |
| `parallelForEach(pool, slice, options, run)` | `run(worker, slice, index)` |
| `parallelForRange(pool, shared, count, options, run)` | `run(worker, shared, chunk)` |
| `parallelFor2D(pool, shared, rows, cols, options, run)` | `run(worker, shared, row, col)` |
| `parallelFold(pool, T, shared, count, options, identity, map, combine)` | fallible `map(worker, shared, index)`, `combine(T, T) T` |
| `parallelFoldInfallible(...)` | infallible `map`, no per-item error check |
| `parallelFoldRange(...)` | fallible `map_range(worker, shared, chunk)` |
| `parallelFoldRangeInfallible(...)` | infallible range callback |
| `parallelReduce` / `parallelReduceInfallible` | aliases of the matching fold |

All APIs return `anyerror!void` or `anyerror!T` so allocation, callback, and
cancellation failures propagate to the caller.

The first argument may also be an explicitly owned `*Worker(Ctx)`. A worker
call uses that lane directly, including its context on the serial path, and
does not claim or release another caller slot. Inside a callback, pass the
current worker for nested calls. Outside callbacks, claim a caller once and
release it after all calls/futures finish; never overlap calls from different
threads on the same worker.

## Options

```zig
pub const Options = struct {
    min_chunk: usize = 1,
    max_chunks: usize = 4096,
    chunks_per_worker: usize = 16,
    schedule: Schedule = .dynamic,
    max_workers: usize = 0,
    serial_threshold: usize = 4096,
    cancel: ?*CancelToken = null,
    estimated_item_ns: usize = 0,
    estimated_work_ns: ?usize = null,
    min_parallel_ns: usize = 50 * std.time.ns_per_us,
    min_parallel_lane_ns: usize = 20 * std.time.ns_per_us,
    scratch: ?*parz.ParallelScratch = null,
};
```

- `min_chunk` — minimum items per chunk unless the whole input is smaller.
- `max_chunks` — hard upper bound on chunks for one call.
- `chunks_per_worker` — target chunks per available lane. More chunks improve
  dynamic load balance; static scheduling assigns them in contiguous lane
  spans. This controls granularity, not the number of jobs to wake.
- `schedule` — `.dynamic` (default) or `.static`; see below.
- `max_workers` — per-call lane cap including the caller. `0` uses all
  available lanes.
- `serial_threshold` — run serially below this item count. Set to `0` to keep
  chunked execution when an owned caller lane is available. The input shape,
  work per lane and pool availability determine concurrency.
- `cancel` — optional cooperative cancellation token.
- `estimated_item_ns` — an estimate of serial nanoseconds per item. Work is
  estimated as saturating `count * estimated_item_ns` when the value is nonzero.
- `estimated_work_ns` — optional estimate of the whole call's serial duration.
  It takes precedence over the per-item hint and can express sub-nanosecond
  item costs. A value of `0` denotes negligible work.
- `min_parallel_ns` — minimum estimated useful work before dispatch. Measure
  the callback to choose an estimate and budget; the library does not sample
  callbacks or infer cost from fallibility.
- `min_parallel_lane_ns` — when a work estimate is supplied, cap lanes by
  useful work per lane so cheap calls do not wake lanes that cannot stay busy.
  `0` disables the cap. Plans without an estimate are unchanged.
- `scratch` — optional strict reusable dispatch buffer; see below.

For a scan that takes about 4 µs serially on the target CPU, set
`.estimated_work_ns = 4 * std.time.ns_per_us`. The default 50 µs work floor
holds that call on the caller. `serial_threshold = 0` skips the item and
total-work floors while retaining the per-lane work floor.

## Pool ownership

`Options.workers = 0` chooses the background worker count automatically.
`Options.max_workers = 0` disables background workers.
`ParallelOptions.max_workers = 0` lets a flat call use the pool's available
lane budget, including the caller.

Call `start` once at the pool's final address before claiming caller slots, and
publish it to other threads after `start` returns. A direct flat call on an
unstarted pool uses a temporary serial lane. Keep worker pointers on their
owning thread and release each caller after its calls and futures complete.
The allocator and context hooks must support concurrent calls if the pool is
shared. Keep the allocator and I/O backend alive through `deinit`.

## Reusing caller context and dispatch storage

`Pool.claimFlatCaller()` reserves a reusable lane for flat calls. In optional
heartbeat parking mode it does not keep the heartbeat awake until a callback
starts recursive work with `Worker.begin()`. Normal `claimCaller()` retains
recursive pacing. Both caller kinds must be released after all jobs/calls end.
The default adaptive heartbeat backs off while idle and wakes when a lane has
recursive local work. Set `adaptive_heartbeat = false` for the historical
periodic timer. `park_idle_heartbeat` and `skip_idle_heartbeat_metadata` remain
explicit power/latency choices, both false by default.

```zig
const caller = pool.claimCaller() orelse return error.NoCallerSlot;
defer pool.releaseCaller(caller);
var bytes: [8192]u8 = undefined;
var scratch = parz.ParallelScratch.init(&bytes);
var values: [8192]u64 = @splat(0);
const Increment = struct {
    fn run(_: *parz.Worker(void), data: []u64, index: usize) anyerror!void {
        data[index] += 1;
    }
};
try parz.parallelFor(caller, &values, values.len, .{
    .scratch = &scratch,
}, Increment.run);
```

All flat API shapes accept a worker. Pool calls retain independent temporary
contexts on the serial/no-slot path, including the existing fallback index.
Worker calls borrow the lane's existing context; no context constructor or
destructor is invoked for that call. A nested callback must reserve/restore
its own arena state if outer code still needs allocations in the same context.

### Reusing background lanes across calls

`withTeam` temporarily reserves background workers from an owned caller
lane. Pass the `*parz.Team(Ctx)` to successive flat calls in the body.
It keeps the same workers and their contexts across those calls. Use the
team handle on the thread that entered the scope. A nested call on that
thread during a round runs on the leader. A callback running on a
background lane can pass its own `*Worker(Ctx)` to a nested operation.

```zig
const Passes = struct {
    fn update(_: *parz.Worker(void), data: []u64, chunk: parz.Chunk) anyerror!void {
        for (data[chunk.start..chunk.end]) |*value| value.* +%= 1;
    }

    fn run(team: *parz.Team(void), data: []u64) anyerror!void {
        for (0..32) |_| {
            try parz.parallelForRange(team, data, data.len, .{
                .min_chunk = 1024,
                .schedule = .static,
                .chunks_per_worker = 1,
            }, update);
        }
    }
};

const caller = pool.claimFlatCaller() orelse return error.NoCallerSlot;
defer pool.releaseCaller(caller);
try parz.withTeam(caller, .{}, values, Passes.run);
```

`TeamOptions.max_workers` counts the caller and defaults to the pool budget
up to 64 total lanes. The scheduler caps the startup jobs to available worker
and execution-state capacity after accounting for jobs already queued.
With eager startup, the caller waits for those jobs for up to
`startup_timeout_ns` (2 ms by default). A timeout of zero seals admission
immediately after publication. `team.laneCount()` reports the admitted
width, including the leader. Busy pools, zero-worker targets, and callers
with outstanding queued work can yield a one-lane team. The body still runs,
and all startup jobs finish before the scope returns, including on an error.
Use the pool for one-off calls and callers that need to share background
capacity throughout an operation.

`TeamOptions.wait_policy` defaults to `.passive`, which parks idle team workers.
`.active` polls between rounds and is intended for short bursts with dedicated
CPU time. `.adaptive` polls for a bounded interval before parking. When
workers have parked, the caller can run unclaimed slots on its own worker
context while they wake up. Active and adaptive scopes also poll briefly
while waiting for eager startup. Eager scopes retain their admitted workers
until exit.

On 64-bit targets, an active scope that reserves the entire idle pool
can dispatch through pool-owned storage with two to 32 background lanes.
Each round waits for its participating callbacks to finish. Scope exit
then releases the capacity and the workers can briefly poll for the
next scope. Admission still waits up to `startup_timeout_ns` for
parked workers. The pool allocates the completion slots during
`Pool.init`, bounded by the worker and execution-state budgets.
A static fold with one chunk per lane can store its result beside the
completion epoch. The caller combines the results in chunk order after
the round completes.

An adaptive scope with `.startup = .on_demand` can reserve the whole idle
pool and enter its body with the granted logical width. A round with parked
workers wakes one worker, which can wake more workers if unclaimed slots
remain. The caller runs any unclaimed slots with its own context, and
`laneCount()` includes those logical lanes. A round uses fixed lanes when
all background workers are polling. After each round joins its callbacks,
scope exit releases the reservation independently of worker retirement.
If the pool cannot grant a whole team, eager admission applies the requested
startup timeout.

Flat-call options control the per-round lane budget, serial fallback,
cancellation, and partitioning. A passive two-lane round can use any admitted
background worker. The static schedule fixes the partition and result order.

### Dispatch scratch

Scratch stores ordered chunk results and, for pool or worker dispatch,
the round's lane futures. It resets after dispatch and ordered reduction
finish, including errors and cancellation. An undersized available explicit
buffer returns `OutOfMemory` before callbacks and releases a claimed caller
slot. Account for the array types, their alignment, and the larger
error-union result type when cancellation is enabled.

A nested call using the active outer scratch takes its own standard 4 KiB
stack fallback, then a pool-owned scratch object if one is free, otherwise the
pool allocator. Independent concurrent calls use separate pool objects when
available. Scratch and its byte buffer must remain at stable addresses until
the call returns. Default calls use the stack fallback for small payloads and a
pool-owned scratch object for larger payloads; if every object is busy or the
payload exceeds one object, the pool allocator is used. Tune or disable this
storage with `Options.dispatch_scratch_count` and
`Options.dispatch_scratch_bytes`.

## Basic loops

```zig
const Run = struct {
    fn run(_: *parz.Worker(void), rows: []Row, index: usize) anyerror!void {
        try renderRow(rows[index]);
    }
};
try parz.parallelFor(&pool, rows, rows.len, .{ .min_chunk = 1 }, Run.run);
```

`parallelFor2D` visits every cell of a row-major `rows x cols` grid exactly
once. It converts a flat chunk offset to `(row, col)` once and then advances
with increments instead of dividing per cell. Empty dimensions are a no-op;
multiplication overflow returns `error.Overflow`.

## Folds

```zig
const Map = struct {
    fn map(_: *parz.Worker(void), data: []const u64, index: usize) anyerror!u64 {
        return data[index];
    }
};
const Add = struct {
    fn combine(a: u64, b: u64) u64 {
        return a + b;
    }
};
const total = try parz.parallelFold(
    &pool, u64, data, data.len, .{ .min_chunk = 4096 }, 0, Map.map, Add.combine,
);
```

`combine` needs an associative operation and a valid identity to match serial
results across different chunk configurations. Chunk-index combination
preserves order; floating-point addition can still change with chunk boundaries
because it is not associative.

When `map` cannot fail, use the infallible variant. Uncancelled infallible folds
use plain-value chunk results and callbacks, reducing dispatch storage while
preserving the same chunk planning:

```zig
const InfallibleMap = struct {
    fn map(_: *parz.Worker(void), values: []const u64, index: usize) u64 {
        return values[index];
    }
};
const total_infallible = try parz.parallelFoldInfallible(
    &pool, u64, data, data.len, .{ .min_chunk = 4096 }, 0, InfallibleMap.map, Add.combine,
);
```

## Range folds

`parallelFoldRange` and `parallelFoldRangeInfallible` invoke the callback once
per planned nonempty `Chunk`, allowing the callback to use a direct inner loop,
SIMD, or a domain-specific kernel. Fallible and infallible forms preserve
chunk-index result and error ordering.

```zig
const RangeMap = struct {
    fn map(_: *parz.Worker(void), values: []const u64, chunk: parz.Chunk) u64 {
        var subtotal: u64 = 0;
        for (values[chunk.start..chunk.end]) |value| subtotal +%= value;
        return subtotal;
    }
};
const total_by_range = try parz.parallelFoldRangeInfallible(
    &pool, u64, data, data.len,
    .{ .min_chunk = 4096, .schedule = .static }, 0,
    RangeMap.map, Add.combine,
);
```

A serial fallback invokes the range callback once for the complete input. Entry
and exit cancellation checks remain automatic; a long-running range callback
should check its token internally when lower cancellation latency is needed.

## Dynamic and static scheduling

Dynamic scheduling is the default and lets fast lanes take more chunks, which
is preferable for irregular callbacks and heterogeneous CPUs. Above 512
planned chunks, each cursor update claims a small adjacent batch (up to eight)
so the shared cursor atomic does not dominate very fine-grained plans; smaller
and default plans keep one-chunk claims and their exact distribution.

Static scheduling divides chunk indices into balanced contiguous spans, one per
dispatch future. A future may execute on any available worker, so static is a
partition/locality guarantee rather than worker-affinity or context-index
binding. Use it only when chunk cost is predictable; no work is redistributed
from a slow static span after execution begins.

## Recursive fork/join

`Future` is the recursive API:

```zig
fn sum(task: *parz.Task(void), node: *const Node) anyerror!i64 {
    var result = node.value;
    if (node.left) |left| {
        if (node.right) |right| {
            var future: parz.Future(void, *const Node, anyerror!i64) = undefined;
            future.initFork(task, sum, right);
            const left_value = task.call(anyerror!i64, sum, left);
            const right_value = future.joinOrCall(task, sum);
            result += try left_value;
            result += try right_value;
            return result;
        }
        result += try task.call(anyerror!i64, sum, left);
    }
    if (node.right) |right| result += try task.call(anyerror!i64, sum, right);
    return result;
}
```

`Task.call` must be used for recursive calls; direct calls bypass heartbeat
checks and the caller-fallback protocol.

Use an explicit grain cutoff before the fork. The cutoff belongs in the workload
callback because only it knows whether an item represents a cheap node visit or
substantial work. Below the cutoff, call a dedicated serial kernel directly;
above it, keep recursive parallel calls on `Task.call`. `bench/tree_sum.zig`
demonstrates a depth-based cutoff without adding fields to the node layout. This
is the recursive counterpart of the flat APIs' `serial_threshold`.

For large or error-union payloads, prefer the non-copying join:

```zig
if (future.tryJoin(task)) {
    const value = future.result();
    // use value
} else {
    const value = task.call(Output, work, input);
    // use value
}
```

## Cancellation

```zig
var token = parz.CancelToken{};
try parz.parallelFor(
    &pool, rows, rows.len, .{ .min_chunk = 1, .cancel = &token }, Run.run,
);
```

Cancellation is cooperative. A cancelled flat call joins all started lane
futures before returning, so its input and scratch storage can be released
after the call unwinds.

Completed callbacks keep their side effects. Make callbacks idempotent if
callers will retry a cancelled or fallible operation. Scratch allocation
errors occur before dispatch, so those errors leave callback output untouched.

Ordering rules:

- A callback error takes precedence over cancellation observed at that
  callback's exit.
- Chunk errors are selected in chunk-index order.
- Cancellation from a final successful callback or ordered reduction is
  observed before successful completion.
- Long `parallelForRange` callbacks can check their token during their own
  work; empty calls retain their no-op result.
- A cancelled nonempty serial call returns before constructing a temporary
  context.

## Per-worker context

```zig
const Ctx = struct { scratch: std.heap.ArenaAllocator };

const Hooks = struct {
    fn init(allocator: std.mem.Allocator, _: usize) !Ctx {
        return .{ .scratch = std.heap.ArenaAllocator.init(allocator) };
    }
    fn deinit(_: std.mem.Allocator, ctx: *Ctx) void {
        ctx.scratch.deinit();
    }
};

var pool = try parz.Pool(Ctx).init(allocator, io, .{
    .context_init = Hooks.init,
    .context_deinit = Hooks.deinit,
});
```

Inside a callback, `worker.context()` returns the lane's context. It is not
shared between lanes.

Serial flat fallbacks use a temporary lane whose `worker.index` matches the
index passed to `context_init`: `pool.worker_count`, outside the registered
lane range. Temporary contexts remain private to each call. Their inactive
workers keep forked work local; `kickstart` leaves it for caller execution.
Already-cancelled nonempty serial calls return before constructing a context.

## Correctness rules

- A `Future` is single-use. Reinitialize it with `.{}` before forking again;
  `join`/`tryJoin` intentionally leave the embedded job unlinked without
  resetting it so the local join path stays cheap.
- `initFork` initializes unused caller-owned storage, including `undefined`
  storage or a previously joined slot. Keep its address stable until joined; do
  not copy or return an enqueued `Future` by value.
- A `Future` must be joined on the worker that forked it. Nested tasks on that
  worker share its local tail. Join every fork before propagating an error that
  could unwind its storage.
- `fork` must be followed by `join`/`tryJoin`/`joinOrCall`; do not drop a forked
  future.
- `Task.call` is the only legal way to invoke a recursive parallel function.
- A worker context is owned by its lane. Do not share it across lanes or keep
  pointers into it after the callback returns.
- `deinit` requires all caller slots released and no active flat call.

## Serial fallback

Flat calls run serially when:

- the input is smaller than `serial_threshold`;
- the work estimate is below its floor or only one useful lane remains;
- no caller slot is available;
- the target is single-threaded or WASM. With `serial_threshold = 0`, the
  caller can still execute multiple chunks serially.

The fallback is a real code path, not an error path. It uses the same callback
contract, checks cancellation, and preserves ordered errors. Every fallback
change needs a zero-worker test.

## Determinism tests

Every scheduling change needs a determinism test covering 1..N workers,
repeated runs, and identical output. `src/parallel.zig` contains the current
suite, including ordered folds, range folds, capped lanes, and cancellation
precedence.
