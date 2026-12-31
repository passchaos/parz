//! A pool-owned handoff for a whole idle team. Workers take their assignment
//! atomically. The completion word lives in the pool so a late futex wake
//! cannot outlive its storage when the owner reuses the scope stack.
const std = @import("std");

pub const max_workers = @min(63, @bitSizeOf(usize) - 1);
const waiting: u32 = 1 << 31;

pub const Work = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, *anyopaque) void,
    ready: *std.Io.Event,
    warm_spins: usize,
};

pub const Handoff = struct {
    available: std.atomic.Value(usize) = .init(0),
    standby: std.atomic.Value(usize) = .init(0),
    work: *const Work = undefined,
    outstanding: std.atomic.Value(u32) = .init(0),

    pub inline fn workerBit(index: usize) usize {
        return if (index < max_workers) @as(usize, 1) << @intCast(index) else 0;
    }

    pub inline fn workerMask(count: usize) usize {
        return (@as(usize, 1) << @intCast(count)) - 1;
    }

    /// Publish to standby workers and offer the remaining assignments for
    /// claiming. A timeout withdraws any offers that were not claimed.
    pub fn publish(self: *Handoff, work: *const Work, count: usize) usize {
        self.work = work;
        self.outstanding.store(@intCast(count), .monotonic);
        // A worker advertises standby before completing the previous team.
        // Taking its bit commits it to the new assignment before it parks.
        const warm = self.standby.swap(0, .release);
        const cold = workerMask(count) & ~warm;
        self.available.store(cold, .release);
        return @popCount(cold);
    }

    pub inline fn enterStandby(self: *Handoff, bit: usize) void {
        _ = self.standby.fetchOr(bit, .monotonic);
    }

    pub fn waitStandby(self: *Handoff, bit: usize, epoch: *const std.atomic.Value(u32), seen: u32, spins: usize) ?*const Work {
        for (0..spins) |_| {
            if (self.standby.load(.acquire) & bit == 0) return self.work;
            if (epoch.load(.monotonic) != seen) break;
            std.atomic.spinLoopHint();
        }
        // Only this worker can restore its bit. If the scope removed it
        // first, this acquire also observes the newly published assignment.
        return if (self.standby.fetchAnd(~bit, .acquire) & bit == 0) self.work else null;
    }

    pub inline fn hasAssignment(self: *const Handoff, bit: usize) bool {
        return self.available.load(.monotonic) & bit != 0;
    }

    pub fn pendingCount(self: *const Handoff) u32 {
        return @popCount(self.available.load(.monotonic));
    }

    pub inline fn claim(self: *Handoff, bit: usize, io: std.Io) ?*const Work {
        if (!self.hasAssignment(bit)) return null;
        const previous = self.available.fetchAnd(~bit, .acquire);
        if (previous & bit == 0) return null;
        const work = self.work;
        if (previous == bit) work.ready.set(io);
        return work;
    }

    pub fn takePending(self: *Handoff) usize {
        if (self.available.load(.monotonic) == 0) return 0;
        return self.available.swap(0, .acq_rel);
    }

    pub fn remaining(self: *const Handoff) usize {
        return self.outstanding.load(.monotonic) & ~waiting;
    }

    pub inline fn complete(self: *Handoff, io: std.Io, count: u32) void {
        if (self.outstanding.fetchSub(count, .release) == waiting | count)
            io.futexWake(u32, &self.outstanding.raw, 1);
    }

    pub fn wait(self: *Handoff, io: std.Io, spin_budget: usize) void {
        const word = &self.outstanding;
        var spins = spin_budget;
        var token = word.load(.acquire);
        while (token & ~waiting != 0) {
            if (spins != 0) {
                spins -= 1;
                std.atomic.spinLoopHint();
            } else if (token & waiting != 0) {
                io.futexWaitUncancelable(u32, &word.raw, token);
            } else if (word.cmpxchgWeak(token, token | waiting, .monotonic, .monotonic) == null) {
                io.futexWaitUncancelable(u32, &word.raw, token | waiting);
            }
            token = word.load(.acquire);
        }
    }
};

test "withdrawing assignments leaves a claimed worker outstanding" {
    const callback = struct {
        fn run(_: *anyopaque, _: *anyopaque) void {}
    }.run;
    var handoff = Handoff{};
    var context: u8 = 0;
    var ready: std.Io.Event = .unset;
    const work = Work{ .run = callback, .context = &context, .ready = &ready, .warm_spins = 0 };
    try std.testing.expectEqual(@as(usize, 3), handoff.publish(&work, 3));

    const taken = handoff.claim(Handoff.workerBit(1), std.testing.io).?;
    try std.testing.expect(taken == &work);
    const withdrawn = handoff.takePending();
    try std.testing.expectEqual(Handoff.workerBit(0) | Handoff.workerBit(2), withdrawn);
    try std.testing.expect(!ready.isSet());
    try std.testing.expect(handoff.claim(Handoff.workerBit(2), std.testing.io) == null);
    handoff.complete(std.testing.io, @popCount(withdrawn));
    try std.testing.expectEqual(@as(usize, 1), handoff.remaining());

    handoff.complete(std.testing.io, 1);
    handoff.wait(std.testing.io, 0);
    try std.testing.expectEqual(@as(usize, 0), handoff.remaining());

    try std.testing.expectEqual(@as(usize, 2), handoff.publish(&work, 2));
    try std.testing.expect(handoff.claim(Handoff.workerBit(1), std.testing.io) == &work);
    try std.testing.expect(!ready.isSet());
    try std.testing.expect(handoff.claim(Handoff.workerBit(0), std.testing.io) == &work);
    try std.testing.expect(ready.isSet());
    try std.testing.expectEqual(@as(usize, 0), handoff.takePending());
    handoff.complete(std.testing.io, 2);
}

test "publishing assigns standby workers even when cold offers are withdrawn" {
    const callback = struct {
        fn run(_: *anyopaque, _: *anyopaque) void {}
    }.run;
    const io = std.testing.io;
    var handoff = Handoff{};
    var context: u8 = 0;
    var ready: std.Io.Event = .unset;
    const work = Work{ .run = callback, .context = &context, .ready = &ready, .warm_spins = 0 };
    const epoch: std.atomic.Value(u32) = .init(1);
    const first = Handoff.workerBit(0);
    const second = Handoff.workerBit(1);
    const third = Handoff.workerBit(2);

    handoff.enterStandby(first);
    handoff.enterStandby(second);
    handoff.enterStandby(third);
    try std.testing.expect(handoff.waitStandby(second, &epoch, 0, 1) == null);
    try std.testing.expectEqual(@as(usize, 1), handoff.publish(&work, 3));
    try std.testing.expectEqual(second, handoff.takePending());
    handoff.complete(io, 1);
    try std.testing.expect(handoff.waitStandby(first, &epoch, 0, 0) == &work);
    try std.testing.expect(handoff.waitStandby(third, &epoch, 0, 1) == &work);
    try std.testing.expect(!ready.isSet());
    try std.testing.expectEqual(@as(usize, 2), handoff.remaining());

    handoff.complete(io, 2);
    handoff.wait(io, 0);
}
