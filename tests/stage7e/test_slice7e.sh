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
    proc_exit(code) { throw Error('unexpected exit ' + code) }
}}).exports
_start()
JS

root=tests/stage7e
for src in "$root"/pass/*.rn "$root"/ir/*.rn; do
    name=$(basename "$src" .rn)
    printf '%s\n' "$name" >"$tmp/expected"
    build/rayn2 check "$src"
    build/rayn2 build --tier0 "$src" -o "$tmp/dev"
    build/rayn2 build --release "$src" --emit-ir "$tmp/$name.ll" -o "$tmp/native"
    build/rayn2 build --target=wasm32 "$src" --emit-ir "$tmp/w.ll" -o "$tmp/p.wasm"
    clang --target=wasm32-unknown-unknown -msimd128 -mtail-call -O0 -Xclang -llvm-verify-each \
        -S "$tmp/w.ll" -o "$tmp/w.s"
    (ulimit -s 1024; "$tmp/dev") >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
    (ulimit -s 1024; "$tmp/native") >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
    for js in node bun; do
        "$js" "$tmp/run.cjs" "$tmp/p.wasm" >"$tmp/out"
        cmp "$tmp/expected" "$tmp/out"
    done
    if [ "$name" = std_generic_ir ]; then
        python3 - "$tmp/$name.ll" "$tmp/w.ll" "$tmp/w.s" <<'PYIR'
from pathlib import Path
import re, sys

for path in sys.argv[1:3]:
    ir = Path(path).read_text()
    bodies = dict(re.findall(r"^define [^\n]*?(@m\d+_f\d+)\(.*?\) \{\n(.*?)^\}", ir, re.M | re.S))
    def calls(body):
        return re.findall(r"call (?:tailcc )?\w+ (@m\d+_f\d+)\(", body)
    # Follow the fixture's calls so the two legacy introsorts cannot satisfy the guard.
    main, = [body for name, body in bodies.items() if name.startswith("@m0_")]
    sort, ordered, eq, cmp, is_eq, hash1, hash2 = calls(main)
    assert hash1 == hash2
    bounds = set(re.findall(r'^(@s\d+) = .*c"index out of bounds"', ir, re.M))
    assert bounds
    for target in (ordered, eq, cmp, hash1):
        body = bodies[target]
        assert "getelementptr inbounds i64" in body, target
        assert not bounds.intersection(re.findall(r"@s\d+", body)), target
    depth, intro = calls(bodies[sort])
    cc = "tailcc " if path == sys.argv[1] else ""
    assert bodies[intro].count("musttail call " + cc + "void " + intro + "(") == 2
    assert "call void @drop" in main
asm = Path(sys.argv[3]).read_text()
assert len(re.findall(r"\breturn_call\s+" + intro[1:] + r"\b", asm)) == 2
print("PASS generic tails, bounds and drop")
PYIR
    fi
    echo "PASS Tier 0 / Release / Wasm32 verifier / Node / Bun $name"
done

python3 - <<'PY'
import json
from pathlib import Path
import subprocess

root = Path("tests/stage7e")
def outline(module, signature):
    path = Path("std") / (module + ".rn")
    cmd = ["build/rayn2", "outline"]
    text = subprocess.check_output([*cmd, path], text=True)
    assert signature in text, module
    return json.loads(subprocess.check_output([*cmd, "--format=json", path]))

cmp = outline("cmp", "fn cmp(self, other: ref Self) -> Ordering")
assert [t["name"] for t in cmp["traits"]] == ["Eq", "Ord", "Hash"]
assert [t["methods"][0]["params"][0]["type"] for t in cmp["traits"]] == ["ref Self", "ref Self", "i64"]
assert {(i["trait"], i["target"]) for i in cmp["impls"] if i["trait"]} == {
    (trait, target) for trait in ("Eq", "Ord", "Hash")
    for target in ("Ordering", "i64", "u8", "bool", "str", "Vec")}
for module, target, bridge in (("option", "Option", "ok_or_throw"), ("result", "Result", "into_throws")):
    data = outline(module, "pub fn " + bridge)
    assert [i["trait"] for i in data["impls"]] == ["", "Eq", "Ord", "Hash"]
    assert all(i["target"] == target for i in data["impls"])
    method, = [m for m in data["impls"][0]["methods"] if m["name"] == bridge]
    assert (method["receiver"], method["ret"], method["throws"]) == ("take self", "T", "E")
for module, target, signature in (("map", "Map", "-> ref V of(self) throws MapErr"),
                                  ("set", "Set", "pub fn union(self.{items, seed}, other: ref Set[T]) -> Set[T]")):
    data = outline(module, signature)
    plain, eq = [i for i in data["impls"] if i["target"] == target]
    assert not plain["trait"] and eq["trait"] == "Eq"
    methods = {m["name"]: m for m in plain["methods"] if m["pub"]}
    assert methods["new_random"]["effects"] == ["Random"]
    if target == "Map":
        ref = methods["get_ref"]
        assert ref["provenance"] == ["self"] and ref["throws"] == "MapErr"
        assert methods["get"]["ret"] == methods["remove_value"]["ret"] == "Option[V]"
        assert eq["type_params"] == ["K: Eq + Hash", "V: Eq"]
    else:
        assert eq["type_params"] == ["T: Eq + Hash"]
sort = outline("sort", "pub fn binary_search[T: Ord](v: ref Vec[T], target: ref T) -> i64")
assert [f["name"] for f in sort["functions"] if f["pub"] and f["type_params"] == ["T: Ord"]] == [
    "sort", "is_sorted", "binary_search"]
print("PASS six std module outlines (text and JSON)")

cases = sorted((root/"fail").glob("*.rn"))
assert len(cases) == 12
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
for name in cmp option_result map set sort unwind; do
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
