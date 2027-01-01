#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"
build/rayn2 build tests/stage8a/validate.rn -o "$tmp/validate"

python3 -u - "$tmp" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()
validator = tmp / 'validate'

def run(*args, status=0, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status and not p.stderr, (args, p.returncode, p.stdout, p.stderr)
    return p.stdout

def run_raw(*args, status=1, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status, (args, p.returncode, p.stdout, p.stderr)
    return p.stdout, p.stderr

def validate_json(data):
    obj = json.loads(data)
    v = subprocess.run([validator], input=data, capture_output=True)
    assert v.returncode == 0 and not v.stderr and v.stdout == data.rstrip(b'\n') + b'\n', (v, data)
    return obj

def run_node(script, *args):
    p = subprocess.run(['node', '-e', script, *args], capture_output=True, text=True)
    assert p.returncode == 0, (p.returncode, p.stdout, p.stderr)
    return p.stdout

# 1. Pure library mode (no main): all scalar types, ensures, become tail-call group,
#    internal handle, private helper, imported pub fn, impl pub method, TS keyword params.
(tmp / 'helper_mod.rn').write_text(
    'pub fn ext_add(x: i64) -> i64 { x + 100 }\n'
)

lib_src = tmp / 'pure_lib.rn'
lib_src.write_text('''use helper_mod.{ext_add}

struct Counter { v: i64 }
impl Counter {
    pub fn bump(self) -> i64 { self.v + 1 }
}

effect Tick {
    ctl step(x: i64) -> i64
}

fn secret_mul(a: i64, b: i64) -> i64 { a * b }

fn sum_loop(n: i64, acc: i64) -> i64 {
    if n <= 0 { acc } else { become sum_loop(n - 1, (acc * 3 + n) & 1073741823) }
}

pub fn add_i64(a: i64, b: i64) -> i64 { a + b }

pub fn mul_ext(a: i64, b: i64) -> i64 {
    let c = Counter { v: secret_mul(a, b) }
    ext_add(c.bump())
}

pub fn scale_f64(x: f64, factor: f64) -> f64 { x * factor }

pub fn next_byte(b: u8) -> u8 { b }

pub fn is_pos(x: i64) -> bool { x > 0 }

pub fn bool_and(a: bool, b: bool) -> bool { a && b }

pub fn noop(x: i64) { let _ = x + 1 }

pub fn clamp_nonneg(x: i64) -> i64
    ensures result >= 0
{
    if x < 0 { 0 } else { x }
}

pub fn sum_down(n: i64) -> i64 {
    become sum_loop(n, 0)
}

pub fn handled_eff(x: i64) -> i64 {
    handle {
        Tick.step(x)
    } with {
        Tick.step(v) => resume(v + 7)
    }
}

pub fn kw_params(function: i64, p_function: i64, default: f64, class: bool) -> i64 {
    let bonus = if class { 1 } else { 0 }
    function + p_function + bonus + if default > 0.0 { 10 } else { 0 }
}
''')

lib_wasm = tmp / 'pure_lib.wasm'
lib_dts = tmp / 'pure_lib.d.ts'
lib_ll = tmp / 'pure_lib.ll'

# Build with --emit-dts <file>, --emit-ir <file>, and --format=json
out = run('build', '--target=wasm32', str(lib_src), '-o', str(lib_wasm),
          '--emit-dts', str(lib_dts), '--emit-ir', str(lib_ll), '--format=json')
obj = validate_json(out)
assert obj['ok'] is True and obj['command'] == 'build'
assert obj['output'] == str(lib_wasm) and obj['dts'] == str(lib_dts), obj
assert list(obj.keys()) == ['version', 'command', 'ok', 'file', 'output', 'dts', 'diagnostics'], obj

# Determinism & --emit-dts=<file> form
lib_wasm2 = tmp / 'pure_lib2.wasm'
lib_dts2 = tmp / 'pure_lib2.d.ts'
run('build', '--target=wasm32', str(lib_src), '-o', str(lib_wasm2), f'--emit-dts={lib_dts2}')
assert lib_wasm.read_bytes() == lib_wasm2.read_bytes(), 'wasm output not deterministic'
assert lib_dts.read_bytes() == lib_dts2.read_bytes(), 'dts output not deterministic'

# rayn check --target=wasm32 --export-pub (text and json)
out_chk = run('check', '--target=wasm32', '--export-pub', '--format=json', str(lib_src))
chk_obj = validate_json(out_chk)
assert chk_obj['ok'] is True and chk_obj['command'] == 'check'
run('check', '--target=wasm32', '--export-pub', str(lib_src))

# Node.js end-to-end execution + .d.ts vs WebAssembly.Module.exports consistency
run_node(r'''
const fs = require('fs');
const assert = require('assert');
const wasmPath = process.argv[1];
const dtsPath = process.argv[2];

const bytes = fs.readFileSync(wasmPath);
const mod = new WebAssembly.Module(bytes);

const imports = WebAssembly.Module.imports(mod);
const importObj = imports.length === 0 ? {} : {
  wasi_snapshot_preview1: {
    fd_write() { return 0; },
    proc_exit(code) { throw { exitCode: code }; }
  }
};
const inst = new WebAssembly.Instance(mod, importObj);
const ex = inst.exports;

// Verify i64 -> bigint (including i64 bounds)
assert.strictEqual(typeof ex.add_i64(10n, 32n), 'bigint');
assert.strictEqual(ex.add_i64(10n, 32n), 42n);
assert.strictEqual(ex.add_i64(-5n, 3n), -2n);
assert.strictEqual(ex.add_i64(9223372036854775807n, 0n), 9223372036854775807n);
assert.strictEqual(ex.add_i64(-9223372036854775808n, 0n), -9223372036854775808n);

// Internal helper + impl + imported module work internally without being exported
assert.strictEqual(ex.mul_ext(6n, 7n), 143n);
assert.strictEqual(ex.secret_mul, undefined);
assert.strictEqual(ex.ext_add, undefined);
assert.strictEqual(ex.bump, undefined);
assert.strictEqual(ex._start, undefined);

// Verify f64 -> number
assert.strictEqual(typeof ex.scale_f64(2.5, -4.0), 'number');
assert.strictEqual(ex.scale_f64(2.5, -4.0), -10.0);
assert.ok(Object.is(ex.scale_f64(-0.0, 1.0), -0.0));

// Verify u8 -> i32 unsigned 0..255 truncation & zero-extension
assert.strictEqual(typeof ex.next_byte(255), 'number');
assert.strictEqual(ex.next_byte(255), 255);
assert.strictEqual(ex.next_byte(0), 0);
assert.strictEqual(ex.next_byte(256), 0);
assert.strictEqual(ex.next_byte(257), 1);
assert.strictEqual(ex.next_byte(-1), 255);

// Verify bool -> i32 normalization (0 or 1)
assert.strictEqual(typeof ex.is_pos(1n), 'number');
assert.strictEqual(ex.is_pos(1n), 1);
assert.strictEqual(ex.is_pos(0n), 0);
assert.strictEqual(ex.is_pos(-9n), 0);
assert.strictEqual(ex.bool_and(0, 1), 0);
assert.strictEqual(ex.bool_and(1, 1), 1);
assert.strictEqual(ex.bool_and(42, -7), 1);
assert.strictEqual(ex.bool_and(42, 0), 0);

// Verify void -> undefined
assert.strictEqual(ex.noop(123n), undefined);

// Verify ensures
assert.strictEqual(ex.clamp_nonneg(-99n), 0n);
assert.strictEqual(ex.clamp_nonneg(5n), 5n);

// Verify become tail-call group with mismatched arity (100,000 depth without stack overflow)
let expectedSum = 0n;
for (let k = 100000n; k > 0n; k--) expectedSum = (expectedSum * 3n + k) & 1073741823n;
assert.strictEqual(ex.sum_down(100000n), expectedSum);

// Verify internal handled effect
assert.strictEqual(ex.handled_eff(35n), 42n);

// Verify TS keyword params function
assert.strictEqual(ex.kw_params(2n, 3n, 1.5, 99), 16n);
assert.strictEqual(ex.kw_params(2n, 3n, -1.0, 0), 5n);

// Verify .d.ts matches WebAssembly.Module.exports 100%
const dts = fs.readFileSync(dtsPath, 'utf8');
const modExports = WebAssembly.Module.exports(mod);
const ifaceMatch = dts.match(/export interface RaynWasmExports extends WebAssembly\.Exports \{\n([\s\S]*?)\n\}/);
assert.ok(ifaceMatch, 'RaynWasmExports interface not found in .d.ts');
const lines = ifaceMatch[1].split('\n').map(l => l.trim()).filter(Boolean);
assert.strictEqual(lines.length, modExports.length, `Member count mismatch: ${lines.length} vs ${modExports.length}`);

for (let i = 0; i < modExports.length; i++) {
  const me = modExports[i];
  const line = lines[i];
  if (me.kind === 'memory') {
    assert.strictEqual(line, 'readonly memory: WebAssembly.Memory;');
  } else {
    assert.strictEqual(me.kind, 'function', `Unexpected export kind: ${me.kind}`);
    const m = line.match(/^([A-Za-z_][A-Za-z0-9_]*)\(([^)]*)\): (bigint|number|void);$/);
    assert.ok(m, `Invalid method declaration: ${line}`);
    assert.strictEqual(m[1], me.name, `Export order/name mismatch at ${i}: ${m[1]} vs ${me.name}`);
    const params = m[2].trim() === '' ? [] : m[2].split(',').map(s => s.trim());
    assert.strictEqual(params.length, ex[me.name].length, `Arity mismatch for ${me.name}`);
    // Ensure unique param names
    const pnames = params.map(p => p.split(':')[0].trim());
    assert.strictEqual(new Set(pnames).size, pnames.length, `Duplicate param names in ${line}`);
  }
}
''', str(lib_wasm), str(lib_dts))

# Verify TS keyword escaping in .d.ts explicitly
dts_text = lib_dts.read_text()
assert 'kw_params(p_function: bigint, p_function_1: bigint, p_default: number, p_class: number): bigint;' in dts_text, dts_text
assert '_start(): void;' not in dts_text, dts_text

# Real TypeScript type-checking with consumer .ts (positive + negative)
pos_ts = tmp / 'consumer_ok.ts'
pos_ts.write_text('''import type { RaynWasmInstance } from "./pure_lib";

export function useLib(inst: RaynWasmInstance): bigint {
  const a: bigint = inst.exports.add_i64(1n, 2n);
  const b: bigint = inst.exports.mul_ext(3n, 4n);
  const c: number = inst.exports.scale_f64(1.5, 2.0);
  const d: number = inst.exports.next_byte(255);
  const e: number = inst.exports.is_pos(a);
  const f: number = inst.exports.bool_and(e, 1);
  inst.exports.noop(b);
  const g: bigint = inst.exports.clamp_nonneg(-5n);
  const h: bigint = inst.exports.sum_down(10n);
  const i: bigint = inst.exports.handled_eff(1n);
  const j: bigint = inst.exports.kw_params(a, b, c + d + f, 1);
  return g + h + i + j;
}
''')

neg_ts = tmp / 'consumer_bad.ts'
neg_ts.write_text('''import type { RaynWasmInstance } from "./pure_lib";

export function badUse(inst: RaynWasmInstance): number {
  return inst.exports.add_i64(1, 2);
}
''')

tsc = shutil.which('tsc')
if tsc:
    r_ok = subprocess.run([tsc, '--noEmit', '--strict', '--target', 'es2022', '--module', 'esnext', str(pos_ts)],
                          capture_output=True, text=True)
    assert r_ok.returncode == 0, (r_ok.stdout, r_ok.stderr)
    r_bad = subprocess.run([tsc, '--noEmit', '--strict', '--target', 'es2022', '--module', 'esnext', str(neg_ts)],
                           capture_output=True, text=True)
    assert r_bad.returncode != 0 and 'bigint' in (r_bad.stdout + r_bad.stderr), (r_bad.returncode, r_bad.stdout, r_bad.stderr)
    print('PASS tsc --noEmit --strict (positive & negative)')

bun = shutil.which('bun')
if bun:
    r_bun = subprocess.run([bun, 'build', str(pos_ts), '--outdir', str(tmp / 'bun_out')],
                           capture_output=True, text=True)
    assert r_bun.returncode == 0, (r_bun.stdout, r_bun.stderr)

print('PASS pure library mode, Node.js WebAssembly interop & .d.ts consistency')

# 1b. Zero-import pure compute library (no trapping ops -> 0 WASI imports, Instance(mod, {}))
zero_src = tmp / 'zero_imp.rn'
zero_src.write_text('''pub fn xor_i64(a: i64, b: i64) -> i64 { a ^ b }
pub fn mul_f64(a: f64, b: f64) -> f64 { a * b }
pub fn id_u8(x: u8) -> u8 { x }
pub fn gt_zero(x: i64) -> bool { x > 0 }
''')
zero_wasm = tmp / 'zero_imp.wasm'
zero_dts = tmp / 'zero_imp.d.ts'
run('build', '--target=wasm32', str(zero_src), '-o', str(zero_wasm), '--emit-dts', str(zero_dts))
run_node(r'''
const fs = require('fs');
const assert = require('assert');
const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
assert.deepStrictEqual(WebAssembly.Module.imports(mod), []);
const inst = new WebAssembly.Instance(mod, {});
assert.strictEqual(inst.exports.xor_i64(0x55n, 0x0fn), 0x5an);
assert.strictEqual(inst.exports.mul_f64(3.0, 4.5), 13.5);
assert.strictEqual(inst.exports.id_u8(255), 255);
assert.strictEqual(inst.exports.gt_zero(1n), 1);
assert.strictEqual(inst.exports.gt_zero(0n), 0);
''', str(zero_wasm))
print('PASS zero-import pure compute library (0 WASI imports)')

# 2. Exported void function with WASI println side effect
io_src = tmp / 'io_lib.rn'
io_src.write_text('''pub fn greet(n: i64) {
    println("hi:" + i64_to_str(n))
}
''')
io_wasm = tmp / 'io_lib.wasm'
run('build', '--target=wasm32', str(io_src), '-o', str(io_wasm), '--export-pub')
io_out = run_node(r'''
const fs = require('fs');
const assert = require('assert');
const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
let out = '';
let mem = null;
const inst = new WebAssembly.Instance(mod, {
  wasi_snapshot_preview1: {
    fd_write(fd, iovs, iovs_len, nwritten) {
      const view = new DataView(mem.buffer);
      let written = 0;
      for (let i = 0; i < iovs_len; i++) {
        const ptr = view.getUint32(iovs + i * 8, true);
        const len = view.getUint32(iovs + i * 8 + 4, true);
        if (fd === 1) out += Buffer.from(mem.buffer, ptr, len).toString('utf8');
        written += len;
      }
      view.setUint32(nwritten, written, true);
      return 0;
    },
    proc_exit(code) { throw { exitCode: code }; }
  }
});
mem = inst.exports.memory;
assert.strictEqual(inst.exports.greet(77n), undefined);
process.stdout.write(out);
''', str(io_wasm))
assert io_out == 'hi:77\n', repr(io_out)
print('PASS void export with WASI stdout side effect')

# 3. Mixed mode: fn main() -> i64 + pub fn (also test --export-pub without --emit-dts)
mixed_src = tmp / 'mixed.rn'
mixed_src.write_text('''use helper_mod.{ext_add}
fn priv_fn(x: i64) -> i64 { x * 2 }
pub fn double_plus(x: i64) -> i64 { ext_add(priv_fn(x)) }
fn main() -> i64 {
    println("main-ran")
    0
}
''')
mixed_wasm = tmp / 'mixed.wasm'
mixed_dts = tmp / 'mixed.d.ts'
# First test --export-pub WITHOUT --emit-dts: JSON must not contain "dts"
out_no_dts = run('build', '--target=wasm32', str(mixed_src), '-o', str(mixed_wasm), '--export-pub', '--format=json')
obj_no_dts = validate_json(out_no_dts)
assert list(obj_no_dts.keys()) == ['version', 'command', 'ok', 'file', 'output', 'diagnostics'], obj_no_dts
assert not mixed_dts.exists()

# Then with --emit-dts
run('build', '--target=wasm32', str(mixed_src), '-o', str(mixed_wasm), '--emit-dts', str(mixed_dts))
assert '_start(): void;' in mixed_dts.read_text()
assert 'double_plus(x: bigint): bigint;' in mixed_dts.read_text()
assert 'priv_fn' not in mixed_dts.read_text()
assert 'ext_add' not in mixed_dts.read_text()

run_node(r'''
const fs = require('fs');
const assert = require('assert');
const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
const names = WebAssembly.Module.exports(mod).map(e => e.name);
assert.deepStrictEqual(names, ['memory', '_start', 'double_plus']);
let out = '';
let mem = null;
const inst = new WebAssembly.Instance(mod, {
  wasi_snapshot_preview1: {
    fd_write(fd, iovs, iovs_len, nwritten) {
      const view = new DataView(mem.buffer);
      let written = 0;
      for (let i = 0; i < iovs_len; i++) {
        const ptr = view.getUint32(iovs + i * 8, true);
        const len = view.getUint32(iovs + i * 8 + 4, true);
        if (fd === 1) out += Buffer.from(mem.buffer, ptr, len).toString('utf8');
        written += len;
      }
      view.setUint32(nwritten, written, true);
      return 0;
    },
    proc_exit(code) { throw { exitCode: code }; }
  }
});
mem = inst.exports.memory;
assert.strictEqual(inst.exports.double_plus(5n), 110n);
let code = -1;
try { inst.exports._start(); } catch (e) { code = e.exitCode; }
assert.strictEqual(code, 0);
assert.strictEqual(out, 'main-ran\n');
''', str(mixed_wasm))

# 4. pub fn main() -> i64 exports both _start and main
pub_main_src = tmp / 'pub_main.rn'
pub_main_src.write_text('pub fn main() -> i64 { 42 }\n')
pub_main_wasm = tmp / 'pub_main.wasm'
pub_main_dts = tmp / 'pub_main.d.ts'
run('build', '--target=wasm32', str(pub_main_src), '-o', str(pub_main_wasm), '--emit-dts', str(pub_main_dts))
pm_dts = pub_main_dts.read_text()
assert '_start(): void;' in pm_dts and 'main(): bigint;' in pm_dts, pm_dts
run_node(r'''
const fs = require('fs');
const assert = require('assert');
const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
assert.deepStrictEqual(WebAssembly.Module.exports(mod).map(e => e.name), ['memory', '_start', 'main']);
const inst = new WebAssembly.Instance(mod, {
  wasi_snapshot_preview1: {
    fd_write() { return 0; },
    proc_exit(code) { throw { exitCode: code }; }
  }
});
assert.strictEqual(inst.exports.main(), 42n);
let code = -1;
try { inst.exports._start(); } catch (e) { code = e.exitCode; }
assert.strictEqual(code, 42);
''', str(pub_main_wasm))
print('PASS mixed mode & pub fn main() mode')

# 5. Default wasm32 backward compatibility (no --export-pub / --emit-dts)
compat_src = tmp / 'compat.rn'
compat_src.write_text('''pub fn generic_id[T](x: T) -> T { x }
pub fn takes_str(s: str) -> str { s }
pub fn memory() -> i64 { 1 }
fn main() -> i64 {
    let s = takes_str("ok")
    generic_id[i64](s.len() - 2)
}
''')
compat_wasm = tmp / 'compat.wasm'
run('build', '--target=wasm32', str(compat_src), '-o', str(compat_wasm))
run_node(r'''
const fs = require('fs');
const assert = require('assert');
const mod = new WebAssembly.Module(fs.readFileSync(process.argv[1]));
assert.deepStrictEqual(WebAssembly.Module.exports(mod).map(e => e.name), ['memory', '_start']);
''', str(compat_wasm))
print('PASS default wasm32 backward compatibility')

# 6. Negative static validation cases (E0701 / E0302)
def expect_err(name, code_text, expected_code, expected_substr, cmd='build'):
    src = tmp / f'neg_{name}.rn'
    src.write_text(code_text)
    args = [cmd, '--target=wasm32', '--export-pub', '--format=json', str(src)]
    if cmd == 'build':
        args = [cmd, '--target=wasm32', '--export-pub', '--format=json', str(src), '-o', str(tmp / f'neg_{name}.wasm')]
    out, err = run_raw(*args, status=1)
    assert not err, (name, err)
    obj = validate_json(out)
    assert obj['ok'] is False and len(obj['diagnostics']) == 1, obj
    d = obj['diagnostics'][0]
    assert d['code'] == expected_code, (name, d)
    assert expected_substr in d['message'], (name, d)

expect_err('generic', 'pub fn id[T](x: T) -> T { x }\n', 'E0701', 'cannot be generic')
expect_err('vec_str_param', 'pub fn f(s: Vec[str]) -> i64 { s.len() }\n', 'E0701', "has unsupported parameter type 'Vec[str]'")
expect_err('vec_ret', 'pub fn f() -> Vec[i64] { Vec[i64].new() }\n', 'E0701', "has unsupported return type 'Vec[i64]'")
expect_err('vec_param', 'pub fn f(v: Vec[i64]) -> i64 { v.len() }\n', 'E0701', "has unsupported parameter type 'Vec[i64]'")
expect_err('struct_param', 'struct P { x: i64 }\npub fn f(p: P) -> i64 { p.x }\n', 'E0701', "has unsupported parameter type 'P'")
expect_err('enum_ret', 'enum E { A, B }\npub fn f() -> E { E.A }\n', 'E0701', "has unsupported return type 'E'")
expect_err('ref_param', 'pub fn f(r: ref i64) -> i64 { r }\n', 'E0701', "has unsupported parameter type 'ref i64'")
expect_err('simd_param', 'pub fn f(v: Simd[i64, 2]) -> i64 { 0 }\n', 'E0701', "has unsupported parameter type 'Simd[i64, 2]'")
expect_err('mut_param', 'pub fn f(mut x: i64) -> i64 { x += 1; x }\n', 'E0701', "cannot be mut")
expect_err('take_param', 'must struct Tok { x: i64 }\npub fn f(take t: Tok) -> i64 { t.x }\n', 'E0701', "cannot be take")
expect_err('effect', 'pub fn f() -> i64 with Clock { Clock.now() }\n', 'E0701', 'cannot declare effects')
expect_err('throws', 'struct Err { c: i64 }\npub fn f() -> i64 throws Err { throw Err { c: 1 } }\n', 'E0701', 'cannot declare effects')
expect_err('requires', 'pub fn f(x: i64) -> i64 requires x > 0 { x }\n', 'E0701', 'cannot declare requires')
expect_err('res_memory', 'pub fn memory() -> i64 { 0 }\n', 'E0701', "wasm export name 'memory' is reserved")
expect_err('res_start', 'pub fn _start() {}\n', 'E0701', "wasm export name '_start' is reserved")
expect_err('res_table', 'pub fn __indirect_function_table() {}\n', 'E0701', "wasm export name '__indirect_function_table' is reserved")
expect_err('res_rayn', 'pub fn __rayn_foo() {}\n', 'E0701', "wasm export name '__rayn_foo' is reserved")
expect_err('no_main_no_pub', 'fn priv_only() -> i64 { 1 }\n', 'E0302', 'expected fn main() or fn main() -> i64')
# Also verify rayn check catches E0701
expect_err('check_generic', 'pub fn id[T](x: T) -> T { x }\n', 'E0701', 'cannot be generic', cmd='check')
print('PASS all negative static validation cases')

# 7. Negative CLI combinations & overwrite guards
def expect_cli_err(args, expected_code, expected_substr=None, status=2):
    out, err = run_raw(*args, '--format=json', status=status)
    assert not err, (args, err)
    obj = validate_json(out)
    assert obj['ok'] is False and len(obj['diagnostics']) == 1, obj
    d = obj['diagnostics'][0]
    assert d['code'] == expected_code, (args, d)
    if expected_substr is not None:
        assert expected_substr in d['message'], (args, d)

expect_cli_err(['build', '--target=native', '--export-pub', str(lib_src), '-o', str(tmp / 'n')],
               'E0001', '--export-pub is only supported with --target=wasm32', status=2)
expect_cli_err(['build', '--target=native', '--emit-dts', str(tmp / 'n.d.ts'), str(lib_src), '-o', str(tmp / 'n')],
               'E0001', '--emit-dts is only supported with --target=wasm32', status=2)
expect_cli_err(['check', '--target=native', '--export-pub', str(lib_src)],
               'E0001', '--export-pub is only supported with --target=wasm32', status=2)
expect_cli_err(['check', '--target=wasm32', '--emit-dts', str(tmp / 'c.d.ts'), str(lib_src)], 'E0001', status=2)
expect_cli_err(['run', '--export-pub', str(lib_src)], 'E0001', status=2)
expect_cli_err(['test', '--target=wasm32', '--export-pub', str(lib_src)], 'E0001', status=2)
expect_cli_err(['outline', '--export-pub', str(lib_src)], 'E0001', status=2)
expect_cli_err(['fmt', '--export-pub', str(lib_src)], 'E0001', status=2)
expect_cli_err(['build', '--target=wasm32', '--export-pub', '--export-pub', str(lib_src)], 'E0001', status=2)
expect_cli_err(['build', '--target=wasm32', '--emit-dts', str(tmp / 'a.d.ts'), '--emit-dts', str(tmp / 'b.d.ts'), str(lib_src)], 'E0001', status=2)
expect_cli_err(['build', '--target=wasm32', '--emit-dts', str(lib_src), str(lib_src), '-o', str(tmp / 'ow.wasm')],
               'E0003', 'output would overwrite input', status=1)
expect_cli_err(['build', '--target=wasm32', '-o', str(tmp / 'same.wasm'), '--emit-dts', str(tmp / 'same.wasm'), str(lib_src)],
               'E0001', status=2)
expect_cli_err(['build', '--target=wasm32', '-o', str(tmp / 'x.wasm'), '--emit-ir', str(tmp / 'same.ll'), '--emit-dts', str(tmp / 'same.ll'), str(lib_src)],
               'E0001', status=2)
expect_cli_err(['build', '--target=wasm32', '--emit-dts', '', str(lib_src), '-o', str(tmp / 'empty.wasm')],
               'E0004', 'empty path', status=1)
dts_dir = tmp / 'dts_dir'
dts_dir.mkdir()
expect_cli_err(['build', '--target=wasm32', '--emit-dts', str(dts_dir), str(lib_src), '-o', str(tmp / 'dir.wasm')],
               'E0004', 'cannot write', status=1)
print('PASS all negative CLI & overwrite guard cases')
PY

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
diff -u "$tmp/before" "$tmp/after"
echo "PASS stage9d"
