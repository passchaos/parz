# Direct handoff for active scoped teams

The baseline scheduler is `ba34ecd`. The heartbeat test fix at
`b37d1e4` changes only the test. The [short scope runner](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)
times entry, every checked round, and exit with already-created pools.
All three runtimes call the same native C object.

An active scope can publish an assignment to the full background team
when the pool has no shared jobs or held execution states and the
scope can reserve at least two background lanes. A worker atomically
claims its bit and uses its own context outside the pool mutex. If
startup times out, the caller seals admission and withdraws unclaimed
bits. Any worker that already acquired the assignment participates
in the group join. Returning reserved capacity also wakes ordinary
queued work. A single pool-owned completion word covers the whole
group and remains valid during a late futex wake.

Background workers leaving a direct team poll briefly for the next
assignment. A pool readiness epoch covers both ordinary queue wakes
and direct assignments. Workers register before releasing the mutex
to wait on that epoch. The warm poll ends when new work is signaled
or its polling budget runs out. The scheduler takes the queue path
for partial teams and for adaptive or passive scopes.

## Measurements

The original exploratory trial uses per-worker pointer slots and
can enter the direct path with any wait policy and a nonzero startup timeout.
[Mailbox trial patch](mailboxes.patch)

The adopted version uses one assignment bitmap, reserves a count
of execution-state credits, and chooses direct handoff for active
scopes. The comparison used 15 interleaved process pairs against
the baseline with 11 alternating serial and parallel samples per
process. The three-way retest uses nine runs per engine per case.
The case checksums are 8386560 for 4K and 2147450880 for 64K.

i9 pins the six lanes to CPUs `2,4,6,8,10,12`. The first Jetson trial
used `2,3,4,5,6,7`. An operating system sample later showed CPUs 2 and
4 saturated. The confirmation and competition retest therefore
use `1,3,5,7,9,13` for both candidates and references. macOS uses
system placement. Linux uses GCC 13.3 libgomp and macOS LLVM 19.1.5
libomp. Rayon participates on the caller with `use_current_thread`.
Hot rows request active parz and OpenMP waiting. The adaptive gap
rows use passive OpenMP and Rayon's runtime-default waiting policy.

Timing cells show `serial_ns / parallel_ns / speedup` per batch.

| Device | Active scope | Baseline | Direct handoff | Pairs won |
|---|---|---:|---:|---:|
| i9-13900K | 4K, 1 rounds | 243 / 5,053 / 0.05× | 237 / 1,822 / 0.13× | 15/15 |
| i9-13900K | 4K, 8 rounds | 1,728 / 7,522 / 0.23× | 1,738 / 4,410 / 0.39× | 15/15 |
| i9-13900K | 64K, 1 rounds | 5,633 / 6,219 / 0.91× | 5,578 / 2,722 / 2.05× | 15/15 |
| i9-13900K | 64K, 8 rounds | 42,066 / 15,891 / 2.65× | 42,392 / 11,889 / 3.57× | 15/15 |
| Jetson AGX Thor | 4K, 1 rounds | 1,557 / 54,569 / 0.03× | 1,556 / 5,108 / 0.30× | 15/15 |
| Jetson AGX Thor | 4K, 8 rounds | 12,448 / 26,546 / 0.47× | 12,448 / 11,885 / 1.05× | 15/15 |
| Jetson AGX Thor | 64K, 1 rounds | 25,573 / 66,859 / 0.38× | 25,418 / 9,098 / 2.79× | 15/15 |
| Jetson AGX Thor | 64K, 8 rounds | 204,379 / 57,770 / 3.54× | 205,372 / 43,695 / 4.70× | 15/15 |
| M5 Pro | 4K, 1 rounds | 232 / 7,609 / 0.03× | 234 / 1,140 / 0.21× | 15/15 |
| M5 Pro | 4K, 8 rounds | 1,817 / 9,832 / 0.18× | 1,858 / 2,770 / 0.67× | 15/15 |
| M5 Pro | 64K, 1 rounds | 3,696 / 8,109 / 0.46× | 3,894 / 2,305 / 1.69× | 15/15 |
| M5 Pro | 64K, 8 rounds | 30,788 / 14,987 / 2.05× | 30,753 / 8,138 / 3.78× | 15/15 |

The adopted version won all 15 paired runs in all 24 hot cases.
The exploratory mailbox variant has mixed adaptive gap results.
The adoption run also retained the resident hot, 16M scan and
skewed 64K controls. On macOS, the first adaptive 64K gap
eight-round run increased the median from 48.42 to 54.04 µs.
In a 21-pair retest the medians were 56.92 and 60.42 µs.
The median paired ratio was 1.044 for the candidate and 1.025
for an identical-baseline control. The ordinary-pool 64K gap
medians in that retest were 28.58 and 28.58 µs.

## Against OpenMP and Rayon

| Device | Active scope | parz | One OpenMP region | Rayon with caller |
|---|---|---:|---:|---:|
| i9-13900K | 64K, 1 rounds | 4,324 / 2,589 / 1.67× | 4,326 / 1,594 / 2.71× | 4,317 / 2,563 / 1.68× |
| i9-13900K | 4K, 8 rounds | 1,726 / 5,526 / 0.31× | 1,734 / 6,564 / 0.26× | 1,720 / 12,224 / 0.14× |
| i9-13900K | 64K, 8 rounds | 38,066 / 13,188 / 2.89× | 38,050 / 12,402 / 3.07× | 37,484 / 20,044 / 1.87× |
| Jetson AGX Thor | 64K, 1 rounds | 25,680 / 9,530 / 2.69× | 26,160 / 6,266 / 4.17× | 26,028 / 23,933 / 1.09× |
| Jetson AGX Thor | 4K, 8 rounds | 12,471 / 14,624 / 0.85× | 12,454 / 20,817 / 0.60× | 12,452 / 29,144 / 0.43× |
| Jetson AGX Thor | 64K, 8 rounds | 205,890 / 44,750 / 4.60× | 211,752 / 49,636 / 4.27× | 205,400 / 72,043 / 2.85× |
| M5 Pro | 64K, 1 rounds | 3,972 / 3,935 / 1.01× | 4,687 / 3,399 / 1.38× | 3,968 / 14,286 / 0.28× |
| M5 Pro | 4K, 8 rounds | 1,937 / 4,600 / 0.42× | 1,937 / 21,535 / 0.09× | 1,992 / 11,186 / 0.18× |
| M5 Pro | 64K, 8 rounds | 33,732 / 14,119 / 2.39× | 34,760 / 29,977 / 1.16× | 33,161 / 99,746 / 0.33× |

The Jetson eight-round rows use the 21-run confirmation. A prior
nine-run matrix measured 253 µs for the parz 64K eight-round median
during high scheduler variance. The retest measured 44.75 µs
and won 21/21 pairs against each competitor. Both results are retained.
The i9 64K eight-round median remains 0.79 µs above OpenMP. Each
device still has a slower 64K single-round scope than OpenMP.
The largest remaining small-batch gap is admission after idle.
In the 4K single call after 1 ms, i9 measured parz 15.33 µs and
caller-participating Rayon 2.30 µs. macOS measured 38.38 and 5.46 µs.

## Correctness and regression gates

Both Linux devices passed 151 Debug and ReleaseSafe tests and 147
ThreadSanitizer root tests. macOS passed 144 tests in each native
configuration with seven skips. Its single-threaded build passed
99 tests with 46 skips. Windows x86-64 GNU and WASI ReleaseSafe
test artifacts compiled. The timing results cover Linux and macOS.

The concurrent scope test confirms a peer observes a one-lane
fallback while the primary team owns every execution-state credit.
The primary exits on a body error, the peer's queued ordinary
work wakes, and the next teams regain the full capacity. The
same test alternates short deadlines and full admission.
A handoff unit test checks withdrawal of unclaimed assignments
while a claimed assignment remains outstanding.

Both Linux devices passed the ordinary pool gates for first-scan,
flat-1m and micro dispatch, and the 1/2/4-caller fair-sharing
gate. The greatest measured increase in the fair-sharing cases
was 0.18%. Paired thousand-node tree speedups were 0.993× on
i9, 0.980× on Jetson and 1.000× on M5 Pro.

## Reproduce

Use the [short scope command](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)
with the CPU lists above, both scan sizes, and
`--scope-rounds 1`, `2`, `4`, and `8`. Build the baseline
in a separate tree and reuse its native object for the candidate
and Rayon's binary. The
[paired trial script](../2026-12-31-scope/fixtures/scope_trials.py)
takes the baseline binary in `PARZ_SCOPE_BASE` and runs the
resident controls along with the scope cases.

- [Linux x86-64 raw data](i9.json.gz)
- [Linux AArch64 raw data](thor.json.gz)
- [macOS arm64 raw data](macos.json.gz)
