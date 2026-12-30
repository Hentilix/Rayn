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

root=tests/stage7d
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
            tail)
                test "$(grep -c 'musttail call' "$ir")" -eq 2
                test "$(grep -cw return_call "$tmp/w.s")" -eq 2 ;;
            prove)
                test "$(grep -c 'getelementptr inbounds %rn.str,' "$ir")" -eq 2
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

root = Path("tests/stage7d")
src = root / "pass/core.rn"
outline = ["build/rayn2", "outline"]
text = subprocess.check_output([*outline, src], text=True)
for line in ("trait Eq {", "fn eq(self, other: Self) -> bool",
             "impl Hash for Box[T: Hash + Eq] {", "struct Key[T: Hash + Eq]",
             "enum Choice[T: Eq]", "impl Choice[T: Eq]", "fn key[T: Hash + Eq]"):
    assert line in text, line
data = json.loads(subprocess.check_output([*outline, "--format=json", src]))
marker, eq = data["traits"]
assert marker["name"] == "Hash" and not marker["methods"]
assert eq["name"] == "Eq" and eq["methods"][0]["receiver"] == "self"
assert eq["methods"][0]["params"][0]["type"] == "Self"
types = {t["name"]: t["type_params"] for t in data["types"]}
assert types == {"Pair": ["A", "B"], "Box": ["T"], "Choice": ["T: Eq"], "Key": ["T: Hash + Eq"]}
blocks = {(i["trait"], i["target"]): i["type_params"] for i in data["impls"]}
assert blocks["Hash", "Box"] == ["T: Hash + Eq"]
assert blocks["", "Choice"] == ["T: Eq"]
assert blocks["Eq", "Pair"] == ["A: Eq", "B: Eq"]
assert data["functions"][1]["type_params"] == ["T: Hash + Eq"]
mod = json.loads(subprocess.check_output([*outline, "--format=json", root/"modules.rn"]))
assert mod["impls"][0]["trait"] == "api.A" and mod["impls"][2]["target"] == "api.Remote"
prove = json.loads(subprocess.check_output([*outline, "--format=json", root/"ir/prove.rn"]))
at, first = prove["traits"][0]["methods"]
assert at["requires"] == ["0 <= pos && pos < self.len()"] and first["ensures"] == ["result == 0"]
assert at["ensures"] == ["result.len() == 1"]
print("PASS trait outline text and JSON")

cases = sorted((root/"fail").glob("*.rn")) + sorted((root/"mods").glob("fail_*.rn")) + sorted(root.glob("fail_*.rn"))
for src in cases:
    _, code, pos, msg = src.read_text().splitlines()[0].split(" ", 3)
    line, col = map(int, pos.split(":"))
    cmd = ["build/rayn2", "check"]
    plain = subprocess.run([*cmd, src], capture_output=True, text=True, timeout=10)
    report = subprocess.run([*cmd, "--format=json", src], capture_output=True, text=True, timeout=10)
    assert plain.returncode == report.returncode == 1 and not plain.stdout and not report.stderr, (plain, report)
    data = json.loads(report.stdout)
    assert data["ok"] is False and data["command"] == "check"
    d, = data["diagnostics"]
    assert (d["file"], d["code"], d["line"], d["col"], d["message"]) == (str(src), code, line, col, msg), (src, d)
    assert plain.stderr == f"{src}:{pos}: error: {msg}\n", plain
print("PASS", len(cases), "exact text and JSON diagnostics")
PY

gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
failed=0
for name in ownership unwind move; do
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
