#!/bin/sh
set -eu
zig=$1
base=$2
obj=$3
rayon=$4
cpus=$5
sh build-native.sh "$zig" final "$base" "$obj" "$rayon" "$cpus"
python3 compare.py final "$base" ./final-bin "$rayon" qualified --trials 20 --control --cpus "$cpus" \
    --case scan-4k-hot:1:128:active:eager \
    --case scan-64k-hot:1:24:active:eager \
    --case scan-64k-hot:1:512:active:eager \
    --case scan-64k-hot:8:24:active:eager \
    --case scan-64k-hot:8:128:active:eager \
    --case scan-64k-hot:0:512:active:eager \
    --case scan-4k-gap-1:1:1:adaptive:on_demand \
    --case scan-64k-gap-1:1:1:adaptive:on_demand \
    --case scan-64k-gap-1:8:1:adaptive:on_demand \
    --case scan-64k-hot:0:512:adaptive:on_demand
python3 compare.py final "$base" ./final-bin "$rayon" extended --trials 8 --control --cpus "$cpus" \
    --case skew-64k:1:1:active:eager \
    --case compute-1m:1:1:active:eager \
    --case scan-16m:0:1:active:eager
