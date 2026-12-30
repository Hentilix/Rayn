#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
root=$PWD
r=$root/build/rayn2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
unset RAYN_RT_PATH RAYN_UNSET
export LC_ALL=C
mkdir "$tmp/bin"
ln -s "$(command -v ld.lld)" "$tmp/bin/ld.lld"
src=tests/stage0/pass/mini_compiler_smoke.rn
PATH="$tmp/bin" "$r" build "$src" -o "$tmp/smoke" --tier0 --emit-obj "$tmp/smoke.o"
readelf -h "$tmp/smoke.o" >"$tmp/header"
grep -q ELF64 "$tmp/header"
grep -q 'REL (Relocatable file)' "$tmp/header"
grep -q 'Advanced Micro Devices X86-64' "$tmp/header"
readelf -SW "$tmp/smoke.o" >"$tmp/sections"
grep -q 'There are 8 section headers' "$tmp/sections"
for name in text rodata rela.text symtab strtab shstrtab note.GNU-stack; do
    grep -Fq " .$name " "$tmp/sections"
done
readelf -rW "$tmp/smoke.o" | awk '
/R_X86_64_/ {
    if ($3=="R_X86_64_PC32" && $5==".rodata") data++
    else if ($3=="R_X86_64_PLT32" && $5~/^rn_/ && $6=="-" && $7=="4") calls++
    else exit 1
}
END { if (!data || !calls) exit 1 }'
objdump -d "$tmp/smoke.o" >/dev/null
readelf -lW "$tmp/smoke" | grep -Eq 'GNU_STACK .* RW '
"$tmp/smoke"
echo 'PASS ELF64, relocations, non-executable stack and ld.lld-only build'

# Only the real linker is visible for both generations.
cp build/rayn_rt.o "$tmp/"
compiler=$r
for out in "$tmp/rayn_t0" "$tmp/rayn_t0_2"; do
    PATH="$tmp/bin" RAYN_RT_PATH="$tmp/rayn_rt.o" "$compiler" build compiler/main.rn \
        -o "$out" --tier0 --emit-obj "$out.o"
    compiler=$out
done
cmp "$tmp/rayn_t0.o" "$tmp/rayn_t0_2.o"
cmp "$tmp/rayn_t0" "$tmp/rayn_t0_2"
RAYN_RT_PATH="$tmp/rayn_rt.o" "$tmp/rayn_t0" build compiler/main.rn \
    -o "$tmp/rayn_t0_llvm" --emit-llvm "$tmp/rayn_t0.ll"
cmp build/rayn2.ll "$tmp/rayn_t0.ll"
echo 'PASS Tier 0 object, executable and LLVM IR fixed points'
RAYN_BIN="$tmp/rayn_t0" sh bootstrap/test_stage0.sh

cd "$tmp"
cp "$root/tests/stage0/pass/control_flow.rn" input.rn
reject() {
    expected=$1
    message=$2
    shift 2
    status=0
    RAYN_RT_PATH="$tmp/rayn_rt.o" "$r" "$@" 2>err || status=$?
    test "$status" = "$expected" && grep -Fq "$message" err || {
        echo "unexpected status $status or diagnostic for $*" >&2
        cat err >&2
        exit 1
    }
}
usage() { reject 2 'usage:' build input.rn -o out "$@"; }
usage --tier0 --release
usage --tier0 --emit-llvm x
usage --release --emit-obj x
usage --emit-llvm x --emit-obj y
usage --tier0 --tier0
usage --release --release
usage --emit-obj x --emit-obj y
usage --emit-obj
usage --emit-obj --tier0
usage --unknown
reject 2 'usage:' check input.rn --tier0
reject 2 'usage:' run --release input.rn --tier0
reject 2 'usage:' run input.rn --emit-obj x
reject 1 'cannot write output: empty path' build input.rn -o out --emit-obj ""
reject 1 'overwrite input' build input.rn -o out --emit-obj ./input.rn
ln rayn_rt.o hard.o
reject 1 'overwrite runtime' build input.rn -o out --emit-obj hard.o
ln -s out dangling.o
usage --emit-obj dangling.o
usage --emit-obj ./out
test ! -e out
test -L dangling.o
cmp input.rn "$root/tests/stage0/pass/control_flow.rn"
cmp hard.o "$root/build/rayn_rt.o"
PATH="$tmp/bin" "$r" build input.rn -o exe --emit-obj obj
PATH="$tmp/bin" "$r" build --tier0 input.rn -o exe2 --emit-obj obj2
cmp obj obj2
cmp exe exe2
echo 'PASS CLI conflicts, aliases, output protection and cross-PID determinism'

# A bare @path must reach each driver as a literal filename.
mkdir response
(
    cd response
    cp ../input.rn input.rn
    echo input.rn >out
    for tier in tier0 release; do
        "$r" build input.rn "--$tier" -o @out
        cmp input.rn ../input.rn
        ./@out
        rm @out
    done
    echo 'fn main() { println("old") }' >old.rn
    "$r" build old.rn -o old --emit-obj old.o
    echo old.o >obj
    "$r" build input.rn -o fresh --emit-obj @obj
    cmp @obj ../obj
    cmp fresh ../exe
    ./fresh
)
echo 'PASS literal @out preserves source and @obj links the emitted object'

# Exercise the hidden return pointer, stack words and mut alias in one call.
cat >abi.rn <<'RN'
struct Pair { x: i64, y: i64 }
fn update(a: i64, b: i64, c: i64, d: i64, e: i64, prev: Pair, mut p: Pair, last: u8) -> Pair {
    p.x += e
    return Pair { x: a + b * c + d + p.y, y: prev.x + p.x + i64.from(last >> b'\x01') }
}
fn main() {
    var p = Pair { x: 10, y: 20 }
    p = update(1, 2, 3, 4, 5, p, mut p, b'\xff')
    assert(p.x == 31 && p.y == 152, "stack arguments")
    println(i64_to_str(p.y))
    eprintln(args_get(1))
}
RN
PATH="$tmp/bin" "$r" run --tier0 abi.rn -- --release >out0 2>err0
"$r" run abi.rn --release -- --release >out1 2>err1
cmp out0 out1
cmp err0 err1
test "$(cat out0)" = 152
test "$(cat err0)" = --release

touch file other
ln file hard
ln -s file soft
ln -s loop loop
export RAYN_SET=value
count=0
for src in "$root"/tests/stage0/pass/*.rn "$root"/tests/stage0/runtime_fail/*.rn \
        "$root"/tests/stage1/bounds.rn "$root"/tests/stage1/aggregate.rn \
        "$root"/tests/stage1/os.rn "$root"/tests/stage1/diamond/main.rn abi.rn; do
    case "$src" in */multi_mod_lib.rn) continue ;; esac
    echo "Comparing $src"
    case "$src" in */runtime_fail/*) expected=1 ;; *) expected=0 ;; esac
    for tier in tier0 release; do
        "$r" build "--$tier" "$src" -o program
        status=0
        printf 'stdin\n' | timeout 10 ./program foo bar >"$tier.out" 2>"$tier.err" || status=$?
        echo "$status" >"$tier.status"
    done
    cmp tier0.status release.status
    cmp tier0.out release.out
    cmp tier0.err release.err
    test "$(cat tier0.status)" = "$expected" || { cat tier0.err >&2; exit 1; }
    count=$((count + 1))
done
echo "PASS $count programs with identical stdout, stderr and exit status"

# Amortize process startup, parsing and checking over 100 real objgen calls.
# Compare each result with the CLI artifact, so this is an upper bound.
cp -R "$root/compiler" bench
cat >bench/emit.rn <<'RN'
use ast.{Program}
use parser.{load_module}
use checker.{check_program}
use x64_backend.{objgen}

fn main() {
    var p = Program.new()
    load_module(mut p, ".", "input.rn", -1)
    check_program(mut p)
    let expected = read_file("obj")
    for i in 0..100 { assert(objgen(mut p) == expected, "object mismatch") }
}
RN
"$r" build bench/emit.rn --release -o emit
measure() {
    name=$1
    divisor=$2
    shift 2
    : >samples
    for sample in 1 2 3 4 5; do
        start=$(date +%s%N)
        "$@"
        elapsed=$(( $(date +%s%N) - start ))
        echo "$elapsed" >>samples
    done
    median=$(sort -n samples | sed -n '3p')
    awk -v name="$name" -v n="$divisor" -v m="$median" 'NR==1 {
        printf "%-24s first %.3f ms   median(5) %.3f ms\n", name, $1/n/1e6, m/n/1e6
    }' samples
}
measure 'control_flow objgen x100 (per object)' 100 ./emit
emit_ns=$((median / 100))
for tier in tier0 release; do
    measure "control_flow $tier build" 1 "$r" build input.rn "--$tier" -o program
    build_ns=$median
    measure "control_flow $tier run" 1 "$r" run "--$tier" input.rn
    run_ns=$median
    measure "compiler $tier build" 1 "$r" build "$root/compiler/main.rn" "--$tier" -o compiler-bin
    if [ "$tier" = tier0 ]; then
        fast_build=$build_ns
        fast_run=$run_ns
        fast_compiler=$median
    fi
done
awk -v a="$fast_compiler" -v b="$median" 'BEGIN { printf "Compiler median speedup %.2fx\n", b/a }'
test "$emit_ns" -lt "${RAYN_TIER0_MAX_EMIT_NS:-10000000}"
test "$fast_build" -lt "$build_ns"
test "$fast_run" -lt "$run_ns"
test "$fast_compiler" -lt "${RAYN_TIER0_MAX_COMPILER_NS:-1000000000}"
test "$((fast_compiler * ${RAYN_TIER0_MIN_SPEEDUP:-10}))" -le "$median"
