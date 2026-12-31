//! Bounded result/future storage, lane scheduling and ordered error selection.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");
const api = @import("../parallel.zig");
const types = @import("types.zig");
const Chunk = types.Chunk;
const Schedule = types.Schedule;
const CancelToken = @import("../cancel.zig").CancelToken;
const Scratch = @import("scratch.zig").Scratch;
const ScratchLease = @import("scratch.zig").Lease;
const ChunkCursor = @import("planning.zig").ChunkCursor;
const dynamicClaimBatch = @import("planning.zig").dynamicClaimBatch;
const Shape = @import("../scheduler/adaptive_team.zig").Shape;

const stack_bytes = 4096;
const StaticInput = struct { state: *anyopaque, lane: usize };

const Allocation = struct {
    size: usize,
    alignment: usize,

    fn of(comptime T: type, count: usize) Allocation {
        return .{ .size = count *| @sizeOf(T), .alignment = @alignOf(T) };
    }

    fn end(self: Allocation, buffer: []const u8, start: usize) usize {
        if (self.size == 0) return start;
        const padding = std.mem.alignPointerOffset(buffer.ptr + start, self.alignment) orelse return std.math.maxInt(usize);
        return start +| padding +| self.size;
    }
};

fn fits(buffer: []const u8, results: Allocation, futures: Allocation) bool {
    // Skip the address-dependent calculation when even worst-case padding fits.
    const maximum = results.size +| futures.size +| (results.alignment -| 1) +| (futures.alignment -| 1);
    if (maximum <= buffer.len) return true;
    const result_end = results.end(buffer, 0);
    return result_end <= buffer.len and futures.end(buffer, result_end) <= buffer.len;
}

fn acquireStorage(
    pool: anytype,
    scratch: ?*Scratch,
    comptime Result: type,
    comptime needs_futures: bool,
    chunks: usize,
    lanes: usize,
    schedule: Schedule,
    fallback: *std.heap.StackFallbackAllocator(stack_bytes),
) ScratchLease {
    // An acquired explicit buffer is strict. A busy explicit buffer uses
    // the same stack, pool, and allocator order as an implicit buffer.
    if (scratch) |explicit| {
        if (ScratchLease.tryAcquire(explicit)) |lease| return lease;
    }
    const P = @TypeOf(pool.*);
    const lane_count = @min(lanes, chunks);
    const future_count = if (needs_futures and lane_count > 1) lane_count else 0;
    const results = Allocation.of(Result, chunks);
    const futures = switch (schedule) {
        .dynamic => Allocation.of(core.Future(P.Context, *anyopaque, void), future_count),
        .static => Allocation.of(core.Future(P.Context, StaticInput, void), future_count),
    };
    if (!fits(&fallback.buffer, results, futures) and results.size +| futures.size <= pool.options.dispatch_scratch_bytes) {
        for (pool.dispatch_scratch) |*slot| {
            if (!fits(slot.buffer.buffer, results, futures)) continue;
            if (ScratchLease.tryAcquire(slot)) |lease| return lease;
        }
    }
    return .{ .scratch = null, .allocator = fallback.get() };
}

pub noinline fn dispatchRange(
    pool: anytype,
    task: anytype,
    team: anytype,
    comptime Input: type,
    runner: anytype,
    count: usize,
    chunks: usize,
    lanes: usize,
    schedule: Schedule,
    scratch: ?*Scratch,
    comptime exec: anytype,
) anyerror!void {
    var fallback = std.heap.stackFallback(stack_bytes, pool.allocator);
    var lease = acquireStorage(pool, scratch, anyerror!void, @TypeOf(team) == void, chunks, lanes, schedule, &fallback);
    defer lease.deinit();
    const allocator = lease.allocator;
    const results = try allocator.alloc(anyerror!void, chunks);
    defer allocator.free(results);
    try runLanes(pool, task, team, Input, runner, count, lanes, schedule, results, allocator, scratch == null, exec);
    for (results) |result| try result;
}

pub noinline fn dispatchFold(
    pool: anytype,
    task: anytype,
    team: anytype,
    comptime T: type,
    comptime Input: type,
    runner: anytype,
    count: usize,
    chunks: usize,
    lanes: usize,
    schedule: Schedule,
    scratch: ?*Scratch,
    identity: T,
    comptime exec: anytype,
    comptime combine: anytype,
) anyerror!T {
    var fallback = std.heap.stackFallback(stack_bytes, pool.allocator);
    var lease = acquireStorage(pool, scratch, anyerror!T, @TypeOf(team) == void, chunks, lanes, schedule, &fallback);
    defer lease.deinit();
    const allocator = lease.allocator;
    const results = try allocator.alloc(anyerror!T, chunks);
    defer allocator.free(results);
    try runLanes(pool, task, team, Input, runner, count, lanes, schedule, results, allocator, scratch == null, exec);
    var total = identity;
    for (results) |result| total = combine(total, try result);
    return total;
}

/// Without callback errors or cancellation, store only values and use the
/// plain-return chunk callback. Allocation errors still propagate to callers.
pub inline fn dispatchFoldValue(
    pool: anytype,
    task: anytype,
    team: anytype,
    comptime T: type,
    comptime Input: type,
    runner: anytype,
    count: usize,
    chunks: usize,
    lanes: usize,
    schedule: Schedule,
    scratch: ?*Scratch,
    identity: T,
    comptime exec: anytype,
    comptime combine: anytype,
) anyerror!T {
    if (comptime @TypeOf(team) != void) {
        const Team = @TypeOf(team.*);
        if (comptime @sizeOf(T) <= Team.fold_result_bytes and @alignOf(T) <= Team.fold_result_alignment) {
            if (scratch == null and schedule == .static and chunks == lanes and lanes > 1 and !team.fold_results_in_use) {
                return foldStaticTeam(task, team, T, Input, runner, count, lanes, identity, exec, combine);
            }
        }
    } else {
        const TeamSlot = @TypeOf(pool.*).TeamSlot;
        if (comptime @sizeOf(T) <= @sizeOf(TeamSlot.Result) and @alignOf(T) <= @alignOf(TeamSlot.Result)) {
            if (scratch == null and schedule == .static and chunks == lanes and lanes > 2 and
                lanes <= pool.parallelWorkerCount() and
                pool.tryOpenDirectAdaptive(task.worker, pool.spawned_background))
            {
                defer pool.closeAdaptiveTeam();
                return foldStaticAdaptive(pool, task, T, Input, runner, count, lanes, identity, exec, combine);
            }
        }
    }
    return dispatchFoldValueSlow(pool, task, team, T, Input, runner, count, chunks, lanes, schedule, scratch, identity, exec, combine);
}

noinline fn dispatchFoldValueSlow(
    pool: anytype,
    task: anytype,
    team: anytype,
    comptime T: type,
    comptime Input: type,
    runner: anytype,
    count: usize,
    chunks: usize,
    lanes: usize,
    schedule: Schedule,
    scratch: ?*Scratch,
    identity: T,
    comptime exec: anytype,
    comptime combine: anytype,
) anyerror!T {
    var fallback = std.heap.stackFallback(stack_bytes, pool.allocator);
    var lease = acquireStorage(pool, scratch, T, @TypeOf(team) == void, chunks, lanes, schedule, &fallback);
    defer lease.deinit();
    const allocator = lease.allocator;
    const results = try allocator.alloc(T, chunks);
    defer allocator.free(results);
    try runLanes(pool, task, team, Input, runner, count, lanes, schedule, results, allocator, scratch == null, exec);
    var total = identity;
    for (results) |result| total = combine(total, result);
    return total;
}

fn dispatchAdaptive(
    pool: anytype,
    task: anytype,
    context: *anyopaque,
    lanes: usize,
    shape: ?Shape,
    comptime allow_local_cold: bool,
    comptime run: *const fn (@TypeOf(task), *anyopaque, usize) void,
) void {
    var remaining = lanes;
    const cold = if (comptime (builtin.os.tag == .macos and allow_local_cold))
        (if (shape) |s| pool.adaptive_team.coldPlan(lanes - 1, s, run, pool.io) else @TypeOf(pool.adaptive_team).Cold{})
    else
        @TypeOf(pool.adaptive_team).Cold{};
    if (cold.start) |start| {
        const budget = @TypeOf(pool.adaptive_team).max_local_work_ns;
        var check_budget = true;
        while (remaining != 0) {
            remaining -= 1;
            run(task, context, remaining);
            if (check_budget and remaining > 1) {
                const done = lanes - remaining;
                if (done == 1 or (done & 3) == 0) {
                    const elapsed = start.durationTo(std.Io.Clock.awake.now(pool.io)).nanoseconds;
                    if (elapsed * @as(i96, @intCast(lanes)) > budget * @as(i96, @intCast(done)))
                        break;
                    if (done == 1 and lanes <= 8 and elapsed * @as(i96, @intCast(lanes * 2)) <= budget)
                        check_budget = false;
                }
            }
        }
        if (remaining != 0) pool.adaptive_team.recordCold(lanes - 1, shape.?, run, true);
        if (remaining == 0) return;
    }
    const width = remaining - 1;
    const round = pool.adaptive_team.publish(width, pool.spawned_background, context, shape, allow_local_cold, run);
    if (round.wake_count != 0) pool.wakeAdaptiveTeam(round.wake_count);
    pool.adaptive_team.assist(task, width, round, context, shape, run, pool.io, cold.sample);
}

fn foldStaticAdaptive(
    pool: anytype,
    task: anytype,
    comptime T: type,
    comptime Input: type,
    runner: anytype,
    count: usize,
    lanes: usize,
    identity: T,
    comptime exec: anytype,
    comptime combine: anytype,
) T {
    const Task = @TypeOf(task.*);
    const State = struct {
        slots: [*]@TypeOf(pool.*).TeamSlot,
        runner: @TypeOf(runner),
        size: usize,
        extra: usize,

        fn run(t: *Task, raw: *anyopaque, index: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const start = index * self.size + @min(index, self.extra);
            const chunk = Chunk{ .start = start, .end = start + self.size + @intFromBool(index < self.extra) };
            const result: *T = @ptrCast(&self.slots[index].result.bytes);
            result.* = t.call(T, exec, Input{ .runner = self.runner, .chunk = chunk });
        }
    };
    const slots = pool.adaptive_team.completions.ptr;
    var state = State{ .slots = slots, .runner = runner, .size = count / lanes, .extra = count % lanes };
    dispatchAdaptive(pool, task, &state, lanes, .{ .items = count, .chunks = lanes }, true, State.run);
    var total = identity;
    for (slots[0..lanes]) |*slot| {
        const result: *const T = @ptrCast(&slot.result.bytes);
        total = combine(total, result.*);
    }
    return total;
}

fn foldStaticTeam(
    task: anytype,
    team: anytype,
    comptime T: type,
    comptime Input: type,
    runner: anytype,
    count: usize,
    lanes: usize,
    identity: T,
    comptime exec: anytype,
    comptime combine: anytype,
) T {
    const Task = @TypeOf(task.*);
    const State = struct {
        slots: [*]@TypeOf(team.*).PoolType.TeamSlot,
        runner: @TypeOf(runner),
        size: usize,
        extra: usize,

        fn run(t: *Task, raw: *anyopaque, index: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const start = index * self.size + @min(index, self.extra);
            const chunk = Chunk{ .start = start, .end = start + self.size + @intFromBool(index < self.extra) };
            const result: *T = @ptrCast(&self.slots[index].result.bytes);
            result.* = t.call(T, exec, Input{ .runner = self.runner, .chunk = chunk });
        }
    };
    // Keep the slots borrowed through the last user combine, which may
    // itself dispatch a nested fold on the owner.
    team.fold_results_in_use = true;
    defer team.fold_results_in_use = false;
    const slots = team.foldSlots();
    var state = State{ .slots = slots, .runner = runner, .size = count / lanes, .extra = count % lanes };
    team.dispatchStatic(task, &state, lanes, .{ .items = count, .chunks = lanes }, State.run);
    var total = identity;
    for (slots[0..lanes]) |*slot| {
        const result: *const T = @ptrCast(&slot.result.bytes);
        total = combine(total, result.*);
    }
    return total;
}

/// One future per lane bounds the number of simultaneous chunk callbacks.
/// Dynamic lanes claim disjoint result slots; static lanes own contiguous
/// spans. All futures are joined before ordered reduction. The caller's
/// future is the retained local tail and runs before any waits.
fn runLanes(
    pool: anytype,
    task: anytype,
    team: anytype,
    comptime Input: type,
    runner: anytype,
    count: usize,
    requested_lanes: usize,
    schedule: Schedule,
    results: anytype,
    allocator: std.mem.Allocator,
    allow_direct: bool,
    comptime exec: anytype,
) anyerror!void {
    const Result = @typeInfo(@TypeOf(results)).pointer.child;
    const lanes = @min(requested_lanes, results.len);
    if (lanes == 1) {
        var cursor = ChunkCursor.init(count, results.len);
        for (results) |*result| result.* = task.call(Result, exec, Input{ .runner = runner, .chunk = cursor.next() });
        return;
    }

    return switch (schedule) {
        .dynamic => runDynamicLanes(pool, task, team, Input, runner, count, lanes, results, allocator, allow_direct, exec),
        .static => runStaticLanes(pool, task, team, Input, runner, count, lanes, results, allocator, allow_direct, exec),
    };
}

fn runDynamicLanes(
    pool: anytype,
    task: anytype,
    team: anytype,
    comptime Input: type,
    runner: anytype,
    count: usize,
    lanes: usize,
    results: anytype,
    allocator: std.mem.Allocator,
    allow_direct: bool,
    comptime exec: anytype,
) anyerror!void {
    const P = @TypeOf(pool.*);
    const Task = P.TaskType;
    const Runner = @TypeOf(runner);
    const Result = @typeInfo(@TypeOf(results)).pointer.child;

    const Cursor = struct {
        // A claim invalidates this line on other cores. Keep the partition
        // metadata and callback input on a separate line.
        next: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
    };
    const State = struct {
        const fast_chunk_ns: i96 = 1000;

        runner: Runner,
        results: []Result,
        io: std.Io,
        size: usize,
        extra: usize,
        lanes: usize,
        max_batch: usize,
        tail_start: usize,
        cursor: Cursor = .{},

        fn run(t: *Task, raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.max_batch == 1) {
                while (true) {
                    const index = self.cursor.next.fetchAdd(1, .monotonic);
                    if (index >= self.results.len) return;
                    self.execute(t, index);
                }
            }
            var batch: usize = 1;
            var heavy_streak: usize = 0;
            var skip_clock: usize = 0;
            var last_time = std.Io.Clock.awake.now(self.io);
            while (true) {
                var claim_size = batch;
                if (claim_size > 1) {
                    const cur = self.cursor.next.load(.monotonic);
                    if (cur >= self.tail_start) {
                        claim_size = 1;
                    } else {
                        const remaining = self.tail_start - cur;
                        claim_size = @min(claim_size, @max(@as(usize, 1), remaining / self.lanes));
                    }
                }
                const first = self.cursor.next.fetchAdd(claim_size, .monotonic);
                if (first >= self.results.len) return;
                const end = @min(first +| claim_size, self.results.len);
                for (first..end) |index| self.execute(t, index);
                if (first >= self.tail_start) continue;
                if (skip_clock != 0) {
                    skip_clock -= 1;
                    if (skip_clock == 0) last_time = std.Io.Clock.awake.now(self.io);
                    continue;
                }
                const now = std.Io.Clock.awake.now(self.io);
                const elapsed_ns = last_time.durationTo(now).nanoseconds;
                last_time = now;
                const ran_ns = @as(i96, @intCast(end - first)) * fast_chunk_ns;
                if (elapsed_ns < ran_ns) {
                    heavy_streak = 0;
                    const mult: usize = if (elapsed_ns * 4 < ran_ns) 4 else 2;
                    batch = @min(self.max_batch, batch * mult);
                } else {
                    batch = 1;
                    if (elapsed_ns >= ran_ns * 4) {
                        heavy_streak += 1;
                        if (heavy_streak >= 2) skip_clock = 7;
                    } else {
                        heavy_streak = 0;
                    }
                }
            }
        }

        inline fn execute(self: *@This(), t: *Task, index: usize) void {
            const start = index * self.size + @min(index, self.extra);
            const chunk = Chunk{ .start = start, .end = start + self.size + @intFromBool(index < self.extra) };
            self.results[index] = t.call(Result, exec, Input{ .runner = self.runner, .chunk = chunk });
        }
    };
    const max_batch = dynamicClaimBatch(results.len, lanes);
    var state = State{
        .runner = runner,
        .results = results,
        .io = pool.io,
        .size = count / results.len,
        .extra = count % results.len,
        .lanes = lanes,
        .max_batch = max_batch,
        .tail_start = results.len -| (lanes *| 2),
    };
    const TeamRun = struct {
        fn run(t: *Task, raw: *anyopaque, _: usize) void {
            State.run(t, raw);
        }
    };
    const shape = Shape{ .items = count, .chunks = results.len };
    if (comptime @TypeOf(team) != void) {
        team.dispatchDynamic(task, &state, lanes, shape, TeamRun.run);
        return;
    }
    if (allow_direct and lanes > 2 and lanes <= pool.parallelWorkerCount() and
        pool.tryOpenDirectAdaptive(task.worker, pool.spawned_background))
    {
        defer pool.closeAdaptiveTeam();
        dispatchAdaptive(pool, task, &state, lanes, shape, false, TeamRun.run);
        return;
    }
    const Fut = core.Future(P.Context, *anyopaque, void);
    const futures = try allocator.alloc(Fut, lanes);
    defer allocator.free(futures);
    for (futures) |*future| future.initFork(task, State.run, &state);
    pool.kickstart(task.worker, lanes);
    futures[lanes - 1].joinOrCall(task, State.run);
    for (futures[0 .. lanes - 1]) |*future| future.joinOrCall(task, State.run);
}

fn runStaticLanes(
    pool: anytype,
    task: anytype,
    team: anytype,
    comptime Input: type,
    runner: anytype,
    count: usize,
    lanes: usize,
    results: anytype,
    allocator: std.mem.Allocator,
    allow_direct: bool,
    comptime exec: anytype,
) anyerror!void {
    const P = @TypeOf(pool.*);
    const Task = P.TaskType;
    const Runner = @TypeOf(runner);
    const Result = @typeInfo(@TypeOf(results)).pointer.child;

    const State = struct {
        runner: Runner,
        results: []Result,
        size: usize,
        extra: usize,
        span_size: usize,
        span_extra: usize,

        fn execute(self: *@This(), t: *Task, index: usize) void {
            const start = index * self.size + @min(index, self.extra);
            const chunk = Chunk{ .start = start, .end = start + self.size + @intFromBool(index < self.extra) };
            self.results[index] = t.call(Result, exec, Input{ .runner = self.runner, .chunk = chunk });
        }

        fn runLane(self: *@This(), t: *Task, lane: usize) void {
            var index = lane * self.span_size + @min(lane, self.span_extra);
            const end = index + self.span_size + @intFromBool(lane < self.span_extra);
            while (index < end) : (index += 1) self.execute(t, index);
        }
    };
    const LaneExec = struct {
        fn run(t: *Task, input: StaticInput) void {
            const state: *State = @ptrCast(@alignCast(input.state));
            state.runLane(t, input.lane);
        }
    };
    var state = State{
        .runner = runner,
        .results = results,
        .size = count / results.len,
        .extra = count % results.len,
        .span_size = results.len / lanes,
        .span_extra = results.len % lanes,
    };
    const TeamRun = struct {
        fn run(t: *Task, raw: *anyopaque, lane: usize) void {
            LaneExec.run(t, .{ .state = raw, .lane = lane });
        }
    };
    if (comptime @TypeOf(team) != void) {
        team.dispatchStatic(task, &state, lanes, .{ .items = count, .chunks = results.len }, TeamRun.run);
        return;
    }
    if (allow_direct and lanes > 2 and lanes <= pool.parallelWorkerCount() and
        pool.tryOpenDirectAdaptive(task.worker, pool.spawned_background))
    {
        defer pool.closeAdaptiveTeam();
        dispatchAdaptive(pool, task, &state, lanes, .{ .items = count, .chunks = results.len }, true, TeamRun.run);
        return;
    }
    const Fut = core.Future(P.Context, StaticInput, void);
    const futures = try allocator.alloc(Fut, lanes);
    defer allocator.free(futures);
    for (futures, 0..) |*future, lane| {
        future.initFork(task, LaneExec.run, .{ .state = &state, .lane = lane });
    }
    pool.kickstart(task.worker, lanes);
    futures[lanes - 1].joinOrCall(task, LaneExec.run);
    for (futures[0 .. lanes - 1]) |*future| future.joinOrCall(task, LaneExec.run);
}

test "capped allocation failures release caller slots before invoking callbacks" {
    const Run = struct {
        fn range(_: *core.Worker(void), calls: *usize, _: Chunk) anyerror!void {
            calls.* += 1;
        }
        fn map(_: *core.Worker(void), _: void, index: usize) anyerror!u64 {
            return index;
        }
        fn combine(a: u64, b: u64) u64 {
            return a + b;
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pool = try core.Pool(void).init(failing.allocator(), std.testing.io, .{
        .workers = 3,
        .max_workers = 3,
        .max_callers = 1,
        // Exercise the stack/heap fallback allocation failure path.
        .dispatch_scratch_count = 0,
    });
    defer pool.deinit();
    try pool.start();
    if (pool.parallelWorkerCount() <= 2) return error.SkipZigTest;
    failing.fail_index = failing.alloc_index;
    var calls: usize = 0;
    // The range results fill the 4 KiB buffer, so lane-future allocation
    // fails. No jobs have been forked at the point either allocation fails.
    try std.testing.expectError(error.OutOfMemory, api.parallelForRange(&pool, &calls, 4096, .{
        .max_workers = 2,
        .chunks_per_worker = 1024,
        .serial_threshold = 0,
    }, Run.range));
    try std.testing.expectEqual(@as(usize, 0), calls);
    const caller = pool.claimCaller().?;
    pool.releaseCaller(caller);
    // The larger fold result array requires the fallback allocator itself.
    try std.testing.expectError(error.OutOfMemory, api.parallelFold(
        &pool,
        u64,
        {},
        4096,
        .{ .max_workers = 2, .chunks_per_worker = 512, .serial_threshold = 0 },
        0,
        Run.map,
        Run.combine,
    ));
    const again = pool.claimCaller().?;
    pool.releaseCaller(again);
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(u64, 8386560), try api.parallelFold(
        &pool,
        u64,
        {},
        4096,
        .{ .max_workers = 2, .chunks_per_worker = 512, .serial_threshold = 0 },
        0,
        Run.map,
        Run.combine,
    ));
}

test "capped nested calls and cancellation drain their lane futures" {
    const n = 32;
    const State = struct {
        counts: [n]std.atomic.Value(u32) = [_]std.atomic.Value(u32){.init(0)} ** n,
        token: CancelToken = .{},

        fn inner(_: *core.Worker(void), self: *@This(), index: usize) anyerror!void {
            _ = self.counts[index].fetchAdd(1, .monotonic);
        }
        fn outer(w: *core.Worker(void), self: *@This(), _: usize) anyerror!void {
            try api.parallelFor(w.pool, self, n, .{ .max_workers = 2, .serial_threshold = 0 }, inner);
        }
        fn cancelling(_: *core.Worker(void), self: *@This(), index: usize) anyerror!void {
            if (index == 2) self.token.cancel();
        }
    };
    for ([_]usize{ 0, 3 }) |workers| {
        var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{
            .workers = workers,
            .max_workers = workers,
            .max_callers = 2,
        });
        defer pool.deinit();
        try pool.start();
        var state = State{};
        try api.parallelFor(&pool, &state, n, .{ .max_workers = 2, .serial_threshold = 0 }, State.outer);
        for (state.counts) |count| try std.testing.expectEqual(@as(u32, n), count.load(.monotonic));
        try std.testing.expectError(error.Cancelled, api.parallelFor(&pool, &state, n, .{
            .max_workers = 2,
            .max_chunks = 8,
            .serial_threshold = 0,
            .cancel = &state.token,
        }, State.cancelling));
        const caller = pool.claimCaller().?;
        pool.releaseCaller(caller);
    }
}

test "parallelFold covers stack and heap dispatch storage" {
    const io = std.testing.io;
    var pool = try core.Pool(void).init(std.testing.allocator, io, .{
        .workers = 4,
        .max_workers = 4,
        .max_callers = 1,
        .max_execute_states = 512,
        .worker_stack_size = 1 * 1024 * 1024,
    });
    defer pool.deinit();
    try pool.start();

    const n = 4096;
    const Map = struct {
        fn map(_: *core.Worker(void), _: void, index: usize) anyerror!u64 {
            return index;
        }
    };
    const Add = struct {
        fn combine(a: u64, b: u64) u64 {
            return a + b;
        }
    };
    const expected = @as(u64, n - 1) * @as(u64, n) / 2;

    // The chunk results and lane futures fit in the stack fallback buffer.
    const stack_total = try api.parallelFold(
        &pool,
        u64,
        {},
        n,
        .{ .min_chunk = 64, .chunks_per_worker = 16, .serial_threshold = 0 },
        0,
        Map.map,
        Add.combine,
    );
    try std.testing.expectEqual(expected, stack_total);

    // The larger result array must use the pool allocator fallback.
    const heap_total = try api.parallelFold(
        &pool,
        u64,
        {},
        n,
        .{ .min_chunk = 1, .chunks_per_worker = 128, .serial_threshold = 0 },
        0,
        Map.map,
        Add.combine,
    );
    try std.testing.expectEqual(expected, heap_total);
}

test "uncancelled infallible fold fits 256 u64 results and lane futures on the stack" {
    const Run = struct {
        fn map(_: *core.Worker(void), _: void, index: usize) u64 {
            return index;
        }
        fn range(_: *core.Worker(void), _: void, chunk: Chunk) u64 {
            return (chunk.start + chunk.end - 1) * (chunk.end - chunk.start) / 2;
        }
        fn add(a: u64, b: u64) u64 {
            return a + b;
        }
    };
    for (0..5) |workers| {
        for ([_]usize{ 0, 16 }) |states| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var pool = try core.Pool(void).init(failing.allocator(), std.testing.io, .{
                .workers = workers,
                .max_workers = workers,
                .max_callers = 1,
                .max_execute_states = states,
            });
            defer pool.deinit();
            try pool.start();
            const allocated = failing.alloc_index;
            failing.fail_index = allocated;
            for (0..3) |_| {
                const result = try api.parallelFoldInfallible(&pool, u64, {}, 4096, .{
                    .min_chunk = 1,
                    .max_chunks = 256,
                    .chunks_per_worker = 256,
                    .serial_threshold = 0,
                }, 0, Run.map, Run.add);
                try std.testing.expectEqual(@as(u64, 8386560), result);
                try std.testing.expectEqual(allocated, failing.alloc_index);
                try std.testing.expect(!failing.has_induced_failure);
                const range_result = try api.parallelFoldRangeInfallible(&pool, u64, {}, 4096, .{
                    .min_chunk = 1,
                    .max_chunks = 256,
                    .chunks_per_worker = 256,
                    .serial_threshold = 0,
                }, 0, Run.range, Run.add);
                try std.testing.expectEqual(@as(u64, 8386560), range_result);
                try std.testing.expectEqual(allocated, failing.alloc_index);
                try std.testing.expect(!failing.has_induced_failure);
                const caller = pool.claimCaller().?;
                pool.releaseCaller(caller);
            }
        }
    }
}

test "infallible value dispatch allocation failures release caller before callbacks" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Packet = struct { words: [8]u64 = @splat(0) };
    const Run = struct {
        fn map(_: *core.Worker(void), calls: *std.atomic.Value(usize), index: usize) u64 {
            _ = calls.fetchAdd(1, .monotonic);
            return index;
        }
        fn packet(w: *core.Worker(void), calls: *std.atomic.Value(usize), index: usize) Packet {
            return .{ .words = @splat(map(w, calls, index)) };
        }
        fn range(_: *core.Worker(void), calls: *std.atomic.Value(usize), chunk: Chunk) u64 {
            _ = calls.fetchAdd(1, .monotonic);
            return (chunk.start + chunk.end - 1) * (chunk.end - chunk.start) / 2;
        }
        fn add(a: u64, b: u64) u64 {
            return a + b;
        }
        fn combine(a: Packet, b: Packet) Packet {
            var result: Packet = undefined;
            for (&result.words, a.words, b.words) |*out, left, right| out.* = left + right;
            return result;
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pool = try core.Pool(void).init(failing.allocator(), std.testing.io, .{
        .workers = 1,
        .max_workers = 1,
        .max_callers = 1,
        // Exercise the stack/heap fallback allocation failure path.
        .dispatch_scratch_count = 0,
    });
    defer pool.deinit();
    try pool.start();
    if (pool.parallelWorkerCount() < 2) return error.SkipZigTest;
    failing.fail_index = failing.alloc_index;
    var calls = std.atomic.Value(usize).init(0);
    try std.testing.expectError(error.OutOfMemory, api.parallelFoldInfallible(&pool, u64, &calls, 4096, .{
        .min_chunk = 1,
        .max_chunks = 1024,
        .chunks_per_worker = 1024,
        .serial_threshold = 0,
    }, 0, Run.map, Run.add));
    try std.testing.expectEqual(@as(usize, 0), calls.load(.monotonic));
    const caller = pool.claimCaller().?;
    pool.releaseCaller(caller);
    try std.testing.expectError(error.OutOfMemory, api.parallelFoldRangeInfallible(&pool, u64, &calls, 4096, .{
        .min_chunk = 1,
        .max_chunks = 1024,
        .chunks_per_worker = 1024,
        .serial_threshold = 0,
    }, 0, Run.range, Run.add));
    try std.testing.expectEqual(@as(usize, 0), calls.load(.monotonic));
    const after_range = pool.claimCaller().?;
    pool.releaseCaller(after_range);
    // The value array fits exactly; allocation of lane futures must fail.
    try std.testing.expectError(error.OutOfMemory, api.parallelFoldInfallible(&pool, Packet, &calls, 64, .{
        .min_chunk = 1,
        .max_chunks = 64,
        .chunks_per_worker = 64,
        .serial_threshold = 0,
    }, .{}, Run.packet, Run.combine));
    try std.testing.expectEqual(@as(usize, 0), calls.load(.monotonic));
    const again = pool.claimCaller().?;
    pool.releaseCaller(again);
    failing.fail_index = std.math.maxInt(usize);
    const result = try api.parallelFoldInfallible(&pool, Packet, &calls, 64, .{
        .min_chunk = 1,
        .max_chunks = 64,
        .chunks_per_worker = 64,
        .serial_threshold = 0,
    }, .{}, Run.packet, Run.combine);
    try std.testing.expectEqual(@as(usize, 64), calls.load(.monotonic));
    for (result.words) |word| try std.testing.expectEqual(@as(u64, 2016), word);
}

test "pool dispatch scratch reuses storage for high chunk counts" {
    const Run = struct {
        fn map(_: *core.Worker(void), _: void, index: usize) u64 {
            return index;
        }
        fn add(a: u64, b: u64) u64 {
            return a + b;
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pool = try core.Pool(void).init(failing.allocator(), std.testing.io, .{
        .workers = 2,
        .max_workers = 2,
        .max_callers = 1,
        .dispatch_scratch_count = 1,
        .dispatch_scratch_bytes = 64 * 1024,
    });
    defer pool.deinit();
    try pool.start();
    const allocated = failing.alloc_index;
    failing.fail_index = allocated;
    for (0..3) |_| {
        try std.testing.expectEqual(@as(u64, 8386560), try api.parallelFoldInfallible(&pool, u64, {}, 4096, .{
            .min_chunk = 1,
            .max_chunks = 1024,
            .chunks_per_worker = 1024,
            .serial_threshold = 0,
        }, 0, Run.map, Run.add));
    }
    try std.testing.expectEqual(allocated, failing.alloc_index);
    try std.testing.expect(!failing.has_induced_failure);
}

test "busy explicit scratch can use another pool slot before the heap" {
    const Run = struct {
        fn map(_: *core.Worker(void), _: void, index: usize) u64 {
            return index;
        }
        fn add(a: u64, b: u64) u64 {
            return a + b;
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pool = try core.Pool(void).init(failing.allocator(), std.testing.io, .{
        .max_workers = 0,
        .max_callers = 1,
        .dispatch_scratch_count = 2,
        .dispatch_scratch_bytes = 8192,
    });
    defer pool.deinit();
    try pool.start();
    failing.fail_index = failing.alloc_index;
    var bytes: [1]u8 = undefined;
    var explicit = Scratch.init(&bytes);
    _ = explicit.acquire().?;
    defer explicit.release();
    const first = &pool.dispatch_scratch[0];
    _ = first.acquire().?;
    defer first.release();
    const options = api.Options{ .serial_threshold = 0, .chunks_per_worker = 1024, .scratch = &explicit };
    try std.testing.expectEqual(@as(u64, 523776), try api.parallelFoldInfallible(&pool, u64, {}, 1024, options, 0, Run.map, Run.add));
    try std.testing.expect(!failing.has_induced_failure);

    const second = &pool.dispatch_scratch[1];
    _ = second.acquire().?;
    defer second.release();
    try std.testing.expectError(error.OutOfMemory, api.parallelFoldInfallible(&pool, u64, {}, 1024, options, 0, Run.map, Run.add));
}

test "dispatch scratch fit accounts for both alignments and zero-sized allocations" {
    var bytes: [128]u8 align(64) = undefined;
    const results = Allocation.of(u16, 3);
    const futures = Allocation.of(u64, 2);
    try std.testing.expect(fits(bytes[1..24], results, futures));
    try std.testing.expect(!fits(bytes[1..23], results, futures));
    try std.testing.expect(fits(bytes[1..8], results, Allocation.of(u64, 0)));
    try std.testing.expect(!fits(bytes[1..7], results, Allocation.of(u64, 0)));
}

test "adaptive dynamic batching and direct adaptive static folds are deterministic across worker counts" {
    const Run = struct {
        fn skewedRange(_: *core.Worker(void), _: void, chunk: Chunk) u64 {
            var total: u64 = 0;
            for (chunk.start..chunk.end) |i| {
                var x: u64 = @intCast(i +% 1);
                const rounds: usize = if (i < 512) 48 else 2;
                for (0..rounds) |_| {
                    x = x *% 6364136223846793005 +% 1442695040888963407;
                    x ^= x >> 17;
                }
                total +%= x;
            }
            return total;
        }
        fn orderedCombine(a: u64, b: u64) u64 {
            // Non-commutative combine verifies chunk-index ordering.
            return (a *% 1315423911) ^ (b +% 0x9e3779b97f4a7c15);
        }
    };
    const count: usize = 4096;
    for ([_]Schedule{ .static, .dynamic }) |schedule| {
        for ([_]usize{ 1, 16, 63 }) |chunks_per_worker| {
            var reference: ?u64 = null;
            for (0..6) |workers| {
                var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{
                    .workers = workers,
                    .max_workers = workers,
                    .max_callers = 1,
                });
                defer pool.deinit();
                try pool.start();
                const lanes = pool.parallelWorkerCount();
                const chunks = @min(count, lanes * chunks_per_worker);
                var expected: u64 = 0;
                var cursor = ChunkCursor.init(count, chunks);
                for (0..chunks) |_| {
                    expected = Run.orderedCombine(expected, Run.skewedRange(undefined, {}, cursor.next()));
                }
                for (0..5) |_| {
                    const actual = try api.parallelFoldRangeInfallible(&pool, u64, {}, count, .{
                        .serial_threshold = 0,
                        .min_chunk = 1,
                        .max_chunks = chunks,
                        .chunks_per_worker = chunks_per_worker,
                        .schedule = schedule,
                    }, 0, Run.skewedRange, Run.orderedCombine);
                    try std.testing.expectEqual(expected, actual);
                }
                if (workers == 0) reference = expected;
            }
            try std.testing.expect(reference != null);
        }
    }
}
