#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"

python3 -u - "$tmp" <<'PY'
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()
rt_c = Path('runtime/rayn_rt.c').resolve()

def run(cmd, status=0, **env):
    p = subprocess.run(cmd, capture_output=True, text=True, env={**os.environ, **env})
    assert p.returncode == status, (cmd, p.returncode, p.stdout, p.stderr)
    return p

def run_nonzero(cmd, **env):
    p = subprocess.run(cmd, capture_output=True, text=True, env={**os.environ, **env})
    assert p.returncode != 0, (cmd, p.returncode, p.stdout, p.stderr)
    return p

wasm_node_runner = tmp / 'run_wasi_node.mjs'
wasm_node_runner.write_text('''import fs from 'node:fs';
import { WASI } from 'node:wasi';
const wasmPath = process.argv[2];
const mode = process.argv[3];
const argVal = process.argv[4];
const bytes = fs.readFileSync(wasmPath);
const mod = new WebAssembly.Module(bytes);
for (const imp of WebAssembly.Module.imports(mod)) {
  if (imp.module !== 'wasi_snapshot_preview1') {
    throw new Error('unexpected wasm import: ' + imp.module + '.' + imp.name);
  }
}
const wasi = new WASI({ version: 'preview1', args: ['prog'], env: {} });
const inst = new WebAssembly.Instance(mod, wasi.getImportObject());
wasi.start(inst);
if (mode === 'ok') {
  inst.exports.case_ok();
} else if (mode === 'panic') {
  inst.exports.run_panic(BigInt(argVal));
}
''')

has_bun = shutil.which('bun') is not None
wasm_bun_runner = tmp / 'run_wasi_bun.mjs'
if has_bun:
    wasm_bun_runner.write_text('''import fs from 'node:fs';
const wasmPath = process.argv[2];
const mode = process.argv[3];
const argVal = process.argv[4];
const dec = new TextDecoder();
const bytes = fs.readFileSync(wasmPath);
const mod = new WebAssembly.Module(bytes);
for (const imp of WebAssembly.Module.imports(mod)) {
  if (imp.module !== 'wasi_snapshot_preview1') {
    throw new Error('unexpected wasm import: ' + imp.module + '.' + imp.name);
  }
}
let mem;
let out = '';
let err = '';
function flush() {
  out += dec.decode();
  err += dec.decode();
  if (out) process.stdout.write(out);
  if (err) process.stderr.write(err);
  out = '';
  err = '';
}
const inst = new WebAssembly.Instance(mod, {
  wasi_snapshot_preview1: {
    fd_write(fd, iovs, iovs_len, nwritten) {
      const view = new DataView(mem.buffer);
      let total = 0;
      for (let i = 0; i < iovs_len; i++) {
        const ptr = view.getUint32(iovs + i * 8, true);
        const len = view.getUint32(iovs + i * 8 + 4, true);
        const chunk = new Uint8Array(mem.buffer, ptr, len);
        if (fd === 1) out += dec.decode(chunk, { stream: true });
        if (fd === 2) err += dec.decode(chunk, { stream: true });
        total += len;
      }
      view.setUint32(nwritten, total, true);
      return 0;
    },
    proc_exit(code) {
      flush();
      process.exit(code);
    },
    args_sizes_get(argc, argv_buf_size) {
      const view = new DataView(mem.buffer);
      view.setUint32(argc, 0, true);
      view.setUint32(argv_buf_size, 0, true);
      return 0;
    },
    args_get() { return 0; },
    environ_sizes_get(c, s) {
      const view = new DataView(mem.buffer);
      view.setUint32(c, 0, true);
      view.setUint32(s, 0, true);
      return 0;
    },
    environ_get() { return 0; },
  },
});
mem = inst.exports.memory;
try {
  inst.exports._start();
  if (mode === 'ok') {
    inst.exports.case_ok();
  } else if (mode === 'panic') {
    inst.exports.run_panic(BigInt(argVal));
  }
  flush();
} catch (e) {
  flush();
  process.stderr.write(String(e) + '\\n');
  process.exit(1);
}
''')

def build_three_backends(lib_src: Path, prefix: str, extra_flags=None):
    extra = list(extra_flags or [])
    native_src = tmp / f'{prefix}_native.rn'
    mod_name = lib_src.stem
    native_src.write_text(f'''use {mod_name}.{{case_ok, run_panic}}

@overflow(wrap)
fn parse_i64(s: str) -> i64 {{
    var v = 0
    for i in 0..s.len() {{
        v = v * 10 + i64.from(s.byte_at(i)) - 48
    }}
    v
}}

fn main() {{
    if args_len() <= 1 || args_get(1) == "ok" {{
        case_ok()
        return
    }}
    run_panic(parse_i64(args_get(1)))
}}
''')
    t0 = tmp / f'{prefix}_t0'
    rel = tmp / f'{prefix}_rel'
    rel_ll = tmp / f'{prefix}_rel.ll'
    wasm = tmp / f'{prefix}.wasm'
    wasm_ll = tmp / f'{prefix}_wasm.ll'
    run([rayn, 'build', '--tier0', *extra, str(native_src), '-o', str(t0)])
    run([rayn, 'build', '--release', *extra, str(native_src), '--emit-ir', str(rel_ll), '-o', str(rel)])
    run([rayn, 'build', '--target=wasm32', '--export-pub', *extra, str(lib_src), '--emit-ir', str(wasm_ll), '-o', str(wasm)])
    return t0, rel, rel_ll, wasm, wasm_ll

def run_all_backends(t0, rel, wasm, case_id=None, expect_panic=False):
    if case_id is None:
        native_args = ['ok']
        wasm_args = ['ok']
    else:
        native_args = [str(case_id)]
        wasm_args = ['panic', str(case_id)]
    targets = [
        ('tier0', [str(t0), *native_args]),
        ('release', [str(rel), *native_args]),
        ('wasm-node', ['node', str(wasm_node_runner), str(wasm), *wasm_args]),
    ]
    if has_bun:
        targets.append(('wasm-bun', ['bun', str(wasm_bun_runner), str(wasm), *wasm_args]))
    outs = {}
    for name, cmd in targets:
        if expect_panic:
            p = run_nonzero(cmd)
            assert 'integer overflow' in p.stderr, (name, case_id, p.returncode, p.stdout, p.stderr)
        else:
            p = run(cmd, status=0)
            outs[name] = p.stdout
    if not expect_panic:
        base = outs['tier0']
        for name, out in outs.items():
            assert out == base, (name, case_id, out, base)
        return base
    return ''

# ---------------------------------------------------------------------------
# 1. Three-backend positive & negative overflow matrix (--checked-overflow)
# ---------------------------------------------------------------------------
checked_src = tmp / 'checked_matrix.rn'
checked_src.write_text('''struct Acc { pub v: i64 }

impl Acc {
    @overflow(wrap)
    pub fn wrap_add(self, rhs: i64) -> i64 { self.v + rhs }

    @overflow(check)
    pub fn check_add(self, rhs: i64) -> i64 { self.v + rhs }
}

@overflow(wrap)
fn fn_wrap_i64(a: i64, b: i64) -> i64 { a + b }

@overflow(wrap)
fn fn_wrap_u8(a: u8, b: u8) -> u8 { a + b }

fn eff_wrap_and_check(x: i64, do_panic: bool) -> i64 throws str {
    let wrapped = @overflow(wrap) { x + 1 }
    if do_panic {
        return x + 1
    }
    wrapped
}

fn sim_wrap_and_check(x: i64, do_panic: bool) -> i64 {
    with sim(42) {
        let w = @overflow(wrap) { x + 1 }
        if do_panic { x + 1 } else { w }
    }
}

pub fn case_ok() {
    let max_i64 = 9223372036854775807
    let m = -9223372036854775808
    let p1 = m * 1
    let p0 = m * 0
    let s0 = max_i64 + 0
    let nm = -max_i64
    let sq = (1 << 31) * (1 << 31) - 1
    var sum1 = 0
    for i in 0..10 { sum1 += i }
    var sum2 = 0
    for i in 0..=10 { sum2 += i }
    let u_add = u8.truncate(200) + u8.truncate(55)
    let u_sub = u8.truncate(5) - u8.truncate(5)
    let u_mul = u8.truncate(15) * u8.truncate(17)
    let u_neg = -u8.truncate(0)
    let w_fn = fn_wrap_i64(max_i64, 1)
    let w_u8 = fn_wrap_u8(u8.truncate(255), u8.truncate(1))
    let w_blk = @overflow(wrap) { max_i64 + 1 }
    let w_nested = @overflow(check) { @overflow(wrap) { max_i64 + 1 } }
    let acc = Acc { v: max_i64 }
    let w_meth = acc.wrap_add(1)
    let w_eff = handle { eff_wrap_and_check(max_i64, false)? } with { throw(_) => 0 }
    let w_sim = sim_wrap_and_check(max_i64, false)
    println(i64_to_str(p1) + "," + i64_to_str(p0) + "," + i64_to_str(s0) + "," + i64_to_str(nm) + "," + i64_to_str(sq))
    println(i64_to_str(sum1) + "," + i64_to_str(sum2))
    println(i64_to_str(i64.from(u_add)) + "," + i64_to_str(i64.from(u_sub)) + "," + i64_to_str(i64.from(u_mul)) + "," + i64_to_str(i64.from(u_neg)))
    println(i64_to_str(w_fn) + "," + i64_to_str(i64.from(w_u8)) + "," + i64_to_str(w_blk) + "," + i64_to_str(w_nested) + "," + i64_to_str(w_meth) + "," + i64_to_str(w_eff) + "," + i64_to_str(w_sim))
}

pub fn run_panic(k: i64) {
    let max_i64 = 9223372036854775807
    let min_i64 = -9223372036854775808
    if k == 1 { println(i64_to_str(max_i64 + 1)); return }
    if k == 2 { println(i64_to_str(min_i64 + (-1))); return }
    if k == 3 { println(i64_to_str(min_i64 - 1)); return }
    if k == 4 { println(i64_to_str(max_i64 - (-1))); return }
    if k == 5 { println(i64_to_str(max_i64 * 2)); return }
    if k == 6 { println(i64_to_str(min_i64 * -1)); return }
    if k == 7 { println(i64_to_str(min_i64 * 2)); return }
    if k == 8 { let a = 1 << 32; println(i64_to_str(a * a)); return }
    if k == 9 { let x = min_i64; println(i64_to_str(-x)); return }
    if k == 10 { var x = max_i64; x += 1; println(i64_to_str(x)); return }
    if k == 11 { var x = min_i64; x -= 1; println(i64_to_str(x)); return }
    if k == 12 { var x = max_i64; x *= 2; println(i64_to_str(x)); return }
    if k == 13 { let r = u8.truncate(255) + u8.truncate(1); println(i64_to_str(i64.from(r))); return }
    if k == 14 { let r = u8.truncate(0) - u8.truncate(1); println(i64_to_str(i64.from(r))); return }
    if k == 15 { let r = u8.truncate(16) * u8.truncate(16); println(i64_to_str(i64.from(r))); return }
    if k == 16 { let r = -u8.truncate(1); println(i64_to_str(i64.from(r))); return }
    if k == 17 { var b = u8.truncate(255); b += u8.truncate(1); println(i64_to_str(i64.from(b))); return }
    if k == 18 { var b = u8.truncate(0); b -= u8.truncate(1); println(i64_to_str(i64.from(b))); return }
    if k == 19 { var b = u8.truncate(200); b *= u8.truncate(2); println(i64_to_str(i64.from(b))); return }
    if k == 20 {
        let _ = @overflow(wrap) { max_i64 + 1 }
        println(i64_to_str(max_i64 + 1))
        return
    }
    if k == 21 {
        let r = handle { eff_wrap_and_check(max_i64, true)? } with { throw(_) => 0 }
        println(i64_to_str(r))
        return
    }
    if k == 22 {
        println(i64_to_str(sim_wrap_and_check(max_i64, true)))
        return
    }
    if k == 23 {
        let acc = Acc { v: max_i64 }
        println(i64_to_str(acc.check_add(1)))
        return
    }
    if k == 24 { let r = b'a' * b'a'; println(i64_to_str(i64.from(r))); return }
    if k == 25 { let r = -b'a'; println(i64_to_str(i64.from(r))); return }
    if k == 26 { let r = u8.truncate(0) - b'a'; println(i64_to_str(i64.from(r))); return }
    if k == 27 { let r = b'z' + b'z' + b'z'; println(i64_to_str(i64.from(r))); return }
}

fn main() {}
''')

t0, rel, rel_ll, wasm, wasm_ll = build_three_backends(checked_src, 'checked', ['--checked-overflow'])

# Verify Wasm32 zero __multi3 & zero smul.with.overflow.i64
wasm_ir = wasm_ll.read_text()
assert 'smul.with.overflow.i64' not in wasm_ir, 'wasm IR must not emit smul.with.overflow.i64'
assert '__multi3' not in wasm_ir, 'wasm IR must not reference __multi3'
assert b'__multi3' not in wasm.read_bytes(), 'wasm binary must not reference __multi3'
run(['clang', '--target=wasm32-unknown-unknown', '-msimd128', '-mtail-call', '-O0',
     '-Xclang', '-llvm-verify-each', '-S', str(wasm_ll), '-o', str(tmp / 'checked_wasm.s')])
assert '__multi3' not in (tmp / 'checked_wasm.s').read_text(), 'wasm asm must not reference __multi3'

ok_out = run_all_backends(t0, rel, wasm, None, expect_panic=False)
expected_ok = (
    '-9223372036854775808,0,9223372036854775807,-9223372036854775807,4611686018427387903\n'
    '45,55\n'
    '255,0,255,0\n'
    '-9223372036854775808,0,-9223372036854775808,-9223372036854775808,-9223372036854775808,-9223372036854775808,-9223372036854775808\n'
)
assert ok_out == expected_ok, (ok_out, expected_ok)

for case_id in range(1, 28):
    run_all_backends(t0, rel, wasm, case_id, expect_panic=True)

# Default mode (no --checked-overflow) with local @overflow(check)
local_src = tmp / 'local_check.rn'
local_src.write_text('''@overflow(check)
fn checked_fn(a: i64, b: i64) -> i64 { a + b }

pub fn case_ok() {
    let max_i64 = 9223372036854775807
    let w = max_i64 + 1
    let c = @overflow(check) { 10 + 20 }
    println(i64_to_str(w) + "," + i64_to_str(c))
}

pub fn run_panic(k: i64) {
    let max_i64 = 9223372036854775807
    if k == 1 {
        println(i64_to_str(checked_fn(max_i64, 1)))
        return
    }
    if k == 2 {
        let v = @overflow(check) { max_i64 + 1 }
        println(i64_to_str(v))
        return
    }
}

fn main() {}
''')
lt0, lrel, _, lwasm, _ = build_three_backends(local_src, 'local_check', [])
assert run_all_backends(lt0, lrel, lwasm, None, expect_panic=False) == '-9223372036854775808,30\n'
run_all_backends(lt0, lrel, lwasm, 1, expect_panic=True)
run_all_backends(lt0, lrel, lwasm, 2, expect_panic=True)

print('PASS 1/4: Three-backend (Tier 0 / Release / Wasm32 Node & Bun) overflow matrix & @overflow(wrap|check) verified')

# ---------------------------------------------------------------------------
# 2. DBM proof elimination (--emit-ir) + soundness negative check + Wasm32
# ---------------------------------------------------------------------------
proof_safe_src = tmp / 'proof_safe.rn'
proof_safe_src.write_text('''fn safe_i64(a: i64, b: i64) -> i64
requires 0 <= a && a <= 1000 && 0 <= b && b <= 1000 {
    (a + b) * 2 - a + (-b)
}

fn safe_u8(a: u8, b: u8) -> u8
requires a <= u8.truncate(10) && b <= u8.truncate(10) {
    (a + b) * u8.truncate(2)
}

fn safe_u8_sub(a: u8, b: u8) -> u8
requires a >= b {
    a - b
}

fn safe_byte_lit() -> u8 {
    b'a' + b'0'
}

pub fn case_ok() {
    let r1 = safe_i64(300, 400)
    let r2 = safe_u8(u8.truncate(4), u8.truncate(5))
    let r3 = safe_u8_sub(u8.truncate(20), u8.truncate(7))
    let r4 = safe_byte_lit()
    println(i64_to_str(r1) + "," + i64_to_str(i64.from(r2)) + "," + i64_to_str(i64.from(r3)) + "," + i64_to_str(i64.from(r4)))
}

pub fn run_panic(k: i64) { let _ = k }

fn main() {}
''')

st0, srel, srel_ll, swasm, swasm_ll = build_three_backends(proof_safe_src, 'proof_safe', ['--checked-overflow'])

forbidden_in_proved = [
    'integer overflow',
    '@llvm.sadd.with.overflow',
    '@llvm.ssub.with.overflow',
    '@llvm.uadd.with.overflow',
    '@llvm.usub.with.overflow',
    '@llvm.umul.with.overflow',
]

for label, ll_path in [('native', srel_ll), ('wasm32', swasm_ll)]:
    ir_text = ll_path.read_text()
    for bad in forbidden_in_proved:
        assert bad not in ir_text, (label, bad)

assert run_all_backends(st0, srel, swasm, None, expect_panic=False) == '700,18,13,145\n'

proof_unsafe_src = tmp / 'proof_unsafe.rn'
proof_unsafe_src.write_text('''fn unsafe_pos_add(a: i64, b: i64) -> i64
requires a >= 0 && b >= 0 {
    a + b
}

pub fn case_ok() {
    println(i64_to_str(unsafe_pos_add(10, 20)))
}

pub fn run_panic(k: i64) {
    if k == 1 {
        let x = 9223372036854775807
        if x >= 0 {
            println(i64_to_str(unsafe_pos_add(x, 1)))
        }
    }
}

fn main() {}
''')

ut0, urel, urel_ll, uwasm, uwasm_ll = build_three_backends(proof_unsafe_src, 'proof_unsafe', ['--checked-overflow'])
for label, ll_path in [('native', urel_ll), ('wasm32', uwasm_ll)]:
    ir_text = ll_path.read_text()
    assert 'integer overflow' in ir_text and '@llvm.sadd.with.overflow.i64' in ir_text, (label, ir_text)

assert run_all_backends(ut0, urel, uwasm, None, expect_panic=False) == '30\n'
run_all_backends(ut0, urel, uwasm, 1, expect_panic=True)

print('PASS 2/4: DBM proof elimination (i64 & u8) and soundness negative check verified on Native & Wasm32')

# ---------------------------------------------------------------------------
# 3. Comptime, parser/diag errors, and full toolchain (fmt/outline/lint/test --affected)
# ---------------------------------------------------------------------------
ct_err_cases = [
    ('ct_check_block', 'fn main() { let _ = @overflow(check) { comptime { 9223372036854775807 + 1 } } }\n', []),
    ('ct_flag', 'fn main() { let _ = comptime { 9223372036854775807 + 1 } }\n', ['--checked-overflow']),
    ('ct_u8', 'fn main() { let _ = @overflow(check) { comptime { u8.truncate(255) + u8.truncate(1) } } }\n', []),
    ('ct_neg_min', 'fn main() { let _ = @overflow(check) { comptime { let x = -9223372036854775808\n -x } } }\n', []),
]
for name, code, flags in ct_err_cases:
    f = tmp / f'{name}.rn'
    f.write_text(code)
    p = run([rayn, 'check', '--format=json', *flags, str(f)], status=1)
    obj = json.loads(p.stdout)
    d = obj['diagnostics'][0]
    assert d['code'] == 'E0804' and 'comptime integer overflow' in d['message'], (name, d)

ct_ok = tmp / 'ct_wrap.rn'
ct_ok.write_text('''fn main() {
    let a = @overflow(wrap) { comptime { 9223372036854775807 + 1 } }
    let b = comptime { 10 + 20 }
    println(i64_to_str(a) + "," + i64_to_str(b))
}
''')
p = run([rayn, 'run', '--checked-overflow', str(ct_ok)], status=0)
assert p.stdout == '-9223372036854775808,30\n', p.stdout

bad_attr_cases = [
    ('bad_name', '@foo(wrap)\nfn main() {}\n'),
    ('bad_mode', '@overflow(sat)\nfn main() {}\n'),
    ('empty_mode', '@overflow()\nfn main() {}\n'),
    ('dup_attr', '@overflow(wrap) @overflow(check) fn main() {}\n'),
    ('on_struct', '@overflow(wrap)\nstruct S { x: i64 }\nfn main() {}\n'),
    ('after_pub', 'pub @overflow(wrap) fn f() {}\nfn main() {}\n'),
]
for name, code in bad_attr_cases:
    f = tmp / f'err_{name}.rn'
    f.write_text(code)
    p = run([rayn, 'check', '--format=json', str(f)], status=1)
    obj = json.loads(p.stdout)
    d = obj['diagnostics'][0]
    assert d['code'] == 'E0201', (name, d)

# fmt --check and fmt idempotency
fmt_file = tmp / 'fmt_test.rn'
fmt_file.write_text('''@ overflow( wrap )
fn f(a: i64) -> i64 {
    @ overflow( check ) { a + 1 }
}

@ overflow( check )
test "t" {
    assert(f(1) == 2, "f")
}

fn main() {
    println(i64_to_str(f(1)))
}
''')
run([rayn, 'fmt', '--write', str(fmt_file)], status=0)
formatted = fmt_file.read_text()
assert '@overflow(wrap)' in formatted and '@overflow(check)' in formatted, formatted
run([rayn, 'fmt', '--check', str(fmt_file)], status=0)
run([rayn, 'fmt', '--write', str(fmt_file)], status=0)
assert fmt_file.read_text() == formatted, 'fmt must be idempotent'

# lint --deny-warnings
run([rayn, 'lint', '--deny-warnings', '--checked-overflow', str(fmt_file)], status=0)

# outline text & json
out_text = run([rayn, 'outline', str(fmt_file)], status=0).stdout
assert '@overflow(wrap) fn f(' in out_text, out_text
assert '@overflow(check) test "t"' in out_text, out_text
out_json = json.loads(run([rayn, 'outline', '--format=json', str(fmt_file)], status=0).stdout)
fns = {item['name']: item for item in out_json['functions']}
assert fns['f'].get('overflow') == 'wrap', fns['f']
assert 'overflow' not in fns['main'], fns['main']
tests_j = {item['name']: item for item in out_json['tests']}
assert tests_j['t'].get('overflow') == 'check', tests_j['t']

# test --affected --cache invalidation on @overflow flip & --checked-overflow toggle
aff_file = tmp / 'aff_test.rn'
cache_file = tmp / 'aff.cache'
aff_base = '''@overflow(wrap)
fn helper_a(x: i64) -> i64 { x + 1 }

fn helper_b(x: i64) -> i64 { x + 2 }

test "ta" {
    assert(helper_a(1) == 2, "a")
}

test "tb" {
    assert(helper_b(1) == 3, "b")
}
'''
aff_file.write_text(aff_base)
r1 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_file)], status=0).stdout)
assert r1['cache_status'] == 'miss' and r1['skipped'] == 0 and r1['passed'] == 2, r1

r2 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_file)], status=0).stdout)
assert r2['cache_status'] == 'hit' and r2['skipped'] == 2 and r2['passed'] == 0, r2

# Flip helper_a from @overflow(wrap) -> @overflow(check): only ta should re-run
aff_file.write_text(aff_base.replace('@overflow(wrap)', '@overflow(check)'))
r3 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_file)], status=0).stdout)
assert r3['cache_status'] == 'hit' and r3['skipped'] == 1 and r3['passed'] == 1, r3

# Toggle --checked-overflow: cache must reset and re-run both tests
r4 = json.loads(run([rayn, 'test', '--affected', '--checked-overflow', '--cache', str(cache_file), '--format=json', str(aff_file)], status=0).stdout)
assert r4['cache_status'] == 'reset' and r4['skipped'] == 0 and r4['passed'] == 2, r4

print('PASS 3/4: Comptime E0804, E0201 diagnostics, fmt, outline, lint, and test --affected cache verified')

# ---------------------------------------------------------------------------
# 4. ASan + LSan check on checked overflow + @overflow(wrap) + Vec
# ---------------------------------------------------------------------------
asan_src = tmp / 'asan_11d.rn'
asan_src.write_text('''@overflow(wrap)
fn wrap_sum(a: i64, b: i64) -> i64 { a + b }

fn main() {
    var v = Vec[i64].new()
    v.push(wrap_sum(9223372036854775807, 1))
    v.push(100 + 200)
    let x = @overflow(wrap) { u8.truncate(255) + u8.truncate(1) }
    v.push(i64.from(x))
    assert(v.len() == 3, "len")
    assert(v[0] == -9223372036854775808, "v0")
    assert(v[1] == 300, "v1")
    assert(v[2] == 0, "v2")
    println("asan-ok")
}
''')
asan_ll = tmp / 'asan_11d.ll'
asan_inst_ll = tmp / 'asan_11d_inst.ll'
asan_bin = tmp / 'asan_11d_bin'
run([rayn, 'build', '--release', '--checked-overflow', str(asan_src), '--emit-ir', str(asan_ll), '-o', str(tmp / 'asan_plain')])
asan_inst_ll.write_text(re.sub(r'^(define [^\n]*) \{$', r'\1 sanitize_address {', asan_ll.read_text(), flags=re.M))
run(['gcc', '-O1', '-fsanitize=address', '-D_POSIX_C_SOURCE=200809L', '-c', str(rt_c), '-o', str(tmp / 'rt.o')])
run(['clang', '-O1', '-fsanitize=address', '-c', str(asan_inst_ll), '-o', str(tmp / 'asan_11d.o')])
nm_out = run(['nm', '-u', str(tmp / 'asan_11d.o')]).stdout
assert '__asan_report' in nm_out, nm_out
run(['gcc', '-no-pie', '-fsanitize=address', str(tmp / 'asan_11d.o'), str(tmp / 'rt.o'), '-o', str(asan_bin), '-lm'])
p_asan = run([str(asan_bin)], status=0, ASAN_OPTIONS='detect_leaks=1')
assert p_asan.stdout.strip() == 'asan-ok', p_asan.stdout

print('PASS 4/4: ASan + LSan check passed')
PY

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
diff -u "$tmp/before" "$tmp/after"
echo "PASS Slice 11D all checks"
