#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != --verify ]; }; then
    echo "usage: sh bootstrap/bootstrap.sh [--verify]" >&2
    exit 2
fi

mkdir -p build
flags="-std=c11 -O2 -Wall -Wextra -Werror -D_POSIX_C_SOURCE=200809L"
test "$(wc -l < runtime/rayn_rt.c)" -le 250
clang $flags bootstrap/rayn0.c -o build/rayn0
clang $flags -c runtime/rayn_rt.c -o build/rayn_rt.o
clang --target=wasm32-unknown-unknown -std=c11 -O2 -ffreestanding -mbulk-memory -Wall -Wextra -Werror -c runtime/rayn_rt_wasm.c -o build/rayn_rt_wasm.o
unset RAYN_RT_PATH
build/rayn0 build compiler/main.rn -o build/rayn1
build/rayn1 build compiler/main.rn -o build/rayn2 --emit-llvm build/rayn2.ll
build/rayn2 build compiler/main.rn -o build/rayn3 --emit-llvm build/rayn3.ll
cmp build/rayn2.ll build/rayn3.ll
cmp build/rayn2 build/rayn3
for stage in 2 3; do
    ir=$(sha256sum "build/rayn$stage.ll")
    bin=$(sha256sum "build/rayn$stage")
    echo "STAGE${stage}_IR_SHA256=${ir%% *}"
    echo "STAGE${stage}_SHA256=${bin%% *}"
done
echo "STAGE2_SHA256 == STAGE3_SHA256"

if [ "${1:-}" = --verify ]; then
    RAYN_BIN=build/rayn2 sh bootstrap/test_stage0.sh
    sh tests/stage1/test_stage1.sh
fi
