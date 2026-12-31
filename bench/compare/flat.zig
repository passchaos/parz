const std = @import("std");
const parz = @import("parz");

const Case = extern struct {
    data: [*]const u64,
    count: usize,
    chunks: usize,
    repetitions: usize,
    idle_ms: c_uint,
    phase: c_uint,
    kind: c_uint,
    lanes: c_int,
    dynamic: c_int,
    caller_cpu: c_int,
};
const IdleTime = extern struct { cpu_ns: u64, wall_ns: u64 };
const Sample = extern struct { serial_ns: u64, parallel_ns: u64, serial_idle: IdleTime, parallel_idle: IdleTime };
const Engine = enum { pool, team, openmp, openmp_team };
const rounds = 11;

extern fn flat_now() u64;
extern fn flat_idle(ms: c_uint, idle: *IdleTime) void;
extern fn flat_kernel(kind: c_uint, data: [*]const u64, start: usize, end: usize) u64;
extern fn flat_pin(cpu: c_int) c_int;
extern fn flat_openmp(c: *const Case) u64;
extern fn flat_openmp_check(c: *const Case) c_int;
extern fn flat_openmp_scope(c: *const Case, expected: u64, count: usize) c_int;
extern fn flat_openmp_team(c: *const Case, expected: u64, samples: [*]Sample, count: usize, startup_ns: *u64) c_int;

const Trial = struct {
    case: Case,
    options: parz.ParallelOptions,
    team_options: parz.TeamOptions,
    scope_rounds: usize,
    checksum: u64,
    samples: [rounds]Sample = undefined,
    startup_begin: u64 = 0,
    startup_ns: u64 = 0,

    fn map(_: *parz.Worker(void), c: *const Case, chunk: parz.Chunk) u64 {
        return flat_kernel(c.kind, c.data, chunk.start, chunk.end);
    }

    fn sum(a: u64, b: u64) u64 {
        return a +% b;
    }

    fn runTeam(team: *parz.Team(void), self: *Trial) anyerror!void {
        self.startup_ns = flat_now() - self.startup_begin;
        if (team.laneCount() != self.case.lanes) return error.TeamCountMismatch;
        try self.measure(team, null);
    }

    fn runScope(team: *parz.Team(void), self: *Trial) anyerror!void {
        if (team.laneCount() != self.case.lanes) return error.TeamCountMismatch;
        try self.runRounds(team, false, self.scope_rounds);
    }

    inline fn runRounds(self: *Trial, executor: anytype, serial: bool, count: usize) !void {
        const c = &self.case;
        for (0..count) |_| {
            const result = if (serial)
                flat_kernel(c.kind, c.data, 0, c.count)
            else if (comptime @TypeOf(executor) == void)
                flat_openmp(c)
            else
                try parz.parallelFoldRangeInfallible(executor, u64, c, c.count, self.options, 0, map, sum);
            if (result != self.checksum) return error.ChecksumMismatch;
        }
    }

    fn measure(self: *Trial, executor: anytype, comptime scope_engine: ?Engine) !void {
        const c = &self.case;
        // Round zero warms up both paths before recording samples.
        for (0..rounds + 1) |round| {
            for (0..2) |path| {
                const serial = (path == 0) == ((round + c.phase) % 2 == 0);
                var idle: IdleTime = undefined;
                flat_idle(c.idle_ms, &idle);
                const start = flat_now();
                for (0..c.repetitions) |_| {
                    if (comptime scope_engine) |engine| {
                        if (serial) {
                            try self.runRounds({}, true, self.scope_rounds);
                        } else switch (engine) {
                            .team => try parz.withTeam(executor, self.team_options, self, runScope),
                            .openmp_team => if (flat_openmp_scope(c, self.checksum, self.scope_rounds) != 0)
                                return error.ChecksumMismatch,
                            .pool, .openmp => try self.runRounds(executor, false, self.scope_rounds),
                        }
                    } else {
                        try self.runRounds(executor, serial, 1);
                    }
                }
                const ns = (flat_now() - start) / c.repetitions;
                if (round != 0) {
                    const sample = &self.samples[round - 1];
                    if (serial) {
                        sample.serial_ns = ns;
                        sample.serial_idle = idle;
                    } else {
                        sample.parallel_ns = ns;
                        sample.parallel_idle = idle;
                    }
                }
            }
        }
    }
};

fn arg(it: *std.process.Args.Iterator) ![:0]const u8 {
    return it.next() orelse error.MissingArgument;
}

fn int(comptime T: type, it: *std.process.Args.Iterator) !T {
    return std.fmt.parseInt(T, try arg(it), 10);
}

pub fn main(init: std.process.Init) !void {
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next();
    const engine = std.meta.stringToEnum(Engine, try arg(&it)) orelse return error.UnknownEngine;
    const policy = std.meta.stringToEnum(parz.TeamWaitPolicy, try arg(&it)) orelse return error.UnknownWaitPolicy;
    const kind = try int(c_uint, &it);
    const count = try int(usize, &it);
    const lanes = try int(usize, &it);
    const caller_cpu = try int(c_int, &it);
    const repetitions = try int(usize, &it);
    const idle_ms = try int(c_uint, &it);
    const chunks_per_lane = try int(usize, &it);
    const phase = try int(c_uint, &it);
    const schedule = std.meta.stringToEnum(parz.ParallelSchedule, try arg(&it)) orelse return error.UnknownSchedule;
    const scope_rounds = if (it.next()) |value| try std.fmt.parseInt(usize, value, 10) else 0;
    const startup = if (it.next()) |value|
        std.meta.stringToEnum(parz.TeamStartupPolicy, value) orelse return error.UnknownStartupPolicy
    else
        .eager;
    const chunks = lanes *| chunks_per_lane;
    if (lanes == 0 or lanes > 64 or kind > 2 or repetitions == 0 or chunks == 0 or chunks > count or scope_rounds > 8)
        return error.InvalidCase;

    const data = try init.gpa.alloc(u64, count);
    defer init.gpa.free(data);
    for (data, 0..) |*value, i| value.* = i;

    var trial = Trial{
        .case = .{
            .data = data.ptr,
            .count = count,
            .chunks = chunks,
            .repetitions = repetitions,
            .idle_ms = idle_ms,
            .phase = phase,
            .kind = kind,
            .lanes = @intCast(lanes),
            .dynamic = @intFromBool(schedule == .dynamic),
            .caller_cpu = caller_cpu,
        },
        .options = .{ .serial_threshold = 0, .max_chunks = chunks, .chunks_per_worker = chunks_per_lane, .schedule = schedule },
        .team_options = .{ .wait_policy = policy, .startup = startup, .startup_timeout_ns = 200 * std.time.ns_per_ms },
        .scope_rounds = scope_rounds,
        .checksum = flat_kernel(kind, data.ptr, 0, count),
    };

    switch (engine) {
        .pool, .team => {
            var pool = try parz.Pool(void).init(init.gpa, init.io, .{
                .workers = lanes - 1,
                .max_workers = lanes - 1,
                .max_callers = 1,
                .enable_heartbeat = false,
                .pin_workers = caller_cpu >= 0,
                .use_smt_siblings = true,
            });
            defer pool.deinit();
            try pool.start();
            if (pool.parallelWorkerCount() != lanes) return error.WorkerCountMismatch;
            if (caller_cpu >= 0) {
                if (pool.pinned_cpus.len < lanes or pool.pinned_cpus[lanes - 1] != caller_cpu)
                    return error.CpuPlacementMismatch;
                for (0..lanes - 1) |i| {
                    const placement = pool.workerPlacement(i).?;
                    if (placement.pinned_cpu != pool.pinned_cpus[i]) return error.PinWorkerFailed;
                }
            }
            if (flat_pin(caller_cpu) != 0) return error.PinCallerFailed;
            const caller = pool.claimFlatCaller() orelse return error.CallerUnavailable;
            defer pool.releaseCaller(caller);
            if (scope_rounds != 0) {
                if (engine == .team) try trial.measure(caller, .team) else try trial.measure(caller, .pool);
            } else if (engine == .team) {
                trial.startup_begin = flat_now();
                try parz.withTeam(caller, trial.team_options, &trial, Trial.runTeam);
            } else {
                try trial.measure(caller, null);
            }
        },
        .openmp, .openmp_team => {
            if (flat_openmp_check(&trial.case) != 0) return error.OpenMPPlacementMismatch;
            if (scope_rounds != 0) {
                if (engine == .openmp_team) try trial.measure({}, .openmp_team) else try trial.measure({}, .openmp);
            } else if (engine == .openmp_team) {
                if (flat_openmp_team(&trial.case, trial.checksum, &trial.samples, rounds, &trial.startup_ns) != 0)
                    return error.OpenMPTeamFailed;
            } else {
                try trial.measure({}, null);
            }
        },
    }

    var serial: [rounds]u64 = undefined;
    var parallel: [rounds]u64 = undefined;
    for (trial.samples, 0..) |sample, round| {
        serial[round] = sample.serial_ns;
        parallel[round] = sample.parallel_ns;
        std.debug.print("sample={d} serial_ns={d} parallel_ns={d} serial_idle_cpu_ns={d} serial_idle_wall_ns={d} parallel_idle_cpu_ns={d} parallel_idle_wall_ns={d}\n", .{
            round,                        sample.serial_ns,           sample.parallel_ns,
            sample.serial_idle.cpu_ns,    sample.serial_idle.wall_ns, sample.parallel_idle.cpu_ns,
            sample.parallel_idle.wall_ns,
        });
    }
    std.mem.sort(u64, &serial, {}, std.sort.asc(u64));
    std.mem.sort(u64, &parallel, {}, std.sort.asc(u64));
    std.debug.print("engine={s} checksum={d} serial_ns={d} parallel_ns={d} parallel_p90_ns={d} startup_ns={d} speedup={d:.4}\n", .{
        @tagName(engine),                                                          trial.checksum, serial[5], parallel[5], parallel[9], trial.startup_ns,
        @as(f64, @floatFromInt(serial[5])) / @as(f64, @floatFromInt(parallel[5])),
    });
}
