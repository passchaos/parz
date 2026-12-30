const std = @import("std");
const builtin = @import("builtin");
const parz = @import("parz");
const Pool = parz.Pool(void);
const Team = parz.Team(void);
const Worker = parz.Worker(void);
const Task = parz.Task(void);

const count = 4096;
const checksum = count * (count - 1) / 2;
const samples = 13;
const reps = 64;
const fold_options = parz.ParallelOptions{
    .serial_threshold = 0,
    .max_workers = 2,
    .schedule = .static,
    .chunks_per_worker = 1,
};

fn elapsed(start: std.Io.Clock.Timestamp, io: std.Io) i96 {
    return start.untilNow(io).raw.nanoseconds;
}

fn pin(cpu: usize) !void {
    if (comptime builtin.os.tag == .linux) {
        var bits = std.mem.zeroes(std.os.linux.cpu_set_t);
        const word_bits = @bitSizeOf(usize);
        if (cpu >= bits.len * word_bits) return error.InvalidCpu;
        bits[cpu / word_bits] = @as(usize, 1) << @intCast(cpu % word_bits);
        try std.os.linux.sched_setaffinity(0, &bits);
    }
}

fn waitForIdle(pool: *Pool, want: usize) !void {
    const io = pool.io;
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    while (pool.idle_workers.load(.acquire) != want) {
        if (elapsed(start, io) > std.time.ns_per_s) return error.IdleTimeout;
        try io.sleep(.fromMicroseconds(50), .awake);
    }
}

noinline fn scan(values: []const u64) u64 {
    var value: u64 = 0;
    for (values) |v| value +%= v;
    return value;
}

fn map(_: *Worker, values: []const u64, chunk: parz.Chunk) u64 {
    return scan(values[chunk.start..chunk.end]);
}

fn add(a: u64, b: u64) u64 {
    return a +% b;
}

fn fold(team: *Team, values: []const u64) !u64 {
    return parz.parallelFoldRangeInfallible(team, u64, values, values.len, fold_options, 0, map, add);
}

const Width = struct {
    io: std.Io,
    values: []const u64,
    want: usize,
    phase: usize,
    serial: [samples]i96 = undefined,
    parallel: [samples]i96 = undefined,

    fn measure(team: *Team, self: *Width) anyerror!void {
        if (team.laneCount() != self.want) return error.TeamWidthMismatch;
        if (scan(self.values) != checksum or try fold(team, self.values) != checksum)
            return error.ChecksumMismatch;

        for (0..samples) |round| {
            for (0..2) |path| {
                const serial_first = (round + self.phase) % 2 == 0;
                const use_serial = (path == 0) == serial_first;
                const start = std.Io.Clock.Timestamp.now(self.io, .awake);
                for (0..reps) |_| {
                    std.mem.doNotOptimizeAway(self.values.ptr);
                    const value = if (use_serial) scan(self.values) else try fold(team, self.values);
                    if (value != checksum) return error.ChecksumMismatch;
                }
                const ns = @divTrunc(elapsed(start, self.io), reps);
                if (use_serial) self.serial[round] = ns else self.parallel[round] = ns;
            }
        }
    }

    fn report(self: *Width) void {
        for (self.serial, self.parallel, 0..) |serial, parallel, i|
            std.debug.print("sample={d} serial_ns={d} parallel_ns={d}\n", .{ i, serial, parallel });
        std.mem.sort(i96, &self.serial, {}, std.sort.asc(i96));
        std.mem.sort(i96, &self.parallel, {}, std.sort.asc(i96));
        const serial = self.serial[samples / 2];
        const parallel = self.parallel[samples / 2];
        std.debug.print("case=width scope_lanes={d} call_lanes=2 checksum={d} serial_ns={d} parallel_ns={d} parallel_p90_ns={d} speedup={d:.4}\n", .{
            self.want,                                                           checksum, serial, parallel, self.parallel[11],
            @as(f64, @floatFromInt(serial)) / @as(f64, @floatFromInt(parallel)),
        });
    }
};

const Blocker = struct {
    entered: std.Io.Event = .unset,
    resume_work: std.Io.Event = .unset,

    fn run(t: *Task, self: *Blocker) void {
        const io = t.worker.pool.io;
        self.entered.set(io);
        self.resume_work.waitUncancelable(io);
    }
};

fn retain(_: *Task, _: void) void {}

const Admission = struct {
    start: std.Io.Clock.Timestamp,
    values: []const u64,
    admit_ns: i96 = undefined,
    admitted: usize = undefined,
    limit: usize,

    fn measure(team: *Team, self: *Admission) anyerror!void {
        self.admit_ns = elapsed(self.start, team.caller.pool.io);
        self.admitted = team.laneCount();
        if (self.admitted == 0 or self.admitted > self.limit) return error.TeamWidthMismatch;
        if (try fold(team, self.values) != checksum) return error.ChecksumMismatch;
    }
};

fn measureAdmission(pool: *Pool, caller: *Worker, values: []const u64, want: usize) !void {
    const owner = pool.claimFlatCaller() orelse return error.NoBusyCaller;
    defer pool.releaseCaller(owner);
    var task = owner.beginFlat();
    var hold = Blocker{};
    var job: parz.Future(void, *Blocker, void) = undefined;
    var tail: parz.Future(void, void, void) = undefined;
    job.initFork(&task, Blocker.run, &hold);
    tail.initFork(&task, retain, {});
    pool.kickstart(owner, 1);
    tail.joinOrCall(&task, retain);
    defer job.joinOrCall(&task, Blocker.run);
    defer hold.resume_work.set(pool.io);
    hold.entered.waitUncancelable(pool.io);

    return measureScopes(pool, caller, values, want, .passive, 1);
}

fn measureScopes(pool: *Pool, caller: *Worker, values: []const u64, want: usize, policy: parz.TeamWaitPolicy, held: usize) !void {
    var admit: [samples]i96 = undefined;
    var scope: [samples]i96 = undefined;
    for (0..samples + 1) |i| {
        if (held != 0) try waitForIdle(pool, 5 - held);
        var run = Admission{ .start = std.Io.Clock.Timestamp.now(pool.io, .awake), .values = values, .limit = 6 - held };
        try parz.withTeam(caller, .{ .max_workers = want, .wait_policy = policy }, &run, Admission.measure);
        const total_ns = elapsed(run.start, pool.io);
        if (i == 0) continue;
        admit[i - 1] = run.admit_ns;
        scope[i - 1] = total_ns;
        std.debug.print("sample={d} admission_ns={d} scope_ns={d} admitted_lanes={d}\n", .{ i - 1, run.admit_ns, total_ns, run.admitted });
    }
    std.mem.sort(i96, &admit, {}, std.sort.asc(i96));
    std.mem.sort(i96, &scope, {}, std.sort.asc(i96));
    std.debug.print("case=admission requested_lanes={d} held_workers={d} checksum={d} admission_ns={d} admission_p90_ns={d} scope_ns={d}\n", .{
        want, held, checksum, admit[samples / 2], admit[11], scope[samples / 2],
    });
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return error.MissingMode;
    const want = try std.fmt.parseInt(usize, args.next() orelse return error.MissingWidth, 10);
    const policy = std.meta.stringToEnum(parz.TeamWaitPolicy, args.next() orelse return error.MissingPolicy) orelse return error.InvalidPolicy;
    const cpu = try std.fmt.parseInt(i32, args.next() orelse return error.MissingCpu, 10);
    const phase = try std.fmt.parseInt(usize, args.next() orelse return error.MissingPhase, 10);

    var values: [count]u64 = undefined;
    for (&values, 0..) |*v, index| v.* = index;
    std.mem.doNotOptimizeAway(&values);
    var pool = try Pool.init(init.gpa, init.io, .{
        .workers = 5,
        .max_workers = 5,
        .max_callers = 2,
        .enable_heartbeat = false,
        .pin_workers = cpu >= 0,
    });
    defer pool.deinit();
    try pool.start();
    if (pool.parallelWorkerCount() != 6) return error.PoolWidthMismatch;
    if (cpu >= 0) {
        const selected: usize = @intCast(cpu);
        if (pool.pinned_cpus.len != 6 or pool.pinned_cpus[5] != selected)
            return error.UnexpectedPlacement;
        for (pool.pinned_cpus[0..5], 0..) |worker_cpu, i| {
            if (pool.workerPlacement(i).?.pinned_cpu != worker_cpu) return error.PinWorkerFailed;
        }
        try pin(selected);
    }
    const caller = pool.claimFlatCaller() orelse return error.NoCaller;
    defer pool.releaseCaller(caller);
    try waitForIdle(&pool, 5);
    if (std.mem.eql(u8, mode, "admission")) return measureAdmission(&pool, caller, &values, want);
    if (std.mem.eql(u8, mode, "admission-free")) return measureScopes(&pool, caller, &values, want, policy, 0);
    if (!std.mem.eql(u8, mode, "width")) return error.InvalidMode;

    var run = Width{ .io = init.io, .values = &values, .want = want, .phase = phase };
    try parz.withTeam(caller, .{
        .max_workers = want,
        .wait_policy = policy,
        .startup_timeout_ns = 50 * std.time.ns_per_ms,
    }, &run, Width.measure);
    run.report();
}
