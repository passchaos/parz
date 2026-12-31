//! Pool-owned publication for adaptive scopes. A cold round exposes
//! tickets to the workers and the owner. With all workers polling the
//! publication, the round can use fixed lanes without ticket claims.
const std = @import("std");
const builtin = @import("builtin");

pub const Result = struct {
    bytes: [32]u8 align(16) = undefined,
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
    .aarch64, .aarch64_be => 4096,
    else => 512,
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
        pub const Completion = struct {
            epoch: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
            result: Result = .{},
        };
        pub const Round = struct { generation: u32, tickets: bool };
        const Ticket = struct { lane: usize, generation: u32, relay: u32 };

        pub const Entry = struct { ticket: ?Ticket };

        token: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        command: Command = undefined,
        generation: u32 = 0,
        completions: []Completion = &.{},

        pub fn open(self: *Self) void {
            _ = self.token.fetchOr(open_bit, .monotonic);
        }

        pub fn close(self: *Self) void {
            // Keep the count of workers polling pool-owned storage. Those
            // workers can take part in the next scope or drop their count.
            _ = self.token.fetchAnd(present_mask, .release);
        }

        pub fn isOpen(self: *const Self) bool {
            return self.token.load(.monotonic) & open_bit != 0;
        }

        /// Only the reservation owner publishes a round, after the prior one joins.
        pub fn publish(self: *Self, width: usize, workers: usize, context: *anyopaque, run: Run) Round {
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
            var previous = self.token.load(.monotonic);
            while (true) {
                const present = previous & present_mask;
                const tickets = present != workers * present_step;
                const mode = if (tickets) ticket_bit | relay_bit else 0;
                previous = self.token.cmpxchgWeak(previous, open_bit | command | present | mode, .release, .monotonic) orelse
                    return .{ .generation = generation, .tickets = tickets };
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

        pub fn enlist(self: *Self, seen: u32) ?Entry {
            var word = self.token.load(.monotonic);
            while (eligible(word, seen)) {
                const width = word & count_mask;
                const ticket: ?Ticket = if (width != 0) decodeTicket(word, true) else null;
                const admitted = word + present_step;
                const next = if (ticket != null) (admitted - 1) & ~relay_bit else admitted;
                word = self.token.cmpxchgWeak(word, next, .acquire, .monotonic) orelse return .{ .ticket = ticket };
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
            if (entry.ticket) |ticket| self.runTicket(task, ticket, pool);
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
                    spins = warm_spins;
                    continue;
                }
                if (spins == 0) {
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
            comptime run: Run,
            io: std.Io,
        ) void {
            run(task, context, width);
            if (!round.tickets) {
                for (self.completions[0..width]) |*slot| {
                    while (slot.epoch.load(.acquire) != round.generation) std.atomic.spinLoopHint();
                }
                return;
            }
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
    const cold = mailbox.publish(2, tasks.len, &frame, Probe.run);
    try std.testing.expect(cold.tickets);
    for (&tasks) |*task| {
        const entry = mailbox.enlist(0).?;
        mailbox.runTicket(task, entry.ticket.?, scheduler);
    }
    mailbox.assist(&caller, 2, cold, &frame, Probe.run, scheduler.io);
    try std.testing.expectEqual([3]usize{ 5, 3, 17 }, frame.values);

    mailbox.generation = generation_limit;
    // The old ticket round used generation 1, which would look complete
    // to the caller (and the worker) if its epochs survived the wrap.
    frame = .{};
    const narrow = mailbox.publish(1, tasks.len, &frame, Probe.run);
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
    mailbox.assist(&caller, 1, narrow, &frame, Probe.run, scheduler.io);
    try std.testing.expectEqual([3]usize{ 3, 17, 0 }, frame.values);
}
