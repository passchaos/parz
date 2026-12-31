# Dynamic chunk claims across three platforms

The baseline is `59ff56e`. The dynamic cursor occupies its own cache
line so claiming work does not invalidate the partition metadata. A
single cursor update can claim several chunks when a plan is dense.
Each bulk claim takes the same offset from several consecutive stripes.
The tail reserves at least twice the lane count in single-chunk claims.

A claim changes which lane runs each callback and when it runs. The
callback ranges and result indices still come from the original
partition. The dispatch joins the lanes before it consumes results and
selects errors in chunk order.

## Experiments

The screening and follow-up compared cursor isolation, wider contiguous
claims, contiguous bulk claims with a single-chunk tail, a per-lane
first chunk, strided claims, strided pairs, and independent shared
cursors. The second screen used 5, 16, 63, and 111 chunks per lane in the
skewed case. At 63, the contiguous bulk prototype increased paired time
by 39.5% on i9, 29.7% on Thor, and 41.4% on M5 Pro. The strided variant
changed paired time by +1.5%, −5.1%, and +0.9% respectively.
[Prototype patches and scripts](experiments.tar.gz)

The first qualified M5 Pro run put the 16-chunk skewed single round 4.0%
above the baseline in paired time. The 24-process repeat measured
+1.2%, with +0.7% for the single-claim candidate at this granularity
and +0.0% for the identical-binary control. The repeat's 16-chunk resident
scan took 2,892.5 ns with strided claims and 3,730 ns with single claims
at that granularity.

## Qualified measurements

Each case uses six lanes. All three engines link the same native
kernel object per host. The runner alternates serial and parallel pairs
within a process and rotates and reverses process order. The qualified
matrix collects 20 processes per engine and 11 sample pairs per process.
It includes a duplicate of the baseline binary. Linux uses CPUs
`2,4,6,8,10,12` on i9 and `1,3,5,7,9,13` on Thor. M5 Pro uses
system placement. OpenMP runs active for eager cases and passive for
adaptive cases. The checksums are `2147450880` for the 64K scan,
`12993408474768613646` for the 64K skew, and `8386560` for the 4K scan.

Each timing cell gives `serial_ns / parallel_ns / speedup`. The
archive includes paired ratios, p90 values, and every sample.

| Host | Case and chunks per lane | Baseline | Parz | OpenMP | Rayon |
|---|---|---:|---:|---:|---:|
| i9-13900K | 64K scan resident, 16 | 5,474 / 4,011.5 / 1.365× | 5,445.5 / 2,609.5 / 2.087× | 5,547.5 / 4,215.5 / 1.316× | 5,517.5 / 5,460 / 1.011× |
| Jetson AGX Thor | 64K scan resident, 16 | 25,407.5 / 17,859.5 / 1.423× | 25,366 / 6,390 / 3.970× | 25,401 / 10,517.5 / 2.415× | 25,523.5 / 14,175 / 1.801× |
| M5 Pro | 64K scan resident, 16 | 3,901 / 5,316 / 0.734× | 3,901 / 2,562 / 1.523× | 3,898.5 / 6,676 / 0.584× | 3,866.5 / 9,384 / 0.412× |
| i9-13900K | 64K scan resident, 128 | 5,363.5 / 31,715.5 / 0.169× | 5,346 / 5,165 / 1.035× | 5,306.5 / 24,576.5 / 0.216× | 5,370.5 / 11,749 / 0.457× |
| Jetson AGX Thor | 64K scan resident, 128 | 25,363 / 74,006.5 / 0.343× | 25,387 / 7,017 / 3.618× | 25,359.5 / 54,969 / 0.461× | 25,479.5 / 25,116.5 / 1.014× |
| M5 Pro | 64K scan resident, 128 | 3,898 / 27,398 / 0.142× | 3,898 / 3,582.5 / 1.088× | 3,899.5 / 9,117 / 0.428× | 3,864 / 14,174 / 0.273× |
| i9-13900K | 64K scan one round, 128 | 5,354.5 / 32,431.5 / 0.165× | 5,310 / 5,870.5 / 0.905× | 5,355.5 / 24,756.5 / 0.216× | 5,280.5 / 12,054.5 / 0.438× |
| Jetson AGX Thor | 64K scan one round, 128 | 25,361.5 / 71,960 / 0.352× | 25,491 / 8,338.5 / 3.057× | 25,379.5 / 53,731.5 / 0.472× | 25,660.5 / 25,423 / 1.009× |
| M5 Pro | 64K scan one round, 128 | 3,903.5 / 26,684.5 / 0.146× | 3,901 / 4,010 / 0.973× | 3,901 / 9,078 / 0.430× | 3,885 / 14,267.5 / 0.272× |
| i9-13900K | 64K skew one round, 16 | 2,783,086 / 460,231.5 / 6.047× | 2,791,049 / 463,855.5 / 6.017× | 2,804,672.5 / 451,062.5 / 6.218× | 2,788,613 / 513,610 / 5.429× |
| Jetson AGX Thor | 64K skew one round, 16 | 2,512,693.5 / 430,197 / 5.841× | 2,504,036 / 428,516.5 / 5.843× | 2,513,818.5 / 422,113 / 5.955× | 2,492,841.5 / 469,622.5 / 5.308× |
| M5 Pro | 64K skew one round, 16 | 2,707,104.5 / 518,854.5 / 5.217× | 2,703,499.5 / 549,292 / 4.922× | 2,748,312.5 / 494,916.5 / 5.553× | 2,704,146.5 / 624,521 / 4.330× |
| i9-13900K | 64K skew one round, 63 | 2,802,369.5 / 452,785.5 / 6.189× | 2,787,546 / 471,430 / 5.913× | 2,843,733.5 / 446,973.5 / 6.362× | 2,875,293 / 482,113.5 / 5.964× |
| Jetson AGX Thor | 64K skew one round, 63 | 2,508,703 / 455,539.5 / 5.507× | 2,511,486 / 432,057.5 / 5.813× | 2,507,546 / 427,891.5 / 5.860× | 2,506,240 / 456,322.5 / 5.492× |
| M5 Pro | 64K skew one round, 63 | 2,703,666.5 / 509,437 / 5.307× | 2,707,541.5 / 520,187.5 / 5.205× | 2,745,813 / 479,875.5 / 5.722× | 2,695,604.5 / 543,458 / 4.960× |
| i9-13900K | 64K skew one round, 111 | 2,727,422.5 / 453,223 / 6.018× | 2,731,279.5 / 461,793 / 5.915× | 2,737,238.5 / 439,693 / 6.225× | 2,718,550 / 467,781.5 / 5.812× |
| Jetson AGX Thor | 64K skew one round, 111 | 2,515,915.5 / 503,067.5 / 5.001× | 2,519,398 / 438,955.5 / 5.740× | 2,516,013.5 / 434,650.5 / 5.789× | 2,515,309.5 / 458,599.5 / 5.485× |
| M5 Pro | 64K skew one round, 111 | 2,704,541.5 / 508,833.5 / 5.315× | 2,704,541.5 / 510,916.5 / 5.294× | 2,754,083.5 / 477,167 / 5.772× | 2,706,562.5 / 535,958.5 / 5.050× |
| i9-13900K | 64K skew on demand, 16 | 2,491,421 / 438,330 / 5.684× | 2,505,663.5 / 440,348 / 5.690× | 2,504,942.5 / 443,679.5 / 5.646× | 2,502,320.5 / 478,922.5 / 5.225× |
| Jetson AGX Thor | 64K skew on demand, 16 | 2,497,449 / 432,030 / 5.781× | 2,500,851.5 / 427,506 / 5.850× | 2,512,555.5 / 440,557.5 / 5.703× | 2,514,518 / 466,752 / 5.387× |
| M5 Pro | 64K skew on demand, 16 | 2,706,541.5 / 577,562.5 / 4.686× | 2,707,917 / 562,417 / 4.815× | 2,704,687.5 / 606,146 / 4.462× | 2,702,500 / 634,917 / 4.256× |

For the resident scan with 128 chunks per lane, the faster competitor
took 2.27×, 3.58×, and 2.54× the parz parallel time on i9, Thor, and
M5 Pro, respectively, by the ratio of medians. Parz also led both
engines in the scoped scan at the same granularity on all three hosts.

OpenMP still leads the eager 16-chunk skewed round on both Linux
hosts. On M5 Pro the qualified sample favored OpenMP and the repeat
measured 508.271 µs for parz and 509.063 µs for OpenMP. Rayon still
leads the i9 64K scan after 1 ms idle. Its repeat took 13,944 ns
compared with 17,038.5 ns for parz and 23,145.5 ns for OpenMP.
The candidate and the identical-binary control changed by +2.6%
and +2.4% in paired time in that repeat.

## Correctness and small-work gates

Debug and ReleaseSafe passed 156 tests on both Linux hosts and
149 on M5 Pro with seven skips. Root ThreadSanitizer passed 152
tests on both Linux hosts. M5 Pro's ThreadSanitizer process received
SIGSEGV at startup with both the root suite and an empty test.
The single-threaded root suite passed 101 tests with 49 skips. The
WASI and Windows x86-64 GNU ReleaseSafe test artifacts compiled.

The tests repeat ordered reductions and error selection at multiple
widths, including zero workers, active and passive scopes, and both
adaptive startup policies. The range test also verifies complete
coverage of a range ending at the maximum `usize` with an uneven
batch tail.

The 1,000-node tree checksum was `1000`. The candidate's tree medians
are listed as `serial_ns / parallel_ns / speedup`.

- i9-13900K measured 1,333.5 / 1,344.5 / 0.989×.
- Jetson AGX Thor measured 1,352 / 1,379 / 0.993×.
- M5 Pro measured 875 / 916 / 0.957×.

The initial i9 tree gate flagged +6.27% parallel time while serial
time increased by 12.95%. The 18 triplets with identical baseline
and candidate text sections measured −4.1% for the candidate and
−2.6% for the duplicate in paired time. The other
i9 ordinary cases and all Thor ordinary cases cleared the gate.

## Replay

Extract the experiment archive in a directory with copies of these
two source revisions named `base` and `final`. Build or reuse the
same native kernel and Rayon binaries for all variants on that host.
[Native build instructions](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)

```sh
sh build-native.sh "$ZIG" base base-bin "$NATIVE_OBJECT" "$RAYON" "$CPUS"
sh qualify.sh "$ZIG" "$PWD/base-bin" "$NATIVE_OBJECT" "$RAYON" "$CPUS"
```

Pass an empty CPU list on macOS. Set `PARZ_OPENMP_LIB_DIR` when libomp
is outside the default Homebrew location. Generate the screening
variants with `make-variants.py` and then `make-stripes.py`.
For the macOS repeat, copy `final` to `single_default` and apply
`patches/single-default.patch` to that copy before running
`recheck.sh` with the same arguments as `qualify.sh`.

- [i9-13900K raw results and gates](i9.json.gz)
- [Jetson AGX Thor raw results and gates](thor.json.gz)
- [M5 Pro raw results and gates](macos.json.gz)
