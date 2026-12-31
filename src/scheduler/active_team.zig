//! Pool-owned coordinator for active teams. An acknowledged round releases
//! every worker's borrow of the command and its context. A worker polls this
//! coordinator between rounds and can rejoin the scheduler after scope exit.
const std = @import("std");
const builtin = @import("builtin");

pub const max_workers = if (@sizeOf(usize) >= 8) 32 else 0;
const reserved: u64 = 1 << 63;
const sealed: u64 = 1 << 62;
const lanes_mask: u64 = std.math.maxInt(u32);
const width_shift = 32;
const generation_shift = 38;
const generation_mask: u32 = (1 << (62 - generation_shift)) - 1;
const second_fence = generation_mask;
const first_fence = second_fence - 1;

pub fn workerMask(count: usize) usize {
    return (@as(usize, 1) << @intCast(count)) - 1;
}

pub fn ActiveTeam(comptime Task: type) type {
    return struct {
        const Self = @This();
        const Run = *const fn (*Task, *anyopaque, usize) void;
        const Command = struct {
            run: Run,
            context: *anyopaque,
        };
        const Publication = struct {
            // Membership occupies the low 32 bits. The remaining bits
            // identify an admission phase or a command and its logical width.
            token: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
            command: Command = undefined,
        };

        pub const Completion = @import("team_slot.zig").Slot;
        pub const Standby = struct {
            io: std.Io,
            active_callers: *const std.atomic.Value(usize),
            max_ns: i96,
        };
        admitted: std.Io.Event = .unset,
        publication: Publication = .{},
        generation: u32 = 0,
        next_fence: u32 = first_fence,
        completions: []Completion = &.{},

        pub fn open(self: *Self, count: usize) usize {
            const previous = self.publication.token.fetchOr(reserved, .seq_cst);
            std.debug.assert(previous & (reserved | sealed) == 0);
            return count - @popCount(previous);
        }

        pub fn holdsReservation(self: *const Self) bool {
            if (comptime max_workers == 0) return false;
            return self.publication.token.load(.monotonic) & reserved != 0;
        }

        pub fn standbyCount(self: *const Self) usize {
            if (comptime max_workers == 0) return 0;
            const word = self.publication.token.load(.monotonic);
            if (word & reserved != 0) return 0;
            return @popCount(word & lanes_mask);
        }

        pub fn accepts(self: *const Self, bit: usize) bool {
            if (comptime max_workers == 0) return false;
            if (bit == 0) return false;
            return self.publication.token.load(.monotonic) & (reserved | sealed) == reserved;
        }

        pub fn enlist(self: *Self, bit: usize) ?usize {
            if (comptime max_workers == 0) return null;
            if (bit == 0) return null;
            var previous = self.publication.token.load(.monotonic);
            while (previous & (reserved | sealed) == reserved) {
                const next = previous | @as(u64, bit);
                previous = self.publication.token.cmpxchgWeak(previous, next, .acq_rel, .monotonic) orelse
                    return @intCast(next & lanes_mask);
            }
            return null;
        }

        pub fn waitForAdmission(self: *Self, full: usize, io: std.Io, timeout_ns: u64, spins: usize) void {
            if (self.publication.token.load(.acquire) & lanes_mask == full) return;
            const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake });
            if (timeout_ns >= 16 * std.time.ns_per_us) {
                for (0..spins) |_| {
                    if (self.publication.token.load(.acquire) & lanes_mask == full) return;
                    std.atomic.spinLoopHint();
                }
            }
            while (true) {
                // The event may have been set by a delayed worker from the
                // preceding scope. Acquire a signal erased here before
                // reading the participant bits, so it cannot be lost.
                _ = @atomicRmw(std.Io.Event, &self.admitted, .Xchg, .unset, .acquire);
                if (self.publication.token.load(.acquire) & lanes_mask == full) return;
                self.admitted.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
                    error.Canceled => return,
                    error.Timeout => {},
                };
                if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return;
            }
        }

        pub fn seal(self: *Self, full: usize) usize {
            if (self.publication.token.load(.acquire) & lanes_mask == full) return full;
            return @intCast(self.publication.token.fetchOr(sealed, .acq_rel) & lanes_mask);
        }

        pub fn close(self: *Self, enrolled: usize) void {
            // The participant set was fixed at admission. Further changes
            // are possible only after this store releases the reservation.
            self.publication.token.store(@as(u64, enrolled), .release);
        }

        fn tryLeave(self: *Self, bit: usize) bool {
            var previous = self.publication.token.load(.monotonic);
            while (previous & reserved == 0) {
                previous = self.publication.token.cmpxchgWeak(previous, previous & ~@as(u64, bit), .acq_rel, .monotonic) orelse
                    return true;
            }
            return false;
        }

        pub fn runWorker(
            self: *Self,
            task: *Task,
            bit: usize,
            ready_epoch: *const std.atomic.Value(u32),
            warm_spins: usize,
            standby: ?Standby,
        ) void {
            if (comptime max_workers == 0) unreachable;
            const token = &self.publication.token;
            const index: usize = @ctz(bit);
            var seen: u32 = 0;
            var seen_ready = ready_epoch.load(.monotonic);
            var spins = warm_spins;
            var standby_start: ?std.Io.Timestamp = null;
            while (true) {
                const word = token.load(.acquire);
                const generation = @as(u32, @truncate(word >> generation_shift)) & generation_mask;
                if (generation != 0 and generation != seen) {
                    seen = generation;
                    const rank = if (word & sealed == 0) index else @popCount(word & @as(u64, bit - 1));
                    const width: u6 = @truncate(word >> width_shift);
                    if (rank < width) {
                        if (generation < first_fence) {
                            const command = self.publication.command;
                            command.run(task, command.context, rank);
                        }
                        // From this point on the worker only reads pool
                        // storage, even if the caller closes this scope.
                        self.completions[rank].epoch.store(generation, .release);
                    }
                    spins = warm_spins;
                    standby_start = null;
                    continue;
                } else if (word & reserved == 0) {
                    if (ready_epoch.load(.monotonic) != seen_ready) {
                        if (self.tryLeave(bit)) return;
                        seen_ready = ready_epoch.load(.monotonic);
                        spins = warm_spins;
                        standby_start = null;
                    } else if (spins == 0) {
                        var stay = false;
                        if (standby) |cfg| {
                            if (cfg.active_callers.load(.monotonic) != 0) {
                                const now = std.Io.Clock.awake.now(cfg.io);
                                if (standby_start) |start| {
                                    stay = start.durationTo(now).nanoseconds < cfg.max_ns;
                                } else {
                                    standby_start = now;
                                    stay = true;
                                }
                            }
                        }
                        if (stay) {
                            spins = warm_spins;
                        } else if (self.tryLeave(bit)) {
                            return;
                        } else {
                            seen_ready = ready_epoch.load(.monotonic);
                            spins = warm_spins;
                            standby_start = null;
                        }
                    } else {
                        spins -= 1;
                    }
                } else {
                    spins = warm_spins;
                    standby_start = null;
                }
                std.atomic.spinLoopHint();
            }
        }

        pub fn publish(self: *Self, enrolled: usize, width: usize, partial: bool, context: *anyopaque, run: Run) u32 {
            var generation = self.generation + 1;
            if (generation == first_fence) generation = self.wrap(enrolled, partial);
            self.generation = generation;
            self.publication.command = .{ .run = run, .context = context };
            self.publishToken(generation, enrolled, width, partial);
            return generation;
        }

        fn publishToken(self: *Self, generation: u32, enrolled: usize, width: usize, partial: bool) void {
            self.publication.token.store(reserved | (if (partial) sealed else 0) |
                (@as(u64, generation) << generation_shift) |
                (@as(u64, width) << width_shift) | @as(u64, enrolled), .release);
        }

        noinline fn wrap(self: *Self, enrolled: usize, partial: bool) u32 {
            const fence = self.next_fence;
            const width = @popCount(enrolled);
            // The other lanes may have skipped old generations. Rebase
            // their observations too, alternating fences in case one was
            // last selected at the previous wrap.
            for (self.completions) |*slot| slot.epoch.store(0, .monotonic);
            self.publishToken(fence, enrolled, width, partial);
            self.wait(width, fence);
            self.next_fence = if (fence == first_fence) second_fence else first_fence;
            return 1;
        }

        pub fn wait(self: *Self, width: usize, generation: u32) void {
            for (self.completions[0..width]) |*slot| {
                if (comptime builtin.cpu.arch == .x86_64) {
                    // Intel PAUSE stalls ~35-40ns; poll briefly before pausing
                    // when a worker finishes within a few nanoseconds.
                    var ready = false;
                    inline for (0..8) |_| {
                        if (slot.epoch.load(.acquire) == generation) {
                            ready = true;
                            break;
                        }
                    }
                    if (ready) continue;
                }
                while (slot.epoch.load(.acquire) != generation) std.atomic.spinLoopHint();
            }
        }
    };
}

test "active round fences include skipped physical lanes after partial admission" {
    if (builtin.single_threaded or builtin.cpu.arch.isWasm() or max_workers == 0) return error.SkipZigTest;
    const Probe = struct {
        const Frame = struct { sums: [2]usize = @splat(0) };
        value: usize,

        fn run(task: *@This(), raw: *anyopaque, rank: usize) void {
            const frame: *Frame = @ptrCast(@alignCast(raw));
            frame.sums[rank] += task.value;
        }
    };
    const Mailbox = ActiveTeam(Probe);
    var completions: [3]Mailbox.Completion = @splat(.{});
    var mailbox = Mailbox{ .completions = &completions };
    var ready_epoch: std.atomic.Value(u32) = .init(0);
    var tasks = [2]Probe{ .{ .value = 11 }, .{ .value = 29 } };
    const enrolled = 0b101;
    try std.testing.expectEqual(@as(usize, 3), mailbox.open(3));
    try std.testing.expectEqual(@as(usize, 1), mailbox.enlist(1).?);
    try std.testing.expectEqual(@as(usize, enrolled), mailbox.enlist(4).?);
    try std.testing.expectEqual(@as(usize, enrolled), mailbox.seal(workerMask(3)));
    try std.testing.expect(mailbox.enlist(2) == null);

    var threads: [2]std.Thread = undefined;
    var launched: usize = 0;
    defer {
        mailbox.close(enrolled);
        for (threads[0..launched]) |thread| thread.join();
    }
    for ([_]usize{ 1, 4 }, &tasks, &threads) |bit, *task, *thread| {
        thread.* = try std.Thread.spawn(.{}, Mailbox.runWorker, .{ &mailbox, task, bit, &ready_epoch, 128, null });
        launched += 1;
    }

    for (0..4) |_| {
        mailbox.generation = first_fence - 2;
        completions[1].epoch.store(1, .monotonic);
        var frame = Probe.Frame{};
        var stamp = mailbox.publish(enrolled, 1, true, &frame, Probe.run);
        mailbox.wait(1, stamp);
        const fence = mailbox.next_fence;
        stamp = mailbox.publish(enrolled, 1, true, &frame, Probe.run);
        mailbox.wait(1, stamp);
        try std.testing.expectEqual(@as(u32, 1), stamp);
        try std.testing.expectEqual(fence, completions[1].epoch.load(.acquire));
        try std.testing.expectEqual([2]usize{ 22, 0 }, frame.sums);
        stamp = mailbox.publish(enrolled, 2, true, &frame, Probe.run);
        mailbox.wait(2, stamp);
        try std.testing.expectEqual([2]usize{ 33, 29 }, frame.sums);
    }
}
