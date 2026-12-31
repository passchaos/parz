#!/bin/sh
set -eu
zig=$1
base=$2
obj=$3
rayon=$4
cpus=$5
sh build-native.sh "$zig" final "$base" "$obj" "$rayon" "$cpus"
python3 compare-adaptive.py final "$base" ./final-bin "$rayon" qualification --trials 20 --control --cpus "$cpus" \
    --case scan-4k-gap-1:1:1:adaptive:on_demand \
    --case scan-64k-gap-1:1:1:adaptive:on_demand \
    --case scan-64k-gap-1:8:1:adaptive:on_demand \
    --case scan-64k-hot:0:512:adaptive:on_demand \
    --case scan-4k-hot:1:128:adaptive:on_demand \
    --case scan-4k-hot:1:128:active:eager \
    --case scan-64k-hot:1:24:active:eager \
    --case scan-64k-hot:8:128:active:eager
python3 compare-adaptive.py final "$base" ./final-bin "$rayon" long-gap --trials 8 --control --cpus "$cpus" \
    --case scan-64k-gap:1:1:adaptive:on_demand
