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
for src in tests/stage4a/fail/*.rn; do
    expected=$(sed -n '1s|^// EXPECT_ERROR: ||p' "$src")
    status=0
    "$compiler" check "$src" >"$tmp/stdout" 2>"$tmp/err" || status=$?
    message=$(sed -E 's/^.+:[0-9]+:[0-9]+: error: //' "$tmp/err")
    if [ -z "$expected" ] || [ "$status" != 1 ] || [ "$message" != "$expected" ] || [ -s "$tmp/stdout" ]; then
        echo "$src: expected status 1 and '$expected', got $status" >&2
        cat "$tmp/err" >&2
        exit 1
    fi
    rejected=$((rejected + 1))
done
echo "PASS $rejected exact compile-time diagnostics"

absent() {
    if grep -Fq "$1" "$2"; then
        echo "$src: unexpected '$1' in $2" >&2
        exit 1
    fi
}

run_case() {
    status=0
    timeout 20 "$tmp/$tier" >"$tmp/$tier.out" 2>"$tmp/$tier.err" || status=$?
    if [ "$status" != "$expected_status" ]; then
        echo "$src $tier: exit $status, expected $expected_status" >&2
        cat "$tmp/$tier.err" >&2
        exit 1
    fi
    cmp "$tmp/stdout" "$tmp/$tier.out"
    cmp "$tmp/stderr" "$tmp/$tier.err"
}

for src in tests/stage4a/pass/*.rn tests/stage4a/ir/*.rn tests/stage4a/runtime_fail/*.rn; do
    echo "Comparing $src"
    PATH="$tmp/bin" "$compiler" build --tier0 "$src" --emit-obj "$tmp/out.o" -o "$tmp/tier0"
    "$compiler" build --release "$src" --emit-llvm "$tmp/out.ll" -o "$tmp/release"
    objdump -d "$tmp/out.o" >"$tmp/asm"
    readelf -rW "$tmp/out.o" >"$tmp/relocs"
    strings "$tmp/out.o" >"$tmp/strings"
    expected_status=0
    sed -n '1s|^// EXPECT: ||p' "$src" >"$tmp/stdout"
    : >"$tmp/stderr"
    case "$src" in
        */runtime_fail/*)
            expected_status=1
            echo 'index out of bounds' >"$tmp/stderr"
            grep -Fq 'call void @rn_panic' "$tmp/out.ll"
            grep -Fq rn_panic "$tmp/relocs" ;;
        */ir/*)
            test -s "$tmp/stdout"
            absent 'index out of bounds' "$tmp/out.ll"
            absent 'index out of bounds' "$tmp/strings"
            absent 'call void @rn_panic' "$tmp/out.ll"
            absent rn_panic "$tmp/relocs" ;;
        *) test -s "$tmp/stdout" ;;
    esac
    case "$src" in
        */tail.rn|*/dispatch.rn|*/effects.rn|*/mixed.rn|*/tokens.rn|*/context.rn|*/become_throw.rn|*/become_throw_try.rn)
            awk '/musttail call tailcc/ { count++; if (getline <= 0 || $1 != "ret") exit 1 }
                 END { if (!count) exit 1 }' "$tmp/out.ll" ;;
    esac
    case "$src" in
        */tail.rn|*/dispatch.rn)
            # Two built-in Vec copy routines precede user functions. Check
            # actual jump destinations against the user function entries.
            awk -v count="$(if [ "${src##*/}" = tail.rn ]; then echo 1; else echo 3; fi)" '
                /push[[:space:]]+%rbp/ { n++; entry[n]=$1; sub(/:$/, "", entry[n]) }
                n > 2 && n <= count+2 && /call[[:space:]]/ { exit 1 }
                n > 2 && n <= count+2 && /jmp[[:space:]]/ { dest[n]=$(NF-1) }
                END {
                    if (n < count+3) exit 1
                    if (count == 1 && dest[3] != entry[3]) exit 1
                    if (count == 3 && (dest[3] != entry[4] || dest[4] != entry[3] || dest[5] != entry[5])) exit 1
                }' "$tmp/asm"
            if [ "${src##*/}" = dispatch.rn ]; then
                grep -Fq 'musttail call tailcc void' "$tmp/out.ll"
                grep -Fq '(ptr %sret,' "$tmp/out.ll"
                grep -Eq 'ret[[:space:]]+\$0x' "$tmp/asm"
            fi ;;
        */columns.rn)
            grep -Eq '%rn.soa[0-9]+ = type \{ i64, i64, ptr, ptr \}' "$tmp/out.ll"
            grep -Fq 'getelementptr inbounds i64' "$tmp/out.ll"
            grep -Fq rn_soa_col "$tmp/relocs" ;;
        */simd.rn)
            for op in 'add <4 x i64>' 'sub <4 x i64>' 'mul <4 x i64>' 'add <16 x i8>' \
                'insertelement' 'shufflevector' 'extractelement' 'call i64 @llvm.vector.reduce.add.v4i64'; do
                grep -Fq "$op" "$tmp/out.ll"
            done
            for op in movdqu paddq psubq paddb imul; do grep -Fq "$op" "$tmp/asm"; done ;;
        */window.rn)
            grep -Eq 'load <4 x i64>, ptr .*, align 8' "$tmp/out.ll"
            grep -Eq 'store <4 x i64> .*, ptr .*, align 8' "$tmp/out.ll"
            grep -Fq 'getelementptr inbounds i64' "$tmp/out.ll"
            grep -Fq movdqu "$tmp/asm" ;;
        */vectors.rn)
            for op in pand por pxor pcmpeqd psubb; do grep -Fq "$op" "$tmp/asm"; done ;;
    esac
    for tier in tier0 release; do
        run_case
        case "$src" in
            */tail.rn|*/dispatch.rn|*/effects.rn|*/mixed.rn|*/tokens.rn|*/become_throw.rn|*/become_throw_try.rn) (ulimit -s 1024; run_case) ;;
        esac
    done
    cmp "$tmp/tier0.out" "$tmp/release.out"
    cmp "$tmp/tier0.err" "$tmp/release.err"
done
echo 'PASS Slice 4A dual execution, 1 MiB stack, LLVM IR, SSE2 and runtime traps'
