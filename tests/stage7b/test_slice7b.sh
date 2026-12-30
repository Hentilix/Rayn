#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
wasm-ld --no-entry --export=rn_alloc --export=rn_free --export=rn_vec_grow \
    build/rayn_rt_wasm.o -o "$tmp/alloc.wasm"
node - "$tmp/alloc.wasm" <<'JS'
const assert = require('node:assert/strict')
const mod = new WebAssembly.Module(require('node:fs').readFileSync(process.argv[2]))
assert.deepEqual(WebAssembly.Module.imports(mod).map(i => i.module+'.'+i.name).sort(),
    ['wasi_snapshot_preview1.fd_write','wasi_snapshot_preview1.proc_exit'])
const {memory, rn_alloc: alloc, rn_free: free, rn_vec_grow: grow} =
    new WebAssembly.Instance(mod, {wasi_snapshot_preview1: {
        fd_write(){throw Error('unexpected write')}, proc_exit(){throw Error('unexpected exit')}
    }}).exports
free(0)
const a = alloc(256n), b = alloc(256n), c = alloc(256n)
for (const p of [a,b,c]) assert.ok(p && p % 32 === 0)
free(b)
assert.equal(alloc(256n), b)
free(a); free(c); free(b)
assert.equal(alloc(768n), a)
free(a)
assert.equal(alloc(128n), a)
const split = alloc(256n)
assert.ok(split > a && split < c)
for (let i = 0; i < 1000; i++) {
    const v = alloc(24n)
    let old = 0
    for (let j = 0; j < 10; j++) {
        grow(v, 8n)
        free(old)
        old = new DataView(memory.buffer).getUint32(v,true)
        assert.ok(old && old % 32 === 0)
    }
    free(old); free(v)
}
assert.ok(memory.buffer.byteLength <= 512*1024)
console.log('PASS wasm allocator',memory.buffer.byteLength)
JS
cat >"$tmp/run.cjs" <<'JS'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const mod = new WebAssembly.Module(fs.readFileSync(process.argv[2]))
const {memory, _start} = new WebAssembly.Instance(mod, {wasi_snapshot_preview1: {
    fd_write(fd, iov, count, written) {
        assert.equal(count, 1)
        const view = new DataView(memory.buffer)
        const ptr = view.getUint32(iov, true)
        const size = view.getUint32(iov + 4, true)
        view.setUint32(written, fs.writeSync(fd, new Uint8Array(memory.buffer, ptr, size)), true)
        return 0
    },
    proc_exit(code) { throw Error('unexpected exit ' + code) }
}}).exports
_start()
if (process.argv[3] === 'json_roundtrip') {
    console.error('Wasm32 peak bytes', memory.buffer.byteLength)
    assert.ok(memory.buffer.byteLength <= 6291456)
}
JS

gcc -fsanitize=address -O1 -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
for name in owners unwind json_roundtrip; do
    src=tests/stage7b/$name.rn
    expected=$name
    if [ "$name" = json_roundtrip ]; then
        src=bench/json_roundtrip.rn
        expected='362160 517770 17259'
    fi
    printf '%s\n' "$expected" >"$tmp/expected"
    build/rayn2 check "$src"
    build/rayn2 build --tier0 "$src" -o "$tmp/dev"
    build/rayn2 build --release "$src" --emit-ir "$tmp/p.ll" -o "$tmp/native"
    build/rayn2 build --target=wasm32 "$src" --emit-ir "$tmp/w.ll" -o "$tmp/p.wasm"
    "$tmp/dev" >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
    /usr/bin/time -f %M -o "$tmp/rss" "$tmp/native" >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
    node "$tmp/run.cjs" "$tmp/p.wasm" "$name" >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
    echo "PASS Tier 0 / Release / Wasm32 $name"
    if [ "$name" = json_roundtrip ]; then
        echo "Native Max RSS $(cat "$tmp/rss") KB"
        test "$(cat "$tmp/rss")" -le 12288
        for ir in "$tmp/p.ll" "$tmp/w.ll"; do
            awk '/^define / {helper = /@copy[0-9]+\(/}
                 /call void @copy/ {total++; if (!helper) outside++}
                 END {printf "copy calls %d total, %d outside helpers\n",total,outside
                      if (total > 12 || outside) exit 1}' "$ir"
            grep -q 'call void @drop' "$ir"
        done
    fi
    # LLVM input needs the function attribute for ASan to instrument IR accesses.
    sed -E '/^define /s/ \{$/ sanitize_address {/' "$tmp/p.ll" >"$tmp/asan.ll"
    clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
    nm -u "$tmp/p.o" | grep -q __asan_report
    gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$tmp/$name.asan"
    ASAN_OPTIONS=detect_leaks=0 "$tmp/$name.asan" >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
    echo "PASS ASan $name"
done
for name in owners unwind; do
    ASAN_OPTIONS=detect_leaks=1 "$tmp/$name.asan" >"$tmp/out"
    printf '%s\n' "$name" | cmp - "$tmp/out"
    echo "PASS ASan + LSan $name"
done

rejected=0
for src in tests/stage7b/fail/*.rn; do
    expected=$(sed -n '1s|^// EXPECT_ERROR: ||p' "$src")
    status=0
    build/rayn2 check "$src" 2>"$tmp/err" || status=$?
    sed -nE 's/^.+:[0-9]+:[0-9]+: error: //p' "$tmp/err" >"$tmp/message"
    if [ -z "$expected" ] || [ "$status" != 1 ] || ! grep -Fq -- "$expected" "$tmp/message"; then
        echo "$src: expected status 1 and '$expected', got $status" >&2
        cat "$tmp/err" >&2
        exit 1
    fi
    rejected=$((rejected + 1))
done
echo "PASS $rejected stage7b compile-time diagnostics"

sh bench/run_bench.sh --runs 3 --json "$tmp/bench.json"
python3 - "$tmp/bench.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    rows = {r['name']: r for r in json.load(f)['runtime_benchmarks']}
assert set(rows) == {'soa_simd', 'sort_introsort', 'tail_call', 'json_roundtrip'}
assert all(r['parity'] and r['runs'] == 3 for r in rows.values())
row = rows['json_roundtrip']
assert row['checksum'] == '362160 517770 17259'
assert row['rayn_vs_c_ratio'] <= 5 and row['wasm32_node_ms'] <= 180, row
PY
