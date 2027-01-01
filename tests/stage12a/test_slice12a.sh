#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/shared.rn" <<'RN'
pub copy struct Keys { pub default: i64, pub class: bool }
RN
cat >"$tmp/api.rn" <<'RN'
use shared.{Keys}
use std.json.{JsonErr, parse, stringify}

pub copy struct Mixed { pub flag: bool, pub id: i64, pub tag: u8, pub score: f64, pub active: bool }
pub copy struct Empty {}

pub fn id_str(s: str) -> str { s }
pub fn slice_str(s: str) -> str { s.slice(1, s.len() - 1) }
pub fn concat(a: str, b: str) -> str { a + b }
pub fn literal() -> str { "const" }
pub fn digits(n: i64) -> str { i64_to_str(n) }
pub fn decode(v: Vec[u8]) -> str { str_from_bytes(v) }
pub fn length(s: str) -> i64 { s.len() }
pub fn first(s: str) -> u8 { s.byte_at(0) }
pub fn show(s: str) { println(s) }
pub fn fail(s: str) -> str { panic(s) }
pub fn fail_bytes(v: Vec[u8]) { panic("bad") }
pub fn fail_move(v: Vec[u8]) { var w = v; w.push(b'x'); assert(w.len() == 0, "bad") }
fn out_of_bounds(v: Vec[u8]) -> u8 { v[v.len()] }
pub fn fail_nested(a: Vec[u8], b: Vec[u8]) -> Vec[u8] {
    let _ = out_of_bounds(b)
    append(a)
}
pub fn log_bytes(v: Vec[u8]) -> i64 { println("hello"); v.len() }
pub fn err_bytes(v: Vec[u8]) -> i64 { eprintln("warn"); v.len() }
pub fn exit_bytes(v: Vec[u8], code: i64) {
    var local = Vec[u8].new()
    for i in 0..4096 { local.push(b'a') }
    exit(code)
}
pub fn oob_set(v: Vec[u8]) { var outer = Vec[Vec[u8]].new(); outer.set(0, v) }
pub fn oob_assign(v: Vec[u8]) -> i64 { var outer = Vec[Vec[u8]].new(); outer[0] = v; outer.len() }
pub fn oob_push(v: Vec[u8]) { var outer = Vec[Vec[Vec[u8]]].new(); outer[0].push(v) }
effect Yield { ctl emit(x: i64) -> i64 }
fn do_yield(v: Vec[u8]) -> u8 with Yield { let _ = Yield.emit(1); v[v.len()] }
fn do_yield_ok(v: Vec[u8]) -> u8 with Yield { let x = Yield.emit(1); v[0] + u8.truncate(x) }
fn do_yield_mut(v: Vec[u8], mut slot: i64) -> i64 with Yield { slot = Yield.emit(v.len()); slot }
pub fn ctl_panic(v: Vec[u8]) -> u8 { handle { do_yield(v) } with { Yield.emit(x) => resume(x + 1) } }
pub fn ctl_arm_panic(v: Vec[u8]) -> u8 { handle { do_yield(v) } with { Yield.emit(x) => panic("arm") } }
pub fn ctl_ok(v: Vec[u8]) -> u8 { handle { do_yield_ok(v) } with { Yield.emit(x) => resume(x + 1) } }
pub fn ctl_v_mut(v: Vec[u8]) -> i64 {
    var outer = Vec[i64].new()
    handle { do_yield_mut(v, mut outer[0]) } with { Yield.emit(x) => resume(x + 1) }
}

pub fn id_bytes(v: Vec[u8]) -> Vec[u8] { v }
pub fn append(v: Vec[u8]) -> Vec[u8] { var w = v; w.push(b'*'); w }
pub fn cleared(v: Vec[u8]) -> Vec[u8] { var w = v; w.push(b'x'); w.clear(); w }
pub fn concat_bytes(a: Vec[u8], b: Vec[u8]) -> Vec[u8] {
    var w = a
    for x in b { w.push(x) }
    w
}
pub fn mixed(m: Mixed) -> Mixed { m }
pub fn empty(e: Empty) -> Empty { e }
pub fn keys(k: Keys) -> Keys { k }
pub fn combine(s: str, v: Vec[u8], m: Mixed, yes: bool) -> bool {
    yes && m.flag && m.id == s.len() && m.tag == v[0] && m.score == 1.5 && !m.active
}
fn loop_str(n: i64, s: str) -> str {
    if n == 0 { s } else { become loop_str(n - 1, s) }
}
pub fn tail(s: str) -> str { become loop_str(100000, s) }
pub fn collide(__raw: str, __r: str, __p0: str, __allocStr: str, ret_ptr: i64, function: str,
               __l0: str, __readStr: str, __allocStruct_Mixed: Mixed) -> str {
    __raw + __r + __p0 + __allocStr + i64_to_str(ret_ptr) + function + __l0 + __readStr + i64_to_str(__allocStruct_Mixed.id)
}
pub fn normalize_json(s: str) -> str {
    handle { stringify(parse(s)?) } with { throw(e: JsonErr) => "invalid" }
}
pub fn main() { println("main") }
RN

rayn() {
    cmd=$1
    shift
    build/rayn2 "$cmd" --target=wasm32 --export-pub "$tmp/api.rn" "$@"
}
rayn check
rayn lint
for base in api repeat; do
    rayn build -o "$tmp/$base.wasm" --emit-llvm "$tmp/$base.ll" --emit-dts "$tmp/$base.d.ts" --emit-esm "$tmp/$base.mjs"
done
rayn build -o "$tmp/solo.wasm" --emit-dts "$tmp/solo.d.ts"
for ext in ll wasm d.ts mjs; do cmp "$tmp/api.$ext" "$tmp/repeat.$ext"; done
for ext in wasm d.ts; do cmp "$tmp/api.$ext" "$tmp/solo.$ext"; done
test "$(grep -c '^declare ptr @rn_alloc(i64)' "$tmp/api.ll")" = 1
test "$(grep -c '^declare void @llvm.memcpy.p0.p0.i32' "$tmp/api.ll")" = 1
test "$(grep -c '^export interface Mixed ' "$tmp/api.d.ts")" = 1
grep -q '"default": bigint;' "$tmp/api.d.ts"
grep -q '"class": boolean;' "$tmp/api.d.ts"
if grep -E '^[[:space:]]*import[[:space:]]' "$tmp/api.mjs" || grep -F -e "$PWD" -e "$tmp" "$tmp/api.mjs"; then exit 1; fi
echo 'PASS check, lint, deterministic builds and standalone declarations'

echo 'pub fn add(a: i64, b: i64) -> i64 { a + b }' >"$tmp/pure.rn"
build/rayn2 build --target=wasm32 --export-pub "$tmp/pure.rn" -o "$tmp/pure.wasm" \
    --emit-llvm "$tmp/pure.ll" --emit-dts "$tmp/pure.d.ts" --emit-esm "$tmp/pure.mjs"
if grep -F '__rayn_wasm_' "$tmp/pure.ll" "$tmp/pure.d.ts" "$tmp/pure.mjs"; then exit 1; fi

cat >"$tmp/str_only.rn" <<'RN'
pub fn alloc_panic(s: str) -> str {
    var v = Vec[u8].new()
    for i in 0..4096 { v.push(b'z') }
    panic(s)
}
RN
build/rayn2 build --target=wasm32 --export-pub "$tmp/str_only.rn" -o "$tmp/str_only.wasm" \
    --emit-llvm "$tmp/str_only.ll" --emit-esm "$tmp/str_only.mjs"
if grep -F 'llvm.memcpy.p0.p0.i32' "$tmp/str_only.ll"; then exit 1; fi
grep -q 'define internal void @__rayn_check_panic()' "$tmp/str_only.ll"

cat >"$tmp/run.mjs" <<'JS'
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {instantiateSync, load, RaynExitError} from './api.mjs';
import {load as loadStrOnly, RaynExitError as StrOnlyExitError} from './str_only.mjs';
const pure = new WebAssembly.Module(readFileSync('pure.wasm'));
assert.deepEqual(WebAssembly.Module.imports(pure), []);
assert.deepEqual(WebAssembly.Module.exports(pure).map(x => x.name), ['memory', 'add']);
let stdout = '', stderr = '';
const options = {wasi: {stdout: s => stdout += s, stderr: s => stderr += s}};
const inst = await load('api.wasm', options);
const {exports: e, raw, memory} = inst;
for (const imp of WebAssembly.Module.imports(inst.module)) {
  assert.equal(imp.module, 'wasi_snapshot_preview1');
  assert.ok(['fd_write', 'proc_exit'].includes(imp.name));
}
const dts = readFileSync('api.d.ts', 'utf8');
const body = dts.match(/interface RaynWasmExports [^{]+{\n([^}]+)}/)[1];
const names = body.trim().split('\n').map(line => {
  if (line.trim() === 'readonly memory: WebAssembly.Memory;') return 'memory';
  const [, name, args] = line.match(/^ *(\w+)\(([^)]*)\):/);
  assert.equal(raw[name].length, args ? args.split(',').length : 0, name);
  return name;
});
assert.deepEqual(names, WebAssembly.Module.exports(inst.module).map(x => x.name));
assert.deepEqual(names.slice(-2), ['__rayn_wasm_alloc', '__rayn_wasm_free']);
assert.ok(names.includes('_start') && names.includes('main'));
assert.equal(raw.__rayn_wasm_alloc(0), 0);
raw.__rayn_wasm_free(0);
e._start();
e.main();
e.show('你好🦀');
assert.equal(stdout, 'main\nmain\n你好🦀\n');
// fd_write must reacquire memory after a user hook reenters Wasm.
const large = 'x'.repeat(2000000);
let outputText = '';
const reentrant = instantiateSync(inst.module, {wasi: {stdout(chunk) {
  outputText += chunk;
  if (chunk === 'grow') assert.equal(reentrant.exports.id_str(large),large);
}}});
const initialSize = reentrant.memory.buffer.byteLength;
reentrant.exports.show('grow');
assert.equal(outputText,'grow\n');
assert.ok(reentrant.memory.buffer.byteLength > initialSize);
for (const s of ['', 'ascii', '你好🦀', '\ufeffBOM', 'a\0b', '汉🦀'.repeat(40000)]) {
  assert.equal(e.id_str(s), s);
  assert.equal(e.slice_str('[' + s + ']'), s);
  assert.equal(e.length(s), BigInt(new TextEncoder().encode(s).length));
}
assert.equal(e.first('🦀'), 240);
assert.equal(e.concat('a\0', '好'), 'a\0好');
assert.equal(e.literal(), 'const');
assert.equal(e.digits(-(2n**63n)), '-9223372036854775808');
assert.equal(e.tail('tail'), 'tail');
assert.equal(e.decode(new TextEncoder().encode('a\0好')), 'a\0好');
const b = Uint8Array.of(19,0,255,1,5).subarray(1,4);
const empty = new Uint8Array(0);
for (const v of [b, empty]) {
  const copy = e.id_bytes(v);
  assert.deepEqual(copy, v);
  assert.notEqual(copy.buffer, memory.buffer);
  assert.deepEqual(e.append(v), Uint8Array.of(...v,42));
  assert.deepEqual(e.cleared(v), empty);
  for (const w of [b, empty]) assert.deepEqual(e.concat_bytes(v,w), Uint8Array.of(...v,...w));
}
assert.deepEqual(b, Uint8Array.of(0,255,1));
// Force memory.grow during the first allocation with two aliased input views.
const fresh = instantiateSync(inst.module);
const n = 131072;
const addr = fresh.raw.__rayn_wasm_alloc(n);
const alias = new Uint8Array(fresh.memory.buffer, addr, n);
alias.fill(19);
const before = fresh.memory.buffer.byteLength;
const joined = fresh.exports.concat_bytes(alias, alias.subarray(1,3));
assert.ok(fresh.memory.buffer.byteLength > before);
assert.deepEqual(joined, new Uint8Array(n+2).fill(19));
fresh.raw.__rayn_wasm_free(addr);

const m = {flag:true, id:3n, tag:255, score:1.5, active:false};
for (const obj of [m, {...m,id:2n**63n-1n,score:-0}, {flag:false,id:-(2n**63n),tag:0,score:NaN,active:true}]) {
  assert.deepEqual(e.mixed(obj), obj);
}
assert.deepEqual(e.keys({default:-1n,class:true}), {default:-1n,class:true});
assert.deepEqual(e.empty({}), {});
raw.empty(0,0);
assert.equal(e.combine('汉', Uint8Array.of(255), m, true), true);
assert.equal(e.combine('汉', Uint8Array.of(255), m, false), false);
assert.equal(e.collide('a','b','c','d',4n,'e','f','g',m), 'abcd4efg3');
assert.equal(e.normalize_json(' { "a" : [ 1, true, "汉" ] } '), '{"a":[1,true,"汉"]}');
assert.equal(e.normalize_json('{'), 'invalid');

// Check the raw layout independently of generated codecs and of each other.
const input = raw.__rayn_wasm_alloc(40), output = raw.__rayn_wasm_alloc(40);
assert.equal(input % 32, 0);
const write = new DataView(memory.buffer,input,40);
write.setUint8(0,1);
write.setBigInt64(8,-123n,true);
write.setUint8(16,255);
write.setFloat64(24,-0,true);
write.setUint8(32,1);
raw.mixed(output,input);
const read = new DataView(memory.buffer,output,40);
assert.equal(read.getUint8(0),1);
assert.equal(read.getBigInt64(8,true),-123n);
assert.equal(read.getUint8(16),255);
assert.equal(read.getFloat64(24,true),-0);
assert.equal(read.getUint8(32),1);
raw.id_bytes(output,input,3);
const vec = new DataView(memory.buffer,output,24);
const data = vec.getUint32(0,true);
assert.notEqual(data,input);
assert.equal(vec.getBigInt64(8,true),3n);
assert.equal(vec.getBigInt64(16,true),3n);
assert.equal(new Uint8Array(memory.buffer)[data],1);
raw.__rayn_wasm_free(data);
raw.__rayn_wasm_free(input);
raw.__rayn_wasm_free(output);

// A separate instance prevents large free blocks from hiding small leaks.
const small = instantiateSync(inst.module, options);
const api = small.exports;
const text = 'x'.repeat(4096), bytes = new Uint8Array(4096).fill(42);
const loops = {
  length: () => assert.equal(api.length(text),4096n),
  id_str: () => assert.equal(api.id_str(text),text),
  id_bytes: () => assert.deepEqual(api.id_bytes(bytes),bytes),
  cleared: () => assert.deepEqual(api.cleared(bytes),empty),
  mixed: () => assert.deepEqual(api.mixed(m),m),
  badString: () => assert.throws(() => api.concat(text,17),TypeError),
  badBytes: () => assert.throws(() => api.id_bytes('bytes'),TypeError),
  badField: () => assert.throws(() => api.mixed({...m,id:1}),TypeError),
  missingField: () => assert.throws(() => api.mixed({flag:true,id:1n}),TypeError),
};
for (const [name, test] of Object.entries(loops)) {
  test();
  const size = small.memory.buffer.byteLength;
  for (let i=0; i<1000; i++) test();
  assert.equal(small.memory.buffer.byteLength,size,name);
}
// Exercise direct panic, move + reallocation, and caller-owned slots on a nested guard.
let diagnostics = '';
const panics = instantiateSync(inst.module, {wasi: {stderr(chunk) {
  diagnostics += chunk;
  if (chunk === 'bad') assert.equal(panics.exports.id_str('ok'),'ok');
}}});
for (const [name, args, message] of [
  ['fail_bytes', [bytes], 'bad'],
  ['fail_move', [bytes], 'bad'],
  ['fail_nested', [bytes,bytes], 'index out of bounds'],
  ['oob_set', [bytes], 'index out of bounds'],
  ['oob_assign', [bytes], 'index out of bounds'],
  ['oob_push', [bytes], 'index out of bounds'],
  ['ctl_panic', [bytes], 'index out of bounds'],
  ['ctl_arm_panic', [bytes], 'arm'],
  ['ctl_v_mut', [bytes], 'index out of bounds'],
]) {
  function run() {
    diagnostics = '';
    assert.throws(() => panics.exports[name](...args), err => err instanceof RaynExitError && err.exitCode === 1);
    assert.equal(diagnostics,message + '\n');
  }
  run();
  const size = panics.memory.buffer.byteLength;
  for (let i=0; i<1000; i++) run();
  assert.equal(panics.memory.buffer.byteLength,size,name);
  assert.deepEqual(panics.exports.id_bytes(bytes),bytes);
}
// Normal ctl path returns exact value and does not double-free or leak.
assert.equal(panics.exports.ctl_ok(bytes), 44);
{
  const size = panics.memory.buffer.byteLength;
  for (let i=0; i<1000; i++) assert.equal(panics.exports.ctl_ok(bytes), 44);
  assert.equal(panics.memory.buffer.byteLength, size, 'ctl_ok');
}
// exit(code) unwinds Vec[u8] input copies and local Vecs while preserving exitCode and onExit.
for (const code of [0, 42]) {
  let exitSeen = -1;
  const exiter = instantiateSync(inst.module, {wasi: {onExit: c => { exitSeen = c; }}});
  const run = () => {
    exitSeen = -1;
    assert.throws(() => exiter.exports.exit_bytes(bytes, BigInt(code)),
      err => err instanceof RaynExitError && err.exitCode === code);
    assert.equal(exitSeen, code);
  };
  run();
  const size = exiter.memory.buffer.byteLength;
  for (let i=0; i<1000; i++) run();
  assert.equal(exiter.memory.buffer.byteLength, size, 'exit_bytes_' + code);
  assert.deepEqual(exiter.exports.id_bytes(bytes), bytes);
}
// stdout/stderr throwing JS errors or reentering panic must unwind Wasm Vecs with 0 leak.
{
  const boom = new Error('stdout-boom');
  let exitCalls = 0;
  const thrower = instantiateSync(inst.module, {wasi: {
    stdout() { throw boom; },
    onExit() { exitCalls += 1; },
  }});
  const run = () => assert.throws(() => thrower.exports.log_bytes(bytes), err => err === boom);
  run();
  const size = thrower.memory.buffer.byteLength;
  for (let i=0; i<1000; i++) run();
  assert.equal(thrower.memory.buffer.byteLength, size, 'stdout_throw');
  assert.equal(exitCalls, 0);
  assert.deepEqual(thrower.exports.id_bytes(bytes), bytes);
}
{
  let stderrText = '';
  const reenterPanic = instantiateSync(inst.module, {wasi: {
    stdout() { reenterPanic.exports.fail_bytes(bytes); },
    stderr(chunk) { stderrText += chunk; },
  }});
  const run = () => {
    stderrText = '';
    assert.throws(() => reenterPanic.exports.log_bytes(bytes),
      err => err instanceof RaynExitError && err.exitCode === 1);
    assert.equal(stderrText, 'bad\n');
  };
  run();
  const size = reenterPanic.memory.buffer.byteLength;
  for (let i=0; i<1000; i++) run();
  assert.equal(reenterPanic.memory.buffer.byteLength, size, 'stdout_reenter_panic');
  assert.deepEqual(reenterPanic.exports.id_bytes(bytes), bytes);
}
{
  let stderrText = '';
  const reenterCaught = instantiateSync(inst.module, {wasi: {
    stdout(chunk) {
      if (chunk === 'hello') {
        assert.throws(() => reenterCaught.exports.fail_bytes(bytes),
          err => err instanceof RaynExitError && err.exitCode === 1);
      }
    },
    stderr(chunk) { stderrText += chunk; },
  }});
  const run = () => {
    stderrText = '';
    assert.equal(reenterCaught.exports.log_bytes(bytes), 4096n);
    assert.equal(stderrText, 'bad\n');
  };
  run();
  const size = reenterCaught.memory.buffer.byteLength;
  for (let i=0; i<1000; i++) run();
  assert.equal(reenterCaught.memory.buffer.byteLength, size, 'stdout_reenter_caught');
}
{
  const errBoom = new Error('stderr-boom');
  const errThrower = instantiateSync(inst.module, {wasi: {stderr() { throw errBoom; }}});
  for (const name of ['err_bytes', 'fail_bytes']) {
    const run = () => assert.throws(() => errThrower.exports[name](bytes), err => err === errBoom);
    run();
    const size = errThrower.memory.buffer.byteLength;
    for (let i=0; i<1000; i++) run();
    assert.equal(errThrower.memory.buffer.byteLength, size, 'stderr_throw_' + name);
    assert.deepEqual(errThrower.exports.id_bytes(bytes), bytes);
  }
}
// Non-scalar module without Vec[u8] parameters must still unwind local Vecs on panic.
{
  let strErr = '';
  const strOnly = await loadStrOnly('str_only.wasm', {wasi: {stderr: s => { strErr += s; }}});
  const run = () => {
    strErr = '';
    assert.throws(() => strOnly.exports.alloc_panic('boom'),
      err => err instanceof StrOnlyExitError && err.exitCode === 1);
    assert.equal(strErr, 'boom\n');
  };
  run();
  const size = strOnly.memory.buffer.byteLength;
  for (let i=0; i<1000; i++) run();
  assert.equal(strOnly.memory.buffer.byteLength, size, 'str_only_local_vec_panic');
}
console.log('PASS reentrant stdout growth and Vec/exit/stdout/oob/ctl/str-only panic cleanup (1000 calls each, 0 pages grown)');
assert.throws(() => api.fail('failed'), err => err instanceof RaynExitError && err.exitCode === 1);
assert.equal(stderr,'failed\n');
assert.deepEqual(api.id_bytes(bytes),bytes);
assert.throws(() => raw.__rayn_wasm_alloc(-1), RaynExitError);
assert.equal(stderr, 'failed\nallocation failed\n');
console.log('PASS raw ABI, ESM, std.json, aliasing, exceptions and 1000 calls per case (0 pages grown)');
JS
(cd "$tmp" && node run.mjs && bun run.mjs)

cat >"$tmp/good.ts" <<'TS'
import {load, instantiate, instantiateSync, RaynExitError} from './api';
import type {Mixed, Empty, Keys, RaynExports, RaynModule, RaynLoadOptions, RaynWasmSource} from './api';
const opts: RaynLoadOptions = {wasi: {stdout: s => console.log(s), onExit: code => console.log(code)}};
const mod: RaynModule = await load('api.wasm', opts);
const src: RaynWasmSource = mod.module;
const e: RaynExports = instantiateSync(src).exports;
const m: Mixed = e.mixed({flag:true,id:42n,tag:255,score:1.2,active:false});
const keys: Keys = e.keys({default:1n,class:false});
const s: string = e.id_str('ok');
const v: Uint8Array = e.id_bytes(new Uint8Array(0));
const yes: boolean = e.combine(s, v, m, keys.class);
const empty: Empty = e.empty({});
const n: bigint = mod.raw.length(0,0);
mod.instance.exports.id_bytes(0,0,0);
(await instantiate(Promise.resolve(src))).exports.show(s);
const err: number = new RaynExitError(1).exitCode;
TS
cat >"$tmp/bad.ts" <<'TS'
import type {RaynExports, Mixed} from './api';
declare const e: RaynExports, m: Mixed;
e.mixed({...m,flag:1});
e.mixed({id:1n});
e.id_bytes('x');
e.id_str(new Uint8Array(1));
e.digits(42);
TS
types() { tsc --noEmit --strict --target es2022 --module esnext --pretty false "$1"; }
types "$tmp/good.ts"
if types "$tmp/bad.ts" >"$tmp/errors" 2>&1; then exit 1; fi
for line in 3 4 5 6 7; do
    grep -Eq "bad.ts\\($line,[0-9]+\\): error TS(2322|2345|2739)" "$tmp/errors" || { cat "$tmp/errors"; exit 1; }
done
echo 'PASS strict TypeScript positive and five negative cases'

python3 - "$tmp" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
src = tmp / 'bad.rn'
def reject(code, detail, expected='E0701'):
    src.write_text(code + '\n')
    for cmd in ['build', 'check', 'lint']:
        args = ['build/rayn2', cmd, '--target=wasm32', '--export-pub', '--format=json', src]
        if cmd == 'build':
            args.extend(['-o', tmp / 'bad.wasm'])
        result = subprocess.run(args, capture_output=True, text=True)
        assert result.returncode == 1 and not result.stderr, (code, result)
        diag, = json.loads(result.stdout)['diagnostics']
        assert diag['code'] == expected and detail in diag['message'], (code, cmd, diag)

for decl, detail in [
    ('copy struct P { pub x: i64 }', 'must be pub'),
    ('pub struct P { pub x: i64 }', 'must be copy'),
    ('pub soa struct P { pub x: i64 }', 'soa struct'),
    ('pub must struct P { pub x: i64 }', 'must struct'),
    ('pub copy struct P { x: i64 }', 'private field'),
    ('pub copy struct P { pub(read) x: i64 }', 'pub(read) field'),
    ('pub copy struct P { pub x: Simd[i64, 2] }', 'non-scalar field'),
    ('pub enum E { A, B }\npub copy struct P { pub x: E }', 'non-scalar field'),
    ('pub copy struct N { pub x: bool }\npub copy struct P { pub x: N }', 'non-scalar field'),
    ('pub copy struct P { pub x: str }', 'non-scalar field'),
    ('pub copy struct P { pub x: Vec[u8] }', 'non-scalar field'),
]:
    reject(decl + '\npub fn f(v: P) -> i64 { 0 }', detail)
    reject(decl + '\npub fn f() -> P { panic("bad") }', detail)
box = 'pub copy struct Box[T] { pub v: T }\n'
reject(box + 'pub fn f(x: Box[i64]) {}', 'generic struct')
reject(box + 'pub fn f(x: Box[str]) {}', "unsupported parameter type 'Box[str]': generic struct")
reject(box + 'pub fn f() -> Box[str] { panic("bad") }', "unsupported return type 'Box[str]': generic struct")
reject(box + 'fn internal(x: Box[str]) {}\npub fn f() {}', 'copy struct cannot contain non-copy field', 'E0305')
for ty in ['Vec[i64]', 'Vec[str]', 'Vec[Point]', 'Vec[soa Rows]']:
    header = 'pub copy struct Point { pub x: i64 }\npub soa struct Rows { pub x: i64 }\n'
    reject(header + f'pub fn f(x: {ty}) {{}}', 'has unsupported parameter type')
    reject(header + f'pub fn f() -> {ty} {{ panic("bad") }}', 'has unsupported return type')
for name in ['class','readonly','unique','keyof','infer','string','Uint8Array','PromiseLike','WebAssembly','RaynExports','RaynWasmSource']:
    reject(f'pub copy struct {name} {{ pub x: bool }}\npub fn f(x: {name}) {{}}',
           f"wasm export struct name '{name}' is reserved")
(tmp / 'other.rn').write_text('pub copy struct Keys { pub x: i64 }\n')
reject('use shared\nuse other\npub fn f(a: shared.Keys, b: other.Keys) {}',
       "wasm export struct name 'Keys' is ambiguous across modules")
print('PASS E0701 invalid signatures, reserved and ambiguous names in build/check/lint')
PY
