# Reproduce the scoped dispatch measurements

Use Zig 0.16.0 ReleaseFast. Linux also needs GCC with libgomp, Python 3,
and `taskset`. Select one logical CPU per physical core. The archived runs
use `2,4,6,8,10,12` on x86_64 and `2,3,4,5,6,7` on aarch64. On macOS pass an
empty CPU list and set `PARZ_LIBOMP_PREFIX` to the LLVM libomp installation
when Homebrew is unavailable.

## Shared C kernel and persistent OpenMP

Run these commands from the parz repository. Set `zig_binary` to the native
Zig executable and `cpus` to one of the CPU lists above or an empty string.

```sh
parz_repo=$PWD
fixture=$parz_repo/docs/validation/2026-12-31-team-latency/fixtures
measurement=$(mktemp -d)
mkdir "$measurement/team-fixture"
cd "$measurement/team-fixture"
cp "$parz_repo/bench/compare/flat.zig" "$parz_repo/bench/compare/flat_omp.c" .
patch -p1 < "$fixture/flat.patch"
sh "$fixture/build-team.sh" "$zig_binary" final "$parz_repo"
python3 "$fixture/compare-team.py" "$cpus" final
python3 "$fixture/compare-team.py" "$cpus" final-adaptive
```

The fixture can set the width of a scope separately from the width of one
call. It validates placement and every result and alternates process order
and the earlier serial invocation within each pair. The publication trials
use the following build names and benchmark modes.

| Mode | Build names |
|---|---|
| `width` | `admission` from `admission-v2`, `participation` |
| `select` | `admission`, `participation`, `select` from `participation-select` |
| `park` | `participation`, `adaptive` |
| `assist` | `participation`, `select`, `assist` from `adaptive-assist` |
| `arm-spin` | `final`, `spin` from `spin-candidate` |
| `final-ab` | `capacity` from `2292256`, `final` |
| `hot-fast`, `hot-64k` | `capacity`, `final`, `hot` from `hot-candidate` |

The patches in [trials](../trials/) record the sources of the candidates.
Apply the admission patches to `7f1b50d`, and apply both participation
patches independently to `admission-v2`. The adaptive polling patch
applies to `participation`. The caller-assist patch applies to
`participation-select`. The spin-count trial changes only the final source.
The outlined publication patch also applies to the final source. On macOS
set `PARZ_SCOPE_QOS=utility` for the QoS control and pass `21` as the
number of process rounds to `compare-team.py`.

## Busy admission and ordinary pool

Export `7f1b50d` to a separate directory for the baseline. Put
`admission_probe.zig` and `admission_pairs.py` in a temporary directory
and build `base-probe` and `admission-probe` there. Use the baseline and
candidate `src/root.zig` respectively.

```sh
"$zig_binary" build-exe -OReleaseFast --dep parz -Mroot=admission_probe.zig \
    -OReleaseFast "-Mparz=$source/src/root.zig" "-femit-bin=$binary"
python3 admission_pairs.py "$cpus"
```

On Linux use the repository's fixed-CPU gate with
`--only tree-1k,micro,first-scan,flat-1m --rounds 9`, and run the same gate
with `--negative-control` to compare binaries from identical source.
On macOS build `bench/tree_sum.zig` against each revision as `tree-base`
and `tree-final`, and run `tree-pairs.py`.

## Veyra

Use the source revision and dispatch patch from the
[Veyra fixture](../../2026-12-31-openmp/veyra/README.md). Create
`veyra-fixture` beside `team-fixture` and place Veyra's patched source
and the fixture's `openmp.c` there. Copy `parz_probe.zig` to `src/` and apply
`veyra.patch` from this directory. Build from `veyra-fixture`.

```sh
sh "$fixture/build-veyra.sh" "$zig_binary" baseline "$baseline_source"
sh "$fixture/build-veyra.sh" "$zig_binary" final "$parz_repo"
python3 "$fixture/compare-veyra.py" "$cpus"
```

The fixture compares the forward output, adjoint output, and both
correction buffers byte for byte. Every measured pair checks the hash.
The 5 ms case measures one forward and adjoint pair after each gap.
