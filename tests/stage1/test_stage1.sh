#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
root=$PWD
tests=$root/tests/stage1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp build/rayn2 build/rayn_rt.o "$tmp/"
cp -R compiler "$tmp/"
cd "$tmp"
unset RAYN_RT_PATH RAYN_UNSET
strings ./rayn2 >symbols
if grep -Fq rayn0 symbols; then exit 1; fi
PATH=/nonexistent ./rayn2 check compiler/main.rn
./rayn2 build compiler/main.rn -o isolated --emit-llvm isolated.ll
cmp "$root/build/rayn2.ll" isolated.ll
cmp ./rayn2 isolated
test "$(head -n 1 isolated.ll)" = 'source_filename = "rayn"'
echo "PASS isolated bootstrap"

# Observe the live artifact before delegating to the real driver.
export REAL_CLANG=$(command -v clang)
export REAL_LLD=$(command -v ld.lld)
mkdir tools
cat > tools/clang <<'EOF'
#!/bin/sh
set -eu
touch clang-called
test "$driver" = clang
dir=${4%/*}
test "$4" = "$dir/program.ll"
printf '%s\n' "$dir" >artifact-dir
stat -c %a "$dir" >artifact-mode
exec "$REAL_CLANG" "$@"
EOF
cat > tools/ld.lld <<'EOF'
#!/bin/sh
set -eu
if [ "$driver" = ld.lld ]; then
    for arg do
        case "$arg" in
            /tmp/rayn_??????/program.o)
                test -s "$arg"
                dir=${arg%/*}
                printf '%s\n' "$dir" >artifact-dir
                stat -c %a "$dir" >artifact-mode
                ;;
        esac
    done
fi
exec "$REAL_LLD" "$@"
EOF
chmod +x tools/clang tools/ld.lld
check_cleanup() {
    dir=$(cat artifact-dir)
    case "$dir" in /tmp/rayn_??????) ;; *) echo "unexpected artifact directory: $dir" >&2; exit 1 ;; esac
    test "$(cat artifact-mode)" = 700
    test ! -e "$dir"
    rm artifact-dir artifact-mode
}

export PATH="$tmp/tools:$PATH"
run_suite() (
./isolated build $tier "$tests/bounds.rn" -o binA
check_cleanup
./isolated build $tier "$tests/bounds.rn" -o binB
check_cleanup
cmp binA binB
timeout 5 ./binA
echo "PASS cross-PID determinism, i64 bounds and Vec[Unit]"

echo 'fn main() { println(i64_to_str(-9223372036854775808 / -1)) }' >overflow.rn
./rayn2 build overflow.rn $tier -o overflow
check_cleanup
status=0
./overflow 2>err || status=$?
test "$status" = 1
grep -Fxq 'division overflow' err
echo "PASS signed division overflow"

cat >extra.rn <<'EOF'
fn main() -> i64 {
    assert(write_file(args_get(0) + ".extra", "child"), "write child file")
    println(args_get(0))
    37
}
EOF
status=0
./rayn2 run $tier extra.rn >run-path 2>err || status=$?
bin=$(cat run-path)
case "$bin" in /tmp/rayn_??????/*) ;; *) exit 1 ;; esac
test ! -e "$bin"
test "$(cat artifact-dir)" = "${bin%/*}"
test "$(cat "$bin.extra")" = child
rm "$bin.extra"
rmdir "${bin%/*}"
check_cleanup
test "$status" = 37
echo "PASS run preserves child file and exit code"

status=0
./rayn2 check "" 2>err || status=$?
test "$status" = 1
grep -Fq ':1:1: error:' err
status=0
RAYN_RT_PATH='' ./rayn2 build $tier "$tests/bounds.rn" -o invalid 2>err || status=$?
test "$status" = 1
test ! -e invalid
check_cleanup
echo "PASS empty input, empty runtime path and failed link cleanup"

check_output_error() {
    expected=$1
    shift
    status=0
    ./rayn2 build $tier "$tests/bounds.rn" "$@" 2>err || status=$?
    test "$status" = "$expected"
    if [ "$expected" = 1 ]; then
        grep -Fq 'cannot write' err
    else
        grep -Fq 'usage:' err
    fi
}
printf 'preserve\n' >a.out
check_output_error 1 -o out --emit-llvm ""
check_output_error 1 -o ""
check_output_error 2 -o
check_output_error 2 -o out --emit-llvm
check_output_error 2 -o "" -o out
check_output_error 2 -o out --emit-llvm "" --emit-llvm out.ll
test "$(cat a.out)" = preserve
test ! -e out
test ! -e out.ll
echo "PASS empty, missing and duplicate output arguments"

./rayn2 run $tier "$tests/aggregate.rn"
check_cleanup
echo "PASS aggregate and return value snapshots"

reject() {
    status=0
    ./rayn2 check bad.rn 2>err || status=$?
    test "$status" = 1
    grep -Fq "$1" err
}
printf 'fn main() { let x = 9223372036854775808 }\n' >bad.rn
reject 'invalid i64 literal'
printf 'fn main() { let x = 0x8000000000000000 }\n' >bad.rn
reject 'invalid i64 literal'
printf 'fn main() {} //\000\n' >bad.rn
reject 'NUL in source'
echo "PASS invalid literals and source NUL"

mkdir sub
ln -s ../rayn2 sub/compiler
sub/compiler run $tier "$tests/diamond/main.rn"
check_cleanup
echo "PASS diamond imports, symlinked compiler and cleanup"

touch file other
ln file hard
ln -s file soft
ln -s loop loop
RAYN_SET=value ./rayn2 run $tier "$tests/os.rn"
check_cleanup
echo "PASS OS primitives"
)

for driver in ld.lld clang; do
    export driver
    tier=
    if [ "$driver" = clang ]; then tier=--release; fi
    echo "Testing $driver"
    mkdir "$driver"
    cp rayn2 isolated rayn_rt.o "$driver/"
    cd "$driver"
    run_suite
    if [ "$driver" = clang ]; then test -e clang-called; else test ! -e clang-called; fi
    cd "$tmp"
done
