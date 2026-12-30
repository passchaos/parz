#!/bin/sh
set -eu
zig=$1
name=$2
core=$3
if [ "$(uname -s)" = Darwin ]
then
    libomp=${PARZ_LIBOMP_PREFIX:-$(brew --prefix libomp)}
    if [ ! -f openmp.o ]; then
        clang -O3 -mcpu=native -Xclang -fopenmp -I"$libomp/include" -c openmp.c -o openmp.o
    fi
    set -- "-L$libomp/lib" -lomp "-rpath" "$libomp/lib"
else
    if [ ! -f openmp.o ]; then gcc -O3 -march=native -fopenmp -c openmp.c -o openmp.o; fi
    set -- "-L$(dirname "$(gcc -print-file-name=libgomp.so)")" -lgomp
fi
"$zig" build-exe -lc -OReleaseFast --dep parz -Mroot=src/parz_probe.zig -OReleaseFast "-Mparz=$core/src/root.zig" openmp.o ../team-fixture/flat_omp.o "$@" "-femit-bin=$name-veyra"
