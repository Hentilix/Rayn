#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
compiler=$PWD/build/rayn2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
unset RAYN_RT_PATH
export LC_ALL=C
mkdir "$tmp/bin"
ln -s "$(command -v ld.lld)" "$tmp/bin/ld.lld"

rejected=0
for src in tests/stage3c/fail/*.rn; do
    expected=$(sed -n '1s|^// EXPECT_ERROR: ||p' "$src")
    status=0
    "$compiler" check "$src" 2>"$tmp/err" || status=$?
    sed -nE 's/^.+:[0-9]+:[0-9]+: error: //p' "$tmp/err" >"$tmp/message"
    if [ -z "$expected" ] || [ "$status" != 1 ] || ! grep -Fq -- "$expected" "$tmp/message"; then
        echo "$src: expected status 1 and '$expected', got $status" >&2
        cat "$tmp/err" >&2
        exit 1
    fi
    rejected=$((rejected + 1))
done
echo "PASS $rejected compile-time diagnostics"

absent() {
    if grep -Fq -- "$1" "$2"; then
        echo "$src: unexpected '$1' in $2" >&2
        exit 1
    fi
}

for src in tests/stage3c/pass/*.rn tests/stage3c/ir/*.rn tests/stage3c/runtime_fail/*.rn; do
    echo "Comparing $src"
    PATH="$tmp/bin" "$compiler" build --tier0 "$src" --emit-obj "$tmp/out.o" -o "$tmp/tier0"
    "$compiler" build --release "$src" --emit-llvm "$tmp/out.ll" -o "$tmp/release"
    strings "$tmp/out.o" >"$tmp/strings"
    readelf -rW "$tmp/out.o" >"$tmp/relocs"
    expected_status=0
    : >"$tmp/stderr"
    case "$src" in
        */ir/*)
            sed -n '1s|^// EXPECT: ||p' "$src" >"$tmp/stdout"
            test -s "$tmp/stdout"
            for msg in 'index out of bounds' 'division by zero'; do
                absent "$msg" "$tmp/out.ll"
                absent "$msg" "$tmp/strings"
            done
            grep -Fq 'getelementptr inbounds ' "$tmp/out.ll"
            case "$src" in
                */join.rn)
                    grep -Fq 'division overflow' "$tmp/out.ll"
                    grep -Fq 'division overflow' "$tmp/strings"
                    ;;
                *)
                    absent 'division overflow' "$tmp/out.ll"
                    absent 'division overflow' "$tmp/strings"
                    absent 'call void @rn_panic' "$tmp/out.ll"
                    absent rn_panic "$tmp/relocs"
                    grep -Fq 'add nsw i64' "$tmp/out.ll"
                    ;;
            esac
            case "$src" in
                */loops.rn) grep -Fq 'sub nsw i64' "$tmp/out.ll" ;;
            esac
            ;;
        */runtime_fail/*)
            expected_status=1
            msg=$(sed -n '1s|^// EXPECT_ERROR: ||p' "$src")
            test -n "$msg"
            printf '%s\n' "$msg" >"$tmp/stderr"
            grep -Fq "$msg" "$tmp/out.ll"
            grep -Fq 'call void @rn_panic' "$tmp/out.ll"
            grep -Fq "$msg" "$tmp/strings"
            grep -Fq rn_panic "$tmp/relocs"
            if [ "$msg" = 'division overflow' ]; then
                absent 'division by zero' "$tmp/out.ll"
                absent 'division by zero' "$tmp/strings"
            fi
            ;;
    esac
    for tier in tier0 release; do
        status=0
        timeout 10 "$tmp/$tier" >"$tmp/$tier.out" 2>"$tmp/$tier.err" || status=$?
        test "$status" = "$expected_status"
        cmp "$tmp/stderr" "$tmp/$tier.err"
        case "$src" in
            */ir/*) cmp "$tmp/stdout" "$tmp/$tier.out" ;;
            */runtime_fail/*) test ! -s "$tmp/$tier.out" ;;
        esac
    done
    cmp "$tmp/tier0.out" "$tmp/release.out"
done
echo "PASS Slice 3C dual execution, LLVM guards and Tier 0 relocations"
