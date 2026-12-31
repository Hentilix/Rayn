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
import time

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()

def run(cmd, status=0, **env):
    p = subprocess.run(cmd, capture_output=True, text=True, env={**os.environ, **env})
    assert p.returncode == status, (cmd, p.returncode, p.stdout, p.stderr)
    return p

# ---------------------------------------------------------------------------
# 1. Positive matrix + three-backend byte-identical check + IR folding proof
# ---------------------------------------------------------------------------
(tmp / 'math_ct.rn').write_text('''pub fn pow_mod(base: i64, exp: i64, modv: i64) -> i64 {
    var r = 1
    var b = base % modv
    var e = exp
    while e > 0 {
        if (e & 1) == 1 { r = (r * b) % modv }
        b = (b * b) % modv
        e = e >> 1
    }
    r
}
''')

main_src = tmp / 'comptime_main.rn'
main_src.write_text('''use math_ct.{pow_mod}

fn fact(n: i64) -> i64 {
    if n <= 1 { 1 } else { n * fact(n - 1) }
}

fn fib(n: i64) -> i64 {
    if n <= 1 { n } else { fib(n - 1) + fib(n - 2) }
}

fn is_even(n: i64) -> bool {
    if n == 0 { true } else { is_odd(n - 1) }
}

fn is_odd(n: i64) -> bool {
    if n == 0 { false } else { is_even(n - 1) }
}

fn id_gen[T](x: T) -> T { x }

fn sum_tail(n: i64, acc: i64) -> i64 {
    if n <= 0 { return acc }
    become sum_tail(n - 1, acc + n)
}

fn forward_nested() -> i64 {
    comptime (10 + 20) + 5
}

fn main() {
    let f12 = comptime fact(12)
    let f15 = comptime fib(15)
    let pm = comptime pow_mod(3, 13, 1000)
    let ev10 = comptime is_even(10)
    let od11 = comptime is_odd(11)
    let g1 = comptime id_gen[i64](77)
    let g2 = comptime id_gen[str]("gen_ok")
    let st = comptime sum_tail(20, 0)
    let nest_fwd = comptime forward_nested()
    let nest_in = comptime {
        let a = comptime (6 * 7)
        a + 1
    }

    let neg = comptime -5
    let imin = comptime (-9223372036854775808)
    let imax = comptime 9223372036854775807
    let imin_rem = comptime ((-9223372036854775808) % -1)
    let bits = comptime (((0x0f | 0xf0) ^ 0x55) & 0xff)
    let shifts = comptime ((1 << 10) >> 3)

    let sc1 = comptime (false && (1 / 0 == 0))
    let sc2 = comptime (true || (1 / 0 == 0))

    let u1 = comptime (u8.truncate(200) + u8.truncate(100))
    let u2 = comptime (~u8.truncate(0x0f))
    let u3 = comptime (-u8.truncate(1))
    let u4 = comptime u8.saturate(999)
    let u5 = comptime u8.saturate(-42)
    let u6 = comptime i64.from(u8.truncate(250))

    let s1 = comptime ("hello" + "_" + i64_to_str(42))
    let s_len = comptime ("abcdef".len())
    let s_b = comptime ("ABC".byte_at(1))
    let s_sl = comptime ("abcdef".slice(1, 4))
    let s_eq = comptime ("ab" == "a" + "b")
    let s_ne = comptime ("ab" != "ac")

    let ctrl = comptime {
        var acc = 0
        for i in 1..10 {
            if i == 3 { continue }
            if i == 8 { break }
            acc += i
        }
        var inc = 0
        for j in 1..=4 { inc += j }
        var w = 0
        while w < 5 { w += 2 }
        let m = match acc {
            25 => 100,
            _ => -1
        }
        let ms = match "ok" {
            "no" => 0,
            "ok" => 7,
            _ => 9
        }
        acc + inc + w + m + ms
    }

    // Explicit overflow primitives: compare comptime vs runtime
    let rt_min = -9223372036854775807 - 1
    let rt_max = 9223372036854775807
    let rt_one = 1
    let rt_neg1 = -1
    let rt_two = 2
    let rt_u250 = u8.truncate(250)
    let rt_u20 = u8.truncate(20)
    let rt_u0 = u8.truncate(0)

    let ct_wa = comptime (9223372036854775807.wrapping_add(1))
    let ct_ws = comptime ((-9223372036854775808).wrapping_sub(1))
    let ct_wm = comptime (9223372036854775807.wrapping_mul(2))
    let ct_sa = comptime (9223372036854775807.saturating_add(1))
    let ct_ss = comptime ((-9223372036854775808).saturating_sub(1))
    let ct_sm1 = comptime ((-9223372036854775808).saturating_mul(-1))
    let ct_sm2 = comptime ((-9223372036854775808).saturating_mul(2))
    let ct_uwa = comptime (u8.truncate(250).wrapping_add(u8.truncate(20)))
    let ct_uws = comptime (u8.truncate(0).wrapping_sub(u8.truncate(1)))
    let ct_uwm = comptime (u8.truncate(250).wrapping_mul(u8.truncate(20)))
    let ct_usa = comptime (u8.truncate(250).saturating_add(u8.truncate(20)))
    let ct_uss = comptime (u8.truncate(0).saturating_sub(u8.truncate(1)))
    let ct_usm = comptime (u8.truncate(250).saturating_mul(u8.truncate(20)))

    assert(ct_wa == rt_max.wrapping_add(rt_one), "wa")
    assert(ct_ws == rt_min.wrapping_sub(rt_one), "ws")
    assert(ct_wm == rt_max.wrapping_mul(rt_two), "wm")
    assert(ct_sa == rt_max.saturating_add(rt_one), "sa")
    assert(ct_ss == rt_min.saturating_sub(rt_one), "ss")
    assert(ct_sm1 == rt_min.saturating_mul(rt_neg1), "sm1")
    assert(ct_sm2 == rt_min.saturating_mul(rt_two), "sm2")
    assert(ct_uwa == rt_u250.wrapping_add(rt_u20), "uwa")
    assert(ct_uws == rt_u0.wrapping_sub(u8.truncate(1)), "uws")
    assert(ct_uwm == rt_u250.wrapping_mul(rt_u20), "uwm")
    assert(ct_usa == rt_u250.saturating_add(rt_u20), "usa")
    assert(ct_uss == rt_u0.saturating_sub(u8.truncate(1)), "uss")
    assert(ct_usm == rt_u250.saturating_mul(rt_u20), "usm")

    // Contextual keyword compatibility: comptime as variable name
    let comptime = 41
    let kw_ok = comptime + 1

    // Comptime assert (must emit 0 runtime assert/panic calls)
    comptime assert(fib(10) == 55, "fib10")

    println("f12=" + i64_to_str(f12))
    println("f15=" + i64_to_str(f15))
    println("pm=" + i64_to_str(pm))
    println("ev10=" + if ev10 { "true" } else { "false" })
    println("od11=" + if od11 { "true" } else { "false" })
    println("g1=" + i64_to_str(g1) + " g2=" + g2)
    println("st=" + i64_to_str(st))
    println("nest=" + i64_to_str(nest_fwd) + "," + i64_to_str(nest_in))
    println("neg=" + i64_to_str(neg) + " imin=" + i64_to_str(imin) + " imax=" + i64_to_str(imax) + " rem=" + i64_to_str(imin_rem))
    println("bits=" + i64_to_str(bits) + " shifts=" + i64_to_str(shifts))
    println("sc=" + (if sc1 { "1" } else { "0" }) + (if sc2 { "1" } else { "0" }))
    println("u=" + i64_to_str(i64.from(u1)) + "," + i64_to_str(i64.from(u2)) + "," + i64_to_str(i64.from(u3)) + "," + i64_to_str(i64.from(u4)) + "," + i64_to_str(i64.from(u5)) + "," + i64_to_str(u6))
    println("s=" + s1 + " len=" + i64_to_str(s_len) + " b=" + i64_to_str(i64.from(s_b)) + " sl=" + s_sl + " eq=" + (if s_eq { "1" } else { "0" }) + " ne=" + (if s_ne { "1" } else { "0" }))
    println("ctrl=" + i64_to_str(ctrl))
    println("ov=" + i64_to_str(ct_wa) + "," + i64_to_str(ct_ws) + "," + i64_to_str(ct_wm) + "," + i64_to_str(ct_sa) + "," + i64_to_str(ct_ss) + "," + i64_to_str(ct_sm1) + "," + i64_to_str(ct_sm2))
    println("uov=" + i64_to_str(i64.from(ct_uwa)) + "," + i64_to_str(i64.from(ct_uws)) + "," + i64_to_str(i64.from(ct_uwm)) + "," + i64_to_str(i64.from(ct_usa)) + "," + i64_to_str(i64.from(ct_uss)) + "," + i64_to_str(i64.from(ct_usm)))
    println("kw=" + i64_to_str(kw_ok))
}
''')

expected_out = "\n".join([
    "f12=479001600",
    "f15=610",
    "pm=323",
    "ev10=true",
    "od11=true",
    "g1=77 g2=gen_ok",
    "st=210",
    "nest=35,43",
    "neg=-5 imin=-9223372036854775808 imax=9223372036854775807 rem=0",
    "bits=170 shifts=128",
    "sc=01",
    "u=44,240,255,255,0,250",
    "s=hello_42 len=6 b=66 sl=bcd eq=1 ne=1",
    "ctrl=148",
    "ov=-9223372036854775808,9223372036854775807,-2,9223372036854775807,-9223372036854775808,9223372036854775807,-9223372036854775808",
    "uov=14,255,136,255,0,255",
    "kw=42",
]) + "\n"

tier0_bin = tmp / 'ct_tier0'
rel_bin = tmp / 'ct_rel'
rel_ll = tmp / 'ct_rel.ll'
wasm_bin = tmp / 'ct.wasm'

run([rayn, 'build', '--tier0', str(main_src), '-o', str(tier0_bin)])
run([rayn, 'build', '--release', str(main_src), '--emit-ir', str(rel_ll), '-o', str(rel_bin)])
run([rayn, 'build', '--target=wasm32', str(main_src), '-o', str(wasm_bin)])

tier0_out = run([str(tier0_bin)]).stdout
rel_out = run([str(rel_bin)]).stdout
assert tier0_out == expected_out, (tier0_out, expected_out)
assert rel_out == expected_out, (rel_out, expected_out)

wasm_runner = tmp / 'run_wasi.mjs'
wasm_runner.write_text('''import fs from 'node:fs';
import { WASI } from 'node:wasi';
const bytes = fs.readFileSync(process.argv[2]);
const mod = new WebAssembly.Module(bytes);
const wasi = new WASI({ version: 'preview1', args: ['ct'], env: {} });
const inst = new WebAssembly.Instance(mod, wasi.getImportObject());
wasi.start(inst);
''')
node_out = run(['node', str(wasm_runner), str(wasm_bin)]).stdout
assert node_out == expected_out, 'Wasm32 (Node) output mismatch'

if shutil.which('bun'):
    bun_runner = tmp / 'run_wasi_bun.mjs'
    bun_runner.write_text('''import fs from 'node:fs';
const bytes = fs.readFileSync(process.argv[2]);
const mod = new WebAssembly.Module(bytes);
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
    clock_time_get() { return 0; },
    random_get() { return 0; },
  }
});
mem = inst.exports.memory;
inst.exports._start();
process.stdout.write(out);
''')
    bun_out = run(['bun', str(bun_runner), str(wasm_bin)]).stdout
    assert bun_out == expected_out, 'Wasm32 (Bun) output mismatch'

# ---------------------------------------------------------------------------
# 2. IR constant folding proof + Prover integration (--emit-ir)
# ---------------------------------------------------------------------------
fold_src = tmp / 'fold_proof.rn'
fold_src.write_text('''use math_ct.{pow_mod}

fn fact(n: i64) -> i64 {
    if n <= 1 { 1 } else { n * fact(n - 1) }
}

fn fib(n: i64) -> i64 {
    if n <= 1 { n } else { fib(n - 1) + fib(n - 2) }
}

fn main() {
    comptime assert(fib(10) == 55, "fib10")
    let a = comptime fact(12)
    let b = comptime fib(15)
    let c = comptime pow_mod(3, 13, 1000)
    println(i64_to_str(a + b + c))
}
''')
fold_ll = tmp / 'fold_proof.ll'
fold_bin = tmp / 'fold_proof'
run([rayn, 'build', '--release', str(fold_src), '--emit-ir', str(fold_ll), '-o', str(fold_bin)])
ir_text = fold_ll.read_text()
m_entry_call = re.search(r'define i32 @main\([^)]*\)[^{]*\{.*?call tailcc void (@[A-Za-z0-9_]+)\(\)', ir_text, re.S)
assert m_entry_call, 'missing entry call in @main IR'
entry_sym = m_entry_call.group(1)
m_main = re.search(r'define [^{]*' + re.escape(entry_sym) + r'\([^)]*\)[^{]*\{(.*?)\n\}', ir_text, re.S)
assert m_main, f'missing {entry_sym} in IR'
main_body = m_main.group(1)
assert '479001600' in main_body, 'folded fact(12) missing in entry IR'
assert '610' in main_body, 'folded fib(15) missing in entry IR'
assert '323' in main_body, 'folded pow_mod missing in entry IR'
for line in main_body.splitlines():
    if 'call ' in line:
        assert '@rn_panic' not in line, ('unexpected rn_panic call', line)
        assert 'fact' not in line and 'fib' not in line and 'pow_mod' not in line, ('unexpected runtime call', line)
        # Only allowed runtime calls in main are i64_to_str and println
        assert '@rn_i64_to_str' in line or '@rn_println' in line, ('unexpected call in folded main', line)

prover_src = tmp / 'prover_ct.rn'
prover_src.write_text('''fn bounded_div(x: i64) -> i64
    requires x >= comptime (0)
    requires x < comptime (1 << 10)
{
    let denom = comptime (3 + 4)
    x / denom
}

fn main() {
    println(i64_to_str(bounded_div(70)))
}
''')
prover_ll = tmp / 'prover_ct.ll'
prover_bin = tmp / 'prover_ct'
run([rayn, 'build', '--release', str(prover_src), '--emit-ir', str(prover_ll), '-o', str(prover_bin)])
assert run([str(prover_bin)]).stdout == "10\n"
prover_ir = prover_ll.read_text()
m_bd_call = re.search(r'call tailcc i64 (@[A-Za-z0-9_]+)\(i64 70\)', prover_ir)
assert m_bd_call, 'missing call to bounded_div(70) in IR'
bd_sym = m_bd_call.group(1)
m_bd = re.search(r'define [^{]*' + re.escape(bd_sym) + r'\([^)]*\)[^{]*\{(.*?)\n\}', prover_ir, re.S)
assert m_bd, f'missing {bd_sym} in IR'
bd_body = m_bd.group(1)
assert 'llvm.assume' in bd_body, 'expected llvm.assume in bounded_div'
assert '1024' in bd_body, 'expected folded 1 << 10 = 1024 in bounded_div'
assert 'division by zero' not in prover_ir, 'prover should eliminate division by zero guard'

# ---------------------------------------------------------------------------
# 3. Negative diagnostics with --format=json (E0801 - E0805)
# ---------------------------------------------------------------------------
def expect_diag(name, code_src, expected_code, substr):
    p_file = tmp / f'neg_{name}.rn'
    p_file.write_text(code_src)
    t0 = time.monotonic()
    res = run([rayn, 'check', '--format=json', str(p_file)], status=1)
    dt = time.monotonic() - t0
    assert dt < 2.0, f'neg_{name} took too long: {dt:.2f}s'
    data = json.loads(res.stdout)
    assert data['ok'] is False, data
    diags = data['diagnostics']
    assert len(diags) >= 1, data
    d = diags[0]
    assert d['code'] == expected_code, (name, d)
    assert substr in d['message'], (name, d)
    assert d['file'].endswith(f'neg_{name}.rn'), (name, d)
    assert d['line'] >= 1 and d['col'] >= 1, (name, d)
    assert d['hint'], (name, d)

# E0801: capture runtime param & local
expect_diag('cap_param', '''fn f(x: i64) -> i64 { comptime (x + 1) }
fn main() { println(i64_to_str(f(1))) }
''', 'E0801', "comptime cannot capture runtime variable 'x'")

expect_diag('cap_local', '''fn main() {
    let x = 10
    let y = comptime (x + 1)
    println(i64_to_str(y))
}
''', 'E0801', "comptime cannot capture runtime variable 'x'")

# E0801: effects, throws, handle, sim, throw, ?
expect_diag('eff_call', '''effect Ping { sync ping() -> i64 }
fn do_ping() -> i64 with Ping { Ping.ping() }
fn main() {
    let x = comptime do_ping()
    println(i64_to_str(x))
}
''', 'E0801', 'comptime cannot call effectful function')

expect_diag('throw_call', '''fn boom() -> i64 throws str { throw "err" }
fn main() {
    let x = comptime boom()
    println(i64_to_str(x))
}
''', 'E0801', 'comptime cannot call throwing function')

expect_diag('handle_in_ct', '''effect Ping { sync ping() -> i64 }
fn main() {
    let x = comptime {
        handle { 1 } with { Ping.ping() => 2 }
    }
    println(i64_to_str(x))
}
''', 'E0801', 'comptime cannot use effect handler')

expect_diag('throw_in_ct', '''fn main() {
    let x = comptime { throw "no" }
    println(i64_to_str(x))
}
''', 'E0801', 'comptime cannot use throw')

expect_diag('try_in_ct', '''fn boom() -> i64 throws str { throw "err" }
fn main() {
    let x = comptime boom()?
    println(i64_to_str(x))
}
''', 'E0801', "comptime cannot use '?'")

# E0801: impure builtins
expect_diag('impure_println', '''fn main() {
    comptime println("hi")
}
''', 'E0801', "comptime cannot call impure builtin 'println'")

expect_diag('impure_read_file', '''fn main() {
    let s = comptime read_file("/etc/hosts")
    println(s)
}
''', 'E0801', "comptime cannot call impure builtin 'read_file'")

# E0801: unsupported result types, return/become directly inside comptime, mut param
expect_diag('ret_f64', '''fn main() {
    let x = comptime (1.5 + 2.5)
    println(i64_to_str(i64.truncate(x)))
}
''', 'E0801', 'comptime unsupported result type')

expect_diag('ret_struct', '''struct P { x: i64 }
fn main() {
    let p = comptime P { x: 1 }
    println(i64_to_str(p.x))
}
''', 'E0801', 'comptime unsupported result type')

expect_diag('direct_return', '''fn main() -> i64 {
    let x = comptime { return 1 }
    x
}
''', 'E0801', 'return is not allowed directly inside comptime')

expect_diag('direct_become', '''fn f() -> i64 { 1 }
fn main() -> i64 {
    comptime { become f() }
}
''', 'E0801', 'become is not allowed directly inside comptime')

expect_diag('mut_param', '''fn inc(mut x: i64) -> i64 { x += 1; x }
fn main() {
    let y = comptime { var a = 1; inc(mut a) }
    println(i64_to_str(y))
}
''', 'E0801', 'mut/ref/take parameter')

# E0802: step limit
expect_diag('step_limit', '''fn main() {
    let x = comptime {
        var i = 0
        while true { i += 1 }
        i
    }
    println(i64_to_str(x))
}
''', 'E0802', 'comptime step limit exceeded (100000 steps)')

# E0803: recursion depth limit
expect_diag('depth_limit', '''fn inf(n: i64) -> i64 { inf(n + 1) }
fn main() {
    let x = comptime inf(0)
    println(i64_to_str(x))
}
''', 'E0803', 'comptime recursion depth limit exceeded (64 frames)')

# E0804: div0, mod0, INT64_MIN / -1, bad shifts, string OOB
expect_diag('div_zero', 'fn main() { let x = comptime (1 / 0); println(i64_to_str(x)) }\n',
            'E0804', 'comptime division by zero')
expect_diag('mod_zero', 'fn main() { let x = comptime (1 % 0); println(i64_to_str(x)) }\n',
            'E0804', 'comptime modulo by zero')
expect_diag('div_ovf', 'fn main() { let x = comptime ((-9223372036854775808) / -1); println(i64_to_str(x)) }\n',
            'E0804', 'comptime division overflow')
expect_diag('shl_64', 'fn main() { let x = comptime (1 << 64); println(i64_to_str(x)) }\n',
            'E0804', 'comptime invalid shift count')
expect_diag('shl_neg', 'fn main() { let x = comptime (1 << -1); println(i64_to_str(x)) }\n',
            'E0804', 'comptime invalid shift count')
expect_diag('u8_shl_8', 'fn main() { let x = comptime (u8.truncate(1) << u8.truncate(8)); println(i64_to_str(i64.from(x))) }\n',
            'E0804', 'comptime invalid shift count')
expect_diag('str_byte_oob', 'fn main() { let x = comptime ("ab".byte_at(5)); println(i64_to_str(i64.from(x))) }\n',
            'E0804', 'comptime string index out of bounds')
expect_diag('str_slice_oob', 'fn main() { let x = comptime ("ab".slice(1, 5)); println(x) }\n',
            'E0804', 'comptime string slice out of bounds')

# E0805: assert failure & panic
expect_diag('assert_fail', 'fn main() { comptime assert(1 == 2, "boom") }\n',
            'E0805', 'comptime assertion failed: boom')
expect_diag('panic_fail', 'fn main() { comptime panic("stop") }\n',
            'E0805', 'comptime panic: stop')

# ---------------------------------------------------------------------------
# 4. Toolchain integration: fmt, outline, lint, test --affected --cache
# ---------------------------------------------------------------------------
fmt_src = tmp / 'fmt_ct.rn'
fmt_src.write_text('''fn main() {
    let a = comptime (1 + 2)
    let b = comptime -5
    let c = comptime {
        let x = 10
        x + 2
    }
    comptime assert(a + b + c == 10, "ok")
    println(i64_to_str(a + b + c))
}
''')
run([rayn, 'fmt', '--write', str(fmt_src)])
fmt_text = fmt_src.read_text()
assert 'comptime (1 + 2)' in fmt_text, fmt_text
assert 'comptime -5' in fmt_text, fmt_text
run([rayn, 'fmt', '--check', str(fmt_src)])

out_text = run([rayn, 'outline', str(prover_src)]).stdout
assert 'comptime' in out_text, out_text
out_json = json.loads(run([rayn, 'outline', '--hashes', '--format=json', str(prover_src)]).stdout)
assert out_json['ok'] is True, out_json

lint_src = tmp / 'lint_ct.rn'
lint_src.write_text('''use math_ct.{pow_mod}

fn main() {
    let v = comptime {
        let k = pow_mod(2, 10, 1000)
        var s = k
        s += 1
        s
    }
    println(i64_to_str(v))
}
''')
run([rayn, 'lint', '--deny-warnings', str(lint_src)])

# test --affected --cache
aff_dir = tmp / 'aff'
aff_dir.mkdir()
(aff_dir / 'helper_ct.rn').write_text('''pub fn magic() -> i64 { 42 }
''')
aff_test = aff_dir / 'suite.rn'
aff_test.write_text('''use helper_ct.{magic}

test "uses_comptime" {
    let v = comptime magic()
    assert(v > 0, "positive")
}

test "unrelated" {
    assert(1 + 1 == 2, "two")
}
''')
cache_file = aff_dir / 'cache.json'
r1 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_test)]).stdout)
assert r1['passed'] == 2 and r1['skipped'] == 0, r1

r2 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_test)]).stdout)
assert r2['passed'] == 0 and r2['skipped'] == 2, r2

# Modify cross-module pure function called inside comptime
(aff_dir / 'helper_ct.rn').write_text('''pub fn magic() -> i64 { 99 }
''')
r3 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_test)]).stdout)
assert r3['passed'] == 1 and r3['skipped'] == 1, r3
ran_names = [t['name'] for t in r3['tests']]
assert ran_names == ['uses_comptime'], ran_names

print('Slice 10D tests passed!')
PY

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
diff -u "$tmp/before" "$tmp/after"
