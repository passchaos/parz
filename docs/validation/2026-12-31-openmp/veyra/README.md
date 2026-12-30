# Veyra block sparse product comparison

The fixture uses Veyra `aa7d593e808255b38c8cd24687c963057199f844` and its
`ComplexF32BsrLeastSquaresPlan`. One iteration runs the forward product and
then its adjoint with the forward output and correction. The fixture compares
both products and both correction buffers byte for byte before timing. It
checks their combined hash after each timed sample.

The dispatch patch applies to a temporary copy of Veyra. It adds two benchmark
modes to the existing thread-pool wrapper and preserves the Veyra lane
callback and product kernels. Ordinary pool mode uses Veyra's existing parz
dispatch. Team mode holds a parz scope across the samples. OpenMP dispatches
the same job indices with an active static `parallel for`.

From the parz repo, with a Veyra checkout next to it and a native GCC/libgomp
installation, run the following. Select CPUs from one physical core per lane.

```sh
parz_repo=$PWD
fixture=$parz_repo/docs/validation/2026-12-31-openmp/veyra
work=$(mktemp -d)
git -C ../veyra archive aa7d593e808255b38c8cd24687c963057199f844 src \
    | tar -x -C "$work"
cd "$work"
patch -p1 < "$fixture/dispatch.patch"
cp "$fixture/parz_probe.zig" src/
gcc -O3 -march=native -fopenmp -c "$fixture/openmp.c" -o openmp.o
gcc -O3 -march=native -fopenmp -c "$parz_repo/bench/compare/flat_omp.c" -o flat_omp.o
zig build-exe -lc -OReleaseFast --dep parz -Mroot=src/parz_probe.zig \
    -OReleaseFast "-Mparz=$parz_repo/src/root.zig" openmp.o flat_omp.o \
    "-L$(dirname "$(gcc -print-file-name=libgomp.so)")" -lgomp -femit-bin=veyra-compare
python3 "$fixture/run.py" ./veyra-compare results --cpus 2,4,6,8,10,12
```

On macOS use Clang/libomp with the options in the
[flat comparison guide](../../../../bench/compare/README.md#same-kernel-openmp-comparison)
and omit `--cpus` when running the benchmark.
