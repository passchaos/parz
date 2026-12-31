//! Pool lifecycle, shared-job publication and bounded execution states.

const std = @import("std");
const builtin = @import("builtin");
const affinity = @import("../affinity.zig");
const job_mod = @import("../job.zig");
const Job = job_mod.Job;
const ExecuteState = job_mod.ExecuteState;
const no_execute_state = job_mod.no_execute_state;
const ReadyOwners = @import("ready_owners.zig").ReadyOwners;
const Options = @import("pool_options.zig").Options;
const Worker = @import("../core.zig").Worker;
const Task = @import("../core.zig").Task;
const Future = @import("../core.zig").Future;
const heartbeat_idle = @import("../core.zig").heartbeat_idle;
const heartbeat_pacing = @import("../core.zig").heartbeat_pacing;
const heartbeat_share = @import("../core.zig").heartbeat_share;
const initContext = @import("context.zig").initContext;
const deinitContext = @import("context.zig").deinitContext;
const Scratch = @import("../parallel/scratch.zig").Scratch;
const team_handoff_mod = @import("team_handoff.zig");
const active_team_mod = @import("active_team.zig");
const adaptive_team_mod = @import("adaptive_team.zig");
const supports_background_threads = !builtin.single_threaded and !builtin.cpu.arch.isWasm();

const wake_general: u32 = 0;
const wake_active: u32 = 1;
const wake_adaptive: u32 = 2;
const wake_handoff: u32 = 3;
const wake_tag_mask: u32 = 3;
const wake_epoch_step: u32 = 4;
const team_reserved_bit: usize = 1;
const team_opening_bit: usize = 2;
const team_credits_shift = 2;

/// Requests and successful assignments recorded when a background lane starts.
pub const WorkerPlacement = struct {
    requested_cpu: ?u32 = null,
    pinned_cpu: ?u32 = null,
    requested_numa_node: ?u16 = null,
    preferred_numa_node: ?u16 = null,
};

pub fn Pool(comptime Ctx: type) type {
    return struct {
        const Self = @This();

        pub const Context = Ctx;
        pub const OptionsType = Options(Ctx);
        pub const WorkerType = Worker(Ctx);
        pub const TaskType = Task(Ctx);
        pub const FutureType = Future;
        pub const TeamWork = team_handoff_mod.Work;
        pub const TeamSlot = @import("team_slot.zig").Slot;
        pub const max_active_workers = active_team_mod.max_workers;
        const ActiveTeam = active_team_mod.ActiveTeam(Task(Ctx));
        const AdaptiveTeam = adaptive_team_mod.AdaptiveTeam(Task(Ctx));

        allocator: std.mem.Allocator,
        io: std.Io,
        options: OptionsType,

        mutex: std.Io.Mutex align(std.atomic.cache_line) = .init,
        heartbeat_ready: std.Io.Condition = .init,
        /// True when adaptive pacing can actually wake the heartbeat. Kept as
        /// a plain field so the hot `tick` path skips atomic demand loads when
        /// pacing is disabled (no heartbeat, parking, or explicit periodic).
        pacing_enabled: bool = false,
        heartbeat_parked: bool = false,
        heartbeat_demand: std.atomic.Value(bool) = .init(false),
        /// Adaptive-heartbeat wake. Caller claims and recursive begins set it
        /// so the pacing thread can leave a backed-off idle wait immediately.
        heartbeat_tick: std.Io.Event = .unset,
        /// Last pacing interval used by the adaptive heartbeat, in
        /// nanoseconds. Diagnostic/test hook; zero until the first tick.
        heartbeat_period_ns: std.atomic.Value(u64) = .init(0),
        workers_ready: std.Io.Semaphore = .{},
        is_stopping: std.atomic.Value(bool) = .init(false),
        started: bool = false,

        /// Caller slots are claimed and released with atomics, so a flat call
        /// in the default heartbeat mode never takes the pool mutex. Parking
        /// demand signaling still uses it.
        active_callers: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        caller_epoch: std.atomic.Value(usize) = .init(0),

        /// Isolated futex word + 2-bit wake hint so waking workers jump
        /// straight to the active coordinator without bouncing pool.mutex.
        ready_epoch: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
        /// Isolated idle counter so concurrent worker wakes do not contend
        /// with ready_epoch or pool.mutex.
        idle_workers: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        /// Workers actively spinning for shared work (post-job or in waitForJob)
        /// so peers share immediately instead of waiting for futex sleep/heartbeat.
        hungry_workers: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        /// Atomic team reservation: bit 0 = reserved, bit 1 = opening,
        /// upper bits = execute-state credits held by the reserved team.
        team_state: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        /// Maintained alongside `ready_owners` under `mutex` with seq_cst so
        /// lock-free team reservation never races ordinary shared work.
        ready_owner_count: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        /// Subset of `ready_owner_count` belonging to background workers,
        /// allowing lock-free check before cooperative helping in waitForJob.
        bg_ready_owner_count: std.atomic.Value(usize) = .init(0),

        background_storage: []Worker(Ctx),
        caller_storage: []Worker(Ctx),
        background_threads: []std.Thread,
        heartbeat_thread: ?std.Thread = null,
        workers: []*Worker(Ctx),
        worker_count: usize = 0,
        background_count: usize = 0,
        spawned_background: usize = 0,
        caller_count: usize = 0,
        caller_busy: []std.atomic.Value(bool),
        pinned_cpus: []u32 = &.{},

        execute_states: []ExecuteState,
        /// Pool-owned dispatch scratch for high-chunk flat calls. Each object
        /// is exclusive while acquired; nested/concurrent calls fall back.
        dispatch_scratch_buffers: []align(64) u8,
        dispatch_scratch: []Scratch,
        /// Dedicated lock and counters for the execute-state free list,
        /// isolated on their own cache line.
        execute_free_lock: std.atomic.Value(bool) align(std.atomic.cache_line) = .init(false),
        execute_free: usize,
        execute_free_count: std.atomic.Value(usize),
        ready_owners: ReadyOwners,
        execute_state_pressure: std.atomic.Value(bool) = .init(false),
        placements: []WorkerPlacement,
        team_handoff: team_handoff_mod.Handoff = .{},
        active_team: ActiveTeam,
        adaptive_team: AdaptiveTeam,
        /// Diagnostic mirror of `team_state & 1`, written only while owning
        /// the atomic reservation.
        team_reserved: bool = false,

        pub fn init(
            allocator: std.mem.Allocator,
            io: std.Io,
            options: OptionsType,
        ) !Self {
            if (comptime Ctx != void) {
                if (options.context_init == null) return error.MissingContextInit;
            }

            const pinned_cpus: []u32 = if (supports_background_threads and options.pin_workers)
                try affinity.pinnedCpuList(allocator, io, .{
                    .prefer_performance_cores = options.prefer_performance_cores,
                    .use_smt_siblings = options.use_smt_siblings,
                })
            else
                &.{};
            errdefer allocator.free(pinned_cpus);
            const cpu_count = if (!supports_background_threads)
                1
            else if (pinned_cpus.len != 0)
                pinned_cpus.len
            else
                affinity.effectiveCpuCount();
            const requested = if (options.workers == 0)
                cpu_count -| 1
            else
                options.workers;
            const pin_cap = if (pinned_cpus.len != 0) pinned_cpus.len else std.math.maxInt(usize);
            const background_count = if (supports_background_threads) @min(requested, options.max_workers, pin_cap) else 0;
            const caller_count = @max(options.max_callers, 1);

            const background_storage = try allocator.alloc(Worker(Ctx), background_count);
            errdefer allocator.free(background_storage);
            const caller_storage = try allocator.alloc(Worker(Ctx), caller_count);
            errdefer allocator.free(caller_storage);
            const background_threads = try allocator.alloc(std.Thread, background_count);
            errdefer allocator.free(background_threads);
            const placements: []WorkerPlacement = if (builtin.os.tag == .linux and
                (pinned_cpus.len != 0 or options.numa_node != null or options.auto_numa))
                try allocator.alloc(WorkerPlacement, background_count)
            else
                &.{};
            errdefer allocator.free(placements);
            const workers = try allocator.alloc(*Worker(Ctx), background_count + caller_count);
            errdefer allocator.free(workers);
            const caller_busy = try allocator.alloc(std.atomic.Value(bool), caller_count);
            errdefer allocator.free(caller_busy);
            const execute_states = try allocator.alloc(ExecuteState, options.max_execute_states);
            errdefer allocator.free(execute_states);
            const team_capacity = @min(background_count, execute_states.len, max_active_workers);
            const active_completions = try allocator.alloc(ActiveTeam.Completion, if (team_capacity < 2) 0 else team_capacity + 1);
            errdefer allocator.free(active_completions);
            @memset(active_completions, .{});
            const adaptive_capacity = @min(background_count, execute_states.len, adaptive_team_mod.max_workers);
            const adaptive_completions = try allocator.alloc(AdaptiveTeam.Completion, if (adaptive_capacity < 2) 0 else adaptive_capacity + 1);
            errdefer allocator.free(adaptive_completions);
            @memset(adaptive_completions, .{});
            const dispatch_scratch_bytes = options.dispatch_scratch_count *| options.dispatch_scratch_bytes;
            const dispatch_scratch_buffers = try allocator.alignedAlloc(u8, .fromByteUnits(64), dispatch_scratch_bytes);
            errdefer allocator.free(dispatch_scratch_buffers);
            const dispatch_scratch = try allocator.alloc(Scratch, options.dispatch_scratch_count);
            errdefer allocator.free(dispatch_scratch);
            for (dispatch_scratch, 0..) |*scratch, index| {
                const offset = index * options.dispatch_scratch_bytes;
                scratch.* = Scratch.init(dispatch_scratch_buffers[offset..][0..options.dispatch_scratch_bytes]);
            }
            var ready_owners = try ReadyOwners.init(allocator, background_count + caller_count);
            errdefer ready_owners.deinit();

            var bg_initialized: usize = 0;
            var caller_initialized: usize = 0;
            errdefer {
                for (background_storage[0..bg_initialized]) |*w| {
                    deinitContext(&w.ctx, allocator, options);
                }
                for (caller_storage[0..caller_initialized]) |*w| {
                    deinitContext(&w.ctx, allocator, options);
                }
            }

            for (background_storage, 0..) |*w, i| {
                w.* = .{
                    .pool = undefined,
                    .index = i,
                    .active = .init(true),
                    .ctx = try initContext(options, allocator, i),
                };
                bg_initialized += 1;
            }
            for (caller_storage, 0..) |*w, i| {
                w.* = .{
                    .pool = undefined,
                    .index = background_count + i,
                    .active = .init(false),
                    .caller_slot = i,
                    .ctx = try initContext(options, allocator, background_count + i),
                };
                caller_initialized += 1;
            }
            for (caller_busy) |*busy| busy.* = .init(false);

            for (execute_states, 0..) |*state, i| {
                state.* = .{ .io = io, .index = i };
                state.next_free = if (i + 1 < execute_states.len) i + 1 else no_execute_state;
            }

            return .{
                .allocator = allocator,
                .io = io,
                .options = options,
                .background_storage = background_storage,
                .caller_storage = caller_storage,
                .background_threads = background_threads,
                .workers = workers,
                .background_count = background_count,
                .caller_count = caller_count,
                .caller_busy = caller_busy,
                .pacing_enabled = options.adaptive_heartbeat and options.enable_heartbeat and
                    !options.park_idle_heartbeat and background_count != 0 and
                    supports_background_threads,
                .pinned_cpus = pinned_cpus,
                .execute_states = execute_states,
                .active_team = .{ .completions = active_completions },
                .adaptive_team = .{ .completions = adaptive_completions },
                .execute_free = if (execute_states.len != 0) 0 else no_execute_state,
                .execute_free_count = .init(execute_states.len),
                .dispatch_scratch_buffers = dispatch_scratch_buffers,
                .dispatch_scratch = dispatch_scratch,
                .ready_owners = ready_owners,
                .placements = placements,
            };
        }

        /// Spawn background workers. The pool must not move after this call.
        pub fn start(self: *Self) !void {
            if (self.started) return error.AlreadyStarted;
            self.started = true;

            for (self.background_storage, 0..) |*w, i| {
                w.pool = self;
                w.index = i;
                w.active.store(true, .monotonic);
                w.pacing_enabled = self.pacing_enabled;
                w.heartbeat.store(if (self.pacing_enabled) heartbeat_pacing else heartbeat_idle, .monotonic);
                w.job_head = Job.head();
                w.local_tail = &w.job_head;
                w.shared_head = Job.head();
                w.shared_tail = &w.shared_head;
            }
            for (self.caller_storage, 0..) |*w, i| {
                w.pool = self;
                w.index = self.background_count + i;
                w.active.store(false, .monotonic);
                w.pacing_enabled = self.pacing_enabled;
                w.heartbeat.store(if (self.pacing_enabled) heartbeat_pacing else heartbeat_idle, .monotonic);
                w.caller_slot = i;
                w.job_head = Job.head();
                w.local_tail = &w.job_head;
                w.shared_head = Job.head();
                w.shared_tail = &w.shared_head;
            }

            var n: usize = 0;
            for (self.background_storage) |*w| {
                self.workers[n] = w;
                n += 1;
            }
            for (self.caller_storage) |*w| {
                self.workers[n] = w;
                n += 1;
            }
            self.worker_count = n;

            var spawned: usize = 0;
            if (supports_background_threads) {
                while (spawned < self.background_count) : (spawned += 1) {
                    self.background_threads[spawned] = std.Thread.spawn(
                        .{ .stack_size = self.options.worker_stack_size },
                        backgroundWorker,
                        .{ self, &self.background_storage[spawned] },
                    ) catch break;
                }
            }
            self.spawned_background = spawned;
            for (self.background_storage[spawned..]) |*w| w.active.store(false, .monotonic);
            if (spawned == 0 and self.pacing_enabled) {
                // Thread spawn failed: no lane can consume shared work, so
                // keep the one-load tick fast path instead of requesting
                // pacing on every callback.
                self.pacing_enabled = false;
                for (self.background_storage) |*w| {
                    w.pacing_enabled = false;
                    w.heartbeat.store(heartbeat_idle, .monotonic);
                }
                for (self.caller_storage) |*w| {
                    w.pacing_enabled = false;
                    w.heartbeat.store(heartbeat_idle, .monotonic);
                }
            }

            var ready: usize = 0;
            while (ready < spawned) : (ready += 1) {
                self.workers_ready.waitUncancelable(self.io);
            }

            if (supports_background_threads and self.options.enable_heartbeat and spawned != 0) {
                self.heartbeat_thread = std.Thread.spawn(
                    .{ .stack_size = 256 * 1024 },
                    heartbeatWorker,
                    .{self},
                ) catch null;
            }
        }

        pub fn deinit(self: *Self) void {
            std.debug.assert(self.active_callers.load(.monotonic) == 0);
            if (supports_background_threads and self.started and self.spawned_background != 0) {
                self.mutex.lockUncancelable(self.io);
                self.is_stopping.store(true, .seq_cst);
                self.wakeWorkersLocked(self.spawned_background);
                self.heartbeat_ready.broadcast(self.io);
                self.heartbeat_tick.set(self.io);
                self.mutex.unlock(self.io);

                for (self.background_threads[0..self.spawned_background]) |thread| {
                    thread.join();
                }
                if (self.heartbeat_thread) |thread| thread.join();
            }

            for (self.background_storage) |*w| {
                deinitContext(&w.ctx, self.allocator, self.options);
            }
            for (self.caller_storage) |*w| {
                deinitContext(&w.ctx, self.allocator, self.options);
            }

            if (self.background_storage.len != 0) self.allocator.free(self.background_storage);
            if (self.caller_storage.len != 0) self.allocator.free(self.caller_storage);
            if (self.background_threads.len != 0) self.allocator.free(self.background_threads);
            self.allocator.free(self.placements);
            if (self.workers.len != 0) self.allocator.free(self.workers);
            if (self.caller_busy.len != 0) self.allocator.free(self.caller_busy);
            if (self.pinned_cpus.len != 0) self.allocator.free(self.pinned_cpus);
            if (self.execute_states.len != 0) self.allocator.free(self.execute_states);
            self.allocator.free(self.active_team.completions);
            self.allocator.free(self.adaptive_team.completions);
            if (self.dispatch_scratch_buffers.len != 0) self.allocator.free(self.dispatch_scratch_buffers);
            if (self.dispatch_scratch.len != 0) self.allocator.free(self.dispatch_scratch);
            self.ready_owners.deinit();
            self.* = undefined;
        }

        /// Number of lanes a flat parallel call may use: background workers
        /// plus the caller.
        pub fn parallelWorkerCount(self: *const Self) usize {
            return self.spawned_background + 1;
        }

        /// Placement recorded at start. Returns null for an unspawned lane.
        pub fn workerPlacement(self: *const Self, index: usize) ?WorkerPlacement {
            if (index >= self.spawned_background) return null;
            return if (self.placements.len != 0) self.placements[index] else .{};
        }

        /// Claim a caller slot. The returned worker is already registered in
        /// the pool's worker list, so its queued jobs can be shared.
        pub fn claimCaller(self: *Self) ?*Worker(Ctx) {
            return self.claimCallerKind(true);
        }

        /// Flat loops kickstart their lanes directly. A callback that starts
        /// recursive work via Worker.begin() requests heartbeat pacing then.
        pub fn claimFlatCaller(self: *Self) ?*Worker(Ctx) {
            return self.claimCallerKind(false);
        }

        fn claimCallerKind(self: *Self, wants_heartbeat: bool) ?*Worker(Ctx) {
            if (!self.started) return null;
            for (self.caller_storage, 0..) |*w, i| {
                if (self.caller_busy[i].cmpxchgStrong(false, true, .acq_rel, .monotonic) != null) continue;
                _ = self.active_callers.fetchAdd(1, .acq_rel);
                if (self.options.park_idle_heartbeat and self.options.enable_heartbeat and self.spawned_background != 0) {
                    _ = self.caller_epoch.fetchAdd(1, .release);
                    if (wants_heartbeat) {
                        // Parking demand is the only claim path that needs the mutex.
                        self.mutex.lockUncancelable(self.io);
                        self.heartbeat_demand.store(true, .monotonic);
                        if (self.heartbeat_parked) self.heartbeat_ready.signal(self.io);
                        self.mutex.unlock(self.io);
                    }
                }
                w.active.store(true, .monotonic);
                w.pacing_enabled = self.pacing_enabled;
                w.job_head = Job.head();
                w.local_tail = &w.job_head;
                w.shared_head = Job.head();
                w.shared_tail = &w.shared_head;
                w.heartbeat.store(if (self.pacing_enabled) heartbeat_pacing else heartbeat_idle, .monotonic);
                return w;
            }
            return null;
        }

        /// Internal scheduler protocol; use Worker/Future for user work.
        pub fn requestHeartbeat(self: *Self) void {
            if (!self.options.park_idle_heartbeat or !self.options.enable_heartbeat or self.spawned_background == 0) return;
            if (self.heartbeat_demand.load(.monotonic)) return;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.heartbeat_demand.store(true, .monotonic);
            if (self.heartbeat_parked) self.heartbeat_ready.signal(self.io);
        }

        /// Adaptive pacing demand. Called only when a lane actually has local
        /// jobs to offer, so tiny serial kernels do not wake the heartbeat.
        pub noinline fn requestPacing(self: *Self) void {
            if (!self.pacing_enabled or self.spawned_background == 0) return;
            self.heartbeat_demand.store(true, .monotonic);
            self.heartbeat_tick.set(self.io);
        }

        pub fn releaseCaller(self: *Self, w: *Worker(Ctx)) void {
            std.debug.assert(w.job_head.isTail());
            std.debug.assert(w.shared_head.isTail());
            // The membership check reads the mutex-protected ready-owner list.
            // Keep it in safety-checked builds only; release itself is lock-free.
            if (comptime builtin.mode == .Debug or builtin.mode == .ReleaseSafe) {
                self.mutex.lockUncancelable(self.io);
                std.debug.assert(!self.ready_owners.contains(w.index));
                self.mutex.unlock(self.io);
            }
            // Reset owner-local fields before publishing the slot as free; a
            // new claimant must never observe or overwrite this lane's state.
            w.active.store(false, .monotonic);
            w.heartbeat.store(if (self.pacing_enabled) heartbeat_pacing else heartbeat_idle, .monotonic);
            w.job_head = Job.head();
            w.local_tail = &w.job_head;
            w.shared_head = Job.head();
            w.shared_tail = &w.shared_head;
            if (w.caller_slot) |slot| {
                std.debug.assert(self.caller_busy[slot].load(.monotonic));
                const previous = self.active_callers.fetchSub(1, .acq_rel);
                std.debug.assert(previous > 0);
                self.caller_busy[slot].store(false, .release);
            }
        }

        /// Context for a caller that could not claim a slot. The caller runs
        /// serially with this temporary worker.
        pub fn createTempContext(self: *Self) !Ctx {
            return initContext(self.options, self.allocator, self.worker_count);
        }

        pub fn destroyTempContext(self: *Self, ctx: *Ctx) void {
            deinitContext(ctx, self.allocator, self.options);
        }

        /// Move up to `max` local jobs to the owner's shared list. The owner
        /// keeps its local tail, so a worker always retains one job to run
        /// even when every idle worker picks up shared work.
        /// Internal scheduler protocol; use Worker/Future for user work.
        pub fn shareMany(self: *Self, owner: *Worker(Ctx), max: usize) void {
            if (max == 0) return;

            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const shared = self.shareManyLocked(owner, max);
            self.wakeWorkersLocked(shared);
        }

        inline fn pushReadyOwnerLocked(self: *Self, index: usize) void {
            self.ready_owners.push(index);
            if (index < self.spawned_background) _ = self.bg_ready_owner_count.fetchAdd(1, .release);
            _ = self.ready_owner_count.fetchAdd(1, .seq_cst);
        }

        inline fn removeReadyOwnerLocked(self: *Self, index: usize) void {
            self.ready_owners.remove(index);
            if (index < self.spawned_background) _ = self.bg_ready_owner_count.fetchSub(1, .release);
            _ = self.ready_owner_count.fetchSub(1, .seq_cst);
        }

        inline fn shareManyLocked(self: *Self, owner: *Worker(Ctx), max: usize) usize {
            if (self.is_stopping.load(.monotonic) or !owner.active.load(.monotonic)) return 0;
            if (@atomicLoad(?*anyopaque, &owner.shared_head.next_or_null, .acquire) != null) return 0;

            var shared: usize = 0;
            while (shared < max) {
                const job = owner.job_head.shift() orelse break;
                job.pushShared(&owner.shared_tail);
                shared += 1;
            }
            if (shared != 0) self.pushReadyOwnerLocked(owner.index);
            return shared;
        }

        pub inline fn readyEpoch(self: *const Self) u32 {
            return self.ready_epoch.load(.monotonic);
        }

        pub inline fn availableIdleWorkers(self: *const Self) usize {
            const idle = self.idle_workers.load(.monotonic) + self.hungry_workers.load(.monotonic);
            if (idle != 0) return idle;
            if (self.team_state.load(.monotonic) != 0) return 0;
            return self.active_team.standbyCount() + self.adaptive_team.standbyCount();
        }

        inline fn signalHeartbeatShare(self: *Self, exclude: *const Worker(Ctx)) void {
            if (!self.options.enable_heartbeat) return;
            for (self.workers[0..self.worker_count]) |peer| {
                if (peer != exclude and peer.active.load(.monotonic) and
                    peer.heartbeat.load(.monotonic) != heartbeat_share)
                {
                    peer.heartbeat.store(heartbeat_share, .monotonic);
                }
            }
        }

        inline fn wakeWorkers(self: *Self, limit: usize, tag: u32) void {
            if (limit == 0) return;
            // Advance the epoch with seq_cst before reading idle_workers with
            // seq_cst so a worker entering futexWait cannot miss this wake.
            self.advanceReadyEpoch(tag);
            const idle = self.idle_workers.load(.seq_cst);
            if (idle == 0) return;
            if (builtin.os.tag == .linux or limit == 1 or limit >= idle) {
                self.io.futexWake(u32, &self.ready_epoch.raw, @intCast(@min(limit, idle)));
            } else {
                // Some platforms implement a count greater than one as a
                // broadcast. Keep partial publications targeted there.
                for (0..limit) |_| self.io.futexWake(u32, &self.ready_epoch.raw, 1);
            }
        }

        inline fn wakeWorkersLocked(self: *Self, limit: usize) void {
            self.wakeWorkers(limit, wake_general);
        }

        inline fn advanceReadyEpoch(self: *Self, tag: u32) void {
            var old = self.ready_epoch.load(.monotonic);
            while (true) {
                const next = ((old & ~wake_tag_mask) +% wake_epoch_step) | tag;
                old = self.ready_epoch.cmpxchgWeak(old, next, .seq_cst, .monotonic) orelse return;
            }
        }

        /// Reclaim a job that is still queued in the owner's shared list.
        /// Returns false when an idle worker already picked it up.
        /// Internal scheduler protocol; use Worker/Future for user work.
        pub fn reclaimShared(self: *Self, owner: *Worker(Ctx), job: *Job) bool {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            if (job.state() != .queued_shared) return false;
            job.remove(&owner.shared_tail);
            if (owner.shared_head.isTail()) self.removeReadyOwnerLocked(owner.index);
            if (self.execute_state_pressure.load(.monotonic) and self.ready_owners.head == null) self.execute_state_pressure.store(false, .monotonic);
            return true;
        }

        const job_wait_spins: usize = switch (builtin.cpu.arch) {
            .aarch64, .aarch64_be => 2048,
            else => 256,
        };

        /// Internal scheduler protocol; use Worker/Future for user work.
        pub inline fn waitForJob(self: *Self, worker: *Worker(Ctx), job: *Job) bool {
            const state = job.getExecuteState();
            if (state.done.isSet()) return true;
            return self.waitForJobSlow(worker, state);
        }

        noinline fn waitForJobSlow(self: *Self, worker: *Worker(Ctx), state: *ExecuteState) bool {
            const can_help = (comptime Ctx == void) and self.options.enable_heartbeat and worker.help_depth < 4;
            if (can_help) {
                var empty_rounds: u8 = 0;
                while (!state.done.isSet()) {
                    if (self.tryPopBackgroundReadyJob()) |helped| {
                        empty_rounds = 0;
                        worker.help_depth += 1;
                        defer worker.help_depth -= 1;
                        worker.executeJob(helped);
                        continue;
                    }
                    if (empty_rounds >= 2) break;
                    empty_rounds += 1;
                    _ = self.hungry_workers.fetchAdd(1, .release);
                    self.signalHeartbeatShare(worker);
                    var found_work = false;
                    var spins = job_wait_spins;
                    while (spins != 0) : (spins -= 1) {
                        if (state.done.isSet()) {
                            _ = self.hungry_workers.fetchSub(1, .release);
                            return true;
                        }
                        if (self.bg_ready_owner_count.load(.acquire) != 0) {
                            found_work = true;
                            break;
                        }
                        std.atomic.spinLoopHint();
                    }
                    _ = self.hungry_workers.fetchSub(1, .release);
                    if (!found_work) break;
                }
                if (state.done.isSet()) return true;
            } else {
                var spins = job_wait_spins;
                while (spins != 0) : (spins -= 1) {
                    if (state.done.isSet()) return true;
                    std.atomic.spinLoopHint();
                }
            }
            state.done.waitUncancelable(self.io);
            return true;
        }

        fn tryPopBackgroundReadyJob(self: *Self) ?*Job {
            if (self.bg_ready_owner_count.load(.acquire) == 0) return null;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const index = self.ready_owners.firstPriority() orelse return null;
            if (index >= self.spawned_background) return null;
            const state = self.acquireExecuteState() orelse return null;
            const w = self.workers[index];
            std.debug.assert(w.active.load(.monotonic));
            const job = Job.popHead(&w.shared_head, &w.shared_tail).?;
            if (w.shared_head.isTail()) {
                self.removeReadyOwnerLocked(index);
            } else if (self.options.fair_shared_owners) {
                self.ready_owners.remove(index);
                self.ready_owners.push(index);
            }
            if (self.execute_state_pressure.load(.monotonic) and self.ready_owners.head == null) self.execute_state_pressure.store(false, .monotonic);
            job.setExecuteState(state);
            return job;
        }

        /// Internal scheduler protocol; use Worker/Future for user work.
        pub fn releaseExecuteState(self: *Self, state: *ExecuteState) void {
            self.pushExecuteState(state);
            // Normal joins already have capacity and publication's wake-ups.
            // Only actual state exhaustion needs the pool mutex for the wake.
            if (self.execute_state_pressure.load(.acquire)) {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.execute_state_pressure.load(.monotonic) and self.ready_owners.head != null)
                    self.wakeWorkersLocked(1);
            }
        }

        fn lockExecuteFree(self: *Self) void {
            while (self.execute_free_lock.swap(true, .acquire)) {
                std.atomic.spinLoopHint();
            }
        }

        fn unlockExecuteFree(self: *Self) void {
            self.execute_free_lock.store(false, .release);
        }

        fn pushExecuteState(self: *Self, state: *ExecuteState) void {
            state.done = .unset;
            self.lockExecuteFree();
            defer self.unlockExecuteFree();
            state.next_free = self.execute_free;
            self.execute_free = state.index;
            self.execute_free_count.store(self.execute_free_count.load(.monotonic) + 1, .release);
        }

        fn acquireExecuteState(self: *Self) ?*ExecuteState {
            self.lockExecuteFree();
            defer self.unlockExecuteFree();
            const free = self.execute_free_count.load(.monotonic);
            if (free == 0) {
                self.execute_state_pressure.store(true, .release);
                return null;
            }
            // Speculatively decrement (seq_cst) before checking team_state
            // (seq_cst) so lock-free tryReserveTeam cannot race an active job.
            self.execute_free_count.store(free - 1, .seq_cst);
            const state_word = self.team_state.load(.seq_cst);
            if ((state_word & team_opening_bit != 0) or (free - 1 < (state_word >> team_credits_shift))) {
                self.execute_free_count.store(free, .release);
                self.execute_state_pressure.store(true, .release);
                return null;
            }
            const state = &self.execute_states[self.execute_free];
            self.execute_free = state.next_free;
            state.io = self.io;
            return state;
        }

        /// Push a state while the pool mutex is already held. Used by tests
        /// that return several states under one lock to exercise pressure
        /// wake-ups without re-locking.
        fn releaseExecuteStateLocked(self: *Self, state: *ExecuteState) void {
            self.pushExecuteState(state);
            if (self.execute_state_pressure.load(.monotonic) and self.ready_owners.head != null and self.idle_workers.load(.monotonic) != 0)
                self.wakeWorkersLocked(1);
        }

        /// Pick one shared job. Called with the pool mutex held.
        fn popReadyJob(self: *Self) ?*Job {
            const index = (if (self.options.fair_shared_owners)
                self.ready_owners.head
            else
                self.ready_owners.firstPriority()) orelse return null;
            const state = self.acquireExecuteState() orelse return null;
            const w = self.workers[index];
            std.debug.assert(w.active.load(.monotonic));
            const job = Job.popHead(&w.shared_head, &w.shared_tail).?;
            if (w.shared_head.isTail()) {
                self.removeReadyOwnerLocked(index);
            } else if (self.options.fair_shared_owners) {
                self.ready_owners.remove(index);
                self.ready_owners.push(index);
            }
            if (self.execute_state_pressure.load(.monotonic) and self.ready_owners.head == null) self.execute_state_pressure.store(false, .monotonic);
            job.setExecuteState(state);
            return job;
        }

        /// Explicitly offer queued work to idle lanes. Flat parallel loops use
        /// this to fill workers immediately instead of waiting for a
        /// heartbeat.
        pub fn kickstart(self: *Self, owner: *Worker(Ctx), max: usize) void {
            self.shareMany(owner, max);
        }

        /// Deduct already offered jobs from the startup budget. Walk only
        /// enough jobs to exhaust capacity, and only during team admission.
        fn unreservedCapacity(self: *Self, capacity: usize) usize {
            if (capacity == 0) return 0;
            var available = capacity;
            var owner = self.ready_owners.head;
            while (owner) |index| : (owner = self.ready_owners.links[index].next) {
                var job = &self.workers[index].shared_head;
                while (job.next_or_null) |next| {
                    available -= 1;
                    if (available == 0) return 0;
                    job = @ptrCast(@alignCast(next));
                }
            }
            return available;
        }

        /// Offer team startup jobs against capacity available at publication.
        /// Initialize the team's target before workers can dequeue those jobs.
        pub fn kickstartAvailable(self: *Self, owner: *Worker(Ctx), max: usize, published: *usize) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const team_word = self.team_state.load(.acquire);
            const team_credits = team_word >> team_credits_shift;
            const free = self.execute_free_count.load(.acquire) -| team_credits;

            const reserved_lanes = if ((team_word & team_reserved_bit != 0) and
                ((team_word & team_opening_bit != 0) or self.active_team.holdsReservation() or self.adaptive_team.isOpen()))
                team_credits
            else
                self.team_handoff.remaining();
            const idle = @min(self.idle_workers.load(.monotonic), self.spawned_background -| reserved_lanes);
            const held = self.execute_states.len - free;
            // A joined job has returned its state. Its worker may still be
            // returning to the scheduler and not yet counted as idle.
            const workers_available = @max(idle, self.spawned_background -| held);
            const available = self.unreservedCapacity(@min(workers_available, free));
            const shared = self.shareManyLocked(owner, @min(max, available));
            published.* = shared;
            self.wakeWorkersLocked(shared);
        }

        /// Reserve the entire idle pool and return the number of lanes that
        /// still need to claim an assignment. Existing queued work has priority.
        pub fn kickstartTeam(self: *Self, owner: *Worker(Ctx), count: usize, work: *const TeamWork) ?usize {
            if (count != self.spawned_background or count < 2 or count > team_handoff_mod.max_workers) return null;
            if (!self.tryReserveTeam(owner, count)) return null;
            const cold = self.team_handoff.publish(work, count);
            self.finishTeamOpen(count);
            if (cold != 0) self.wakeWorkers(cold, wake_handoff);
            return cold;
        }

        fn tryReserveTeam(self: *Self, owner: *Worker(Ctx), count: usize) bool {
            if (self.is_stopping.load(.monotonic) or !owner.active.load(.monotonic) or
                !owner.job_head.isTail() or !owner.shared_head.isTail())
                return false;
            if (self.ready_owner_count.load(.acquire) != 0) return false;
            const free = self.execute_free_count.load(.acquire);
            if (free != self.execute_states.len or count > free) return false;

            const target = (count << team_credits_shift) | team_reserved_bit | team_opening_bit;
            if (self.team_state.cmpxchgStrong(0, target, .seq_cst, .monotonic) != null) return false;

            if (self.ready_owner_count.load(.seq_cst) != 0 or
                self.execute_free_count.load(.seq_cst) != self.execute_states.len or
                self.is_stopping.load(.seq_cst))
            {
                self.releaseTeam();
                return false;
            }
            self.team_reserved = true;
            return true;
        }

        inline fn finishTeamOpen(self: *Self, count: usize) void {
            self.team_state.store((count << team_credits_shift) | team_reserved_bit, .release);
        }

        fn releaseTeamCredits(self: *Self, count: usize) void {
            if (count == 0) return;
            _ = self.team_state.fetchSub(count << team_credits_shift, .seq_cst);
            if (self.ready_owner_count.load(.seq_cst) != 0 or self.execute_state_pressure.load(.seq_cst)) {
                self.wakeWorkers(count, wake_general);
            }
        }

        fn releaseTeam(self: *Self) void {
            self.team_reserved = false;
            const previous = self.team_state.swap(0, .seq_cst);
            const credits = previous >> team_credits_shift;
            if (credits != 0 and (self.ready_owner_count.load(.seq_cst) != 0 or self.execute_state_pressure.load(.seq_cst))) {
                self.wakeWorkers(credits, wake_general);
            }
        }

        pub fn kickstartActiveTeam(self: *Self, owner: *Worker(Ctx), count: usize) ?usize {
            if (count != self.spawned_background or count < 2 or count >= self.active_team.completions.len) return null;
            if (!self.tryReserveTeam(owner, count)) return null;
            const cold = self.active_team.open(count);
            self.finishTeamOpen(count);
            if (cold != 0) {
                @branchHint(.unlikely);
                self.wakeWorkers(cold, wake_active);
            }
            return cold;
        }

        pub fn sealActiveTeam(self: *Self, count: usize, cold: usize, timeout_ns: u64, spins: usize) usize {
            const full = active_team_mod.workerMask(count);
            if (cold == 0) return full;
            self.active_team.waitForAdmission(full, self.io, timeout_ns, spins);
            const enrolled = self.active_team.seal(full);
            const withdrawn = count - @popCount(enrolled);
            if (withdrawn != 0) self.releaseTeamCredits(withdrawn);
            return enrolled;
        }

        pub fn closeActiveTeam(self: *Self, enrolled: usize) void {
            self.active_team.close(enrolled);
            self.releaseTeam();
        }

        pub fn openAdaptiveTeam(self: *Self, owner: *Worker(Ctx), count: usize) bool {
            if (count != self.spawned_background or count < 2 or count >= self.adaptive_team.completions.len) return false;
            if (!self.tryReserveTeam(owner, count)) return false;
            self.adaptive_team.open();
            self.finishTeamOpen(count);
            return true;
        }

        pub fn admitAdaptiveTeam(self: *Self, count: usize, timeout_ns: u64, spins: usize) void {
            const missing = self.adaptive_team.beginAdmit(count);
            if (missing == 0) return;
            self.wakeAdaptiveTeam(@intCast(count));
            self.adaptive_team.waitForAdmit(count, self.io, timeout_ns, spins);
        }

        /// Single-caller fast path for ordinary flat Pool/Worker dispatch:
        /// use the lock-free adaptive coordinator when no peer caller shares
        /// the pool, keeping fair_shared_owners for multi-caller workloads.
        pub inline fn tryOpenDirectAdaptive(self: *Self, owner: *Worker(Ctx), count: usize) bool {
            if (self.active_callers.load(.monotonic) > 1) return false;
            return self.openAdaptiveTeam(owner, count);
        }

        pub fn closeAdaptiveTeam(self: *Self) void {
            self.adaptive_team.close();
            self.releaseTeam();
        }

        pub fn wakeAdaptiveTeam(self: *Self, limit: u32) void {
            self.advanceReadyEpoch(wake_adaptive);
            self.relayAdaptiveTeam(limit);
        }

        pub fn relayAdaptiveTeam(self: *Self, limit: u32) void {
            const idle = self.idle_workers.load(.seq_cst);
            if (limit != 0 and idle != 0)
                self.io.futexWake(u32, &self.ready_epoch.raw, @intCast(@min(limit, idle)));
        }

        pub fn sealTeam(self: *Self, count: usize) usize {
            const pending = self.team_handoff.takePending();
            if (pending != 0) {
                const withdrawn = @popCount(pending);
                self.team_handoff.complete(self.io, withdrawn);
                self.releaseTeamCredits(withdrawn);
            }
            return team_handoff_mod.Handoff.workerMask(count) & ~pending;
        }

        pub fn joinTeamHandoff(self: *Self, spins: usize) void {
            self.team_handoff.wait(self.io, spins);
            self.releaseTeam();
        }

        fn placeWorker(self: *Self, index: usize) void {
            if (comptime builtin.os.tag != .linux) return;
            if (self.placements.len == 0) return;

            const placement = &self.placements[index];
            placement.* = .{};
            if (self.pinned_cpus.len != 0) {
                const cpu = self.pinned_cpus[index];
                placement.requested_cpu = cpu;
                if (affinity.pinCurrentThread(cpu)) placement.pinned_cpu = cpu;
            }
            placement.requested_numa_node = self.options.numa_node orelse
                (if (self.options.auto_numa) affinity.currentNumaNode() else null);
            if (placement.requested_numa_node) |node| {
                if (affinity.applyNumaPreferred(node)) placement.preferred_numa_node = node;
            }
        }

        const heartbeatWorker = @import("heartbeat.zig").Heartbeat(Self).run;

        const active_warm_spins: usize = switch (builtin.cpu.arch) {
            .aarch64, .aarch64_be => 4096 * 4,
            else => 128 * 4,
        };
        const active_standby_ns: i96 = 8 * std.time.ns_per_ms;
        const job_warm_spins: usize = switch (builtin.cpu.arch) {
            .aarch64, .aarch64_be => 2048,
            else => 256,
        };

        fn backgroundWorker(self: *Self, w: *Worker(Ctx)) void {
            self.placeWorker(w.index);
            self.workers_ready.post(self.io);

            const bit = team_handoff_mod.Handoff.workerBit(w.index);
            const active_standby = ActiveTeam.Standby{
                .io = self.io,
                .active_callers = &self.active_callers,
                .max_ns = active_standby_ns,
            };
            var warm_assignment: ?*const TeamWork = null;
            var seen_adaptive: u32 = 0;
            while (true) {
                if (self.active_team.enlist(bit)) |enrolled| {
                    if (enrolled == active_team_mod.workerMask(self.spawned_background))
                        self.active_team.admitted.set(self.io);
                    var task = w.beginFlat();
                    self.active_team.runWorker(&task, bit, &self.ready_epoch, active_warm_spins, active_standby);
                    continue;
                }
                if (warm_assignment orelse self.team_handoff.claim(bit, self.io)) |work| {
                    const warm_spins = work.warm_spins;
                    var task = w.beginFlat();
                    work.run(@ptrCast(&task), work.context);
                    const observed_epoch = self.ready_epoch.load(.monotonic);
                    self.team_handoff.enterStandby(bit);
                    // No scope-owned data is used after completion.
                    self.team_handoff.complete(self.io, 1);
                    warm_assignment = self.team_handoff.waitStandby(bit, &self.ready_epoch, observed_epoch, warm_spins);
                    continue;
                }

                if (self.adaptive_team.enlist(seen_adaptive, self.io)) |entry| {
                    var task = w.beginFlat();
                    seen_adaptive = self.adaptive_team.runWorker(&task, w.index, entry, self);
                    continue;
                }

                self.mutex.lockUncancelable(self.io);
                if (self.is_stopping.load(.acquire)) {
                    self.mutex.unlock(self.io);
                    return;
                }
                // A publisher can advance the epoch without this mutex.
                // Read it with seq_cst before checking for work so that a
                // racing publication either appears here or breaks the wait.
                const epoch = self.ready_epoch.load(.seq_cst);
                const adaptive_status = self.adaptive_team.workerStatus(seen_adaptive);
                if (self.team_handoff.hasAssignment(bit) or self.active_team.accepts(bit) or adaptive_status == .ready) {
                    self.mutex.unlock(self.io);
                    continue;
                }
                if (adaptive_status == .closed) {
                    if (self.popReadyJob()) |job| {
                        self.mutex.unlock(self.io);
                        w.executeJob(job);
                        if (self.ready_owner_count.load(.acquire) == 0 and
                            !self.execute_state_pressure.load(.monotonic) and
                            self.active_callers.load(.monotonic) != 0)
                        {
                            _ = self.hungry_workers.fetchAdd(1, .release);
                            defer _ = self.hungry_workers.fetchSub(1, .release);
                            self.signalHeartbeatShare(w);
                            const seen_epoch = self.ready_epoch.load(.monotonic);
                            var spins = job_warm_spins;
                            while (spins != 0) : (spins -= 1) {
                                if (self.ready_owner_count.load(.acquire) != 0 or
                                    self.ready_epoch.load(.monotonic) != seen_epoch or
                                    self.is_stopping.load(.monotonic) or
                                    self.active_callers.load(.monotonic) == 0)
                                    break;
                                std.atomic.spinLoopHint();
                            }
                        }
                        continue;
                    }
                }

                _ = self.idle_workers.fetchAdd(1, .seq_cst);
                self.mutex.unlock(self.io);
                if (self.ready_epoch.load(.seq_cst) == epoch) {
                    self.io.futexWaitUncancelable(u32, &self.ready_epoch.raw, epoch);
                }
                _ = self.idle_workers.fetchSub(1, .acq_rel);

                const woke_hint = self.ready_epoch.load(.acquire) & wake_tag_mask;
                if (woke_hint == wake_adaptive) {
                    if (self.adaptive_team.enlist(seen_adaptive, self.io)) |entry| {
                        var task = w.beginFlat();
                        seen_adaptive = self.adaptive_team.runWorker(&task, w.index, entry, self);
                        continue;
                    }
                } else if (woke_hint == wake_active) {
                    if (self.active_team.enlist(bit)) |enrolled| {
                        if (enrolled == active_team_mod.workerMask(self.spawned_background))
                            self.active_team.admitted.set(self.io);
                        var task = w.beginFlat();
                        self.active_team.runWorker(&task, bit, &self.ready_epoch, active_warm_spins, active_standby);
                        continue;
                    }
                }
            }
        }
    };
}

test "zero worker caller accounting preserves serial fallback" {
    var pool = try Pool(void).init(std.testing.allocator, std.testing.io, .{
        .max_workers = 0,
        .max_callers = 1,
    });
    defer pool.deinit();
    try std.testing.expect(pool.claimCaller() == null);
    try std.testing.expect(pool.claimFlatCaller() == null);
    try pool.start();
    try std.testing.expect(pool.heartbeat_thread == null);
    for (0..10) |_| {
        const caller = pool.claimCaller().?;
        try std.testing.expectEqual(@as(usize, 1), pool.active_callers.load(.monotonic));
        try std.testing.expect(pool.claimCaller() == null);
        pool.releaseCaller(caller);
        try std.testing.expectEqual(@as(usize, 0), pool.active_callers.load(.monotonic));
    }
}

test "concurrent handoff counts a claimed caller slot exactly once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Handoff = struct {
        pool: *Pool(void),
        mismatches: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This()) void {
            for (0..4000) |_| {
                const caller = while (true) {
                    if (self.pool.claimCaller()) |worker| break worker;
                    std.atomic.spinLoopHint();
                };
                if (self.pool.active_callers.load(.acquire) != 1) {
                    _ = self.mismatches.fetchAdd(1, .monotonic);
                }
                self.pool.releaseCaller(caller);
            }
        }
    };
    var pool = try Pool(void).init(std.testing.allocator, std.testing.io, .{ .max_workers = 0, .max_callers = 1 });
    defer pool.deinit();
    try pool.start();
    var handoff = Handoff{ .pool = &pool };
    const peer = try std.Thread.spawn(.{}, Handoff.run, .{&handoff});
    handoff.run();
    peer.join();
    try std.testing.expectEqual(@as(usize, 0), handoff.mismatches.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), pool.active_callers.load(.acquire));
}

test "shared ready owners rotate fairly and state exhaustion preserves reclamation" {
    const Run = struct {
        fn leaf(_: *Task(void), value: u64) u64 {
            return value;
        }
    };
    const F = Future(void, u64, u64);
    for ([_]usize{ 0, 1 }) |states| {
        var pool = try Pool(void).init(std.testing.allocator, std.testing.io, .{
            .max_workers = 0,
            .max_callers = 3,
            .max_execute_states = states,
            .enable_heartbeat = false,
            .fair_shared_owners = true,
        });
        defer pool.deinit();
        try pool.start();
        var callers: [3]*Worker(void) = undefined;
        var tasks: [3]Task(void) = undefined;
        var futures: [3][3]F = undefined;
        for (&callers, &tasks, &futures, 0..) |*caller, *task, *slots, owner| {
            caller.* = pool.claimCaller().?;
            task.* = caller.*.begin();
            for (slots, 0..) |*f, index| f.initFork(task, Run.leaf, owner * 10 + index);
            pool.kickstart(caller.*, 3);
        }
        try std.testing.expectEqual(@as(usize, 0), pool.unreservedCapacity(5));
        try std.testing.expectEqual(@as(usize, 2), pool.unreservedCapacity(8));
        if (states != 0) {
            for (0..6) |step| {
                const owner = step % callers.len;
                const offset = step / callers.len;
                pool.mutex.lockUncancelable(pool.io);
                const job = pool.popReadyJob().?;
                pool.mutex.unlock(pool.io);
                try std.testing.expectEqual(&futures[owner][offset].job, job);
                callers[owner].executeJob(job);
                try std.testing.expectEqual(@as(u64, owner * 10 + offset), futures[owner][offset].joinOrCall(&tasks[owner], Run.leaf));
            }
        } else {
            pool.mutex.lockUncancelable(pool.io);
            const empty = pool.popReadyJob() == null;
            pool.mutex.unlock(pool.io);
            try std.testing.expect(empty);
            // Reclaim the middle owner first; both list links must survive.
            for (futures[1][0..2], 0..) |*f, i| try std.testing.expectEqual(@as(u64, 10 + i), f.joinOrCall(&tasks[1], Run.leaf));
            try std.testing.expect(!pool.ready_owners.contains(callers[1].index));
            try std.testing.expectEqual(callers[0].index, pool.ready_owners.head.?);
            try std.testing.expectEqual(callers[2].index, pool.ready_owners.tail.?);
            for ([_]usize{ 0, 2 }) |owner| for (futures[owner][0..2], 0..) |*f, i| {
                try std.testing.expectEqual(@as(u64, owner * 10 + i), f.joinOrCall(&tasks[owner], Run.leaf));
            };
        }
        try std.testing.expect(pool.ready_owners.head == null);
        try std.testing.expectEqual(@as(usize, 8), pool.unreservedCapacity(8));
        try std.testing.expectEqual(states, pool.execute_free_count.load(.monotonic));
        for (callers, &tasks, &futures, 0..) |caller, *task, *slots, owner| {
            try std.testing.expectEqual(@as(u64, owner * 10 + 2), slots[2].joinOrCall(task, Run.leaf));
            pool.releaseCaller(caller);
        }
    }
}

test "shareMany bounds offered jobs and retains the local tail" {
    const F = Future(void, u64, u64);
    const Run = struct {
        fn leaf(_: *Task(void), value: u64) u64 {
            return value;
        }
    };
    var pool = try Pool(void).init(std.testing.allocator, std.testing.io, .{
        .max_workers = 0,
        .max_callers = 1,
        .max_execute_states = 16,
        .enable_heartbeat = false,
    });
    defer pool.deinit();
    try pool.start();
    const caller = pool.claimCaller().?;
    defer pool.releaseCaller(caller);
    for ([_]usize{ 1, 2, 4, 8 }) |batch| {
        var task = caller.begin();
        var futures: [8]F = undefined;
        for (&futures, 0..) |*future, index| future.initFork(&task, Run.leaf, index);
        pool.shareMany(caller, batch);
        var shared: usize = 0;
        for (&futures) |*future| {
            if (future.job.state() == .queued_shared) shared += 1;
        }
        try std.testing.expect(shared <= batch);
        try std.testing.expect(shared <= futures.len - 1);
        try std.testing.expect(!caller.job_head.isTail());
        for (&futures, 0..) |*future, index| {
            try std.testing.expectEqual(@as(u64, index), future.joinOrCall(&task, Run.leaf));
        }
        try std.testing.expect(caller.job_head.isTail());
    }
}

test "pool: start and stop without workers" {
    const io = std.testing.io;
    var pool = try Pool(void).init(std.testing.allocator, io, .{
        .workers = 0,
        .max_workers = 0,
        .max_callers = 2,
        .max_execute_states = 16,
    });
    defer pool.deinit();
    try pool.start();
    try std.testing.expectEqual(@as(usize, 0), pool.spawned_background);
    try std.testing.expectEqual(@as(usize, 1), pool.parallelWorkerCount());
}

test "pool pins workers when requested" {
    if (comptime builtin.os.tag != .linux or !supports_background_threads) return error.SkipZigTest;
    const io = std.testing.io;
    var pool = try Pool(void).init(std.testing.allocator, io, .{
        .workers = 2,
        .max_workers = 2,
        .max_callers = 1,
        .max_execute_states = 8,
        .pin_workers = true,
    });
    defer pool.deinit();
    try pool.start();
    try std.testing.expectEqual(@min(2, pool.pinned_cpus.len), pool.spawned_background);
    try std.testing.expect(pool.pinned_cpus.len > 0);
    for (0..pool.spawned_background) |index| {
        const placement = pool.workerPlacement(index).?;
        try std.testing.expectEqual(@as(?u32, pool.pinned_cpus[index]), placement.requested_cpu);
        if (placement.pinned_cpu) |cpu| try std.testing.expectEqual(pool.pinned_cpus[index], cpu);
    }
    try std.testing.expect(pool.workerPlacement(pool.spawned_background) == null);
}

test "pool accepts performance-core and SMT placement policies" {
    if (comptime builtin.os.tag != .linux or !supports_background_threads) return error.SkipZigTest;
    var pool = try Pool(void).init(std.testing.allocator, std.testing.io, .{
        .workers = 2,
        .max_workers = 2,
        .max_callers = 1,
        .max_execute_states = 8,
        .pin_workers = true,
        .prefer_performance_cores = true,
        .use_smt_siblings = true,
    });
    defer pool.deinit();
    try pool.start();
    try std.testing.expect(pool.pinned_cpus.len > 0);
    try std.testing.expect(pool.spawned_background <= pool.pinned_cpus.len);
    for (pool.pinned_cpus, 0..) |cpu, index| {
        for (pool.pinned_cpus[0..index]) |previous| try std.testing.expect(cpu != previous);
    }
}

test "affinity: pinned worker counts fit selected CPUs before startup" {
    if (comptime builtin.os.tag != .linux or !supports_background_threads) return error.SkipZigTest;
    var automatic = try Pool(void).init(std.testing.allocator, std.testing.io, .{ .pin_workers = true });
    defer automatic.deinit();
    try std.testing.expect(automatic.pinned_cpus.len > 0);
    try std.testing.expect(automatic.background_count < automatic.pinned_cpus.len);
    var explicit = try Pool(void).init(std.testing.allocator, std.testing.io, .{
        .workers = 128,
        .max_workers = 128,
        .pin_workers = true,
    });
    defer explicit.deinit();
    try std.testing.expect(explicit.background_count <= explicit.pinned_cpus.len);
    for (explicit.pinned_cpus, 0..) |cpu, index| {
        for (explicit.pinned_cpus[0..index]) |previous| try std.testing.expect(cpu != previous);
    }
}

test "pool applies a preferred numa node" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var pool = try Pool(void).init(std.testing.allocator, io, .{
        .workers = 1,
        .max_workers = 1,
        .max_callers = 1,
        .max_execute_states = 8,
        .numa_node = 0,
    });
    defer pool.deinit();
    try pool.start();
    try std.testing.expectEqual(@as(usize, if (builtin.single_threaded) 0 else 1), pool.spawned_background);
    if (pool.workerPlacement(0)) |placement| {
        try std.testing.expectEqual(@as(?u16, 0), placement.requested_numa_node);
        if (placement.preferred_numa_node) |node| try std.testing.expectEqual(@as(u16, 0), node);
    }
}

test "pool applies automatic numa policy" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var pool = try Pool(void).init(std.testing.allocator, io, .{
        .workers = 1,
        .max_workers = 1,
        .max_callers = 1,
        .max_execute_states = 8,
        .pin_workers = true,
        .auto_numa = true,
    });
    defer pool.deinit();
    try pool.start();
    try std.testing.expectEqual(@as(usize, if (builtin.single_threaded) 0 else 1), pool.spawned_background);
}

test "exhausted execution states wake ready work on capacity return across workers" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const F = Future(void, u64, u64);
    const Run = struct {
        fn leaf(_: *Task(void), value: u64) u64 {
            return value;
        }
        fn exhausted(pool: *Pool(void)) !void {
            for (0..20000) |_| {
                pool.mutex.lockUncancelable(pool.io);
                const stalled = pool.execute_free == no_execute_state and pool.ready_owners.head != null and
                    pool.idle_workers.load(.monotonic) == pool.spawned_background;
                pool.mutex.unlock(pool.io);
                if (stalled) return;
                try pool.io.sleep(std.Io.Duration.fromNanoseconds(50 * std.time.ns_per_us), .awake);
            }
            return error.StateExhaustionNotObserved;
        }
        fn picked(pool: *Pool(void), future: *F) !void {
            for (0..20000) |_| {
                if (future.job.state() == .executing) return;
                try pool.io.sleep(std.Io.Duration.fromNanoseconds(50 * std.time.ns_per_us), .awake);
            }
            return error.ReadyWorkWasStranded;
        }
    };
    for (1..5) |workers| {
        var pool = try Pool(void).init(std.testing.allocator, std.testing.io, .{
            .workers = workers,
            .max_workers = workers,
            .max_callers = 1,
            .max_execute_states = 1,
            .enable_heartbeat = false,
        });
        defer pool.deinit();
        try pool.start();
        if (pool.spawned_background == 0) continue;
        const caller = pool.claimCaller().?;
        defer pool.releaseCaller(caller);
        for (0..3) |_| {
            var task = caller.begin();
            var futures: [4]F = undefined;
            for (&futures, 0..) |*future, index| future.initFork(&task, Run.leaf, (index + 1) * 11);
            var joined: usize = 0;
            defer for (futures[joined..]) |*future| {
                _ = future.joinOrCall(&task, Run.leaf);
            };
            pool.kickstart(caller, futures.len);
            // The first job finishes, but every worker must wait for state
            // capacity before another queued job can run. The caller's join
            // returns that capacity and must wake one of those workers.
            try Run.exhausted(&pool);
            for (futures[0..3], 0..) |*future, index| {
                try Run.picked(&pool, future);
                const value = future.joinOrCall(&task, Run.leaf);
                joined += 1;
                try std.testing.expectEqual(@as(u64, (index + 1) * 11), value);
            }
            const value = futures[3].joinOrCall(&task, Run.leaf);
            joined += 1;
            try std.testing.expectEqual(@as(u64, 44), value);
        }
    }
}

test "multiple capacity returns wake blocked peers before any state is consumed" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Barrier = struct {
        started: std.atomic.Value(usize) = .init(0),
        release: std.Io.Event = .unset,
    };
    const Input = struct { value: u64, barrier: *Barrier, blocks: bool };
    const F = Future(void, Input, u64);
    const Run = struct {
        fn leaf(t: *Task(void), input: Input) u64 {
            if (input.blocks) {
                _ = input.barrier.started.fetchAdd(1, .acq_rel);
                input.barrier.release.waitUncancelable(t.worker.pool.io);
            }
            return input.value;
        }
        fn idle(pool: *Pool(void)) !void {
            for (0..20000) |_| {
                pool.mutex.lockUncancelable(pool.io);
                const stalled = pool.execute_free == no_execute_state and pool.ready_owners.head != null and
                    pool.idle_workers.load(.monotonic) == pool.spawned_background;
                pool.mutex.unlock(pool.io);
                if (stalled) return;
                try pool.io.sleep(std.Io.Duration.fromNanoseconds(50 * std.time.ns_per_us), .awake);
            }
            return error.StateExhaustionNotObserved;
        }
        fn bothStarted(pool: *Pool(void), barrier: *Barrier) !void {
            for (0..20000) |_| {
                if (barrier.started.load(.acquire) == 2) return;
                try pool.io.sleep(std.Io.Duration.fromNanoseconds(50 * std.time.ns_per_us), .awake);
            }
            return error.ReadyPeerWasStranded;
        }
    };
    for (2..5) |workers| {
        var pool = try Pool(void).init(std.testing.allocator, std.testing.io, .{
            .workers = workers,
            .max_workers = workers,
            .max_callers = 1,
            .max_execute_states = 2,
            .enable_heartbeat = false,
        });
        defer pool.deinit();
        try pool.start();
        if (pool.spawned_background < 2) continue;
        const caller = pool.claimCaller().?;
        defer pool.releaseCaller(caller);
        for (0..3) |_| {
            var barrier = Barrier{};
            var task = caller.begin();
            var futures: [5]F = undefined;
            for (&futures, 0..) |*future, index| future.initFork(&task, Run.leaf, .{
                .value = (index + 1) * 11,
                .barrier = &barrier,
                .blocks = index == 2 or index == 3,
            });
            var joined: usize = 0;
            defer {
                barrier.release.set(pool.io);
                for (futures[joined..]) |*future| _ = future.joinOrCall(&task, Run.leaf);
            }
            pool.kickstart(caller, futures.len);
            try Run.idle(&pool);
            var states: [2]*ExecuteState = undefined;
            for (futures[0..2], &states, 0..) |*future, *state, index| {
                state.* = future.job.getExecuteState();
                // Perform the wait/result part of join first, then return both
                // states under one lock so no worker can consume the first
                // capacity before the second return. This is a white-box join.
                try std.testing.expect(pool.waitForJob(caller, &future.job));
                try std.testing.expectEqual(@as(u64, (index + 1) * 11), future.result());
            }
            pool.mutex.lockUncancelable(pool.io);
            for (states) |state| pool.releaseExecuteStateLocked(state);
            pool.mutex.unlock(pool.io);
            joined = 2;
            try Run.bothStarted(&pool, &barrier);
            barrier.release.set(pool.io);
            for (futures[2..], 2..) |*future, index| {
                const value = future.joinOrCall(&task, Run.leaf);
                joined += 1;
                try std.testing.expectEqual(@as(u64, (index + 1) * 11), value);
            }
            try std.testing.expect(!pool.execute_state_pressure.load(.monotonic));
        }
    }
}

test "cooperative helping and recursive rebalancing are deterministic across worker counts" {
    const Span = struct { start: u64, end: u64 };
    const F = Future(void, Span, u64);
    const Run = struct {
        fn mix(x: u64) u64 {
            var v = x +% 0x9e3779b97f4a7c15;
            v = (v ^ (v >> 30)) *% 0xbf58476d1ce4e5b9;
            return v ^ (v >> 27);
        }
        fn serial(span: Span) u64 {
            var total: u64 = 0;
            var i = span.start;
            while (i < span.end) : (i += 1) total +%= mix(i);
            return total;
        }
        fn parallel(task: *Task(void), span: Span) u64 {
            const len = span.end - span.start;
            if (len <= 64) return serial(span);
            // Asymmetric split exercises rebalancing and waitForJob helping.
            const mid = span.start + len / 4;
            var right: F = undefined;
            right.initFork(task, parallel, .{ .start = mid, .end = span.end });
            const left = task.call(u64, parallel, Span{ .start = span.start, .end = mid });
            return left +% right.joinOrCall(task, parallel);
        }
    };
    const root = Span{ .start = 0, .end = 8192 };
    const expected = Run.serial(root);
    for (0..6) |workers| {
        var pool = try Pool(void).init(std.testing.allocator, std.testing.io, .{
            .workers = workers,
            .max_workers = workers,
            .max_callers = 1,
            .max_execute_states = 128,
            .enable_heartbeat = true,
            .heartbeat_interval_ns = 10 * std.time.ns_per_us,
        });
        defer pool.deinit();
        try pool.start();
        const caller = pool.claimCaller().?;
        defer pool.releaseCaller(caller);
        for (0..8) |_| {
            var task = caller.begin();
            const actual = task.call(u64, Run.parallel, root);
            try std.testing.expectEqual(expected, actual);
        }
        try std.testing.expectEqual(@as(usize, 0), pool.bg_ready_owner_count.load(.acquire));
    }
}

test {
    _ = active_team_mod;
    _ = team_handoff_mod;
    _ = adaptive_team_mod;
}
