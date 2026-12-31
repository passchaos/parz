use rayon::prelude::*;
use rayon::{ThreadPool, ThreadPoolBuilder};
use std::ffi::{c_int, c_uint};

const ROUNDS: usize = 11;

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct IdleTime {
    cpu_ns: u64,
    wall_ns: u64,
}

#[derive(Clone, Copy, Default)]
struct Sample {
    serial_ns: u64,
    parallel_ns: u64,
    serial_idle: IdleTime,
    parallel_idle: IdleTime,
}

extern "C" {
    fn flat_now() -> u64;
    fn flat_idle(ms: c_uint, idle: *mut IdleTime);
    fn flat_kernel(kind: c_uint, data: *const u64, start: usize, end: usize) -> u64;
    fn flat_pin(cpu: c_int) -> c_int;
}

fn now() -> u64 {
    unsafe { flat_now() }
}

fn pin(cpu: c_int) {
    assert_eq!(unsafe { flat_pin(cpu) }, 0, "cannot pin to CPU {cpu}");
}

fn span(size: usize, extra: usize, index: usize) -> std::ops::Range<usize> {
    let start = index * size + index.min(extra);
    start..start + size + usize::from(index < extra)
}

struct Trial {
    data: Vec<u64>,
    kind: c_uint,
    lanes: usize,
    chunks: usize,
    repetitions: usize,
    scope_rounds: usize,
    idle_ms: c_uint,
    phase: usize,
    dynamic: bool,
}

impl Trial {
    fn kernel(&self, range: std::ops::Range<usize>) -> u64 {
        unsafe { flat_kernel(self.kind, self.data.as_ptr(), range.start, range.end) }
    }

    fn fold(&self) -> u64 {
        let size = self.data.len() / self.chunks;
        let extra = self.data.len() % self.chunks;
        let kernel = |chunk| self.kernel(span(size, extra, chunk));
        if self.dynamic {
            // Expose the same fine-grained chunks as OpenMP's dynamic
            // schedule. The default splitter can put the heavy prefix
            // inside a single, already-running serial leaf.
            (0..self.chunks)
                .into_par_iter()
                .with_max_len(1)
                .map(kernel)
                .reduce(|| 0, u64::wrapping_add)
        } else {
            let chunks_per_part = self.chunks / self.lanes;
            let extra_parts = self.chunks % self.lanes;
            (0..self.lanes)
                .into_par_iter()
                .map(|index| {
                    span(chunks_per_part, extra_parts, index)
                        .map(kernel)
                        .fold(0u64, u64::wrapping_add)
                })
                .reduce(|| 0, u64::wrapping_add)
        }
    }

    fn measure(&self, pool: &ThreadPool, checksum: u64) -> [Sample; ROUNDS] {
        let mut samples = [Sample::default(); ROUNDS];
        for round in 0..=ROUNDS {
            for path in 0..2 {
                let serial = (path == 0) == ((round + self.phase) % 2 == 0);
                let mut idle = IdleTime::default();
                unsafe { flat_idle(self.idle_ms, &mut idle) };
                let start = now();
                for _ in 0..self.repetitions {
                    if serial {
                        for _ in 0..self.scope_rounds {
                            assert_eq!(
                                self.kernel(0..self.data.len()),
                                checksum,
                                "checksum mismatch"
                            );
                        }
                    } else {
                        pool.install(|| {
                            for _ in 0..self.scope_rounds {
                                assert_eq!(self.fold(), checksum, "checksum mismatch");
                            }
                        });
                    }
                }
                let ns = (now() - start) / self.repetitions as u64;
                if round != 0 {
                    let sample = &mut samples[round - 1];
                    if serial {
                        sample.serial_ns = ns;
                        sample.serial_idle = idle;
                    } else {
                        sample.parallel_ns = ns;
                        sample.parallel_idle = idle;
                    }
                }
            }
        }
        samples
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    assert!((12..=13).contains(&args.len()));
    let engine = args[1].as_str();
    let current_thread = match engine {
        "rayon" => false,
        "rayon_current_thread" => true,
        _ => panic!("invalid Rayon engine"),
    };
    let kind = args[3].parse().unwrap();
    let count: usize = args[4].parse().unwrap();
    let lanes: usize = args[5].parse().unwrap();
    let caller_cpu: c_int = args[6].parse().unwrap();
    let repetitions: usize = args[7].parse().unwrap();
    let idle_ms = args[8].parse().unwrap();
    let chunks_per_lane = args[9].parse().unwrap();
    let phase = args[10].parse().unwrap();
    let dynamic = match args[11].as_str() {
        "static" => false,
        "dynamic" => true,
        _ => panic!("invalid schedule"),
    };
    let scope_rounds = args.get(12).map_or(1, |value| value.parse().unwrap());
    let chunks = lanes.checked_mul(chunks_per_lane).unwrap();
    assert!(kind <= 2 && (1..=64).contains(&lanes) && (1..=count).contains(&chunks));
    assert!(repetitions > 0 && (1..=8).contains(&scope_rounds));

    let mut cpus = std::env::var("PARZ_COMPARE_CPUS")
        .unwrap_or_default()
        .split(',')
        .filter(|cpu| !cpu.is_empty())
        .map(|cpu| cpu.parse::<c_int>().unwrap())
        .collect::<Vec<_>>();
    if caller_cpu >= 0 {
        assert_eq!(cpus.len(), lanes);
        assert_eq!(cpus.last(), Some(&caller_cpu));
        cpus.rotate_right(1);
    } else {
        assert!(cpus.is_empty());
    }

    let mut builder = ThreadPoolBuilder::new()
        .num_threads(lanes)
        .start_handler(move |index| {
            if let Some(&cpu) = cpus.get(index) {
                pin(cpu);
            }
        });
    if current_thread {
        builder = builder.use_current_thread();
    }
    let pool = builder.build().unwrap();
    pin(caller_cpu);
    assert_eq!(pool.current_num_threads(), lanes);
    pool.broadcast(|_| ());
    let startup_begin = now();
    pool.install(|| ());
    let startup_ns = now() - startup_begin;

    let trial = Trial {
        data: (0..count as u64).collect(),
        kind,
        lanes,
        chunks,
        repetitions,
        scope_rounds,
        idle_ms,
        phase,
        dynamic,
    };
    let checksum = trial.kernel(0..count);
    let samples = trial.measure(&pool, checksum);
    let mut serial = samples.map(|sample| sample.serial_ns);
    let mut parallel = samples.map(|sample| sample.parallel_ns);
    for (round, sample) in samples.iter().enumerate() {
        eprintln!(
            "sample={round} serial_ns={} parallel_ns={} serial_idle_cpu_ns={} serial_idle_wall_ns={} parallel_idle_cpu_ns={} parallel_idle_wall_ns={}",
            sample.serial_ns,
            sample.parallel_ns,
            sample.serial_idle.cpu_ns,
            sample.serial_idle.wall_ns,
            sample.parallel_idle.cpu_ns,
            sample.parallel_idle.wall_ns,
        );
    }
    serial.sort_unstable();
    parallel.sort_unstable();
    let serial_ns = serial[ROUNDS / 2];
    let parallel_ns = parallel[ROUNDS / 2];
    eprintln!(
        "engine={engine} checksum={checksum} serial_ns={serial_ns} parallel_ns={parallel_ns} parallel_p90_ns={} startup_ns={startup_ns} speedup={:.4}",
        parallel[9],
        serial_ns as f64 / parallel_ns as f64,
    );
}
