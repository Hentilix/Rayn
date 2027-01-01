#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/attrs.rn" <<'RN'
struct Pair { x: i64, y: i64 }
impl Pair {
    fn get(self.{x}) -> i64 { self.x }
    fn f(self.{mut x, y}, other: ref i64) { self.x = self.y + other }
}
fn add_refs(a: ref i64, b: ref i64) -> i64 { a + b }
fn borrow(a: i64) -> ref i64 of(a) { ref a }
fn inc(mut a: i64) { a += 1 }
fn pair() -> Pair { Pair { x: 1, y: 5 } }
enum Err { Bad }
fn may_fail(mut a: i64) throws Err { if a == 0 { throw .Bad }; a += 1 }
effect E { sync peek() -> i64 }
fn observe(mut x: i64) -> i64 with E { x = 42; E.peek() }
fn even(mut x: i64, y: ref i64, n: i64) -> i64 {
    if n == 0 { return x }
    x += y
    become odd(y, mut x, n - 1)
}
fn odd(y: ref i64, mut x: i64, n: i64) -> i64 {
    if n == 0 { return x }
    become even(mut x, y, n - 1)
}
fn main() {
    var p = pair()
    p.f(p.y)
    assert(p.get() == 10, "project")
    let y = 2
    assert(add_refs(y, y) == 4 && borrow(y) == 2, "shared")
    var x = 1
    inc(mut x)
    handle { may_fail(mut x)? } with { throw(e) => panic("bad") }
    assert(x == 3 && even(mut x, y, 100000) == 100003, "tail")
    let n = handle { observe(mut x) } with { E.peek() => x }
    println(i64_to_str(n))
}
RN

cat >"$tmp/ctl.rn" <<'RN'
effect E { ctl pause() -> i64 }
fn work(mut x: i64) -> i64 with E ensures result == 1 {
    x = E.pause()
    1
}
fn main() {
    var x = 0
    let n = handle { work(mut x) } with { E.pause() => resume(4) }
    println(i64_to_str(n + x))
}
RN

cat >"$tmp/pure.rn" <<'RN'
pub fn add(a: i64, b: i64) -> i64 { a + b }
RN

cat >"$tmp/positive.rn" <<'RN'
fn checked(x: i64, n: i64) -> i64 {
    check x >= 0 && x < n else return -1
    if x < 0 { panic("dead_check_marker") }
    x
}
enum Err { Bad }
fn throwing(i: i64, n: i64) -> i64 throws Err {
    check i >= 0 && i < n else throw .Bad
    i
}
fn bounded(i: i64, n: i64) -> i64 requires n > 0 ensures result >= 0 && result < n {
    if i < 0 || i >= n { return 0 }
    i
}
fn fill(mut v: Vec[i64]) ensures v.len() > 0 { v.push(7) }
fn rec(i: i64) -> i64 ensures result >= 0 {
    if i <= 0 { return 0 }
    let k = rec(i - 1)
    assert(k == i - 1, "recursive binding")
    i
}
fn caller(i: i64) -> i64 {
    let x = bounded(i, 10)
    if x < 0 || x >= 10 { panic("dead_ensures_marker") }
    var v = Vec[i64].new()
    fill(mut v)
    x + v[0] + rec(5)
}
fn main() {
    assert(checked(-1, 5) == -1 && checked(3, 5) == 3, "check")
    let ok = handle { throwing(3, 5)? } with { throw(e) => -1 }
    let bad = handle { throwing(5, 5)? } with { throw(e) => -1 }
    assert(ok == 3 && bad == -1, "throw")
    println(i64_to_str(caller(4)))
}
RN

cat >"$tmp/sret.rn" <<'RN'
fn echo(s: str) -> str ensures result.len() == s.len() { s }
fn main() { println(echo("OK")) }
RN

cat >"$tmp/drop.rn" <<'RN'
fn size(v: Vec[i64]) -> i64 ensures result == v.len() ensures result >= 0 { v.len() }
fn main() {
    var v = Vec[i64].new()
    v.push(9)
    println(i64_to_str(size(v)))
}
RN

cat >"$tmp/bridge.rn" <<'RN'
fn guarded(s: str) -> i64 ensures result == 1 {
    if s.len() == 0 { panic("empty") }
    1
}
pub fn call(s: str) -> i64 { guarded(s) }
RN

cat >"$tmp/negative.rn" <<'RN'
fn unsafe_req(x: i64, n: i64) -> i64 requires x / n > 0 { x }
fn identity(x: i64) -> i64 { x }
fn probe(x: i64, n: i64, v: Vec[i64]) -> i64 {
    check x / n > 0 else return -1
    check x % n == 0 else return -2
    check x << n > 0 else return -3
    check x >> n > 0 else return -4
    check identity(x) > 0 else return -5
    check v[0] == x else return -6
    x
}
enum Err { Bad }
fn fail(x: i64) -> i64 throws Err ensures result > 0 {
    if x == 0 { throw .Bad }
    1
}
fn one() -> i64 ensures result == 1 || result / 2 == 0 { 1 }
fn main() {
    assert(one() == 1, "division in ensures")
    var v = Vec[i64].new()
    v.push(4)
    let n = handle { fail(0)? } with { throw(e) => 0 }
    println(i64_to_str(n + probe(4, 2, v)))
}
RN

cat >"$tmp/overflow.rn" <<'RN'
fn sum(a: i64, b: i64) -> i64 {
    check a + b > 0 else return -1
    a
}
fn main() {
    assert(sum(1, 2) == 1 && sum(-1, 0) == -1, "sum")
    if args_len() > 1 { println(i64_to_str(sum(9223372036854775807, 1))) }
}
RN

cat >"$tmp/checks.rn" <<'RN'
fn neg(x: i64) -> i64 { check -x < 0 else return 0; x }
fn sub(x: i64, y: i64) -> i64 { check x - y > 0 else return 0; x }
fn mul(x: i64, y: i64) -> i64 { check x * y > 0 else return 0; x }
fn byte(x: u8, y: u8) -> i64 { check x + y > b'a' else return 0; 1 }
fn main() { println(i64_to_str(neg(1) + sub(2, 1) + mul(3, 2) + byte(b'a', b'b'))) }
RN

cat >"$tmp/proof.rn" <<'RN'
fn plus(x: i64) -> i64 requires x >= 0 && x < 100 {
    check x + 1 > 0 else return -1
    x
}
fn main() { println(i64_to_str(plus(5))) }
RN

cat >"$tmp/std.rn" <<'RN'
use std.map.{MapErr, StrMap}
use std.json.{Json, JsonErr, as_str, parse, stringify, to_json, from_json, write_json}

fn maps() throws MapErr {
    var m = StrMap.with_seed(-1)
    assert(m.is_empty() && !m.remove("absent") && m.keys().len() == 0, "empty")
    for i in 0..8 {
        assert(m.set(i64_to_str(i), i) && m.capacity() == 8, "dense")
    }
    assert(!m.set("4", 41) && m.get_ref("4")? == 41 && m.capacity() == 8, "overwrite")
    let keys = m.keys()
    assert(m.remove("4") && !m.contains("4") && m.get("7")? == 7, "swap remove")
    assert(m.remove("6") && m.len() == 6, "remove last")
    m.clear()
    assert(keys.len() == 8 && m.keys().len() == 0 && !m.contains("7"), "snapshot")
    for i in 0..9 { assert(m.set(i64_to_str(i), i), "reinsert") }
    assert(m.capacity() == 16 && m.len() == 9, "promotion")
    for i in 0..9 { assert(m.get_ref(i64_to_str(i))? == i, "promoted values") }
    assert(!m.set("1", 42) && m.get("1")? == 42 && m.remove("1"), "hash")
    m.clear()
    assert(m.is_empty() && m.capacity() == 16 && !m.contains("2"), "hash clear")
    for i in 0..5002 { assert(m.set(i64_to_str(i), i), "grow") }
    assert(m.capacity() == 8192 && m.keys().len() == 5002, "capacity")
    for i in 0..5002 { assert(m.get(i64_to_str(i))? == i, "rehash") }
}

fn error(s: str) -> i64 {
    handle { parse(s)?; -1 } with {
        throw(e: JsonErr) => match e {
            .InvalidNumber(i) => i
            .InvalidEscape(i) => 100 + i
            .NestingTooDeep(i) => 200 + i
            _ => -2
        }
    }
}

struct Data { pub text: str, pub n: i64 }
fn snapshot(v: Json) -> str { stringify(v) }
fn json() throws JsonErr {
    let nested = "[{\"child\":[1,2]}]"
    let doc = parse(nested)?
    assert(snapshot(doc) == nested && stringify(doc) == nested, "recursive deep copy")
    let data = Data { text: "中文", n: -9223372036854775808 }
    var out = Vec[u8].new()
    write_json(mut out, data)
    let raw = to_json(data)
    assert(raw == "{\"text\":\"中文\",\"n\":-9223372036854775808}" && str_from_bytes(out) == raw, "write")
    assert(to_json(from_json[Data](raw)?) == raw, "read")
    let ints = "[-9223372036854775808,9223372036854775807,-0]"
    assert(stringify(parse(ints)?) == "[-9223372036854775808,9223372036854775807,0]", "limits")
    let text = "[\"\",\"猫\",\"A\\nB\",\"\\uD83D\\uDE00\",\"C\\tD\"]"
    assert(stringify(parse(text)?) == "[\"\",\"猫\",\"A\\nB\",\"😀\",\"C\\tD\"]", "chunks")
    var bytes = Vec[u8].new()
    for i in 0..32 { bytes.push(u8.truncate(i)) }
    let control = str_from_bytes(bytes)
    let value: Json = .Str(control)
    assert(as_str(parse(stringify(value))?)? == control, "controls")
    assert(error(" 9223372036854775808") == 1 && error("[-9223372036854775809]") == 1, "overflow")
    assert(error("\"\\q\"") == 102 && error("\"\\uD800\\u12xz\"") == 111, "escape offsets")
    assert(error("\"\\uDC00\"") == 102 && error("\"\\uD800\\u0000\"") == 102, "surrogates")
    var deep = "0"
    for i in 0..128 { deep = "[" + deep + "]" }
    assert(stringify(parse(deep)?) == deep && error("[" + deep + "]") == 328, "depth")
}

fn main() {
    handle { maps()? } with { throw(e) => panic("map") }
    handle { json()? } with { throw(e) => panic("json") }
    println("ok")
}
RN

build/rayn2 lint --deny-warnings bench/json_roundtrip.rn
python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import re
from statistics import median
import subprocess as sp
import sys
from time import perf_counter_ns

tmp = Path(sys.argv[1])
compiler = 'build/rayn2'

def wasm(name, *flags):
    src = tmp / (name + '.rn')
    dst = tmp / (name + '.wasm')
    ir = tmp / (name + '.wasm.ll')
    sp.check_call([compiler, 'build', '--target=wasm32', *flags, src, '-o', dst, '--emit-llvm', ir])
    return ir.read_text()

def three(name, expected, *flags):
    src = tmp / (name + '.rn')
    ir = tmp / (name + '.ll')
    sp.check_call([compiler, 'check', *flags, src])
    for mode in ['tier0', 'release']:
        exe = tmp / (name + '.' + mode)
        emit = ['--emit-llvm', ir] if mode == 'release' else []
        sp.check_call([compiler, 'build', '--' + mode, *flags, src, '-o', exe, *emit])
        out = sp.check_output(['sh', '-ec', 'ulimit -s 1024; exec "$1"', '_', exe])
        assert out == (expected + '\n').encode(), (name, mode, out)
    w = wasm(name, *flags)
    for host in ['node', 'bun']:
        data = sp.check_output([host, 'bench/run_wasm.cjs', tmp / (name + '.wasm'), '1'])
        assert json.loads(data)['stdout'] == expected + '\n', (name, host, data)
    return ir.read_text(), w

# Function definitions follow declaration order. Ignore generated SSA numbers.
def functions(ir, module=0):
    return re.findall(r'^define [^\n]*@m%d_f\d+\((.*?)\) \{\n(.*?)^\}' % module, ir, re.M | re.S)

for ir in three('attrs', '42'):
    params = [re.sub(r' %r\d+', '', sig) for sig, _ in functions(ir)]
    assert params == [
        'ptr readonly', 'ptr, ptr readonly', 'ptr readonly, ptr readonly',
        'ptr readonly', 'ptr noalias', 'ptr noalias %sret',
        'ptr noalias, ptr', 'ptr, ptr',
        'ptr noalias, ptr readonly, i64', 'ptr readonly, ptr noalias, i64', ''
    ], params
    assert ir.count('musttail call') == 2
    helpers = re.findall(r'^define .*@__(?:perform|sync).*', ir, re.M)
    assert helpers and all('noalias' not in s and 'readonly' not in s for s in helpers)
for ir in three('ctl', '5'):
    assert '@llvm.assume' not in ir
    steps = re.findall(r'^define .*@__step_.*', ir, re.M)
    assert steps and all('noalias' not in s and 'readonly' not in s for s in steps)
pure = wasm('pure', '--export-pub')
assert 'noalias' not in pure and 'readonly' not in pure
sp.check_call(['node', '-e', '''
const m = new WebAssembly.Module(require('fs').readFileSync(process.argv[1]));
if (WebAssembly.Module.imports(m).length || new WebAssembly.Instance(m).exports.add(2n,3n) !== 5n)
    throw Error('scalar export ABI');
''', tmp / 'pure.wasm'])
print('PASS pointer attributes, aliasing, sync/ctl, musttail and scalar exports')

assume = 'call void @llvm.assume(i1 '
native, guest = three('positive', '16')
for ir in [native, guest]:
    counts = [body.count(assume) for _, body in functions(ir)]
    assert counts == [2, 1, 1, 0, 1, 4, 0], counts
    assert ir.count('declare void @llvm.assume(i1)') == 1
opt = sp.check_output(['clang', '-O2', '-S', '-emit-llvm', tmp / 'positive.ll', '-o', '-'], text=True)
for marker in ['dead_check_marker', 'dead_ensures_marker']:
    assert marker in native and marker not in opt, marker
for ir in three('drop', '1'):
    # Only the result bound survives. v.len() would read a consumed owner.
    assert ir.count(assume) == 1 and 'icmp sge i64' in functions(ir)[-1][1]
for ir in three('sret', 'OK'):
    body = functions(ir)[-1][1]
    assert body.index('call ') < body.index('load %rn.str') < body.index(assume)
bridge = functions(wasm('bridge', '--export-pub'))[-1][1]
assert bridge.index('call i64 @m0_') < bridge.index('@__rayn_failure') < bridge.index('br i1') < bridge.index('ret i64 zeroinitializer') < bridge.index(assume)
for ir in three('negative', '4'):
    assert '@llvm.assume' not in ir
checked = '--checked-overflow'
for ir in three('checks', '7', checked):
    assert '@llvm.assume' not in ir
for ir in three('proof', '5', checked):
    assert ir.count(assume) == 3 and 'sadd.with.overflow' not in ir
for mode in ['tier0', 'release']:
    exe = tmp / ('overflow.' + mode)
    emit = ['--emit-llvm', tmp / 'overflow.ll'] if mode == 'release' else []
    sp.check_call([compiler, 'build', checked, '--' + mode, tmp / 'overflow.rn', '-o', exe, *emit])
    sp.check_call([exe])
    p = sp.run([exe, 'overflow'], capture_output=True)
    assert p.returncode == 1 and not p.stdout and p.stderr == b'integer overflow\n', p
ir = (tmp / 'overflow.ll').read_text()
assert '@llvm.assume' not in ir and ir.count('call { i64, i1 } @llvm.sadd.with.overflow') == 1
print('PASS check/requires/ensures, recursion, ownership, Wasm guard, optimized IR and overflow')

three('std', 'ok', checked)
print('PASS StrMap promotion, JSON offsets, escaping, limits, depth and reflection')

base = 'bench/json_roundtrip'
src = base + '.rn'
release, tier0, c = tmp / 'native', tmp / 'tier0', tmp / 'reference'
sp.check_call([compiler, 'build', '--release', src, '--emit-llvm', tmp / 'json.ll', '-o', release])
sp.check_call([compiler, 'build', '--tier0', src, '-o', tier0])
sp.check_call([compiler, 'build', '--target=wasm32', src, '-o', tmp / 'json.wasm'])
sp.check_call(['clang', '-std=c11', '-O2', base + '.c', '-o', c])
ir = (tmp / 'json.ll').read_text()
lib = functions(ir, 1)
assert all('call void @copy' not in body for _, body in functions(ir, 0) + lib)
assert lib and all('@rn_i64_to_str' not in body for _, body in lib)
cursor = re.search(r'^(%t\d+) = type \{ %rn.str, i64, i64, i64 \}', ir, re.M)[1]
# parse owns the cursor. Private methods receive its address as the first non-sret argument.
methods = [b for sig, b in lib if cursor in b and sig.removeprefix('ptr noalias %sret, ').startswith('ptr ')]
assert len(methods) >= 10 and all('__Locals' not in b for b in methods), len(methods)
checksum = b'362160 517770 17259\n'
assert sp.check_output([tier0]) == checksum
samples = {release: [], c: []}
for _ in range(5):
    for exe in samples:
        start = perf_counter_ns()
        output = sp.check_output([exe])
        samples[exe].append((perf_counter_ns() - start) / 1e6)
        assert output == checksum, (exe, output)
native_ms, c_ms = median(samples[release]), median(samples[c])
print(f'json_roundtrip (median 5) Native {native_ms:.3f} ms, C {c_ms:.3f} ms, ratio {native_ms/c_ms:.3f}x')
assert native_ms / c_ms <= 1.65, samples
result = json.loads(sp.check_output(['node', 'bench/run_wasm.cjs', tmp / 'json.wasm', '5']))
assert result['stdout'].encode() == checksum, result
print(f"PASS four-way checksum {result['stdout'].strip()}, Wasm32 Node {result['median_ns']/1e6:.3f} ms")
PY

# Linear memory can only grow. Read its high-water mark after _start returns.
node - "$tmp/json.wasm" <<'JS'
const { WASI } = require('node:wasi');
const wasi = new WASI({ version: 'preview1', returnOnExit: true });
const mod = new WebAssembly.Module(require('node:fs').readFileSync(process.argv[2]));
const inst = new WebAssembly.Instance(mod, { wasi_snapshot_preview1: wasi.wasiImport });
if (wasi.start(inst) !== 0) throw Error('json_roundtrip failed');
const bytes = inst.exports.memory.buffer.byteLength;
if (bytes > 4 * 1024 * 1024) throw Error('Wasm memory exceeded 4 MiB: ' + bytes);
console.log('PASS Wasm32 peak linear memory', bytes, 'bytes');
JS
