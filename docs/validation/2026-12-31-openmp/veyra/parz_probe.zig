const std = @import("std");
const parz = @import("parz");
const threads = @import("dense/thread_pool.zig");
const Plan = @import("iterative/block_least_squares.zig").ComplexF32BsrLeastSquaresPlan;
const Narrow = std.math.Complex(f32);
const Wide = std.math.Complex(f64);
const Matrix = @import("sparse/types.zig").BsrView(Narrow);
const View = @import("iterative/least_squares_operator.zig").LeastSquaresOperator(Narrow);
const Engine = enum { pool, team, openmp };
const rounds = 11;

extern fn flat_now() u64;
extern fn flat_pin(c_int) c_int;
extern fn veyra_openmp_check(lanes: c_int, caller: c_int) c_int;

const Trial = struct {
    serial: View,
    parallel: View,
    input: []const Wide,
    forward: []Wide,
    forward_low: []Wide,
    adjoint: []Wide,
    adjoint_low: []Wide,
    reps: usize,
    phase: usize,
    lanes: usize,
    expected: u64 = 0,
    startup_begin: u64 = 0,
    startup_ns: u64 = 0,
    serial_ns: [rounds]u64 = undefined,
    parallel_ns: [rounds]u64 = undefined,

    fn product(self: *Trial, view: View) !void {
        try view.apply(view.context, self.input, null, self.forward, self.forward_low);
        try view.apply_adjoint(view.context, self.forward, self.forward_low, self.adjoint, self.adjoint_low);
    }

    fn output(self: Trial) [4][]const u8 {
        return .{
            std.mem.sliceAsBytes(self.forward),
            std.mem.sliceAsBytes(self.forward_low),
            std.mem.sliceAsBytes(self.adjoint),
            std.mem.sliceAsBytes(self.adjoint_low),
        };
    }

    fn hash(self: Trial) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (self.output()) |bytes| hasher.update(bytes);
        return hasher.final();
    }

    fn team(t: *parz.Team(void), self: *Trial) anyerror!void {
        self.startup_ns = flat_now() - self.startup_begin;
        if (t.laneCount() != self.lanes) return error.TeamSize;
        threads.benchmark_team = t;
        defer threads.benchmark_team = null;
        try self.measure();
    }

    fn measure(self: *Trial) !void {
        // Compare every output byte and the two correction arrays before timing.
        try self.product(self.parallel);
        var reference: [4][]u8 = undefined;
        var initialized: usize = 0;
        defer for (reference[0..initialized]) |buf| std.heap.smp_allocator.free(buf);
        for (self.output(), &reference) |src, *dst| {
            dst.* = try std.heap.smp_allocator.dupe(u8, src);
            initialized += 1;
        }
        try self.product(self.serial);
        for (reference, self.output()) |a, b| {
            if (!std.mem.eql(u8, a, b)) return error.ReferenceMismatch;
        }
        self.expected = self.hash();

        for (0..rounds + 1) |round| {
            for (0..2) |path| {
                const serial = (path == 0) == ((round + self.phase) % 2 == 0);
                const view = if (serial) self.serial else self.parallel;
                const start = flat_now();
                for (0..self.reps) |_| try self.product(view);
                const ns = (flat_now() - start) / self.reps;
                if (self.hash() != self.expected) return error.Checksum;
                if (round > 0) {
                    if (serial) self.serial_ns[round - 1] = ns else self.parallel_ns[round - 1] = ns;
                }
            }
        }
    }
};

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    const engine = std.meta.stringToEnum(Engine, args.next().?) orelse return error.Engine;
    const blocks = try std.fmt.parseInt(usize, args.next().?, 10);
    const lanes = try std.fmt.parseInt(usize, args.next().?, 10);
    const cpu = try std.fmt.parseInt(c_int, args.next().?, 10);
    const phase = try std.fmt.parseInt(usize, args.next().?, 10);
    const repeats = try std.fmt.parseInt(usize, args.next().?, 10);
    const bandwidth = 7;
    const cols = blocks + 3;
    if (blocks < bandwidth or lanes < 2 or repeats == 0) return error.Arguments;

    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const rows = try alloc.alloc(usize, blocks + 1);
    for (rows, 0..) |*offset, i| offset.* = i * bandwidth;
    const indices = try alloc.alloc(usize, blocks * bandwidth);
    for (indices, 0..) |*index, i| {
        index.* = (i / bandwidth * 3) % (cols - bandwidth + 1) + i % bandwidth;
    }
    const values = try alloc.alloc(Narrow, indices.len * 6);
    for (values, 0..) |*value, i| {
        value.* = .init(@as(f32, @floatFromInt(@as(i32, @intCast(i % 29)) - 14)) / 64, @as(f32, @floatFromInt(i % 7)) / 128);
    }
    const matrix = try Matrix.fromSlices(blocks, cols, 2, 3, rows, indices, values);
    const input = try alloc.alloc(Wide, matrix.cols());
    for (input, 0..) |*value, i| {
        value.* = .init(@as(f64, @floatFromInt(i % 17)) / 16, -@as(f64, @floatFromInt(i % 23)) / 32);
    }

    var serial = try Plan.init(alloc, matrix, 1);
    defer serial.deinit();
    threads.benchmark_openmp = engine == .openmp;
    var parallel = try Plan.init(alloc, matrix, lanes);
    defer parallel.deinit();
    if (parallel.pool.?.workerCount() != lanes) return error.WorkerCount;
    if (engine == .openmp) {
        if (veyra_openmp_check(@intCast(lanes), cpu) != 0) return error.OmpPlacement;
    } else if (cpu >= 0) {
        const pool = parallel.pool.?.parz_pool.?;
        if (pool.pinned_cpus[lanes - 1] != cpu) return error.CallerPlacement;
        for (0..lanes - 1) |i| {
            if (pool.workerPlacement(i).?.pinned_cpu != pool.pinned_cpus[i]) return error.WorkerPlacement;
        }
        if (flat_pin(cpu) != 0) return error.CallerPin;
    }
    var trial = Trial{
        .serial = serial.asOperator(),
        .parallel = parallel.asOperator(),
        .input = input,
        .forward = try alloc.alloc(Wide, matrix.rows()),
        .forward_low = try alloc.alloc(Wide, matrix.rows()),
        .adjoint = try alloc.alloc(Wide, matrix.cols()),
        .adjoint_low = try alloc.alloc(Wide, matrix.cols()),
        .reps = repeats,
        .phase = phase,
        .lanes = lanes,
    };
    if (engine == .team) {
        const pool = parallel.pool.?.parz_pool.?;
        const caller = pool.claimFlatCaller() orelse return error.CallerSlot;
        defer pool.releaseCaller(caller);
        trial.startup_begin = flat_now();
        try parz.withTeam(caller, .{ .wait_policy = .active, .startup_timeout_ns = 200 * std.time.ns_per_ms }, &trial, Trial.team);
    } else {
        try trial.measure();
    }
    for (trial.serial_ns, trial.parallel_ns, 0..) |serial_ns, parallel_ns, round| {
        std.debug.print("sample={d} serial_ns={d} parallel_ns={d}\n", .{ round, serial_ns, parallel_ns });
    }
    std.mem.sort(u64, &trial.serial_ns, {}, std.sort.asc(u64));
    std.mem.sort(u64, &trial.parallel_ns, {}, std.sort.asc(u64));
    std.debug.print("engine={s} checksum={d} serial_ns={d} parallel_ns={d} parallel_p90_ns={d} startup_ns={d} speedup={d:.4}\n", .{
        @tagName(engine),                                                                            trial.expected, trial.serial_ns[5], trial.parallel_ns[5], trial.parallel_ns[9], trial.startup_ns,
        @as(f64, @floatFromInt(trial.serial_ns[5])) / @as(f64, @floatFromInt(trial.parallel_ns[5])),
    });
}
