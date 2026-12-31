//! Saturating granularity planning and balanced contiguous partitions.

const std = @import("std");
const types = @import("types.zig");
const Chunk = types.Chunk;
const Options = types.Options;

/// Balanced contiguous partitions. The first `extra` chunks get one more
/// item; every chunk is nonempty and lengths differ by at most one. Advancing
/// a cursor avoids both per-chunk division and overflowing `index * size` or
/// ceil-division intermediates for ranges reaching usize's limit.
pub const ChunkCursor = struct {
    size: usize,
    extra: usize,
    start: usize = 0,

    pub inline fn init(count: usize, chunks: usize) ChunkCursor {
        std.debug.assert(chunks > 0 and chunks <= count);
        return .{ .size = count / chunks, .extra = count % chunks };
    }

    pub inline fn next(self: *ChunkCursor) Chunk {
        const end = self.start + self.size + @intFromBool(self.extra > 0);
        const chunk = Chunk{ .start = self.start, .end = end };
        self.start = end;
        self.extra -|= 1;
        return chunk;
    }
};

/// Upper bound on adaptive contiguous chunk claims for dense dynamic plans.
/// Lanes start at 1 and double only while chunks remain sub-microsecond, so
/// skewed workloads keep single-chunk granularity while tiny scans amortize
/// cursor updates and avoid false sharing on result slots.
pub inline fn dynamicClaimBatch(chunks: usize, lanes: usize) usize {
    if (chunks < lanes *| 4) return 1;
    const per_lane = @min(@as(usize, 16), chunks / lanes / 2);
    return @max(1, per_lane);
}

pub const Plan = struct {
    chunks: usize,
    lanes: usize,
};

/// Null selects the direct serial path. A requested chunked call retains its
/// partitions even with a single lane, including on single-threaded targets.
pub fn plan(count: usize, options: Options, worker_count: usize) ?Plan {
    if (count == 0 or count < options.serial_threshold) return null;
    const force_chunks = options.serial_threshold == 0;
    const work_ns: ?usize = options.estimated_work_ns orelse
        if (options.estimated_item_ns != 0) count *| options.estimated_item_ns else null;
    var lanes = @max(1, if (options.max_workers == 0) worker_count else @min(worker_count, options.max_workers));
    if (work_ns) |estimated| {
        if (!force_chunks and estimated < options.min_parallel_ns) return null;
        if (options.min_parallel_lane_ns != 0) {
            lanes = @min(lanes, @max(1, estimated / options.min_parallel_lane_ns));
        }
    }

    const by_grain = @max(1, count / @max(1, options.min_chunk));
    const limit = @min(by_grain, @max(1, options.max_chunks));
    lanes = @min(lanes, limit);
    if (!force_chunks and lanes == 1) return null;
    return .{ .lanes = lanes, .chunks = @min(limit, lanes *| @max(1, options.chunks_per_worker)) };
}

test "planning uses fewer lanes when there are fewer usable chunks" {
    for (2..9) |workers| {
        try std.testing.expectEqual(Plan{ .chunks = 2, .lanes = 2 }, plan(8192, .{ .min_chunk = 4096 }, workers).?);
        try std.testing.expectEqual(Plan{ .chunks = 3, .lanes = @min(3, workers) }, plan(8192, .{ .max_chunks = 3 }, workers).?);
    }
    try std.testing.expect(plan(8192, .{}, 1) == null);
    try std.testing.expectEqual(Plan{ .chunks = 16, .lanes = 1 }, plan(8192, .{ .serial_threshold = 0 }, 1).?);
    try std.testing.expect(plan(8192, .{ .max_chunks = 1 }, 8) == null);
}

test "total work estimates cover sub-nanosecond items and cap lane count" {
    for (2..9) |workers| {
        try std.testing.expect(plan(4096, .{ .estimated_item_ns = 1 }, workers) == null);
        try std.testing.expect(plan(65536, .{ .estimated_work_ns = 4100, .estimated_item_ns = 10 }, workers) == null);
        try std.testing.expect(plan(65536, .{ .estimated_work_ns = 0 }, workers) == null);
        try std.testing.expectEqual(@min(workers, 3), plan(65536, .{ .estimated_item_ns = 1 }, workers).?.lanes);
        try std.testing.expectEqual(@min(workers, 5), plan(65536, .{ .estimated_work_ns = 100_000 }, workers).?.lanes);
        try std.testing.expectEqual(@as(usize, 2), plan(65536, .{ .estimated_work_ns = 100_000, .max_workers = 2 }, workers).?.lanes);
        try std.testing.expectEqual(workers, plan(65536, .{ .estimated_item_ns = std.math.maxInt(usize) }, workers).?.lanes);
        try std.testing.expectEqual(@as(usize, 1), plan(16, .{ .estimated_work_ns = 2, .serial_threshold = 0 }, workers).?.lanes);
    }
}
