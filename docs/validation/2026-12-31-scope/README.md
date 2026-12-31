# Short parallel scopes against OpenMP and Rayon

This measures entry, execution, and exit on warm thread pools. The parz
scheduler baseline is `9218c5e`. Each timed batch verifies every round
against the same C kernel's serial checksum. Thread creation and the
inter-batch sleep are outside the timer. The [runner](../../../bench/compare/README.md#same-kernel-openmp-and-rayon-comparison)
describes each engine's batching semantics.

Linux uses GCC 13.3 libgomp and pins the six lanes to CPUs
`2,4,6,8,10,12` on i9 and `2,3,4,5,6,7` on Jetson. macOS uses
LLVM 19.1.5 libomp and system placement. Rayon 1.12.0 runs with its
runtime-default waiting policy. Hot rows use parz and OpenMP active
waiting. Gap rows wait 1 ms between batches and compare adaptive parz
with passive OpenMP. Each row has nine interleaved process runs of
eleven alternating serial and parallel samples per engine. The
checksums for 4K and 64K are 8386560 and 2147450880.

Each timing cell gives `serial_ns / parallel_ns / speedup` for a whole
batch. The raw reports retain p90, idle CPU time and the ordinary pool,
separate OpenMP parallel regions, and external Rayon install controls.

| Device | 64K case | parz team | One OpenMP region | Rayon with caller |
|---|---|---:|---:|---:|
| i9-13900K | hot, 1 rounds | 5,767 / 10,295 / 0.56× | 5,758 / 1,882 / 3.06× | 5,748 / 2,804 / 2.05× |
| i9-13900K | hot, 8 rounds | 38,502 / 19,851 / 1.94× | 39,233 / 13,009 / 3.02× | 38,061 / 19,855 / 1.92× |
| i9-13900K | gap, 1 rounds | 9,776 / 25,339 / 0.39× | 10,418 / 21,583 / 0.48× | 10,283 / 12,931 / 0.80× |
| i9-13900K | gap, 8 rounds | 49,497 / 46,711 / 1.06× | 48,775 / 90,877 / 0.54× | 49,395 / 35,194 / 1.40× |
| Jetson AGX Thor | hot, 1 rounds | 25,490 / 30,147 / 0.85× | 25,723 / 6,299 / 4.08× | 25,484 / 8,625 / 2.95× |
| Jetson AGX Thor | hot, 8 rounds | 203,972 / 64,821 / 3.15× | 206,720 / 47,658 / 4.34× | 205,875 / 67,029 / 3.07× |
| Jetson AGX Thor | gap, 1 rounds | 29,047 / 30,500 / 0.95× | 29,888 / 20,500 / 1.46× | 29,768 / 18,584 / 1.60× |
| Jetson AGX Thor | gap, 8 rounds | 213,980 / 65,148 / 3.28× | 224,823 / 198,351 / 1.13× | 212,879 / 77,287 / 2.75× |
| M5 Pro | hot, 1 rounds | 3,746 / 17,449 / 0.21× | 3,897 / 1,677 / 2.32× | 3,701 / 2,781 / 1.33× |
| M5 Pro | hot, 8 rounds | 30,847 / 28,616 / 1.08× | 31,149 / 16,130 / 1.93× | 30,876 / 40,378 / 0.76× |
| M5 Pro | gap, 1 rounds | 10,625 / 92,708 / 0.11× | 11,417 / 60,417 / 0.19× | 10,334 / 34,542 / 0.30× |
| M5 Pro | gap, 8 rounds | 72,625 / 354,416 / 0.20× | 73,875 / 575,625 / 0.13× | 71,625 / 130,417 / 0.55× |

The active parz team takes more time to enter and exit across these
short hot batches than the better of the two competing engines. The
resident team measurements in the
[previous report](../2026-12-31-openmp-rayon/) time individual rounds
after admission and show a different ordering. The 1 ms gaps also
expose variability in wake-up costs and differ from hot batches in
idle CPU time.

- [Linux x86-64 samples](i9.json.gz)
- [Linux AArch64 samples](thor.json.gz)
- [macOS arm64 samples](macos.json.gz)
