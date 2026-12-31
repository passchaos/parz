//! A scoped team for repeated flat dispatch. Each background lane enters the
//! scope through explicit kickstart and keeps its own context.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");
const Shape = @import("../scheduler/adaptive_team.zig").Shape;

const max_lanes = 64;
const sealed = @as(usize, 1) << (@bitSizeOf(usize) - 1);
const width_mask: u32 = max_lanes - 1;
const ticket_bit: u32 = max_lanes;
const parked_bit: u32 = 2 * max_lanes;
const generation_step: u32 = 4 * max_lanes;
const generation_mask: u32 = ~(generation_step - 1);
const stop_generation: u32 = generation_mask;
const second_fence: u32 = stop_generation - generation_step;
const first_fence: u32 = second_fence - generation_step;
const adaptive_spins: usize = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be => if (builtin.os.tag == .macos) 8192 else 512,
    else => 384,
};

const assist_completion_spins: usize = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be => 256,
    else => 32,
};

const scope_spins: usize = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be => 4096,
    else => 128,
};
const active_admission_spins: usize = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be => 65536,
    else => 4096,
};
pub const WaitPolicy = enum {
    /// Release idle CPU time between rounds.
    passive,
    /// Poll between rounds. Use for a short burst on dedicated CPUs.
    active,
    /// Poll briefly between rounds and park if the caller stays idle.
    adaptive,
};

pub const StartupPolicy = enum {
    /// Admit workers up to the startup deadline before calling the body.
    eager,
    /// Start work as soon as an adaptive scope reserves the whole idle team.
    /// The caller handles unclaimed slots while the workers wake.
    on_demand,
};

pub const Options = struct {
    /// Includes the caller. Zero uses the pool budget up to 64 lanes.
    max_workers: usize = 0,
    wait_policy: WaitPolicy = .passive,
    startup: StartupPolicy = .eager,
    /// Eager admission waits up to this duration for offered startup jobs.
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
        const FoldResult = PoolType.TeamSlot.Result;
        pub const fold_result_bytes = @sizeOf(FoldResult);
        pub const fold_result_alignment = @alignOf(FoldResult);
        const Completion = PoolType.TeamSlot;
        const Command = struct {
            run: Run,
            context: *anyopaque,
        };
        const Publication = struct {
            // Keep the command with the word observed by waiting workers.
            token: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
            command: Command = undefined,
        };

        caller: *Worker,
        wait_policy: WaitPolicy,
        expected: usize = 0,
        joined: std.atomic.Value(usize) = .init(0),
        ready: std.Io.Event = .unset,
        admitted_mask: usize = undefined,
        active_participants: usize = 0,
        pooled_adaptive: bool = false,
        background_lanes: usize = 0,
        publication: Publication = .{},
        generation: u32 = 0,
        next_fence: u32 = first_fence,
        running: bool = false,
        fold_results_in_use: bool = false,
        completions: *[max_lanes]Completion = undefined,

        /// Number of lanes available to a flat call. A nested call on the
        /// owner uses the current lane while a command is in flight.
        pub fn laneCount(self: *const Self) usize {
            return if (self.running) 1 else self.background_lanes + 1;
        }

        pub fn foldSlots(self: *Self) [*]Completion {
            if (comptime PoolType.max_active_workers != 0) {
                if (self.active_participants != 0) return self.caller.pool.active_team.completions.ptr;
            }
            if (self.pooled_adaptive) return self.caller.pool.adaptive_team.completions.ptr;
            return self.completions;
        }

        fn joinTeam(self: *Self) ?usize {
            // The owner captures the admitted count when sealing. Late
            // arrivals may increment the low bits without joining the team.
            const count = self.joined.fetchAdd(1, .acq_rel);
            return if (count & sealed == 0) count else null;
        }

        fn directWorker(raw_task: *anyopaque, raw_team: *anyopaque) void {
            const task: *Task = @ptrCast(@alignCast(raw_task));
            const self: *Self = @ptrCast(@alignCast(raw_team));
            const io = task.worker.pool.io;
            // The first generation also publishes the admitted mask.
            // Its rank maps physical workers to contiguous lanes even
            // if some assignments were withdrawn.
            _ = waitForRound(&self.publication.token, 0, io, .active);
            const lower_workers = (@as(usize, 1) << @intCast(task.worker.index)) - 1;
            self.runRounds(task, @popCount(self.admitted_mask & lower_workers), io, .active);
        }

        fn workerLoop(task: *Task, self: *Self) void {
            const index = self.joinTeam() orelse return;
            const io = self.caller.pool.io;
            if (index + 1 == self.expected) self.ready.set(io);
            switch (self.wait_policy) {
                inline else => |policy| self.runRounds(task, index, io, policy),
            }
        }

        fn runRounds(self: *Self, task: *Task, index: usize, io: std.Io, comptime policy: WaitPolicy) void {
            const word = &self.publication.token;
            var seen: u32 = 0;
            while (true) {
                const token = waitForRound(word, seen, io, policy);

                const generation = token & generation_mask;
                const tag = token & (ticket_bit | width_mask);
                var lane = index;
                if (tag != 0) {
                    if (generation == stop_generation) return;
                    if (generation >= first_fence) {
                        seen = generation;
                        self.complete(io, index, generation, policy == .passive);
                        continue;
                    }
                    if (tag > ticket_bit) {
                        // A task for an unclaimed logical slot can run on
                        // whichever worker reaches it first.
                        if (word.cmpxchgWeak(token, token - 1, .acquire, .monotonic) != null) continue;
                        lane = (tag & width_mask) - 1;
                    } else if (tag == ticket_bit or index >= tag) {
                        seen = generation;
                        continue;
                    }
                }
                seen = generation;
                const command = self.publication.command;
                command.run(task, command.context, lane);
                if (policy == .adaptive and tag > ticket_bit) {
                    const completion = &self.completions[lane].epoch;
                    // Registering the wait and storing completion use the same
                    // word. Either the publisher wakes the owner or the owner
                    // observes completion before it can park.
                    if (completion.swap(generation, .release) & parked_bit != 0) {
                        io.futexWake(u32, &completion.raw, 1);
                    }
                } else {
                    self.complete(io, lane, generation, policy == .passive);
                }
            }
        }

        inline fn waitForRound(word: *std.atomic.Value(u32), seen: u32, io: std.Io, comptime policy: WaitPolicy) u32 {
            var spins = adaptive_spins;
            var token = word.load(.acquire);
            while (token & generation_mask == seen) {
                switch (policy) {
                    .passive => io.futexWaitUncancelable(u32, &word.raw, token),
                    .active => std.atomic.spinLoopHint(),
                    .adaptive => {
                        if (spins != 0) {
                            spins -= 1;
                            std.atomic.spinLoopHint();
                        } else if (token & parked_bit != 0) {
                            io.futexWaitUncancelable(u32, &word.raw, token);
                        } else if (word.cmpxchgWeak(token, token | parked_bit, .monotonic, .monotonic) == null) {
                            io.futexWaitUncancelable(u32, &word.raw, token | parked_bit);
                        }
                    },
                }
                token = word.load(.acquire);
            }
            return token;
        }

        inline fn complete(self: *Self, io: std.Io, lane: usize, generation: u32, wake: bool) void {
            const completion = &self.completions[lane].epoch;
            completion.store(generation, .release);
            if (wake) io.futexWake(u32, &completion.raw, 1);
        }

        fn publish(self: *Self, token: u32, wake_limit: usize, adaptive_width: usize) bool {
            if (self.wait_policy == .adaptive) return self.publishAdaptive(token, adaptive_width);
            const word = &self.publication.token;
            word.store(token, .release);
            if (self.wait_policy == .passive) {
                self.caller.pool.io.futexWake(u32, &word.raw, @intCast(wake_limit));
            }
            return false;
        }

        inline fn publishAdaptive(self: *Self, token: u32, width: usize) bool {
            const word = &self.publication.token;
            var old = word.load(.monotonic);
            while (true) {
                const parked = old & parked_bit != 0;
                const use_tickets = parked and width != 0;
                const next = if (use_tickets)
                    (token & generation_mask) | ticket_bit | @as(u32, @intCast(width))
                else
                    token;
                // Marking the wait and publishing the command use the
                // same word. Either the publisher wakes that worker or
                // the worker sees the new generation before it sleeps.
                old = word.cmpxchgWeak(old, next, .release, .monotonic) orelse {
                    if (parked) self.caller.pool.io.futexWake(u32, &word.raw, @intCast(self.background_lanes));
                    return use_tickets;
                };
            }
        }

        fn awaitCompletion(self: *Self, generation: u32, background: usize, passive: bool) void {
            const io = self.caller.pool.io;
            for (self.completions[0..background]) |*slot| {
                awaitEpoch(&slot.epoch, generation, io, passive);
            }
        }

        inline fn awaitEpoch(completion: *const std.atomic.Value(u32), generation: u32, io: std.Io, passive: bool) void {
            var old = completion.load(.acquire);
            while (old != generation) {
                if (passive) io.futexWaitUncancelable(u32, &completion.raw, old) else std.atomic.spinLoopHint();
                old = completion.load(.acquire);
            }
        }

        noinline fn awaitAssistedCompletion(self: *Self, generation: u32, background: usize) void {
            const io = self.caller.pool.io;
            var spins = assist_completion_spins;
            for (self.completions[0..background]) |*slot| {
                const completion = &slot.epoch;
                var old = completion.load(.acquire);
                while (old != generation) {
                    if (spins != 0) {
                        spins -= 1;
                        std.atomic.spinLoopHint();
                    } else if (old & parked_bit != 0) {
                        io.futexWaitUncancelable(u32, &completion.raw, old);
                    } else if (completion.cmpxchgWeak(old, old | parked_bit, .monotonic, .monotonic) == null) {
                        io.futexWaitUncancelable(u32, &completion.raw, old | parked_bit);
                    }
                    old = completion.load(.acquire);
                }
            }
        }

        fn nextGeneration(self: *Self) u32 {
            const next = self.generation + generation_step;
            if (next == first_fence) return self.wrapGenerations();
            self.generation = next;
            return next;
        }

        noinline fn wrapGenerations(self: *Self) u32 {
            // Skipped workers may remember an old normal generation.
            // Every worker must see a distinct fence before generations
            // can repeat. Fences alternate because inactive slots may
            // still contain the previous fence's acknowledgment.
            const fence = self.next_fence;
            _ = self.publish(fence | ticket_bit, self.background_lanes, 0);
            self.awaitCompletion(fence, self.background_lanes, self.wait_policy == .passive);
            self.next_fence = if (fence == first_fence) second_fence else first_fence;
            self.generation = generation_step;
            return generation_step;
        }

        /// Internal flat dispatch protocol. Call from the team's owner.
        pub fn dispatch(self: *Self, task: *Task, context: *anyopaque, lanes: usize, comptime run: Run) void {
            self.dispatchMode(task, context, lanes, null, false, run);
        }

        /// Dynamic dispatch passes its shape for cold wake sizing without local cold deferral.
        pub fn dispatchDynamic(self: *Self, task: *Task, context: *anyopaque, lanes: usize, shape: Shape, comptime run: Run) void {
            self.dispatchMode(task, context, lanes, shape, false, run);
        }

        /// A fixed partition gives the adaptive team a comparable owner span.
        pub fn dispatchStatic(self: *Self, task: *Task, context: *anyopaque, lanes: usize, shape: ?Shape, comptime run: Run) void {
            self.dispatchMode(task, context, lanes, shape, true, run);
        }

        fn dispatchMode(
            self: *Self,
            task: *Task,
            context: *anyopaque,
            lanes: usize,
            shape: ?Shape,
            comptime allow_local_cold: bool,
            comptime run: Run,
        ) void {
            std.debug.assert(!self.running and lanes > 1 and lanes <= self.laneCount());
            self.running = true;
            defer self.running = false;
            if (comptime PoolType.max_active_workers != 0) {
                if (self.active_participants != 0) {
                    self.dispatchActive(task, context, lanes - 1, run);
                    return;
                }
            }
            if (self.pooled_adaptive) {
                const pool = self.caller.pool;
                var remaining = lanes;
                const cold = if (comptime (builtin.os.tag == .macos and allow_local_cold))
                    (if (shape) |s| pool.adaptive_team.coldPlan(lanes - 1, s, run, pool.io) else @TypeOf(pool.adaptive_team).Cold{})
                else
                    @TypeOf(pool.adaptive_team).Cold{};
                if (cold.start) |start| {
                    const budget = @TypeOf(pool.adaptive_team).max_local_work_ns;
                    var check_budget = true;
                    // Publish only the low slots if these spans take longer
                    // than expected. Their result indices stay the same.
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
                const round = pool.adaptive_team.publish(width, self.background_lanes, context, shape, allow_local_cold, run);
                if (round.wake_count != 0) pool.wakeAdaptiveTeam(round.wake_count);
                pool.adaptive_team.assist(task, width, round, context, shape, run, pool.io, cold.sample);
                return;
            }
            const generation = self.nextGeneration();
            const background = lanes - 1;
            const tag: u32 = if (background == self.background_lanes) 0 else if (self.wait_policy == .passive and background == 1)
                ticket_bit | 1
            else
                @intCast(background);
            self.publication.command = .{ .run = run, .context = context };
            const assist = self.publish(generation | tag, if (tag == ticket_bit | 1) 1 else self.background_lanes, background);
            run(task, context, background);
            if (assist) {
                // A worker delayed by wake-up or descheduling hasn't claimed
                // its slot yet. Run available slots on the owner's context.
                const word = &self.publication.token;
                var token = word.load(.monotonic);
                while (token & width_mask != 0) {
                    token = word.cmpxchgWeak(token, token - 1, .monotonic, .monotonic) orelse {
                        const lane = (token & width_mask) - 1;
                        run(task, context, lane);
                        self.completions[lane].epoch.store(generation, .release);
                        token = word.load(.monotonic);
                        continue;
                    };
                }
                self.awaitAssistedCompletion(generation, background);
            } else {
                self.awaitCompletion(generation, background, self.wait_policy == .passive);
            }
        }

        fn dispatchActive(self: *Self, task: *Task, context: *anyopaque, background: usize, comptime run: Run) void {
            const enrolled = self.active_participants;
            const partial = self.background_lanes != self.expected;
            const mailbox = &self.caller.pool.active_team;
            const generation = mailbox.publish(enrolled, background, partial, context, run);
            run(task, context, background);
            mailbox.wait(background, generation);
        }
    };
}

fn retain(_: anytype, _: void) void {}

fn waitForAdmission(ready: *std.Io.Event, io: std.Io, timeout_ns: u64, policy: WaitPolicy) void {
    if (timeout_ns == 0 or ready.isSet()) return;
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake });
    // A promptly admitted team can enter without parking its caller.
    // Keep the same deadline when polling has to fall back to a timed wait.
    if (policy != .passive and timeout_ns >= 16 * std.time.ns_per_us) {
        for (0..scope_spins) |_| {
            if (ready.isSet()) return;
            std.atomic.spinLoopHint();
        }
    }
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
    if (options.wait_policy == .adaptive and requested != 0) {
        if (options.startup == .on_demand) {
            if (tryWithOnDemand(caller, requested, shared, body)) |called| return called.result;
        } else if (options.startup_timeout_ns != 0) {
            if (tryWithEagerAdaptive(caller, options, requested, shared, body)) |called| return called.result;
        }
    }
    var team = T{ .caller = caller, .wait_policy = options.wait_policy };
    if (requested == 0) return body(&team, shared);

    if (options.wait_policy == .active and options.startup_timeout_ns != 0) {
        if (requested <= T.PoolType.max_active_workers) {
            if (comptime T.PoolType.max_active_workers != 0) {
                if (pool.kickstartActiveTeam(caller, requested)) |cold| {
                    const enrolled = pool.sealActiveTeam(requested, cold, options.startup_timeout_ns, active_admission_spins);
                    team.active_participants = enrolled;
                    team.expected = requested;
                    team.background_lanes = @popCount(enrolled);
                    defer pool.closeActiveTeam(enrolled);
                    return body(&team, shared);
                }
            }
        } else {
            if (tryWithDirectTeam(&team, options, requested, shared, body)) |called| return called.result;
        }
    }

    return withOfferedTeam(&team, options, requested, shared, body);
}

noinline fn tryWithDirectTeam(
    team: anytype,
    options: Options,
    requested: usize,
    shared: anytype,
    comptime body: anytype,
) ?struct { result: @typeInfo(@TypeOf(body)).@"fn".return_type.? } {
    const T = @TypeOf(team.*);
    const caller = team.caller;
    const pool = caller.pool;
    var completions: [max_lanes]T.Completion = undefined;
    team.completions = &completions;
    const work = T.PoolType.TeamWork{
        .context = @ptrCast(team),
        .run = T.directWorker,
        .ready = &team.ready,
        .warm_spins = scope_spins * 4,
    };
    if (pool.kickstartTeam(caller, requested, &work)) |cold| {
        team.expected = requested;
        for (team.completions[0 .. requested + 1]) |*slot| slot.epoch = .init(0);
        if (cold != 0) waitForAdmission(&team.ready, pool.io, options.startup_timeout_ns, options.wait_policy);
        team.admitted_mask = pool.sealTeam(requested);
        team.background_lanes = @popCount(team.admitted_mask);
        defer {
            if (team.background_lanes != 0) _ = team.publish(stop_generation | ticket_bit, team.background_lanes, 0);
            pool.joinTeamHandoff(scope_spins);
        }
        return .{ .result = body(team, shared) };
    }
    return null;
}

noinline fn withOfferedTeam(
    team: anytype,
    options: Options,
    requested: usize,
    shared: anytype,
    comptime body: anytype,
) @typeInfo(@TypeOf(body)).@"fn".return_type.? {
    const T = @TypeOf(team.*);
    const caller = team.caller;
    const pool = caller.pool;
    var completions: [max_lanes]T.Completion = undefined;
    team.completions = &completions;
    var task = caller.beginFlat();
    var jobs: [max_lanes - 1]T.Future = undefined;
    for (jobs[0..requested]) |*job| job.initFork(&task, T.workerLoop, team);
    var tail: core.Future(@TypeOf(pool.*).Context, void, void) = undefined;
    tail.initFork(&task, retain, {});
    pool.kickstartAvailable(caller, requested, &team.expected);
    // Startup futures are internal. Call the local fallbacks directly so a
    // heartbeat tick cannot offer jobs beyond the admission budget.
    if (!tail.tryJoin(&task)) retain(&task, {});

    // The caller and only the offered lane slots can participate in rounds.
    for (team.completions[0 .. team.expected + 1]) |*slot| slot.epoch = .init(0);
    if (team.expected != 0) waitForAdmission(&team.ready, pool.io, options.startup_timeout_ns, options.wait_policy);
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
        if (team.background_lanes != 0) _ = team.publish(stop_generation | ticket_bit, team.background_lanes, 0);
        // Full admission means every offered future has an execute state.
        // Share one polling budget across all of the retiring workers.
        var spins = if (options.wait_policy != .passive and team.background_lanes == team.expected) scope_spins else 0;
        for (jobs[0..team.expected]) |*job| {
            if (spins != 0) {
                const done = &job.job.getExecuteState().done;
                while (!done.isSet() and spins != 0) : (spins -= 1) std.atomic.spinLoopHint();
            }
            if (job.job.handler != null) job.joinOrCall(&task, T.workerLoop);
        }
    }
    return body(team, shared);
}

noinline fn tryWithOnDemand(
    caller: anytype,
    requested: usize,
    shared: anytype,
    comptime body: anytype,
) ?struct { result: @typeInfo(@TypeOf(body)).@"fn".return_type.? } {
    const pool = caller.pool;
    const T = Team(@TypeOf(pool.*).Context);
    if (!pool.openAdaptiveTeam(caller, requested)) return null;
    defer pool.closeAdaptiveTeam();
    var team = T{ .caller = caller, .wait_policy = .adaptive, .pooled_adaptive = true, .background_lanes = requested };
    return .{ .result = body(&team, shared) };
}

noinline fn tryWithEagerAdaptive(
    caller: anytype,
    options: Options,
    requested: usize,
    shared: anytype,
    comptime body: anytype,
) ?struct { result: @typeInfo(@TypeOf(body)).@"fn".return_type.? } {
    const pool = caller.pool;
    const T = Team(@TypeOf(pool.*).Context);
    if (!pool.openAdaptiveTeam(caller, requested)) return null;
    defer pool.closeAdaptiveTeam();
    pool.admitAdaptiveTeam(requested, options.startup_timeout_ns, scope_spins);
    var team = T{ .caller = caller, .wait_policy = .adaptive, .pooled_adaptive = true, .background_lanes = requested };
    return .{ .result = body(&team, shared) };
}

test "scoped teams preserve results and errors across worker counts" {
    const api = @import("../parallel.zig");
    const count = 1025;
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
                const granularities = [_]usize{ 1, 4, 23, 137 };
                for (0..granularities.len * 4) |round| {
                    const options = api.Options{
                        .serial_threshold = 0,
                        .max_workers = if (round % 2 == 0) 2 else 0,
                        .chunks_per_worker = granularities[round / 2 % granularities.len],
                        .schedule = schedule,
                    };
                    const result = try api.parallelFoldInfallible(team, Sequence, {}, count, options, .{}, Sequence.map, Sequence.combine);
                    try std.testing.expectEqualDeep(check.expected, result);
                    try std.testing.expectError(error.FirstChunk, api.parallelForRange(team, {}, count, options, fail));
                }
            }
        }
    };

    var expected = Sequence{};
    for (0..count) |i| expected = Sequence.combine(expected, .{ .hash = i + 1, .factor = 127 });
    for (0..5) |workers| {
        var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .workers = workers, .max_workers = workers });
        defer pool.deinit();
        try pool.start();
        const caller = pool.claimFlatCaller().?;
        defer pool.releaseCaller(caller);
        for ([_]WaitPolicy{ .passive, .active, .adaptive }) |policy| {
            try withTeam(caller, .{ .wait_policy = policy, .startup_timeout_ns = std.time.ns_per_s }, Check{
                .lanes = pool.parallelWorkerCount(),
                .expected = expected,
            }, Check.run);
        }
        try withTeam(caller, .{ .wait_policy = .adaptive, .startup = .on_demand }, Check{
            .lanes = pool.parallelWorkerCount(),
            .expected = expected,
        }, Check.run);
    }
}

test "on-demand scopes release their reservation after an empty body, an error, and repeated rounds" {
    const api = @import("../parallel.zig");
    const Check = struct {
        fn returnNull(_: *Team(void), calls: *usize) ?u8 {
            calls.* += 1;
            return null;
        }

        fn abort(team: *Team(void), _: void) anyerror!void {
            try std.testing.expect(team.pooled_adaptive);
            try std.testing.expectEqual(@as(usize, 4), team.laneCount());
            return error.Stop;
        }

        fn map(_: *core.Worker(void), _: void, index: usize) usize {
            return index;
        }

        fn add(a: usize, b: usize) usize {
            return a + b;
        }

        fn repeatRounds(team: *Team(void), _: void) anyerror!void {
            try std.testing.expect(team.pooled_adaptive);
            for (0..4) |round| {
                const narrow = round % 2 == 0;
                const value = try api.parallelFoldInfallible(team, usize, {}, 128, .{
                    .serial_threshold = 0,
                    .max_workers = if (narrow) 2 else 4,
                    .chunks_per_worker = 1,
                    .schedule = .static,
                }, 0, map, add);
                try std.testing.expectEqual(@as(usize, 8128), value);
                try std.testing.expectEqual(@as(usize, 4), team.laneCount());
            }
        }
    };
    var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{
        .workers = 3,
        .max_workers = 3,
        .max_execute_states = 3,
        .enable_heartbeat = false,
    });
    defer pool.deinit();
    try pool.start();
    if (pool.parallelWorkerCount() != 4) return error.SkipZigTest;
    const caller = pool.claimFlatCaller().?;
    defer pool.releaseCaller(caller);
    const options = Options{ .wait_policy = .adaptive, .startup = .on_demand };

    var calls: usize = 0;
    try std.testing.expectEqual(@as(?u8, null), withTeam(caller, options, &calls, Check.returnNull));
    try std.testing.expectEqual(@as(usize, 1), calls);
    for (0..3) |_| {
        try std.testing.expectError(error.Stop, withTeam(caller, options, {}, Check.abort));
        try std.testing.expect(!pool.team_reserved);
        try std.testing.expect(!pool.adaptive_team.isOpen());
        try withTeam(caller, options, {}, Check.repeatRounds);
    }
}

test "scoped team drains skipped lanes before reusing generations" {
    const api = @import("../parallel.zig");
    const Check = struct {
        fn map(_: *core.Worker(void), _: void, index: usize) usize {
            return index;
        }

        fn add(a: usize, b: usize) usize {
            return a + b;
        }

        fn fold(team: *Team(void), max_workers: usize) !void {
            const value = try api.parallelFoldInfallible(team, usize, {}, 128, .{
                .serial_threshold = 0,
                .max_workers = max_workers,
                .schedule = .static,
                .chunks_per_worker = 1,
            }, 0, map, add);
            try std.testing.expectEqual(@as(usize, 8128), value);
        }

        fn run(team: *Team(void), _: void) anyerror!void {
            try std.testing.expectEqual(@as(usize, 4), team.laneCount());
            for (0..4) |cycle| {
                team.generation = first_fence - 2 * generation_step;
                try fold(team, 2);
                try fold(team, 2);
                try std.testing.expectEqual(generation_step, team.generation);
                const fence = if (cycle % 2 == 0) first_fence else second_fence;
                for (team.completions[1..team.background_lanes]) |*slot| {
                    try std.testing.expectEqual(fence, slot.epoch.load(.acquire));
                }
            }
            try fold(team, 4);
        }
    };

    var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .workers = 4, .max_workers = 4 });
    defer pool.deinit();
    try pool.start();
    if (pool.parallelWorkerCount() != 5) return error.SkipZigTest;
    const caller = pool.claimFlatCaller().?;
    defer pool.releaseCaller(caller);
    for ([_]WaitPolicy{ .passive, .active, .adaptive }) |policy| {
        try withTeam(caller, .{ .max_workers = 4, .wait_policy = policy, .startup_timeout_ns = std.time.ns_per_s }, {}, Check.run);
    }
}

test "scoped adaptive dispatch runs each unclaimed slot once on the caller" {
    const Check = struct {
        caller: *core.Worker(void),
        lanes: [4]usize = @splat(0),

        fn run(task: *core.Task(void), context: *anyopaque, lane: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(task.worker == self.caller);
            self.lanes[lane] += 1;
        }
    };
    var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .max_workers = 0 });
    defer pool.deinit();
    try pool.start();
    const caller = pool.claimFlatCaller().?;
    defer pool.releaseCaller(caller);
    var task = caller.beginFlat();
    var completions: [max_lanes]Team(void).Completion = @splat(.{});
    var team = Team(void){
        .caller = caller,
        .background_lanes = 3,
        .wait_policy = .adaptive,
        .completions = &completions,
    };
    // Model a parked team whose workers haven't returned from the wake yet.
    team.publication.token.store(parked_bit, .monotonic);
    var check = Check{ .caller = caller };
    team.dispatch(&task, &check, 4, Check.run);
    try std.testing.expectEqual(@as([4]usize, @splat(1)), check.lanes);
}

test "cold adaptive fixed spans preserve slots through local and published rounds" {
    if (comptime builtin.os.tag != .macos or builtin.single_threaded) return error.SkipZigTest;

    const Check = struct {
        caller: *core.Worker(void),
        time_ns: i96 = 0,
        span_ns: i96 = 100,
        calls: [6]usize = @splat(0),

        fn now(raw: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return .fromNanoseconds(self.time_ns);
        }

        fn run(task: *core.Task(void), raw: *anyopaque, lane: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(task.worker == self.caller);
            self.calls[lane] += 1;
            self.time_ns += self.span_ns;
        }
    };
    var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .max_workers = 0 });
    defer pool.deinit();
    try pool.start();
    const caller = pool.claimFlatCaller().?;
    defer pool.releaseCaller(caller);
    var task = caller.beginFlat();
    var check = Check{ .caller = caller };
    var vtable = pool.io.vtable.*;
    vtable.now = Check.now;
    const original_io = pool.io;
    pool.io = .{ .userdata = &check, .vtable = &vtable };
    defer pool.io = original_io;

    const mailbox = &pool.adaptive_team;
    mailbox.open();
    defer mailbox.close();
    for (2..check.calls.len + 1) |lanes| {
        var team = Team(void){
            .caller = caller,
            .background_lanes = lanes - 1,
            .wait_policy = .adaptive,
            .pooled_adaptive = true,
        };
        var expected: [6]usize = @splat(0);
        const shape = Shape{ .items = 600, .chunks = lanes };

        check = .{ .caller = caller, .time_ns = check.time_ns + std.time.ns_per_ms };
        const previous = mailbox.generation;
        team.dispatchStatic(&task, &check, lanes, shape, Check.run);
        const sampled = mailbox.generation;
        try std.testing.expectEqual(previous + 1, sampled);

        check.time_ns += std.time.ns_per_ms;
        team.dispatchStatic(&task, &check, lanes, shape, Check.run);
        try std.testing.expectEqual(sampled, mailbox.generation);

        team.dispatchStatic(&task, &check, lanes, shape, Check.run);
        check.time_ns += std.time.ns_per_ms;
        team.dispatchStatic(&task, &check, lanes, shape, Check.run);
        try std.testing.expectEqual(sampled + 2, mailbox.generation);
        @memset(expected[0..lanes], 4);
        try std.testing.expectEqual(expected, check.calls);

        if (lanes > 2) {
            const changed = Shape{ .items = shape.items * 2, .chunks = lanes };
            check.time_ns += std.time.ns_per_ms;
            team.dispatchStatic(&task, &check, lanes, changed, Check.run);
            check.time_ns += std.time.ns_per_ms;
            check.span_ns = @TypeOf(mailbox.*).max_local_work_ns;
            team.dispatchStatic(&task, &check, lanes, changed, Check.run);
            try std.testing.expectEqual(sampled + 4, mailbox.generation);
            @memset(expected[0..lanes], 6);
            try std.testing.expectEqual(expected, check.calls);
        }
    }
}

test "scoped adaptive completion wakes the waiting owner" {
    const T = Team(void);
    const Check = struct {
        team: *T,
        started: std.Io.Event = .unset,

        fn run(task: *core.Task(void), context: *anyopaque, lane: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const io = self.team.caller.pool.io;
            if (lane == 0) {
                std.debug.assert(task.worker != self.team.caller);
                self.started.set(io);
                const epoch = &self.team.completions[0].epoch;
                while (epoch.load(.monotonic) & parked_bit == 0) std.atomic.spinLoopHint();
            } else {
                // Let the background worker claim slot zero before the
                // owner can take any unclaimed slots.
                self.started.waitUncancelable(io);
            }
        }

        fn dispatch(team: *T, _: void) anyerror!void {
            try std.testing.expectEqual(@as(usize, 2), team.laneCount());
            var task = team.caller.beginFlat();
            var check = @This(){ .team = team };
            // Make the first publication use tickets even if the worker is
            // still polling after admission.
            team.publication.token.store(parked_bit, .monotonic);
            team.dispatch(&task, &check, 2, run);
            try std.testing.expectEqual(team.generation, team.completions[0].epoch.load(.acquire));
        }
    };
    var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .workers = 1, .max_workers = 1 });
    defer pool.deinit();
    try pool.start();
    if (pool.parallelWorkerCount() != 2) return error.SkipZigTest;
    const caller = pool.claimFlatCaller().?;
    defer pool.releaseCaller(caller);
    try withTeam(caller, .{ .wait_policy = .adaptive, .startup_timeout_ns = std.time.ns_per_s }, {}, Check.dispatch);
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
        for ([_]Options{
            .{ .startup_timeout_ns = std.time.ns_per_s },
            .{ .wait_policy = .active, .startup_timeout_ns = std.time.ns_per_s },
            .{ .wait_policy = .adaptive, .startup = .on_demand },
        }) |options| try withTeam(caller, options, {}, Check.run);
    }
}

test "direct team holds its reservation against a concurrent caller" {
    if (builtin.single_threaded or builtin.cpu.arch.isWasm()) return error.SkipZigTest;
    const api = @import("../parallel.zig");
    const P = core.Pool(void);
    const W = core.Worker(void);
    const Check = struct {
        pool: *P,
        entered: std.Io.Event = .unset,
        peer_offered: std.Io.Event = .unset,
        peer_failure: ?anyerror = null,

        fn sum(_: *W, _: void, index: usize) usize {
            return index;
        }

        fn add(a: usize, b: usize) usize {
            return a + b;
        }

        fn fold(team: *Team(void)) !void {
            const result = try api.parallelFoldInfallible(team, usize, {}, 128, .{
                .serial_threshold = 0,
                .schedule = .static,
                .chunks_per_worker = 1,
            }, 0, sum, add);
            try std.testing.expectEqual(@as(usize, 8128), result);
        }

        fn primary(team: *Team(void), self: *@This()) anyerror!void {
            const io = self.pool.io;
            defer {
                self.entered.set(io);
                self.peer_offered.waitUncancelable(io);
            }
            try std.testing.expect(self.pool.team_reserved);
            try std.testing.expectEqual(@as(usize, 4), team.laneCount());
            try fold(team);
            return error.Stop;
        }

        fn checkPeer(team: *Team(void), _: void) anyerror!void {
            try std.testing.expectEqual(@as(usize, 1), team.laneCount());
            try fold(team);
        }

        fn signal(task: *core.Task(void), started: *std.Io.Event) void {
            started.set(task.worker.pool.io);
        }

        fn runPeer(self: *@This()) void {
            const io = self.pool.io;
            defer self.peer_offered.set(io);
            const caller = self.pool.claimFlatCaller() orelse {
                self.peer_failure = error.NoCaller;
                return;
            };
            defer self.pool.releaseCaller(caller);
            self.entered.waitUncancelable(io);
            withTeam(caller, .{}, {}, checkPeer) catch |err| {
                self.peer_failure = err;
                return;
            };

            // Publish ordinary work while the primary team holds every
            // execution-state credit. Releasing the team must wake it.
            var started: std.Io.Event = .unset;
            var task = caller.beginFlat();
            var pending: core.Future(void, *std.Io.Event, void) = undefined;
            var tail: core.Future(void, void, void) = undefined;
            pending.initFork(&task, signal, &started);
            tail.initFork(&task, retain, {});
            self.pool.kickstart(caller, 1);
            tail.joinOrCall(&task, retain);
            self.peer_offered.set(io);
            started.waitTimeout(io, .{ .duration = .{
                .raw = .fromNanoseconds(std.time.ns_per_s),
                .clock = .awake,
            } }) catch |err| {
                self.peer_failure = err;
            };
            pending.joinOrCall(&task, signal);
        }

        fn checkTimed(team: *Team(void), _: void) anyerror!void {
            try std.testing.expect(team.caller.pool.team_reserved);
            try std.testing.expect(team.laneCount() <= 4);
            try fold(team);
        }

        fn checkRestored(team: *Team(void), _: void) anyerror!void {
            try std.testing.expect(team.caller.pool.team_reserved);
            try std.testing.expectEqual(@as(usize, 4), team.laneCount());
            try fold(team);
        }
    };

    var pool = try P.init(std.testing.allocator, std.testing.io, .{
        .workers = 3,
        .max_workers = 3,
        .max_execute_states = 3,
        .max_callers = 2,
    });
    defer pool.deinit();
    try pool.start();
    if (pool.parallelWorkerCount() != 4) return error.SkipZigTest;
    const caller = pool.claimFlatCaller().?;
    defer pool.releaseCaller(caller);

    for ([_]Options{
        .{ .wait_policy = .active, .startup_timeout_ns = std.time.ns_per_s },
        .{ .wait_policy = .adaptive, .startup = .eager, .startup_timeout_ns = std.time.ns_per_s },
        .{ .wait_policy = .adaptive, .startup = .on_demand },
    }) |options| {
        var check = Check{ .pool = &pool };
        const peer = try std.Thread.spawn(.{}, Check.runPeer, .{&check});
        const result = withTeam(caller, options, &check, Check.primary);
        check.entered.set(pool.io);
        peer.join();
        if (check.peer_failure) |err| return err;
        try std.testing.expectError(error.Stop, result);
    }

    for (0..4) |_| {
        try withTeam(caller, .{ .wait_policy = .active, .startup_timeout_ns = 1 }, {}, Check.checkTimed);
        try withTeam(caller, .{ .wait_policy = .active, .startup_timeout_ns = std.time.ns_per_s }, {}, Check.checkRestored);
    }
}

test "eager adaptive scopes admit full team, handle empty and error bodies, and stay deterministic" {
    const api = @import("../parallel.zig");
    const Check = struct {
        fn empty(team: *Team(void), calls: *usize) void {
            std.debug.assert(team.pooled_adaptive);
            calls.* += 1;
        }

        fn abort(team: *Team(void), _: void) anyerror!void {
            try std.testing.expect(team.pooled_adaptive);
            try std.testing.expectEqual(@as(usize, 4), team.laneCount());
            return error.Stop;
        }

        fn map(_: *core.Worker(void), _: void, chunk: api.Chunk) usize {
            var sum: usize = 0;
            for (chunk.start..chunk.end) |i| sum += i + 1;
            return sum;
        }

        fn add(a: usize, b: usize) usize {
            return a + b;
        }

        fn rounds(team: *Team(void), _: void) anyerror!void {
            try std.testing.expect(team.pooled_adaptive);
            try std.testing.expectEqual(@as(usize, 4), team.laneCount());
            try std.testing.expectEqual(@as(usize, 3), team.caller.pool.adaptive_team.presentCount());
            for ([_]api.Schedule{ .static, .dynamic }) |schedule| {
                const value = try api.parallelFoldRangeInfallible(team, usize, {}, 4096, .{
                    .serial_threshold = 0,
                    .schedule = schedule,
                    .chunks_per_worker = 4,
                }, 0, map, add);
                try std.testing.expectEqual(@as(usize, 4096 * 4097 / 2), value);
            }
        }
    };

    var pool = try core.Pool(void).init(std.testing.allocator, std.testing.io, .{ .workers = 3, .max_workers = 3 });
    defer pool.deinit();
    try pool.start();
    if (pool.parallelWorkerCount() != 4) return error.SkipZigTest;
    const caller = pool.claimFlatCaller().?;
    defer pool.releaseCaller(caller);

    const options = Options{ .wait_policy = .adaptive, .startup = .eager, .startup_timeout_ns = std.time.ns_per_s };
    var calls: usize = 0;
    withTeam(caller, options, &calls, Check.empty);
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(!pool.adaptive_team.isOpen());
    try std.testing.expectError(error.Stop, withTeam(caller, options, {}, Check.abort));
    try std.testing.expect(!pool.adaptive_team.isOpen());
    for (0..4) |_| try withTeam(caller, options, {}, Check.rounds);
    try std.testing.expect(!pool.adaptive_team.isOpen());
}
