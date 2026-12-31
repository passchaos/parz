//! Pool-owned publication for adaptive scopes. A cold round exposes
//! tickets to the workers and the owner. With all workers polling the
//! publication, the round can use fixed lanes without ticket claims.
const std = @import("std");
const builtin = @import("builtin");

pub const Shape = struct {
    items: usize,
    chunks: usize,
};

pub const max_workers = @min(63, @bitSizeOf(usize) - 1);
const count_mask: usize = std.math.maxInt(u6);
const present_step: usize = 1 << 6;
const present_mask = count_mask * present_step;
const ticket_bit: usize = 1 << 12;
const relay_bit: usize = 1 << 13;
const open_bit: usize = 1 << 14;
const generation_shift = 15;
const parked_bit: u32 = 1 << 31;
const generation_limit: u32 = @min(std.math.maxInt(usize) >> generation_shift, parked_bit - 1);
const warm_spins: usize = switch (builtin.cpu.arch) {
    .aarch64, .aarch64_be => if (builtin.os.tag == .macos) 8192 else 512,
    else => 384,
};

fn generationOf(word: usize) u32 {
    return @intCast(word >> generation_shift);
}

pub fn AdaptiveTeam(comptime Task: type) type {
    return struct {
        const Self = @This();
        const Run = *const fn (*Task, *anyopaque, usize) void;
        const Command = struct {
            run: Run,
            context: *anyopaque,
        };
        pub const Completion = @import("team_slot.zig").Slot;
        pub const Round = struct {
            generation: u32,
            tickets: bool,
            wake_count: u32,
            sample: bool,
        };
        const Ticket = struct { lane: usize, generation: u32, relay: u32 };
        const Observation = struct {
            run: ?Run = null,
            shape: Shape = .{ .items = 0, .chunks = 0 },
            width: usize = 0,
            wide: bool = false,
            until_refresh: u8 = 0,

            fn matches(self: Observation, shape: Shape, width: usize, run: Run) bool {
                return self.run == run and self.width == width and
                    self.shape.items == shape.items and self.shape.chunks == shape.chunks;
            }
        };
        // Linux can wake several waiters with a count-limited futex syscall.
        // Other targets keep the one-worker notification and ticket relay.
        const measure_wake = builtin.os.tag == .linux;
        const wake_all_limit = 8;
        const min_span_ns = 1500;
        const darwin = builtin.os.tag == .macos;
        const cold_gap_ns = 200 * std.time.ns_per_us;
        pub const max_local_work_ns = 32 * std.time.ns_per_us;

        /// Sample the published owner span or try the fixed slots locally.
        pub const Cold = struct {
            start: ?std.Io.Timestamp = null,
            sample: bool = false,
        };
        const refresh_interval = 32;

        pub const Entry = struct { ticket: ?Ticket };

        token: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        admit_state: std.atomic.Value(u32) = .init(0),
        command: Command = undefined,
        generation: u32 = 0,
        completions: []Completion = &.{},
        /// Only the reserved scope's owner reads and updates this observation.
        observation: if (measure_wake or darwin) Observation else void =
            if (measure_wake or darwin) .{} else {},
        last_cold: if (darwin) ?std.Io.Timestamp else void = if (darwin) null else {},
        burst: if (darwin) u8 else void = if (darwin) 0 else {},

        pub fn open(self: *Self) void {
            _ = self.token.fetchOr(open_bit, .seq_cst);
        }

        pub fn close(self: *Self) void {
            // Keep the count of workers polling pool-owned storage. Those
            // workers can take part in the next scope or drop their count.
            _ = self.token.fetchAnd(present_mask, .release);
        }

        pub fn presentCount(self: *const Self) usize {
            return (self.token.load(.acquire) & present_mask) / present_step;
        }

        const admit_done: u32 = 1;

        pub fn beginAdmit(self: *Self, target_workers: usize) usize {
            const current = self.token.load(.acquire);
            if ((current & present_mask) / present_step >= target_workers) return 0;
            const target: u32 = @intCast(target_workers << 1);
            self.admit_state.store(target, .seq_cst);
            var generation = self.generation + 1;
            if (generation > generation_limit) {
                _ = self.token.fetchAnd(open_bit | present_mask, .release);
                for (self.completions) |*slot| slot.epoch.store(0, .release);
                generation = 1;
            }
            self.generation = generation;
            const command = @as(usize, generation) << generation_shift;
            var previous = self.token.load(.monotonic);
            while (true) {
                const present = previous & present_mask;
                const count = present / present_step;
                if (count >= target_workers) {
                    self.admit_state.store(0, .release);
                    return 0;
                }
                previous = self.token.cmpxchgWeak(previous, open_bit | command | present | ticket_bit, .release, .monotonic) orelse {
                    return target_workers - count;
                };
            }
        }

        pub fn waitForAdmit(self: *Self, target_workers: usize, io: std.Io, timeout_ns: u64, spins: usize) void {
            defer self.admit_state.store(0, .release);
            for (0..spins) |_| {
                if ((self.token.load(.acquire) & present_mask) / present_step >= target_workers) return;
                std.atomic.spinLoopHint();
            }
            if (timeout_ns == 0) return;
            const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake });
            const waiting: u32 = @intCast((target_workers << 1) | 1);
            while ((self.token.load(.seq_cst) & present_mask) / present_step < target_workers) {
                self.admit_state.store(waiting, .seq_cst);
                if ((self.token.load(.seq_cst) & present_mask) / present_step >= target_workers) return;
                if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return;
                io.futexWaitTimeout(u32, &self.admit_state.raw, waiting, .{ .deadline = deadline }) catch {};
                if (self.admit_state.load(.acquire) == admit_done) return;
            }
        }

        pub fn standbyCount(self: *const Self) usize {
            const word = self.token.load(.monotonic);
            if (word & open_bit != 0) return 0;
            return (word & present_mask) / present_step;
        }

        pub fn coldPlan(self: *Self, width: usize, shape: Shape, run: Run, io: std.Io) Cold {
            if (self.token.load(.monotonic) & present_mask != 0) return .{};
            const now = std.Io.Clock.awake.now(io);
            const last = self.last_cold;
            self.last_cold = now;
            if (last) |previous| {
                if (previous.durationTo(now).nanoseconds < cold_gap_ns) {
                    // Keep starting workers for this shape after a burst,
                    // including the first round of its next few scopes.
                    if (self.observation.matches(shape, width, run)) self.burst = 32;
                    return .{};
                }
            }
            if (!self.observation.matches(shape, width, run) or self.observation.until_refresh == 0)
                return .{ .sample = true };
            self.observation.until_refresh -= 1;
            if (self.burst != 0) {
                self.burst -= 1;
                return .{};
            }
            if (self.observation.wide) return .{};
            return .{ .start = now };
        }

        pub fn recordCold(self: *Self, width: usize, shape: Shape, run: Run, heavy: bool) void {
            if (!self.observation.matches(shape, width, run)) self.burst = 0;
            self.observation = .{
                .run = run,
                .shape = shape,
                .width = width,
                .wide = heavy,
                .until_refresh = refresh_interval - 1,
            };
        }

        pub fn isOpen(self: *const Self) bool {
            return self.token.load(.monotonic) & open_bit != 0;
        }

        /// Only the reservation owner publishes a round, after the prior one joins.
        pub fn publish(
            self: *Self,
            width: usize,
            workers: usize,
            context: *anyopaque,
            shape: ?Shape,
            comptime allow_local_cold: bool,
            run: Run,
        ) Round {
            var generation = self.generation + 1;
            if (generation > generation_limit) {
                // Invalidate the old command before clearing the epochs
                // used by polling workers to recognize that command.
                _ = self.token.fetchAnd(open_bit | present_mask, .release);
                for (self.completions) |*slot| slot.epoch.store(0, .release);
                generation = 1;
            }
            self.generation = generation;
            self.command = .{ .run = run, .context = context };
            const command = (@as(usize, generation) << generation_shift) | width;
            const use_measure = comptime (measure_wake or (darwin and !allow_local_cold));
            var previous = self.token.load(.monotonic);
            while (true) {
                const present = previous & present_mask;
                const tickets = present != workers * present_step;
                const can_sample = use_measure and shape != null and present == 0 and width >= 2 and width <= wake_all_limit;
                const matches = if (comptime use_measure)
                    can_sample and self.observation.matches(shape.?, width, run)
                else
                    false;
                const darwin_wide = if (comptime (darwin and allow_local_cold))
                    shape != null and present == 0 and width == workers and width >= 2 and
                        self.observation.matches(shape.?, width, run) and self.observation.wide
                else
                    false;
                const wide = (if (comptime use_measure) matches and self.observation.wide else false) or darwin_wide;
                const sample = if (comptime use_measure)
                    can_sample and (!matches or self.observation.until_refresh == 0)
                else
                    false;
                const mode = if (tickets) ticket_bit | (if (wide) @as(usize, 0) else relay_bit) else 0;
                const wake_count: u32 = if (tickets) (if (wide) @intCast(width) else 1) else 0;
                previous = self.token.cmpxchgWeak(previous, open_bit | command | present | mode, .release, .monotonic) orelse {
                    if (use_measure and matches and !sample) self.observation.until_refresh -= 1;
                    return .{
                        .generation = generation,
                        .tickets = tickets,
                        .wake_count = wake_count,
                        .sample = sample,
                    };
                };
            }
        }

        // A worker that wakes late can poll for the next round. Remember the
        // round on departure so that an idle worker can then park.
        fn eligible(word: usize, seen: u32) bool {
            return word & ticket_bit != 0 and (word & count_mask != 0 or generationOf(word) != seen);
        }

        pub fn workerStatus(self: *const Self, seen: u32) enum { closed, reserved, ready } {
            const word = self.token.load(.monotonic);
            if (eligible(word, seen)) return .ready;
            return if (word & open_bit != 0) .reserved else .closed;
        }

        pub fn enlist(self: *Self, seen: u32, io: std.Io) ?Entry {
            var word = self.token.load(.monotonic);
            while (eligible(word, seen)) {
                const width = word & count_mask;
                const admitted = word + present_step;
                if (width != 0) {
                    const ticket = decodeTicket(word, true);
                    const next = (admitted - 1) & ~relay_bit;
                    if (self.token.cmpxchgWeak(word, next, .acquire, .monotonic)) |actual| {
                        word = actual;
                        continue;
                    }
                    return .{ .ticket = ticket };
                }
                if (self.token.cmpxchgWeak(word, admitted, .seq_cst, .monotonic)) |actual| {
                    word = actual;
                    continue;
                }
                const state = self.admit_state.load(.seq_cst);
                const target = state >> 1;
                if (target != 0 and ((admitted & present_mask) / present_step) >= target) {
                    if (self.admit_state.cmpxchgStrong(state, admit_done, .acq_rel, .monotonic) == null and (state & 1) != 0) {
                        io.futexWake(u32, &self.admit_state.raw, 1);
                    }
                }
                return .{ .ticket = null };
            }
            return null;
        }

        inline fn decodeTicket(word: usize, comptime background: bool) Ticket {
            const lane = (word & count_mask) - 1;
            const relay = if (background and word & relay_bit != 0) lane else 0;
            return .{ .lane = lane, .generation = generationOf(word), .relay = @intCast(relay) };
        }

        inline fn claim(self: *Self, word: usize, comptime background: bool) ?Ticket {
            const next = if (background) (word - 1) & ~relay_bit else word - 1;
            if (self.token.cmpxchgWeak(word, next, if (background) .acquire else .monotonic, .monotonic) != null) return null;
            return decodeTicket(word, background);
        }

        inline fn runTicket(self: *Self, task: *Task, ticket: Ticket, pool: anytype) void {
            pool.relayAdaptiveTeam(ticket.relay);
            const command = self.command;
            command.run(task, command.context, ticket.lane);
            const epoch = &self.completions[ticket.lane].epoch;
            if (epoch.swap(ticket.generation, .release) & parked_bit != 0)
                pool.io.futexWake(u32, &epoch.raw, 1);
        }

        pub fn runWorker(self: *Self, task: *Task, index: usize, entry: Entry, pool: anytype) u32 {
            var seen_ready = pool.readyEpoch();
            if (entry.ticket) |ticket| {
                self.runTicket(task, ticket, pool);
                seen_ready = pool.readyEpoch();
            }
            var spins = warm_spins;
            const local = &self.completions[index].epoch;
            while (true) {
                const word = self.token.load(.acquire);
                const width = word & count_mask;
                const generation = generationOf(word);
                if (word & ticket_bit != 0) {
                    if (width != 0) {
                        const ticket = self.claim(word, true) orelse continue;
                        self.runTicket(task, ticket, pool);
                        seen_ready = pool.readyEpoch();
                        spins = warm_spins;
                        continue;
                    }
                } else if (index < width and local.load(.acquire) != generation) {
                    // A reset observed above follows an invalidation in the
                    // token. Recheck before interpreting its old command.
                    if (self.token.load(.acquire) & ~present_mask != word & ~present_mask) continue;
                    const command = self.command;
                    command.run(task, command.context, index);
                    local.store(generation, .release);
                    seen_ready = pool.readyEpoch();
                    spins = warm_spins;
                    continue;
                }
                const current_ready = pool.readyEpoch();
                var other_wake = false;
                if (current_ready != seen_ready) {
                    if (current_ready & 3 == 2) {
                        seen_ready = current_ready;
                    } else if (word & open_bit == 0) {
                        other_wake = true;
                    }
                }
                if (spins == 0 or other_wake) {
                    if (!other_wake and self.admit_state.load(.monotonic) != 0) {
                        spins = warm_spins;
                        std.Thread.yield() catch {};
                        continue;
                    }
                    // A publisher sees either our departure or a worker
                    // still checking the same word for its assigned lane.
                    if (self.token.cmpxchgWeak(word, word - present_step, .release, .monotonic) == null) return generation;
                } else {
                    spins -= 1;
                }
                std.atomic.spinLoopHint();
            }
        }

        pub fn assist(
            self: *Self,
            task: *Task,
            width: usize,
            round: Round,
            context: *anyopaque,
            shape: ?Shape,
            comptime run: Run,
            io: std.Io,
            cold_sample: bool,
        ) void {
            if (!round.tickets) {
                run(task, context, width);
                for (self.completions[0..width]) |*slot| {
                    if (comptime builtin.cpu.arch == .x86_64) {
                        var ready = false;
                        inline for (0..8) |_| {
                            if (slot.epoch.load(.acquire) == round.generation) {
                                ready = true;
                                break;
                            }
                        }
                        if (ready) continue;
                    }
                    while (slot.epoch.load(.acquire) != round.generation) std.atomic.spinLoopHint();
                }
                return;
            }

            if ((measure_wake or darwin) and round.sample) {
                // The owner's fixed span supplies a work sample. Reuse it
                // for matching cold rounds and refresh it periodically.
                const start = std.Io.Clock.awake.now(io);
                run(task, context, width);
                const elapsed = start.durationTo(std.Io.Clock.awake.now(io));
                self.observation = .{
                    .run = run,
                    .shape = shape.?,
                    .width = width,
                    .wide = elapsed.nanoseconds >= min_span_ns,
                    .until_refresh = refresh_interval - 1,
                };
            } else if (darwin and cold_sample) {
                const start = std.Io.Clock.awake.now(io);
                run(task, context, width);
                const elapsed = start.durationTo(std.Io.Clock.awake.now(io));
                self.recordCold(width, shape.?, run, elapsed.nanoseconds * @as(i96, @intCast(width + 1)) > max_local_work_ns);
            } else run(task, context, width);
            var pending = (@as(usize, 1) << @intCast(width)) - 1;
            var word = self.token.load(.monotonic);
            while (word & count_mask != 0) : (word = self.token.load(.monotonic)) {
                const ticket = self.claim(word, false) orelse continue;
                pending &= ~(@as(usize, 1) << @intCast(ticket.lane));
                run(task, context, ticket.lane);
            }
            if (pending != 0) self.awaitCompletion(round.generation, pending, io);
        }

        noinline fn awaitCompletion(self: *Self, generation: u32, pending: usize, io: std.Io) void {
            // A worker that claimed a cold ticket may be only a few
            // microseconds behind the caller. Poll for one bounded window
            // before paying for a second park and wake in that round.
            var spins = warm_spins;
            var remaining = pending;
            while (remaining != 0) : (remaining &= remaining - 1) {
                const epoch = &self.completions[@ctz(remaining)].epoch;
                var word = epoch.load(.acquire);
                while (word != generation) {
                    if (spins != 0) {
                        spins -= 1;
                        std.atomic.spinLoopHint();
                    } else if (word & parked_bit != 0) {
                        io.futexWaitUncancelable(u32, &epoch.raw, word);
                    } else if (epoch.cmpxchgWeak(word, word | parked_bit, .monotonic, .monotonic) == null) {
                        io.futexWaitUncancelable(u32, &epoch.raw, word | parked_bit);
                    }
                    word = epoch.load(.acquire);
                }
            }
        }
    };
}

test "adaptive rounds clear stale completions when the generation wraps" {
    if (builtin.single_threaded or builtin.cpu.arch.isWasm()) return error.SkipZigTest;
    const Probe = struct {
        const Frame = struct { values: [3]usize = @splat(0) };
        value: usize,

        fn run(task: *@This(), context: *anyopaque, lane: usize) void {
            const frame: *Frame = @ptrCast(@alignCast(context));
            frame.values[lane] = task.value;
        }
    };
    const Mailbox = AdaptiveTeam(Probe);
    const Scheduler = struct {
        io: std.Io,

        pub fn relayAdaptiveTeam(_: @This(), _: u32) void {}
        pub fn readyEpoch(_: @This()) u32 {
            return 0;
        }
    };
    const Harness = struct {
        fn workerMain(mailbox: *Mailbox, task: *Probe, index: usize, scheduler: Scheduler) void {
            _ = mailbox.runWorker(task, index, .{ .ticket = null }, scheduler);
        }
    };
    const scheduler = Scheduler{ .io = std.testing.io };
    var completions: [2]Mailbox.Completion = @splat(.{});
    var mailbox = Mailbox{ .completions = &completions };
    mailbox.open();
    defer mailbox.close();

    var caller = Probe{ .value = 17 };
    var tasks = [2]Probe{ .{ .value = 3 }, .{ .value = 5 } };
    var frame = Probe.Frame{};
    const cold = mailbox.publish(2, tasks.len, &frame, null, false, Probe.run);
    try std.testing.expect(cold.tickets);
    for (&tasks) |*task| {
        const entry = mailbox.enlist(0, scheduler.io).?;
        mailbox.runTicket(task, entry.ticket.?, scheduler);
    }
    mailbox.assist(&caller, 2, cold, &frame, null, Probe.run, scheduler.io, false);
    try std.testing.expectEqual([3]usize{ 5, 3, 17 }, frame.values);

    mailbox.generation = generation_limit;
    // The old ticket round used generation 1, which would look complete
    // to the caller (and the worker) if its epochs survived the wrap.
    frame = .{};
    const narrow = mailbox.publish(1, tasks.len, &frame, null, false, Probe.run);
    try std.testing.expect(!narrow.tickets);
    try std.testing.expectEqual(@as(u32, 1), narrow.generation);
    for (&completions) |*slot| try std.testing.expectEqual(@as(u32, 0), slot.epoch.load(.acquire));

    var threads: [2]std.Thread = undefined;
    var launched: usize = 0;
    defer for (threads[0..launched]) |thread| thread.join();
    for (&tasks, &threads, 0..) |*task, *thread, index| {
        thread.* = try std.Thread.spawn(.{}, Harness.workerMain, .{ &mailbox, task, index, scheduler });
        launched += 1;
    }
    mailbox.assist(&caller, 1, narrow, &frame, null, Probe.run, scheduler.io, false);
    try std.testing.expectEqual([3]usize{ 3, 17, 0 }, frame.values);
}

test "adaptive wake observations match fixed spans and expire after repeated cold rounds" {
    if (comptime builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;

    const Probe = struct {
        fn run(_: *@This(), raw: *anyopaque, lane: usize) void {
            const calls: *[3]usize = @ptrCast(@alignCast(raw));
            calls[lane] += 1;
        }
    };
    const Mailbox = AdaptiveTeam(Probe);
    const shape = Shape{ .items = 600, .chunks = 3 };
    var mailbox = Mailbox{};
    var caller = Probe{};
    var calls: [3]usize = @splat(0);
    mailbox.open();
    defer mailbox.close();

    mailbox.observation = .{
        .run = Probe.run,
        .shape = shape,
        .width = 2,
        .wide = true,
        .until_refresh = Mailbox.refresh_interval - 1,
    };
    for (0..Mailbox.refresh_interval) |round_index| {
        const round = mailbox.publish(2, 2, &calls, shape, true, Probe.run);
        try std.testing.expectEqual(@as(u32, 2), round.wake_count);
        try std.testing.expectEqual(round_index + 1 == Mailbox.refresh_interval, round.sample);
        try std.testing.expectEqual(@as(usize, 0), mailbox.token.load(.monotonic) & relay_bit);
        mailbox.assist(&caller, 2, round, &calls, shape, Probe.run, std.testing.io, false);
        try std.testing.expectEqual([3]usize{ round_index + 1, round_index + 1, round_index + 1 }, calls);
    }

    const changed = Shape{ .items = shape.items, .chunks = shape.chunks * 2 };
    const round = mailbox.publish(2, 2, &calls, changed, true, Probe.run);
    try std.testing.expectEqual(@as(u32, 1), round.wake_count);
    try std.testing.expect(round.sample);
    try std.testing.expect(mailbox.token.load(.monotonic) & relay_bit != 0);
    mailbox.assist(&caller, 2, round, &calls, changed, Probe.run, std.testing.io, false);
}

test "adaptive dynamic rounds learn wide wakes across linux and macos" {
    if (comptime (builtin.os.tag != .linux and builtin.os.tag != .macos) or builtin.single_threaded) return error.SkipZigTest;

    const Probe = struct {
        fn run(_: *@This(), raw: *anyopaque, lane: usize) void {
            const calls: *[3]usize = @ptrCast(@alignCast(raw));
            calls[lane] += 1;
        }
    };
    const Mailbox = AdaptiveTeam(Probe);
    const shape = Shape{ .items = 65536, .chunks = 128 };
    var mailbox = Mailbox{};
    var caller = Probe{};
    var calls: [3]usize = @splat(0);
    mailbox.open();
    defer mailbox.close();

    const first = mailbox.publish(2, 2, &calls, shape, false, Probe.run);
    try std.testing.expect(first.tickets);
    try std.testing.expect(first.sample);
    try std.testing.expectEqual(@as(u32, 1), first.wake_count);
    mailbox.assist(&caller, 2, first, &calls, shape, Probe.run, std.testing.io, false);

    mailbox.observation.wide = true;
    const second = mailbox.publish(2, 2, &calls, shape, false, Probe.run);
    try std.testing.expectEqual(@as(u32, 2), second.wake_count);
    try std.testing.expectEqual(@as(usize, 0), mailbox.token.load(.monotonic) & relay_bit);
    mailbox.assist(&caller, 2, second, &calls, shape, Probe.run, std.testing.io, false);
    try std.testing.expectEqual([3]usize{ 2, 2, 2 }, calls);
}
