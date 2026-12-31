#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"

python3 -u - "$tmp" <<'PY'
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()

def run(cmd, status=0, **env):
    p = subprocess.run(cmd, capture_output=True, text=True, env={**os.environ, **env})
    assert p.returncode == status, (cmd, p.returncode, p.stdout, p.stderr)
    return p

# ---------------------------------------------------------------------------
# 1. Three-backend extreme-value matrix (Tier 0 / Release / Wasm32 Node & Bun)
# ---------------------------------------------------------------------------
matrix_src = tmp / 'matrix.rn'
matrix_src.write_text('''fn try_u8(x: i64) -> str {
    handle {
        let b = u8.try_from(x)?
        "ok:" + i64_to_str(i64.from(b))
    } with {
        throw(e) => "err:" + e
    }
}

fn try_i64(x: f64) -> str {
    handle {
        let v = i64.try_from(x)?
        "ok:" + i64_to_str(v)
    } with {
        throw(e) => "err:" + e
    }
}

fn main() {
    let min_i64 = -9223372036854775807 - 1
    let max_i64 = 9223372036854775807
    var ivs = Vec[i64].new()
    ivs.push(min_i64)
    ivs.push(min_i64 + 1)
    ivs.push(-2)
    ivs.push(-1)
    ivs.push(0)
    ivs.push(1)
    ivs.push(2)
    ivs.push(max_i64 - 1)
    ivs.push(max_i64)

    for i in 0..ivs.len() {
        let a = ivs[i]
        for j in 0..ivs.len() {
            let b = ivs[j]
            println(
                "i64 " + i64_to_str(a) + " " + i64_to_str(b) +
                " wa=" + i64_to_str(a.wrapping_add(b)) +
                " ws=" + i64_to_str(a.wrapping_sub(b)) +
                " wm=" + i64_to_str(a.wrapping_mul(b)) +
                " sa=" + i64_to_str(a.saturating_add(b)) +
                " ss=" + i64_to_str(a.saturating_sub(b)) +
                " sm=" + i64_to_str(a.saturating_mul(b))
            )
        }
    }

    var uvs = Vec[u8].new()
    uvs.push(u8.truncate(0))
    uvs.push(u8.truncate(1))
    uvs.push(u8.truncate(16))
    uvs.push(u8.truncate(127))
    uvs.push(u8.truncate(128))
    uvs.push(u8.truncate(254))
    uvs.push(u8.truncate(255))

    for i in 0..uvs.len() {
        let a = uvs[i]
        for j in 0..uvs.len() {
            let b = uvs[j]
            println(
                "u8 " + i64_to_str(i64.from(a)) + " " + i64_to_str(i64.from(b)) +
                " wa=" + i64_to_str(i64.from(a.wrapping_add(b))) +
                " ws=" + i64_to_str(i64.from(a.wrapping_sub(b))) +
                " wm=" + i64_to_str(i64.from(a.wrapping_mul(b))) +
                " sa=" + i64_to_str(i64.from(a.saturating_add(b))) +
                " ss=" + i64_to_str(i64.from(a.saturating_sub(b))) +
                " sm=" + i64_to_str(i64.from(a.saturating_mul(b)))
            )
        }
    }

    var u8_inputs = Vec[i64].new()
    u8_inputs.push(min_i64)
    u8_inputs.push(-1)
    u8_inputs.push(0)
    u8_inputs.push(1)
    u8_inputs.push(255)
    u8_inputs.push(256)
    u8_inputs.push(max_i64)
    for i in 0..u8_inputs.len() {
        let x = u8_inputs[i]
        println("u8_conv " + i64_to_str(x) + " sat=" + i64_to_str(i64.from(u8.saturate(x))) + " try=" + try_u8(x))
    }

    let neg_2_63 = f64.from_bits(-4332462841530417152)
    let pos_2_63 = f64.from_bits(4890909195324358656)
    println("f64_conv neg_2_63 " + try_i64(neg_2_63))
    println("f64_conv below_min " + try_i64(neg_2_63 - 2048.0))
    println("f64_conv max_exact " + try_i64(pos_2_63 - 1024.0))
    println("f64_conv pos_2_63 " + try_i64(pos_2_63))
    println("f64_conv nan " + try_i64(0.0 / 0.0))
    println("f64_conv pos_inf " + try_i64(1.0 / 0.0))
    println("f64_conv neg_inf " + try_i64(-1.0 / 0.0))
    println("f64_conv zero " + try_i64(0.0))
    println("f64_conv neg_zero " + try_i64(-0.0))
    println("f64_conv pos_frac " + try_i64(42.9))
    println("f64_conv neg_frac " + try_i64(-42.9))
}
''')

# Build independent Python oracle for every single line
MIN64 = -(1 << 63)
MAX64 = (1 << 63) - 1
def wrap64(v):
    v &= (1 << 64) - 1
    return v - (1 << 64) if v >= (1 << 63) else v
def sat64(v):
    return MIN64 if v < MIN64 else (MAX64 if v > MAX64 else v)
def wrap8(v):
    return v & 0xFF
def sat8(v):
    return 0 if v < 0 else (255 if v > 255 else v)

expected_lines = []
ivs = [MIN64, MIN64 + 1, -2, -1, 0, 1, 2, MAX64 - 1, MAX64]
for a in ivs:
    for b in ivs:
        expected_lines.append(
            f"i64 {a} {b}"
            f" wa={wrap64(a + b)} ws={wrap64(a - b)} wm={wrap64(a * b)}"
            f" sa={sat64(a + b)} ss={sat64(a - b)} sm={sat64(a * b)}"
        )
uvs = [0, 1, 16, 127, 128, 254, 255]
for a in uvs:
    for b in uvs:
        expected_lines.append(
            f"u8 {a} {b}"
            f" wa={wrap8(a + b)} ws={wrap8(a - b)} wm={wrap8(a * b)}"
            f" sa={sat8(a + b)} ss={sat8(a - b)} sm={sat8(a * b)}"
        )
for x in [MIN64, -1, 0, 1, 255, 256, MAX64]:
    t = f"ok:{x}" if 0 <= x <= 255 else "err:u8.try_from: out of range"
    expected_lines.append(f"u8_conv {x} sat={sat8(x)} try={t}")

expected_lines.extend([
    f"f64_conv neg_2_63 ok:{MIN64}",
    "f64_conv below_min err:i64.try_from: out of range",
    f"f64_conv max_exact ok:{(1 << 63) - 1024}",
    "f64_conv pos_2_63 err:i64.try_from: out of range",
    "f64_conv nan err:i64.try_from: out of range",
    "f64_conv pos_inf err:i64.try_from: out of range",
    "f64_conv neg_inf err:i64.try_from: out of range",
    "f64_conv zero ok:0",
    "f64_conv neg_zero ok:0",
    "f64_conv pos_frac ok:42",
    "f64_conv neg_frac ok:-42",
])
expected_out = "\n".join(expected_lines) + "\n"

# Build & run Tier 0, Release, Wasm32
tier0_bin = tmp / 'matrix_tier0'
rel_bin = tmp / 'matrix_rel'
rel_ll = tmp / 'matrix_rel.ll'
wasm_bin = tmp / 'matrix.wasm'
wasm_ll = tmp / 'matrix_wasm.ll'

run([rayn, 'build', '--tier0', str(matrix_src), '-o', str(tier0_bin)])
run([rayn, 'build', '--release', str(matrix_src), '--emit-ir', str(rel_ll), '-o', str(rel_bin)])
run([rayn, 'build', '--target=wasm32', str(matrix_src), '--emit-ir', str(wasm_ll), '-o', str(wasm_bin)])

# Verify Wasm32 LLVM IR and absence of __multi3
run(['clang', '--target=wasm32-unknown-unknown', '-msimd128', '-mtail-call', '-O0',
     '-Xclang', '-llvm-verify-each', '-S', str(wasm_ll), '-o', str(tmp / 'matrix_wasm.s')])
wasm_ir_text = wasm_ll.read_text()
assert '__multi3' not in wasm_ir_text, 'wasm IR must not reference __multi3'
assert '__multi3' not in (tmp / 'matrix_wasm.s').read_text(), 'wasm asm must not reference __multi3'
assert b'__multi3' not in wasm_bin.read_bytes(), 'wasm binary must not reference __multi3'

tier0_out = run([str(tier0_bin)]).stdout
rel_out = run([str(rel_bin)]).stdout
assert tier0_out == expected_out, 'Tier 0 output mismatch vs oracle'
assert rel_out == expected_out, 'Release output mismatch vs oracle'

wasm_runner = tmp / 'run_wasi.mjs'
wasm_runner.write_text('''import fs from 'node:fs';
import { WASI } from 'node:wasi';
const bytes = fs.readFileSync(process.argv[2]);
const mod = new WebAssembly.Module(bytes);
for (const imp of WebAssembly.Module.imports(mod)) {
  if (imp.module !== 'wasi_snapshot_preview1') {
    throw new Error('unexpected wasm import: ' + imp.module + '.' + imp.name);
  }
}
const wasi = new WASI({ version: 'preview1', args: ['matrix'], env: {} });
const inst = new WebAssembly.Instance(mod, wasi.getImportObject());
wasi.start(inst);
''')

node_out = run(['node', str(wasm_runner), str(wasm_bin)]).stdout
assert node_out == expected_out, 'Wasm32 (Node) output mismatch vs oracle'

if shutil.which('bun'):
    bun_runner = tmp / 'run_wasi_bun.mjs'
    bun_runner.write_text('''import fs from 'node:fs';
const bytes = fs.readFileSync(process.argv[2]);
const mod = new WebAssembly.Module(bytes);
for (const imp of WebAssembly.Module.imports(mod)) {
  if (imp.module !== 'wasi_snapshot_preview1') {
    throw new Error('unexpected wasm import: ' + imp.module + '.' + imp.name);
  }
}
let mem;
let out = '';
const dec = new TextDecoder();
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
        total += len;
      }
      view.setUint32(nwritten, total, true);
      return 0;
    },
    proc_exit(code) { process.exit(code); },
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
inst.exports._start();
out += dec.decode();
process.stdout.write(out);
''')
    bun_out = run(['bun', str(bun_runner), str(wasm_bin)]).stdout
    assert bun_out == expected_out, 'Wasm32 (Bun) output mismatch vs oracle'

print("PASS 1/4: Tier 0 / Release / Wasm32 (Node & Bun) extreme-value matrix 100% consistent")

# ASan + LSan on try_from throw/handle unwind (with Vec drop) + wrapping/saturating
asan_src = tmp / 'asan_lsan.rn'
asan_src.write_text('''fn check_u8(x: i64) -> i64 {
    handle {
        var v = Vec[i64].new()
        v.push(x.wrapping_add(1))
        v.push(x.saturating_mul(2))
        let b = u8.try_from(x)?
        i64.from(b) + v.len()
    } with {
        throw(_) => -1
    }
}

fn check_i64(x: f64) -> i64 {
    handle {
        var v = Vec[i64].new()
        v.push(1)
        v.push(2)
        let n = i64.try_from(x)?
        n.saturating_add(v.len())
    } with {
        throw(_) => -2
    }
}

fn main() {
    let a = check_u8(42)
    let b = check_u8(999)
    let c = check_u8(-5)
    let d = check_i64(10.0)
    let e = check_i64(1.0 / 0.0)
    let f = check_i64(0.0 / 0.0)
    let g = i64.from(u8.saturate(300))
    if a == 44 && b == -1 && c == -1 && d == 12 && e == -2 && f == -2 && g == 255 {
        println("ok")
    } else {
        panic("unexpected asan_lsan result")
    }
}
''')
asan_ll = tmp / 'asan_lsan.ll'
asan_inst_ll = tmp / 'asan_lsan_inst.ll'
run([rayn, 'build', '--release', str(asan_src), '--emit-ir', str(asan_ll), '-o', str(tmp / 'asan_lsan_rel')])
asan_inst_ll.write_text(re.sub(r'^(define [^\n]*) \{$', r'\1 sanitize_address {', asan_ll.read_text(), flags=re.M))
run(['gcc', '-O1', '-fsanitize=address', '-D_POSIX_C_SOURCE=200809L', '-c', 'runtime/rayn_rt.c', '-o', str(tmp / 'rt.o')])
run(['clang', '-O1', '-fsanitize=address', '-c', str(asan_inst_ll), '-o', str(tmp / 'asan_lsan.o')])
nm_out = run(['nm', '-u', str(tmp / 'asan_lsan.o')]).stdout
assert '__asan_report' in nm_out, nm_out
run(['gcc', '-no-pie', '-fsanitize=address', str(tmp / 'asan_lsan.o'), str(tmp / 'rt.o'), '-o', str(tmp / 'asan_lsan.asan')])
asan_out = run([str(tmp / 'asan_lsan.asan')], ASAN_OPTIONS='detect_leaks=1').stdout
assert asan_out == 'ok\n', asan_out
print("PASS 2/4: ASan + LSan clean on wrapping/saturating/try_from unwind")

# ---------------------------------------------------------------------------
# 2. Proof-Guided IR positive & negative assertions (--emit-ir)
# ---------------------------------------------------------------------------
def split_user_functions(ir_text):
    funcs = []
    cur = None
    buf = []
    for line in ir_text.splitlines():
        m = re.match(r'^define\b.*@([A-Za-z0-9_$.]+)\(', line)
        if m:
            cur = m.group(1)
            buf = [line]
        elif cur is not None:
            buf.append(line)
            if line.strip() == '}':
                if cur.startswith('m0_f'):
                    funcs.append((cur, '\n'.join(buf)))
                cur = None
    return funcs

pos_src = tmp / 'proof_pos.rn'
pos_src.write_text('''fn proven_add(a: i64, b: i64) -> i64
    requires a >= 0 && b >= 0
{
    a + b
}

fn proven_sub(a: i64, b: i64) -> i64
    requires a >= b && b >= 0
{
    a - b
}

fn proven_mul_nonneg(a: i64, b: i64) -> i64
    requires a >= 0 && a <= 1000 && b >= 0 && b <= 1000
{
    a * b
}

fn proven_mul_signed(a: i64, b: i64) -> i64
    requires a >= -1000 && a <= 1000 && b >= -1000 && b <= 1000
{
    a * b
}

fn proven_try_from(x: i64) -> u8 throws str
    requires x >= 0 && x <= 255
{
    u8.try_from(x)?
}

fn wrapping_proven(a: i64, b: i64) -> i64
    requires a >= 0 && a <= 100 && b >= 0 && b <= 100
{
    a.wrapping_add(b).wrapping_sub(a).wrapping_mul(b)
}

fn main() {
    let x = proven_add(10, 20)
    let y = proven_sub(30, 10)
    let z = proven_mul_nonneg(10, 20)
    let w = proven_mul_signed(-10, 20)
    let r = wrapping_proven(5, 7)
    let b = handle {
        i64.from(proven_try_from(42)?)
    } with {
        throw(_) => -1
    }
    println(i64_to_str(x + y + z + w + r + b))
}
''')

pos_ll = tmp / 'proof_pos.ll'
pos_bin = tmp / 'proof_pos'
run([rayn, 'build', '--release', str(pos_src), '--emit-ir', str(pos_ll), '-o', str(pos_bin)])
assert run([str(pos_bin)]).stdout.strip() == '141'

pos_ir = pos_ll.read_text()
assert 'declare void @llvm.assume(i1)' in pos_ir
pos_fns = split_user_functions(pos_ir)
# User functions in declaration order:
# 0: proven_add, 1: proven_sub, 2: proven_mul_nonneg,
# 3: proven_mul_signed, 4: proven_try_from, 5: wrapping_proven, 6: main(wrapper)
assert len(pos_fns) >= 6, [n for n, _ in pos_fns]
fn_add = pos_fns[0][1]
fn_sub = pos_fns[1][1]
fn_mul_nn = pos_fns[2][1]
fn_mul_s = pos_fns[3][1]
fn_tf = pos_fns[4][1]
fn_wrap = pos_fns[5][1]

assert 'call void @llvm.assume(i1' in fn_add, fn_add
assert 'add nuw i64' in fn_add, fn_add
assert 'add nuw nsw i64' not in fn_add and 'add nsw i64' not in fn_add, fn_add

assert 'call void @llvm.assume(i1' in fn_sub, fn_sub
assert 'sub nuw nsw i64' in fn_sub, fn_sub

assert 'call void @llvm.assume(i1' in fn_mul_nn, fn_mul_nn
assert 'mul nuw nsw i64' in fn_mul_nn, fn_mul_nn

assert 'call void @llvm.assume(i1' in fn_mul_s, fn_mul_s
assert 'mul nsw i64' in fn_mul_s and 'mul nuw' not in fn_mul_s, fn_mul_s

assert 'u8.try_from: out of range' not in pos_ir, 'proven u8.try_from must eliminate error string'
assert 'trunc i64' in fn_tf, fn_tf

assert 'add i64' in fn_wrap and 'sub i64' in fn_wrap and 'mul i64' in fn_wrap, fn_wrap
assert 'nsw' not in fn_wrap and 'nuw' not in fn_wrap, fn_wrap

# Negative IR file: unbounded variables must NEVER emit nsw/nuw or llvm.assume
neg_src = tmp / 'proof_neg.rn'
neg_src.write_text('''fn unb_add(a: i64, b: i64) -> i64 { a + b }
fn unb_sub(a: i64, b: i64) -> i64 { a - b }
fn unb_mul(a: i64, b: i64) -> i64 { a * b }
fn unb_inc(a: i64) -> i64 { a + 1 }

fn main() {
    println(i64_to_str(unb_add(1, 2) + unb_sub(5, 3) + unb_mul(2, 3) + unb_inc(4)))
}
''')
neg_ll = tmp / 'proof_neg.ll'
run([rayn, 'build', '--release', str(neg_src), '--emit-ir', str(neg_ll), '-o', str(tmp / 'proof_neg')])
neg_ir = neg_ll.read_text()
assert 'declare void @llvm.assume' not in neg_ir
assert 'call void @llvm.assume' not in neg_ir
neg_fns = split_user_functions(neg_ir)
assert len(neg_fns) >= 4, [n for n, _ in neg_fns]
for idx, label in enumerate(['unb_add', 'unb_sub', 'unb_mul', 'unb_inc']):
    body = neg_fns[idx][1]
    assert 'nsw' not in body and 'nuw' not in body, (label, body)

# Unsafe requires (division) must NOT emit llvm.assume
unsafe_req_src = tmp / 'unsafe_req.rn'
unsafe_req_src.write_text('''pub fn div_req(a: i64, b: i64) -> i64
    requires a / b > 0
{
    a
}
fn main() {
    println("ok")
}
''')
unsafe_req_ll = tmp / 'unsafe_req.ll'
run([rayn, 'build', '--release', str(unsafe_req_src), '--emit-ir', str(unsafe_req_ll), '-o', str(tmp / 'unsafe_req')])
unsafe_ir = unsafe_req_ll.read_text()
assert len(split_user_functions(unsafe_ir)) >= 1, 'div_req must be emitted into IR'
assert 'declare void @llvm.assume' not in unsafe_ir, unsafe_ir
assert 'call void @llvm.assume' not in unsafe_ir, unsafe_ir

print("PASS 3/4: Proof-Guided IR positive & negative assertions verified")

# ---------------------------------------------------------------------------
# 3. Negative type-checking & diagnostics
# ---------------------------------------------------------------------------
def expect_fail(name, code, expected_msg):
    f = tmp / f'fail_{name}.rn'
    f.write_text(code)
    p = run([rayn, 'check', str(f)], status=1)
    assert expected_msg in p.stderr, (name, expected_msg, p.stderr)
    return f

f_try = expect_fail(
    'missing_try',
    'fn f(x: i64) -> u8 throws str { u8.try_from(x) }\nfn main() {}\n',
    'throwing call requires ?',
)
# Verify --suggest-edits gives a machine-applicable patch inserting '?'
p_edit = run([rayn, 'check', '--format=json', '--suggest-edits', str(f_try)], status=1)
diag_obj = json.loads(p_edit.stdout)
assert diag_obj['ok'] is False
diags = diag_obj['diagnostics']
assert len(diags) >= 1 and 'throwing call requires ?' in diags[0]['message']
edits = diags[0].get('suggested_edits', [])
assert len(edits) == 1 and edits[0]['replacement'] == '?' and edits[0]['applicability'] == 'machine-applicable', diags[0]

expect_fail(
    'static_wrapping',
    'fn main() { let _ = i64.wrapping_add(1, 2) }\n',
    'unknown function',
)
expect_fail(
    'instance_saturate',
    'fn main() { let _ = (1).saturate(2) }\n',
    'unknown function',
)
expect_fail(
    'instance_try_from',
    'fn main() { let _ = (1).try_from(2) }\n',
    'unknown function',
)
expect_fail(
    'type_mismatch',
    "fn main() { let _ = 1.wrapping_add(b'\\x01') }\n",
    'type mismatch',
)
expect_fail(
    'impure_contract',
    "fn f(x: i64) -> i64 requires u8.try_from(x) > b'\\x00' { x }\nfn main() {}\n",
    'impure expression in contract',
)

print("PASS 4/4: Negative type-checking, purity, and --suggest-edits diagnostics verified")
PY

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
diff -u "$tmp/before" "$tmp/after"
echo "PASS Slice 10C all checks"
