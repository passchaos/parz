//! parz: Zig-native fine-grained parallelism.
//!
//! Public surface:
//! - `Pool(Ctx)` / `Worker(Ctx)` / `Task(Ctx)` / `Future(Ctx, Input, Output)`
//! - `parallelFor`, `parallelForEach`, `parallelForRange`, `parallelFold`,
//!   `parallelFoldRange`, `parallelReduce`
//!
//! The scheduler core is derived from judofyr/spice (0BSD). The flat loop
//! APIs, error propagation, per-worker context, deterministic combine, and
//! bounded execute-state pool are project-specific additions.

pub const core = @import("core.zig");
pub const parallel = @import("parallel.zig");
pub const job = @import("job.zig");
pub const cancel = @import("cancel.zig");
pub const sync = @import("sync.zig");
pub const numa = @import("numa.zig");
pub const NumaAllocator = numa.NumaAllocator;

pub const Pool = core.Pool;
pub const WorkerPlacement = @import("scheduler/pool.zig").WorkerPlacement;
pub const Options = core.Options;
pub const Worker = core.Worker;
pub const Task = core.Task;
pub const Future = core.Future;
pub const CancelToken = cancel.CancelToken;
const team = @import("parallel/team.zig");
pub const Team = team.Team;
pub const TeamOptions = team.Options;
pub const TeamWaitPolicy = team.WaitPolicy;
pub const TeamStartupPolicy = team.StartupPolicy;
pub const withTeam = team.withTeam;

pub const Chunk = parallel.Chunk;
pub const ParallelSchedule = parallel.Schedule;
pub const ParallelOptions = parallel.Options;
pub const ParallelScratch = parallel.Scratch;
pub const parallelFor = parallel.parallelFor;
pub const parallelForEach = parallel.parallelForEach;
pub const parallelForRange = parallel.parallelForRange;
pub const parallelFor2D = parallel.parallelFor2D;
pub const parallelFold = parallel.parallelFold;
pub const parallelFoldInfallible = parallel.parallelFoldInfallible;
pub const parallelFoldRange = parallel.parallelFoldRange;
pub const parallelFoldRangeInfallible = parallel.parallelFoldRangeInfallible;
pub const parallelReduce = parallel.parallelReduce;
pub const parallelReduceInfallible = parallel.parallelReduceInfallible;

test {
    _ = job;
    _ = core;
    _ = parallel;
    _ = cancel;
    _ = sync;
    _ = numa;
    _ = team;
}
