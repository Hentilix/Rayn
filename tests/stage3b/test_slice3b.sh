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
for src in tests/stage3b/fail/*.rn; do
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

passed=0
for src in tests/stage3b/pass/*.rn; do
    echo "Comparing $src"
    PATH="$tmp/bin" "$compiler" build --tier0 "$src" -o "$tmp/tier0"
    "$compiler" build --release "$src" -o "$tmp/release"
    for tier in tier0 release; do
        status=0
        timeout 10 "$tmp/$tier" >"$tmp/$tier.out" 2>"$tmp/$tier.err" || status=$?
        echo "$status" >"$tmp/$tier.status"
        repeat=0
        timeout 10 "$tmp/$tier" >"$tmp/repeat.out" 2>"$tmp/repeat.err" || repeat=$?
        test "$status" = "$repeat"
        cmp "$tmp/$tier.out" "$tmp/repeat.out"
        cmp "$tmp/$tier.err" "$tmp/repeat.err"
    done
    cmp "$tmp/tier0.out" "$tmp/release.out"
    cmp "$tmp/tier0.err" "$tmp/release.err"
    cmp "$tmp/tier0.status" "$tmp/release.status"
    if [ "$(cat "$tmp/tier0.status")" != 0 ]; then
        cat "$tmp/tier0.err" >&2
        exit 1
    fi
    passed=$((passed + 1))
done
echo "PASS $passed programs with identical stdout, stderr and zero exit status (Tier 0 with ld.lld only)"

for src in tests/stage3b/runtime_fail/*.rn; do
    expected=$(sed -n '1s|^// EXPECT_ERROR: ||p' "$src")
    test -n "$expected"
    printf '%s\n' "$expected" >"$tmp/expected"
    PATH="$tmp/bin" "$compiler" build --tier0 "$src" -o "$tmp/tier0"
    "$compiler" build --release "$src" -o "$tmp/release"
    for tier in tier0 release; do
        status=0
        timeout 10 "$tmp/$tier" >"$tmp/out" 2>"$tmp/err" || status=$?
        test "$status" = 1
        test ! -s "$tmp/out"
        cmp "$tmp/expected" "$tmp/err"
    done
    echo "PASS $src (both tiers rejected at runtime)"
done
