//! A pool-owned handoff for a whole idle team. Workers take their assignment
//! atomically. The completion word lives in the pool so a late futex wake
//! cannot outlive its storage when the owner reuses the scope stack.
const std = @import("std");

pub const max_workers = @min(63, @bitSizeOf(usize) - 1);
const waiting: u32 = 1 << 31;

pub const Work = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, *anyopaque) void,
    warm_spins: usize,
};

pub const Handoff = struct {
    available: std.atomic.Value(usize) = .init(0),
    work: *const Work = undefined,
    outstanding: std.atomic.Value(u32) = .init(0),

    pub inline fn workerBit(index: usize) usize {
        return if (index < max_workers) @as(usize, 1) << @intCast(index) else 0;
    }

    /// The available mask publishes the assignment and gives each selected
    /// worker exactly one claim. Withdrawals clear the same mask.
    pub fn publish(self: *Handoff, work: *const Work, count: usize) void {
        self.work = work;
        self.outstanding.store(@intCast(count), .monotonic);
        self.available.store((@as(usize, 1) << @intCast(count)) - 1, .release);
    }

    pub inline fn hasAssignment(self: *const Handoff, bit: usize) bool {
        return self.available.load(.monotonic) & bit != 0;
    }

    pub inline fn claim(self: *Handoff, bit: usize) ?*const Work {
        if (!self.hasAssignment(bit)) return null;
        return if (self.available.fetchAnd(~bit, .acquire) & bit != 0) self.work else null;
    }

    pub fn takePending(self: *Handoff) u32 {
        return @popCount(self.available.swap(0, .acq_rel));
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
    const work = Work{ .run = callback, .context = &context, .warm_spins = 0 };
    handoff.publish(&work, 3);

    const taken = handoff.claim(Handoff.workerBit(1)).?;
    try std.testing.expect(taken == &work);
    const withdrawn = handoff.takePending();
    try std.testing.expectEqual(@as(u32, 2), withdrawn);
    handoff.complete(std.testing.io, withdrawn);
    try std.testing.expectEqual(@as(usize, 1), handoff.remaining());

    handoff.complete(std.testing.io, 1);
    handoff.wait(std.testing.io, 0);
    try std.testing.expectEqual(@as(usize, 0), handoff.remaining());
}
