# Optimization progress

Objective: optimize every item in the 2026-11-11 implementation audit while
preserving correctness, serial fallback and measured performance. A candidate
lands only after fixed-input, fixed-CPU alternating baseline/candidate runs;
an observed regression requires confirmation and correction or withdrawal.
Changes must preserve chunk-index output/error order, per-lane context
ownership, bounded hot-path storage, plain-store fork and callbacks outside
the pool mutex. The 1000-node tree parity floor is 0.9x.

| Item | Status | Completion evidence required |
|---|---|---|
| Paired compute/flat/2D timing and default small-tree gate | Complete | [Paired calibration and all samples](validation/2026-11-11-benchmark-gates/README.md); default gate wired into check.sh |
| Light flat-work granularity | Complete | [Cost guard with E/P-core rows and unknown/heavy controls](validation/2026-11-11-flat-controls/README.md); defaults preserved |
| Explicit lane context reuse | Complete | All ten API shapes, nested parent futures, zero-worker/error/cancel coverage, zero repeated context allocations |
| Explicit reusable dispatch scratch | Complete | Aligned noncommutative results, strict two-stage OOM, nested/cancel drain tests and zero measured dispatch allocations |
| Idle heartbeat parking | Complete | [Checkpoint trials](validation/2026-11-11-scheduler-controls/README.md) and [cumulative correction](validation/2026-11-11-final/README.md); parking and metadata shortcut are opt-in, adaptive pacing is now the default (2026-11-18 report) |
| Multiple-caller owner lookup/fairness | Complete | Default priority bitmap, optional round robin, 1/2/4/8 caller controls and deterministic/state-exhaustion contracts |
| BlockingQueue batch wake strategy | Complete | [Trial evidence](validation/2026-11-11-sync-arena/README.md): waiter tracking withdrawn for repeated small slowdowns; original hot path retained, cancellation/no-stranding coverage added |
| Treiber optional count | Complete | Uncounted variant verified with mixed scalar/batch/reuse/TSan; default counted retry preserved after regression trial |
| MPSC contention/backoff | Complete | Unconditional and batch-only pause trials withdrawn; bounded batch/CAS protocol preserved with all evidence |
| Sharded MPSC empty-shard polling | Complete | Compile-time known-producer view eliminates unused-shard scans; default dense path preserved and FIFO checked |
| NUMA context locality / arena path | Complete | Lazy first-touch and owned-lane capacity reuse integration; measured VMA/arena comparison with explicit single-node scope |
| Semantic parallel/core source modules | Complete | Compatible public exports, tests beside implementations and `docs/validation/2026-11-18-adaptive-scheduler` |
| Cold-path measurement tooling | Complete | `bench-wake-latency`, `bench-cold-phases`, `perf_gate --statistic/--negative-control`, `idle_profile --adaptive` |
| Lock-free caller slots and execute-state release | Complete | Atomic caller CAS/release, dedicated execute-state free-list lock, Debug/ReleaseSafe/TSan coverage |
| Work-aware lane planning | Complete | `min_parallel_lane_ns`; `cheap-65536` parallel ratio 0.825 with no flat-gate regressions |
| Adaptive heartbeat default | Complete | Demand-woken timeout waits, tri-state worker flag and out-of-line slow path; E/P tree and idle evidence |
| Topology-aware placement policies | Complete | Opt-in `prefer_performance_cores` and `use_smt_siblings` with pure ordering tests |
| Configurable heartbeat share batch | Complete | `share_batch` option with bound/tail-retention test; default 4 preserves prior behavior |
| Small-tree pacing depth and serial tick | Complete | `pacing_min_depth` gate, next-tick self-share and zero-lane pacing disable; tree-10k parity 0.81 -> 1.01, tree-100k -6%, zero-worker tick 1.92x -> 0.99x ([report](validation/2026-11-18-pacing-depth/README.md)) |
| Pool-owned dispatch storage | Complete | High-chunk flat calls reuse pool scratch; cpw=1024 allocations 1 -> 0; small calls keep the 4 KiB stack path |
| Future-embedded completion event | Evaluated | Retained bounded state pool: cold dispatch is wake-dominated, release is one uncontended CAS, and the pool preserves the `max_execute_states` fallback contract |
| Per-owner locking / shared heartbeat mask | Evaluated | Claim/release is ~0.1-0.6 us and adaptive pacing already cuts idle ticks; no measured pool-mutex or flag-write bottleneck |
| Static scheduling / recursive grain | Evaluated | Dynamic remains the default; static and serial depth are caller/benchmark policy without new fixed-CPU evidence |
| Join-wait helping and wider wake batches | Evaluated | Shared/local helping and wider broadcasts improved trees by 2-4% but regressed cold first-scan or micro; rejected with data ([report](validation/2026-11-18-pacing-depth/README.md)) |
| Worker spin-before-park | Evaluated | Three shapes (new epoch field, reused caller epoch, noinline helper) all shifted micro by 6-9%; the gates have no burst row that would show the wake-latency benefit ([report](validation/2026-11-18-pacing-depth/README.md)) |
| Scoped worker reuse for repeated flat calls | Complete | [Three-device validation](validation/2026-12-31-openmp/README.md) compares both wait policies with OpenMP, including a persistent region, and checks real Veyra products. |
| Final correctness/platform/performance gates and Git sync | Complete | Debug/ReleaseSafe/TSan/serial/WASM/cross-target, E/P/cold/negative-control gates and cross-library comparison pass; `main` pushed to GitHub |

The original baseline is commit `04ab4e1`; the 2026-11-18 adaptive pass uses
`2a11f8b` for adaptive/topology rows and `59456fa` for lane planning. The
pacing-depth pass uses `93f52fa`. Historical rejected worker padding, payload
layouts, 8 KiB fixed-stack expansion and forced outlining remain rejected
unless new evidence justifies revisiting them. Dynamic remains the default
until mixed-cost and heterogeneous CPU rows support a change. A rejected
experiment must retain its patch, input/CPU configuration and measured reason.
