#define _GNU_SOURCE
#include <errno.h>
#include <omp.h>
#include <stddef.h>
#include <stdint.h>
#include <time.h>
#ifdef __linux__
#include <sched.h>
#endif

struct flat_case {
    const uint64_t *data;
    size_t count, chunks, repetitions;
    unsigned idle_ms, phase, kind;
    int lanes, dynamic, caller_cpu;
};

struct idle_time { uint64_t cpu_ns, wall_ns; };
struct sample { uint64_t serial_ns, parallel_ns; struct idle_time serial_idle, parallel_idle; };

uint64_t flat_now(void) {
#ifdef __APPLE__
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * UINT64_C(1000000000) + now.tv_nsec;
#endif
}

static uint64_t cpu_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &now);
    return (uint64_t)now.tv_sec * UINT64_C(1000000000) + now.tv_nsec;
}

void flat_idle(unsigned ms, struct idle_time *idle) {
    *idle = (struct idle_time){0};
    if (ms == 0) return;
    struct timespec ts = { .tv_sec = ms / 1000, .tv_nsec = (ms % 1000) * 1000000 };
    const uint64_t wall = flat_now();
    const uint64_t cpu = cpu_now();
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {}
    idle->cpu_ns = cpu_now() - cpu;
    idle->wall_ns = flat_now() - wall;
}

// The resident OpenMP code calls this with a constant start index in its
// serial leg. GCC can clone that call even when inlining is disabled.
#if defined(__GNUC__) && !defined(__clang__)
__attribute__((noipa))
#else
__attribute__((noinline))
#endif
uint64_t flat_kernel(unsigned kind, const uint64_t *data, size_t start, size_t end) {
    uint64_t total = 0;
    if (kind == 0) {
        for (size_t i = start; i < end; ++i) total += data[i];
        return total;
    }

    for (size_t i = start; i < end; ++i) {
        uint64_t x = i + UINT64_C(0x9e3779b97f4a7c15);
        unsigned rounds = kind == 1 ? 64 : (i < 8192 ? 256 : 8);
        for (unsigned r = 0; r < rounds; ++r) {
            x = x * UINT64_C(6364136223846793005) + UINT64_C(1442695040888963407);
            x ^= x >> 17;
        }
        total += x;
    }
    return total;
}

static inline uint64_t span(const struct flat_case *c, size_t index, size_t size, size_t extra) {
    size_t start = index * size + (index < extra ? index : extra);
    return flat_kernel(c->kind, c->data, start, start + size + (index < extra));
}

uint64_t flat_openmp(const struct flat_case *c) {
    size_t size = c->count / c->chunks;
    size_t extra = c->count % c->chunks;
    uint64_t total = 0;
    if (c->dynamic) {
        #pragma omp parallel for num_threads(c->lanes) schedule(dynamic, 1) reduction(+:total)
        for (size_t i = 0; i < c->chunks; ++i) total += span(c, i, size, extra);
    } else {
        #pragma omp parallel for num_threads(c->lanes) schedule(static) reduction(+:total)
        for (size_t i = 0; i < c->chunks; ++i) total += span(c, i, size, extra);
    }
    return total;
}

int flat_openmp_scope(const struct flat_case *c, uint64_t expected, size_t rounds) {
    if (rounds == 1) return flat_openmp(c) != expected;

    const size_t size = c->count / c->chunks;
    const size_t extra = c->count % c->chunks;
    uint64_t total = 0;
    int fail = 0;
    #pragma omp parallel num_threads(c->lanes)
    {
        const int caller = omp_get_thread_num() == 0;
        for (size_t round = 0; round < rounds; ++round) {
            if (c->dynamic) {
                #pragma omp for schedule(dynamic, 1) reduction(+:total)
                for (size_t i = 0; i < c->chunks; ++i) total += span(c, i, size, extra);
            } else {
                #pragma omp for schedule(static) reduction(+:total)
                for (size_t i = 0; i < c->chunks; ++i) total += span(c, i, size, extra);
            }
            if (caller) {
                fail |= total != expected;
                total = 0;
            }
            // The caller consumes this result before the next round can start.
            if (round + 1 < rounds) {
                #pragma omp barrier
            }
        }
    }
    return fail;
}

int flat_pin(int cpu) {
    if (cpu < 0) return 0;
#ifdef __linux__
    if (cpu >= CPU_SETSIZE) return -1;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    return sched_setaffinity(0, sizeof(set), &set);
#else
    return -1;
#endif
}

int flat_openmp_check(const struct flat_case *c) {
    int fail = 0;
    int cpus[64];
    omp_set_dynamic(0);
    #pragma omp parallel num_threads(c->lanes) reduction(|:fail)
    {
        fail |= omp_get_num_threads() != c->lanes;
        if (c->caller_cpu >= 0) {
#ifdef __linux__
            int lane = omp_get_thread_num();
            cpu_set_t set;
            if (sched_getaffinity(0, sizeof(set), &set) == 0 && CPU_COUNT(&set) == 1) {
                cpus[lane] = sched_getcpu();
                fail |= cpus[lane] < 0;
            } else {
                fail = 1;
            }
#else
            fail = 1;
#endif
        }
    }
    if (fail || c->caller_cpu < 0) return fail;
    if (cpus[0] != c->caller_cpu) return 1;
    for (int i = 0; i < c->lanes; ++i)
        for (int j = 0; j < i; ++j)
            if (cpus[i] == cpus[j]) return 1;
    return 0;
}

struct partial {
    _Alignas(128) uint64_t value;
};

// Keep a single native OpenMP region across the samples. Static lanes use
// private sums and a barrier. Dynamic lanes use the native worksharing loop.
int flat_openmp_team(const struct flat_case *c, uint64_t expected,
                     struct sample *samples, size_t rounds, uint64_t *startup_ns) {
    struct partial results[64];
    const size_t size = c->count / c->chunks;
    const size_t extra = c->count % c->chunks;
    const size_t span_size = c->chunks / (size_t)c->lanes;
    const size_t span_extra = c->chunks % (size_t)c->lanes;
    uint64_t total = 0;
    int fail = 0;
    const uint64_t created = flat_now();

    #pragma omp parallel num_threads(c->lanes)
    {
        const size_t lane = (size_t)omp_get_thread_num();
        const int actual = omp_get_num_threads();
        const size_t first = lane * span_size + (lane < span_extra ? lane : span_extra);
        const size_t end = first + span_size + (lane < span_extra);
        #pragma omp barrier
        if (lane == 0) {
            *startup_ns = flat_now() - created;
            fail = actual != c->lanes;
        }
        #pragma omp barrier
        // Warm up both worksharing and the kernel before collecting samples.
        for (size_t round = 0; round <= rounds; ++round) {
            for (unsigned path = 0; path < 2; ++path) {
                const int serial = (path == 0) == ((round + c->phase) % 2 == 0);
                uint64_t start = 0;
                struct idle_time idle;
                if (lane == 0) {
                    flat_idle(c->idle_ms, &idle);
                    start = flat_now();
                }
                for (size_t r = 0; r < c->repetitions; ++r) {
                    if (serial) {
                        if (lane == 0)
                            fail |= flat_kernel(c->kind, c->data, 0, c->count) != expected;
                        continue;
                    }
                    #pragma omp barrier
                    if (c->dynamic) {
                        #pragma omp for schedule(dynamic, 1) reduction(+:total)
                        for (size_t i = 0; i < c->chunks; ++i) total += span(c, i, size, extra);
                        if (lane == 0) {
                            fail |= total != expected;
                            total = 0;
                        }
                    } else {
                        uint64_t sum = 0;
                        for (size_t i = first; i < end; ++i) sum += span(c, i, size, extra);
                        results[lane].value = sum;
                        #pragma omp barrier
                        if (lane == 0) {
                            uint64_t sum_all = 0;
                            for (int i = 0; i < actual; ++i) sum_all += results[i].value;
                            fail |= sum_all != expected;
                        }
                    }
                }
                if (round != 0 && lane == 0) {
                    uint64_t ns = (flat_now() - start) / c->repetitions;
                    if (serial) {
                        samples[round - 1].serial_ns = ns;
                        samples[round - 1].serial_idle = idle;
                    } else {
                        samples[round - 1].parallel_ns = ns;
                        samples[round - 1].parallel_idle = idle;
                    }
                }
            }
        }
    }
    return fail;
}
