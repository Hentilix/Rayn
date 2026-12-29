#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
root=$PWD
compiler=$root/build/rayn2
tests=$root/tests/stage4b
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
unset RAYN_STD_PATH RAYN_RT_PATH
export LC_ALL=C
mkdir "$tmp/bin" "$tmp/ext" "$tmp/pkg"
ln -s "$(command -v ld.lld)" "$tmp/bin/ld.lld"
ln -s "$compiler" "$tmp/rayn"
cp build/rayn2 build/rayn_rt.o "$tmp/pkg/"
cd "$tmp/ext"

reject() {
    expected=$(sed -n '1s|^// EXPECT_ERROR: ||p' "$1")
    rc=0
    "$compiler" check "$1" >"$tmp/out" 2>"$tmp/err" || rc=$?
    message=$(sed -E 's/^.+:[0-9]+:[0-9]+: error: //' "$tmp/err")
    if [ "$rc" != 1 ] || [ -z "$expected" ] || [ "$message" != "$expected" ] || [ -s "$tmp/out" ]; then
        echo "$1 expected status 1 and '$expected', got $rc" >&2
        cat "$tmp/err" >&2
        exit 1
    fi
    echo "PASS $1 ($message)"
}

for src in "$tests"/fail/*.rn; do
    case "$src" in
        */missing_root.rn)
            RAYN_STD_PATH="" reject "$src"
            RAYN_STD_PATH="$tmp/absent" reject "$src"
            RAYN_STD_PATH="$compiler" reject "$src" ;;
        *) reject "$src" ;;
    esac
done

run_case() {
    rc=0
    (ulimit -s 1024 && timeout 30 "$tmp/$1") >"$tmp/$1.out" 2>"$tmp/$1.err" || rc=$?
    echo "$rc" >"$tmp/$1.status"
    if [ "$rc" != 0 ] || [ -s "$tmp/$1.err" ]; then
        echo "$src $1 exited $rc" >&2
        cat "$tmp/$1.err" >&2
        exit 1
    fi
    cmp "$tmp/expected" "$tmp/$1.out"
}

compare() {
    src=$2
    echo "Comparing $src using $1"
    sed -n '1s|^// EXPECT: ||p' "$src" >"$tmp/expected"
    test -s "$tmp/expected"
    "$1" check "$src"
    PATH="$tmp/bin" "$1" build --tier0 "$src" --emit-obj "$tmp/out.o" -o "$tmp/tier0"
    "$1" build --release "$src" --emit-llvm "$tmp/out.ll" -o "$tmp/release"
    case "$src" in
        */sort.rn)
            test "$(grep -c 'musttail call tailcc' "$tmp/out.ll")" -eq 4 ;;
        */ir/std_proofs.rn)
            for file in "$tmp/out.ll" "$tmp/out.o"; do
                if grep -aFq 'index out of bounds' "$file"; then
                    echo "DBM did not eliminate index check in $file" >&2
                    exit 1
                fi
            done ;;
        */ir/json_readonly.rn)
            python3 - "$tmp/out.ll" <<'PY'
import re, sys

text = open(sys.argv[1]).read()
fns = {
    m.group(1): m.group(2)
    for m in re.finditer(r"define [^\n]*@([^\s(]+)\([^\n]*\)\s*[^{]*\{(.*?)\n\}", text, re.S)
}
main_callees = set(re.findall(r"@(m0_f\d+)\(", fns.get("main", "")))
roots = sorted(f for f in fns if f.startswith("m0_f") and f not in main_callees)
if len(roots) != 2:
    sys.exit(f"expected 2 json_readonly probe roots, got {roots}")

seen = set()
stack = list(roots)
copy_hits = []
while stack:
    cur = stack.pop()
    if cur in seen or cur not in fns:
        continue
    seen.add(cur)
    for callee in re.findall(r"call [^\n]*@([A-Za-z0-9_]+)\(", fns[cur]):
        if callee.startswith("copy"):
            copy_hits.append((cur, callee))
        elif callee in fns and callee not in seen:
            stack.append(callee)

m1_reached = sorted(f for f in seen if f.startswith("m1_f"))
if len(m1_reached) < 10:
    sys.exit(f"expected >=10 std.json readonly functions in call graph, got {m1_reached}")
if copy_hits:
    sys.exit(f"unexpected @copy calls in json_readonly call graph: {copy_hits}")
PY
            ;;
    esac
    run_case tier0
    run_case release
    for suffix in out err status; do cmp "$tmp/tier0.$suffix" "$tmp/release.$suffix"; done
    case "$src" in
        */map.rn)
            for tier in tier0 release; do
                cp "$tmp/$tier.out" "$tmp/first"
                run_case "$tier"
                cmp "$tmp/first" "$tmp/$tier.out"
            done ;;
        */ir/json_readonly.rn)
            for tier in tier0 release; do
                /usr/bin/time -f '%M' -o "$tmp/$tier.rss" sh -c 'ulimit -s 1024 && timeout 5 "$1"' _ "$tmp/$tier" >"$tmp/$tier.rss.out" 2>"$tmp/$tier.rss.err"
                test ! -s "$tmp/$tier.rss.err"
                cmp "$tmp/expected" "$tmp/$tier.rss.out"
                rss=$(cat "$tmp/$tier.rss")
                if [ "$rss" -gt 65536 ]; then
                    echo "$src $tier peak RSS ${rss} KB exceeded 65536 KB" >&2
                    exit 1
                fi
            done ;;
    esac
}

for source in "$tests"/pass/*.rn "$tests"/ir/*.rn; do
    compare "$compiler" "$source"
done
compare "$tmp/rayn" "$tests/pass/cross_dir.rn"
RAYN_STD_PATH="" compare "$tmp/pkg/rayn2" "$tests/pass/local_helper.rn"
RAYN_STD_PATH="$root/std///" compare "$tmp/pkg/rayn2" "$tests/pass/cross_dir.rn"
cp -R "$root/std" "$tmp/pkg/"
cp "$tests/pass/cross_dir.rn" "$tests/pass/local_helper.rn" .
compare "$tmp/pkg/rayn2" cross_dir.rn

# Conflicting directory in the parent must lose to the installed library.
mkdir "$tmp/std"
echo 'invalid' >"$tmp/std/str.rn"
"$tmp/pkg/rayn2" check cross_dir.rn
# An explicit override wins even if both discovered directories exist.
echo 'invalid' >"$tmp/pkg/std/str.rn"
RAYN_STD_PATH="$root/std" "$tmp/pkg/rayn2" check cross_dir.rn

# Type identity must survive a local path alias to the same file.
ln -s "$root/std/map.rn" alias.rn
cat > inode.rn <<'RN'
use alias
use std.map.{StrMap}
fn accept(m: ref StrMap) -> bool { m.is_empty() }
fn main() { assert(accept(alias.StrMap.new()), "module identity") }
RN
"$compiler" check inode.rn
echo "PASS Slice 4B diagnostics, resolution, DBM, musttail, 1 MiB stack and backend parity"
