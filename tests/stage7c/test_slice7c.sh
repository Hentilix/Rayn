#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/run.cjs" <<'JS'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const mod = new WebAssembly.Module(fs.readFileSync(process.argv[2]))
const imports = WebAssembly.Module.imports(mod)
assert.deepEqual(imports.map(x => x.name).sort(), ['fd_write', 'proc_exit'])
for (const entry of imports) {
    assert.equal(entry.module, 'wasi_snapshot_preview1')
    assert.equal(entry.kind, 'function')
}
const {memory, _start} = new WebAssembly.Instance(mod, {wasi_snapshot_preview1: {
    fd_write(fd, iov, count, written) {
        assert.equal(count, 1)
        const view = new DataView(memory.buffer)
        const ptr = view.getUint32(iov, true)
        const size = view.getUint32(iov + 4, true)
        view.setUint32(written, fs.writeSync(fd, new Uint8Array(memory.buffer, ptr, size)), true)
        return 0
    },
    proc_exit(code) { process.exit(code) }
}}).exports
_start()
JS

root=tests/stage7c
for src in "$root"/pass/*.rn "$root"/ir/*.rn "$root"/modules.rn; do
    name=$(basename "$src" .rn)
    printf '%s\n' "$name" >"$tmp/expected"
    build/rayn2 check "$src"
    build/rayn2 build --tier0 "$src" -o "$tmp/dev"
    build/rayn2 build --release "$src" --emit-ir "$tmp/$name.ll" -o "$tmp/native"
    build/rayn2 build --target=wasm32 "$src" --emit-ir "$tmp/w.ll" -o "$tmp/p.wasm"
    clang --target=wasm32-unknown-unknown -msimd128 -mtail-call -O0 -Xclang -llvm-verify-each \
        -S "$tmp/w.ll" -o "$tmp/w.s"
    "$tmp/dev" >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
    "$tmp/native" >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
    for js in node bun; do
        "$js" "$tmp/run.cjs" "$tmp/p.wasm" >"$tmp/out"
        cmp "$tmp/expected" "$tmp/out"
    done
    for ir in "$tmp/$name.ll" "$tmp/w.ll"; do
        case "$name" in
            cache)
                # Two Box layouts, two wrap bodies, two get bodies and main.
                test "$(grep -c '^%t[0-9]* = type' "$ir")" -eq 2
                test "$(grep -c '^define .*@m0_f' "$ir")" -eq 5 ;;
            simd) grep -Fq 'fadd <4 x double>' "$ir" ;;
            tail)
                test "$(grep -c 'musttail call' "$ir")" -eq 3
                test "$(grep -cw return_call "$tmp/w.s")" -eq 3 ;;
            prove)
                grep -q 'getelementptr inbounds' "$ir"
                if grep -Fq 'index out of bounds' "$ir"; then
                    echo "unexpected bounds check in $ir" >&2
                    exit 1
                fi ;;
            move)
                grep -q 'call void @drop' "$ir"
                awk '/^define / {helper = /@copy[0-9]+\(/}
                     /call void @copy/ && !helper {print "unexpected copy", $0; exit 1}' "$ir" ;;
            ownership|unwind) grep -q 'call void @drop' "$ir" ;;
        esac
    done
    echo "PASS Tier 0 / Release / Wasm32 verifier / Node / Bun $name"
done

python3 - <<'PY'
import json
from pathlib import Path
import subprocess

root = Path("tests/stage7c")
src = root / "pass/core.rn"
outline = ["build/rayn2", "outline"]
text = subprocess.check_output([*outline, src], text=True)
for line in ("struct Pair[A, B] { a: A, b: B }", "enum Option[T] { None, Some(T) }",
             "impl Box[X]", "fn zip[Y](self, y: Y) -> Pair[X, Y]",
             "fn first[T, U](xs: Vec[Pair[T, Option[U]]]) -> U"):
    assert line in text, line
data = json.loads(subprocess.check_output([*outline, "--format=json", src]))
types = {t["name"]: t for t in data["types"]}
assert types["Pair"]["type_params"] == ["A", "B"]
assert types["Unit"]["type_params"] == []
assert types["Option"]["type_params"] == types["Option"]["variants"][1]["payload"] == ["T"]
funcs = {f["name"]: f for f in data["functions"]}
assert funcs["main"]["type_params"] == []
assert funcs["first"]["type_params"] == ["T", "U"]
assert funcs["first"]["params"][0]["type"] == "Vec[Pair[T, Option[U]]]"
assert funcs["pair"]["ret"] == "Pair[A, B]"
block = data["impls"][0]
assert block["target"] == "Box" and block["type_params"] == ["X"]
assert block["methods"][0]["type_params"] == []
assert block["methods"][1]["type_params"] == ["Y"]
assert block["methods"][1]["ret"] == "Pair[X, Y]"
tree = json.loads(subprocess.check_output([*outline, "--format=json", root/"pass/explicit.rn"]))
assert tree["types"][0]["fields"][1]["type"] == "Vec[Tree[T]]"
print("PASS generic outline text and JSON")

cases = sorted((root/"fail").glob("*.rn")) + sorted((root/"mods").glob("private_*.rn"))
for src in cases:
    _, code, msg = src.read_text().splitlines()[0].split(" ", 2)
    cmd = ["build/rayn2", "check"]
    plain = subprocess.run([*cmd, src], capture_output=True, text=True, timeout=10)
    report = subprocess.run([*cmd, "--format=json", src], capture_output=True, text=True, timeout=10)
    assert plain.returncode == report.returncode == 1 and not plain.stdout and not report.stderr, (plain, report)
    data = json.loads(report.stdout)
    assert data["ok"] is False and data["command"] == "check"
    d, = data["diagnostics"]
    assert (d["file"], d["code"], d["message"]) == (str(src), code, msg), (src, d)
    assert plain.stderr == f"{src}:{d['line']}:{d['col']}: error: {msg}\n", plain
print("PASS", len(cases), "exact text and JSON diagnostics")
PY

gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
failed=0
for name in ownership unwind move explicit; do
    sed -E '/^define /s/ \{$/ sanitize_address {/' "$tmp/$name.ll" >"$tmp/asan.ll"
    clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
    nm -u "$tmp/p.o" | grep -q __asan_report
    gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$tmp/$name.asan"
    if ASAN_OPTIONS=detect_leaks=1 "$tmp/$name.asan" >"$tmp/out"; then
        printf '%s\n' "$name" | cmp - "$tmp/out"
        echo "PASS ASan + LSan $name"
    else
        echo "FAIL ASan + LSan $name" >&2
        failed=1
    fi
done
exit "$failed"
