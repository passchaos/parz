#define _GNU_SOURCE
#include <omp.h>
#include <stddef.h>
#ifdef __linux__
#include <sched.h>
#endif

void veyra_openmp_run(int lanes, const void *context, void (*run)(const void *, size_t)) {
    #pragma omp parallel for num_threads(lanes) schedule(static)
    for (size_t lane = 0; lane < (size_t)lanes; ++lane) run(context, lane);
}

int veyra_openmp_check(int lanes, int caller) {
    int fail = 0;
    omp_set_dynamic(0);
    #pragma omp parallel num_threads(lanes) reduction(|:fail)
    {
        fail |= omp_get_num_threads() != lanes;
        if (caller >= 0) {
#ifdef __linux__
            cpu_set_t set;
            fail |= sched_getaffinity(0, sizeof(set), &set) != 0 || CPU_COUNT(&set) != 1;
            if (omp_get_thread_num() == 0) fail |= sched_getcpu() != caller;
#else
            fail = 1;
#endif
        }
    }
    return fail;
}
