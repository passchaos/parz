//! A scoped team for repeated flat dispatch. Each background lane enters the
//! scope through the ordinary kickstart protocol and keeps its own context.
const std = @import("std");
const core = @import("../core.zig");

const max_lanes = 64;
const sealed = @as(usize, 1) << (@bitSizeOf(usize) - 1);

pub const WaitPolicy = enum {
    /// Release idle CPU time between rounds.
    passive,
    /// Poll between rounds. Use for a short burst on dedicated CPUs.
    active,
};

pub const Options = struct {
    /// Includes the caller. Zero uses the pool budget up to 64 lanes.
    max_workers: usize = 0,
    wait_policy: WaitPolicy = .passive,
    /// Wait up to this duration for the startup jobs offered to the pool.
    /// Zero takes the ready lanes immediately after publication.
    startup_timeout_ns: u64 = 2 * std.time.ns_per_ms,
};

pub fn Team(comptime Ctx: type) type {
    return struct {
        const Self = @This();
        pub const is_parz_team = true;
        pub const PoolType = core.Pool(Ctx);
        const Task = core.Task(Ctx);
        const Future = core.Future(Ctx, *Self, void);
        const Worker = core.Worker(Ctx);
        const Run = *const fn (*Task, *anyopaque, usize) void;
        pub const fold_result_bytes = 32;
        pub const fold_result_alignment = 16;
        const Completion = struct {
            epoch: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
            result: [fold_result_bytes]u8 align(fold_result_alignment) = undefined,
        };
        const Command = struct {
            run: Run,
            context: *anyopaque,
            background_lanes: usize,
        };
        const Publication = struct {
            // Keep the command with the word observed by waiting workers.
            epoch: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
            command: Command = undefined,
            stopping: bool = false,
        };

        caller: *Worker,
        wait_policy: WaitPolicy,
        expected: usize = 0,
        joined: std.atomic.Value(usize) = .init(0),
        ready: std.Io.Event = .unset,
        background_lanes: usize = 0,
        publication: Publication = .{},
        running: bool = false,
        fold_results_in_use: bool = false,
        completions: [max_lanes]Completion = @splat(.{}),

        /// Number of lanes available to a flat call. A nested call on the
        /// owner uses the current lane while a command is in flight.
        pub fn laneCount(self: *const Self) usize {
            return if (self.running) 1 else self.background_lanes + 1;
        }

        pub fn foldResult(self: *Self, comptime T: type, lane: usize) *T {
            comptime std.debug.assert(@sizeOf(T) <= fold_result_bytes and @alignOf(T) <= fold_result_alignment);
            return @ptrCast(&self.completions[lane].result);
        }

        fn joinTeam(self: *Self) ?usize {
            var count = self.joined.load(.monotonic);
            while (count & sealed == 0) {
                count = self.joined.cmpxchgWeak(count, count + 1, .acq_rel, .monotonic) orelse return count;
            }
            return null;
        }

        fn workerLoop(task: *Task, self: *Self) void {
            const index = self.joinTeam() orelse return;
            const io = self.caller.pool.io;
            const policy = self.wait_policy;
            if (index + 1 == self.expected) self.ready.set(io);
            const completion = &self.completions[index].epoch;
            const publication = &self.publication;
            var seen: u32 = 0;
            while (true) {
                const epoch = waitForChange(policy, io, &publication.epoch, seen);
                if (publication.stopping) return;

                // Every registered worker acknowledges each generation,
                // including workers outside a call's smaller lane budget.
                const command = publication.command;
                if (index < command.background_lanes) command.run(task, command.context, index);
                completion.store(epoch, .release);
                if (policy == .passive) io.futexWake(u32, &completion.raw, 1);
                seen = epoch;
            }
        }

        fn publish(self: *Self) u32 {
            const word = &self.publication.epoch;
            const epoch = word.load(.monotonic) +% 1;
            word.store(epoch, .release);
            if (self.wait_policy == .passive) {
                self.caller.pool.io.futexWake(u32, &word.raw, @intCast(self.background_lanes));
            }
            return epoch;
        }

        /// Internal flat dispatch protocol. Call from the team's owner.
        pub fn dispatch(self: *Self, task: *Task, context: *anyopaque, lanes: usize, comptime run: Run) void {
            std.debug.assert(!self.running and lanes > 1 and lanes <= self.laneCount());
            self.running = true;
            defer self.running = false;
            self.publication.command = .{ .run = run, .context = context, .background_lanes = lanes - 1 };
            const epoch = self.publish();
            run(task, context, lanes - 1);

            const io = self.caller.pool.io;
            for (self.completions[0..self.background_lanes]) |*slot| {
                const completion = &slot.epoch;
                const old = completion.load(.acquire);
                if (old != epoch) _ = waitForChange(self.wait_policy, io, completion, old);
            }
        }
    };
}

fn waitForChange(policy: WaitPolicy, io: std.Io, word: *const std.atomic.Value(u32), seen: u32) u32 {
    while (true) {
        const epoch = word.load(.acquire);
        if (epoch != seen) return epoch;
        switch (policy) {
            .passive => io.futexWaitUncancelable(u32, &word.raw, seen),
            .active => std.atomic.spinLoopHint(),
        }
    }
}

fn retain(_: anytype, _: void) void {}

fn waitForAdmission(ready: *std.Io.Event, io: std.Io, timeout_ns: u64) void {
    if (timeout_ns == 0 or ready.isSet()) return;
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake });
    while (!ready.isSet()) {
        ready.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
            error.Canceled => return,
            error.Timeout => if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return,
        };
    }
}

/// Run `body(team, shared)` while the caller owns a temporary team. Pass the
/// team to the same flat APIs that accept a Pool or Worker. All team jobs join
/// before this function returns, including when the body returns an error.
/// The team pointer is valid only on the caller's thread and inside the body.
pub fn withTeam(
    caller: anytype,
    options: Options,
    shared: anytype,
    comptime body: anytype,
) @typeInfo(@TypeOf(body)).@"fn".return_type.? {
    const pool = caller.pool;
    const T = Team(@TypeOf(pool.*).Context);
    const budget = if (options.max_workers != 0) @min(options.max_workers, max_lanes) else max_lanes;
    const requested = if (caller.active.load(.monotonic) and caller.job_head.isTail() and
        @atomicLoad(?*anyopaque, &caller.shared_head.next_or_null, .acquire) == null)
        @min(budget - 1, pool.spawned_background, pool.execute_states.len)
    else
        0;
    var team = T{ .caller = caller, .wait_policy = options.wait_policy };
    if (requested == 0) return body(&team, shared);

    var task = caller.beginFlat();
    var jobs: [max_lanes - 1]T.Future = undefined;
    for (jobs[0..requested]) |*job| job.initFork(&task, T.workerLoop, &team);
    var tail: core.Future(@TypeOf(pool.*).Context, void, void) = undefined;
    tail.initFork(&task, retain, {});
    pool.kickstartAvailable(caller, requested, &team.expected);
    // Startup futures are internal. Call the local fallbacks directly so a
    // heartbeat tick cannot offer jobs beyond the admission budget.
    if (!tail.tryJoin(&task)) retain(&task, {});

    if (team.expected != 0) waitForAdmission(&team.ready, pool.io, options.startup_timeout_ns);
    team.background_lanes = team.joined.fetchOr(sealed, .acq_rel);
    var unoffered = requested;
    while (unoffered > team.expected) {
        unoffered -= 1;
        const job = &jobs[unoffered];
        if (!job.tryJoin(&task)) T.workerLoop(&task, job.getInput());
    }
    if (team.background_lanes < team.expected) {
        // Remove unclaimed startup jobs before the body can publish other
        // work on this caller. A concurrent pick-up will see sealed (or is
        // already admitted) and remains owned by the join on scope exit.
        for (jobs[0..team.expected]) |*job| {
            if (job.job.state() != .queued_shared) continue;
            if (!pool.reclaimShared(caller, &job.job)) continue;
            T.workerLoop(&task, job.getInput());
            job.job = .pending();
        }
    }
    defer {
        team.publication.stopping = true;
        if (team.background_lanes != 0) _ = team.publish();
        for (jobs[0..team.expected]) |*job| {
            if (job.job.handler != null) job.joinOrCall(&task, T.workerLoop);
        }
    }
    return body(&team, shared);
}

test "scoped teams preserve results and errors across worker counts" {
    const api = @import("../parallel.zig");
    const Sequence = struct {
        hash: u64 = 0,
        factor: u64 = 1,

        fn combine(a: @This(), b: @This()) @This() {
            return .{ .hash = a.hash *% b.factor +% b.hash, .factor = a.factor *% b.factor };
        }
        fn map(_: *core.Worker(void), _: void, index: usize) @This() {
            return .{ .hash = index + 1, .factor = 127 };
        }
    };
    const Check = struct {
        lanes: usize,
        expected: Sequence,

        fn fail(_: *core.Worker(void), _: void, chunk: api.Chunk) anyerror!void {
            return if (chunk.start == 0) error.FirstChunk else error.LaterChunk;
        }

        fn run(team: *Team(void), check: @This()) anyerror!void {
            try std.testing.expectEqual(check.lanes, team.laneCount());
            for ([_]api.Schedule{ .static, .dynamic }) |schedule| {
                for (0..8) |round| {
                    const options = api.Options{
                        .serial_threshold = 0,
                        .max_workers = if (round % 2 == 0) 2 else 0,
                        .chunks_per_worker = if (round % 4 < 2) 1 else 4,
                        .schedule = schedule,
                    };
                    const result = try api.parallelFoldInfallible(team, Sequence, {}, 128, options, .{}, Sequence.map, Sequence.combine);
                    try std.testing.expectEqualDeep(check.expected, result);
                    try std.testing.expectError(error.FirstChunk, api.parallelForRange(team, {}, 128, options, fail));
                }
            }
        }
    };

    var expected = Sequence{};
    for (0..128) |i| expected = Sequence.combine(expected, .{ .hash = i + 1, .factor = 127 });
    for (0..5) |workers| {
        var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .workers = workers, .max_workers = workers });
        defer pool.deinit();
        try pool.start();
        const caller = pool.claimFlatCaller().?;
        defer pool.releaseCaller(caller);
        for ([_]WaitPolicy{ .passive, .active }) |policy| {
            try withTeam(caller, .{ .wait_policy = policy, .startup_timeout_ns = std.time.ns_per_s }, Check{
                .lanes = pool.parallelWorkerCount(),
                .expected = expected,
            }, Check.run);
        }
    }
}

test "scoped team fallback retains outstanding caller futures" {
    const Body = struct {
        fn id(_: *core.Task(void), value: usize) usize {
            return value;
        }
        fn run(team: *Team(void), caller: *core.Worker(void)) anyerror!void {
            try std.testing.expect(team.caller == caller);
            try std.testing.expectEqual(@as(usize, 1), team.laneCount());
            return error.Stop;
        }
    };
    var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .workers = 2, .max_workers = 2 });
    defer pool.deinit();
    try pool.start();
    const caller = pool.claimFlatCaller().?;
    defer pool.releaseCaller(caller);
    var task = caller.beginFlat();
    var parent: core.Future(void, usize, usize) = undefined;
    parent.initFork(&task, Body.id, 42);
    const body_result = withTeam(caller, .{}, caller, Body.run);
    try std.testing.expectEqual(@as(usize, 42), parent.joinOrCall(&task, Body.id));
    try std.testing.expectError(error.Stop, body_result);
}

test "scoped team respects busy workers and execute-state capacity" {
    const W = core.Worker(void);
    const Block = struct {
        entered: std.Io.Event = .unset,
        resume_work: std.Io.Event = .unset,

        fn run(t: *core.Task(void), block: *@This()) void {
            const io = t.worker.pool.io;
            block.entered.set(io);
            block.resume_work.waitUncancelable(io);
        }
    };
    const Check = struct {
        owner: *W,
        lanes: ?usize,
        offered: usize,

        fn run(team: *Team(void), context: @This()) anyerror!void {
            if (context.lanes) |lanes| try std.testing.expectEqual(lanes, team.laneCount());
            try std.testing.expectEqual(context.offered, team.expected);
            try std.testing.expect(context.owner.job_head.isTail());
            try std.testing.expect(@atomicLoad(?*anyopaque, &context.owner.shared_head.next_or_null, .acquire) == null);
            return error.Stop;
        }
    };

    const io = std.testing.io;
    for ([_]usize{ 1, 2, 8 }) |states| {
        var pool = try core.Pool(void).init(std.testing.allocator, io, .{
            .workers = 3,
            .max_workers = 3,
            .max_callers = 2,
            .max_execute_states = states,
        });
        defer pool.deinit();
        try pool.start();
        if (pool.parallelWorkerCount() != 4) return error.SkipZigTest;
        const caller = pool.claimFlatCaller().?;
        defer pool.releaseCaller(caller);
        const other = pool.claimFlatCaller().?;
        defer pool.releaseCaller(other);

        {
            var block = Block{};
            var task = other.beginFlat();
            var blocker: core.Future(void, *Block, void) = undefined;
            var tail: core.Future(void, void, void) = undefined;
            blocker.initFork(&task, Block.run, &block);
            tail.initFork(&task, retain, {});
            pool.kickstart(other, 1);
            tail.joinOrCall(&task, retain);
            defer blocker.joinOrCall(&task, Block.run);
            defer block.resume_work.set(io);
            block.entered.waitUncancelable(io);

            const available: usize = @min(2, states - 1);
            try std.testing.expectError(error.Stop, withTeam(caller, .{
                .startup_timeout_ns = std.time.ns_per_s,
            }, Check{ .owner = caller, .lanes = available + 1, .offered = available }, Check.run));
        }

        const available: usize = @min(3, states);
        for (0..4) |round| {
            const wait: u64 = if (round % 2 == 0) 0 else std.time.ns_per_s;
            try std.testing.expectError(error.Stop, withTeam(caller, .{
                .wait_policy = .active,
                .startup_timeout_ns = wait,
            }, Check{
                .owner = caller,
                .lanes = if (wait == 0) null else available + 1,
                .offered = available,
            }, Check.run));
        }
    }
}

test "scoped team nested calls borrow the leader and canceled rounds drain" {
    const api = @import("../parallel.zig");
    const W = core.Worker(usize);
    const Check = struct {
        const T = Team(usize);
        const CancelToken = @import("../cancel.zig").CancelToken;
        const options = api.Options{ .serial_threshold = 0, .chunks_per_worker = 1, .schedule = .static };

        team: *T,
        leader: *W,

        fn init(_: std.mem.Allocator, _: usize) anyerror!usize {
            return 0;
        }

        fn nested(worker: *W, expected: *W, _: api.Chunk) anyerror!void {
            try std.testing.expect(worker == expected);
            worker.ctx += 1;
        }

        fn outer(worker: *W, self: @This(), _: api.Chunk) anyerror!void {
            if (worker == self.leader) {
                try std.testing.expectEqual(@as(usize, 1), self.team.laneCount());
                try api.parallelForRange(self.team, worker, 8, options, nested);
            }
            worker.ctx += 1;
        }

        fn cancel(_: *W, token: *CancelToken, _: api.Chunk) anyerror!void {
            token.cancel();
        }

        fn run(team: *T, leader: *W) anyerror!void {
            const context = @This(){ .team = team, .leader = leader };
            try api.parallelForRange(team, context, 32, options, outer);
            var token = CancelToken{};
            var canceled_options = options;
            canceled_options.cancel = &token;
            try std.testing.expectError(error.Cancelled, api.parallelForRange(team, &token, 32, canceled_options, cancel));
            try api.parallelForRange(team, context, 32, options, outer);
            try std.testing.expectEqual(@as(usize, 4), leader.ctx);
        }
    };
    for (0..4) |workers| {
        var pool = try core.Pool(usize).init(std.testing.allocator, std.testing.io, .{
            .workers = workers,
            .max_workers = workers,
            .context_init = Check.init,
        });
        defer pool.deinit();
        try pool.start();
        const caller = pool.claimFlatCaller().?;
        defer pool.releaseCaller(caller);
        try withTeam(caller, .{ .wait_policy = .active }, caller, Check.run);
    }
}

test "scoped team keeps ordered results when a combine runs another fold" {
    const api = @import("../parallel.zig");
    const T = Team(void);
    const Check = struct {
        const options = api.Options{ .serial_threshold = 0, .chunks_per_worker = 1, .schedule = .static };
        const Value = struct { team: ?*T = null, total: u64 = 0 };

        fn map(_: *core.Worker(void), team: *T, chunk: api.Chunk) Value {
            return .{ .team = team, .total = chunk.end - chunk.start };
        }

        fn nestedMap(_: *core.Worker(void), _: void, chunk: api.Chunk) u64 {
            return (chunk.end - chunk.start) * 2;
        }

        fn add(a: u64, b: u64) u64 {
            return a + b;
        }

        fn combine(a: Value, b: Value) Value {
            const inner = api.parallelFoldRangeInfallible(b.team.?, u64, {}, 91, options, 0, nestedMap, add) catch unreachable;
            return .{ .total = a.total + b.total + inner };
        }

        fn run(team: *T, _: void) anyerror!void {
            const result = try api.parallelFoldRangeInfallible(team, Value, team, 41, options, .{}, map, combine);
            try std.testing.expectEqual(@as(u64, 41 + 182 * team.laneCount()), result.total);

            var bytes: [0]u8 = undefined;
            var scratch = api.Scratch.init(&bytes);
            var strict = options;
            strict.scratch = &scratch;
            try std.testing.expectError(error.OutOfMemory, api.parallelFoldRangeInfallible(
                team,
                Value,
                team,
                41,
                strict,
                .{},
                map,
                combine,
            ));
        }
    };
    for (0..4) |workers| {
        var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .workers = workers, .max_workers = workers });
        defer pool.deinit();
        try pool.start();
        const caller = pool.claimFlatCaller().?;
        defer pool.releaseCaller(caller);
        try withTeam(caller, .{ .startup_timeout_ns = std.time.ns_per_s }, {}, Check.run);
    }
}
