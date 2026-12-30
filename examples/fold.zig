const std = @import("std");
const parz = @import("parz");

fn sumRange(_: *parz.Worker(void), _: void, chunk: parz.Chunk) u64 {
    var sum: u64 = 0;
    for (chunk.start..chunk.end) |index| sum += index;
    return sum;
}

fn add(a: u64, b: u64) u64 {
    return a + b;
}

pub fn main(init: std.process.Init) !void {
    var pool = try parz.Pool(void).init(init.gpa, init.io, .{ .max_workers = 4 });
    defer pool.deinit();
    try pool.start();

    const count = 8192;
    const total = try parz.parallelFoldRangeInfallible(&pool, u64, {}, count, .{
        .min_chunk = 1024,
        .schedule = .static,
    }, 0, sumRange, add);
    if (total != count * (count - 1) / 2) return error.IncorrectSum;
    std.debug.print("total={d}\n", .{total});
}
