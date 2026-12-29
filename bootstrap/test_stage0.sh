#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
flags="-std=c11 -O2 -Wall -Wextra -Werror -D_POSIX_C_SOURCE=200809L"
if [ -z "${RAYN_BIN:-}" ]; then
    clang $flags bootstrap/rayn0.c -o build/rayn0
    RAYN_BIN=$PWD/build/rayn0
fi
case "$RAYN_BIN" in
    /*) r=$RAYN_BIN ;;
    *) r=$PWD/$RAYN_BIN ;;
esac
clang $flags -c runtime/rayn_rt.c -o build/rayn_rt.o
test "$(wc -l < runtime/rayn_rt.c)" -le 250

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tests=$PWD/tests/stage0
cd "$tmp"
for src in "$tests"/pass/*.rn; do
    case "$src" in
        */multi_mod_lib.rn) continue ;; # imported by multi_mod_main
    esac
    PATH=/nonexistent "$r" check "$src"
    printf 'stdin\n' | timeout 10 "$r" run "$src" -- foo bar
    echo "PASS $(basename "$src")"
done
for src in "$tests"/fail/*.rn "$tests"/runtime_fail/*.rn; do
    expected=$(sed -n '1s|^// EXPECT_ERROR: ||p' "$src")
    test -n "$expected"
    status=0
    case "$src" in
        */runtime_fail/*)
            "$r" build "$src" -o panic
            timeout 5 ./panic 2>err || status=$?
            ;;
        *)
            "$r" check "$src" 2>err || status=$?
            sed -nE 's/^.+:[0-9]+:[0-9]+: error: //p' err >message
            grep -Fq "$expected" message || { cat err >&2; exit 1; }
            ;;
    esac
    if [ "$status" != 1 ] || ! grep -Fq "$expected" err; then
        echo "$src: expected 1 and '$expected', got $status" >&2
        cat err >&2
        exit 1
    fi
    echo "PASS $(basename "$src")"
done

cat > cli.rn <<'EOF'
fn main() -> i64 {
    print("arg=")
    println(args_get(1))
    eprintln(i64_to_str(-9))
    assert(write_file("run-path", args_get(0)), "record executable path")
    return 37
}
EOF
status=0
"$r" run cli.rn -- 'x ; $PATH' >stdout 2>err &
pid=$!
wait "$pid" || status=$?
test "$status" = 37
test "$(cat stdout)" = 'arg=x ; $PATH'
test "$(cat err)" = -9
run_path=$(cat run-path)
test ! -e "$run_path"
case "$run_path" in
    "/tmp/rayn0_run_$pid") ;;
    /tmp/rayn_??????/*) test ! -e "${run_path%/*}" ;;
    *) echo "unexpected run path: $run_path" >&2; exit 1 ;;
esac
status=0
"$r" check cli.rn -o unused 2>err || status=$?
test "$status" = 2
grep -q 'usage:' err
cp cli.rn original
status=0
"$r" build cli.rn -o program --emit-llvm ./cli.rn 2>err || status=$?
test "$status" = 1
grep -q 'overwrite input' err
cmp cli.rn original
echo "PASS CLI"

rt=$(dirname "$r")/rayn_rt.o
cp "$rt" copy.o
ln copy.o alias.o
for flag in ir bin; do
    status=0
    if [ "$flag" = ir ]; then
        RAYN_RT_PATH=copy.o "$r" build cli.rn -o program --emit-llvm copy.o 2>err || status=$?
    else
        RAYN_RT_PATH=copy.o "$r" build cli.rn -o alias.o 2>err || status=$?
    fi
    test "$status" = 1
    grep -q 'overwrite runtime' err
    cmp "$rt" copy.o
    cmp "$rt" alias.o
    echo "PASS runtime collision ($flag)"
done
mkdir sub
ln -s . parent
for path in ./same.ll sub/../same.ll parent/same.ll; do
    status=0
    "$r" build cli.rn -o same.ll --emit-llvm "$path" 2>err || status=$?
    test "$status" = 2
    grep -q 'usage:' err
    test ! -e same.ll
done
echo "PASS output aliases"

ln -s out t.ll
ln -s ../t.ll sub/chain.ll
ln -s "$PWD/sub/chain.ll" absolute.ll
ln -s out bin-link
for path in t.ll sub/chain.ll absolute.ll; do
    status=0
    "$r" build cli.rn -o out --emit-llvm "$path" 2>err || status=$?
    test "$status" = 2
    grep -q 'usage:' err
    test -L "$path"
    test ! -e out
done
status=0
"$r" build cli.rn -o bin-link --emit-llvm absolute.ll 2>err || status=$?
test "$status" = 2
test ! -e out
ln -s loop.ll loop.ll
status=0
"$r" build cli.rn -o out --emit-llvm loop.ll 2>err || status=$?
test "$status" = 2
test ! -e out
"$r" build cli.rn -o separate --emit-llvm t.ll
grep -q '^target triple' out
echo "PASS dangling symlinks"

"$r" build "$tests/pass/bottom_operands.rn" -o bottom --emit-llvm bottom.ll
if grep -E 'division by zero|out of bounds| (sdiv|srem|udiv|urem) ' bottom.ll; then
    echo 'unexpected instructions after terminating operand' >&2
    exit 1
fi
echo "PASS terminating operands IR"

"$r" build "$tests/pass/bottom_calls.rn" -o calls --emit-llvm calls.ll
if grep -E 'call void @rn_(println|i64_to_str)\(' calls.ll; then
    echo 'unexpected call after terminating argument' >&2
    exit 1
fi
echo "PASS terminating calls IR"

for n in 1 2; do
    "$r" build "$tests/pass/mini_compiler_smoke.rn" -o "det$n" --emit-llvm "det$n.ll"
done
sha256sum det1.ll det2.ll
cmp det1.ll det2.ll
