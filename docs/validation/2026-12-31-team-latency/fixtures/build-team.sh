#!/bin/sh
set -eu
zig=$1
name=$2
core=$3
if [ "$(uname -s)" = Darwin ]
then
    libomp=${PARZ_LIBOMP_PREFIX:-$(brew --prefix libomp)}
    if [ ! -f flat_omp.o ]; then
        clang -O3 -mcpu=native -Xclang -fopenmp -I"$libomp/include" -c flat_omp.c -o flat_omp.o
    fi
    set -- "-L$libomp/lib" -lomp "-rpath" "$libomp/lib"
else
    if [ ! -f flat_omp.o ]; then gcc -O3 -march=native -fopenmp -c flat_omp.c -o flat_omp.o; fi
    set -- "-L$(dirname "$(gcc -print-file-name=libgomp.so)")" -lgomp
fi
"$zig" build-exe -lc -OReleaseFast --dep parz -Mroot=flat.zig -OReleaseFast "-Mparz=$core/src/root.zig" flat_omp.o "$@" "-femit-bin=$name-compare"
