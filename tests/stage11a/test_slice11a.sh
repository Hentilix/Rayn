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
# 1. Flagship E2E: Zero-boilerplate generic Struct JSON serializer
#    Three backends (Tier 0, Release, Wasm32 Node & Bun) byte-identical +
#    Python json.loads() + std.json.parse() double validation + ASan/LSan
# ---------------------------------------------------------------------------
flagship_src = tmp / 'json_reflect.rn'
flagship_src.write_text(r'''use std.json.{parse, stringify}

trait ToJson {
    fn to_json(self) -> str
}

impl ToJson for i64 {
    fn to_json(self) -> str { i64_to_str(self) }
}

impl ToJson for bool {
    fn to_json(self) -> str { if self { "true" } else { "false" } }
}

impl ToJson for str {
    fn to_json(self) -> str { "\"" + self + "\"" }
}

struct User {
    pub id: i64,
    pub name: str,
    pub active: bool
}

struct Outer {
    pub tag: str,
    pub owner: User
}

struct Empty {}

struct Pair[A, B] {
    pub first: A,
    pub second: B
}

fn struct_to_json[T](x: ref T) -> str {
    var out = "{"
    comptime for f in Type.fields[T]() {
        if f.index > 0 { out += "," }
        out += comptime { "\"" + f.name + "\":" } + x.(f).to_json()
    }
    out + "}"
}

impl ToJson for User {
    fn to_json(self) -> str { struct_to_json[User](self) }
}

fn verify_std_json(raw: str) {
    handle {
        let parsed = parse(raw)?
        let rt = stringify(parsed)
        assert(rt == raw, "std.json roundtrip mismatch")
    } with {
        throw(_) => panic("std.json.parse failed")
    }
}

fn main() {
    let u = User { id: 42, name: "alice", active: true }
    let o = Outer { tag: "v1", owner: u }
    let e = Empty {}
    let p = Pair[i64, bool] { first: 7, second: false }

    let s1 = struct_to_json[User](u)
    let s2 = struct_to_json[Outer](o)
    let s3 = struct_to_json[Empty](e)
    let s4 = struct_to_json[Pair[i64, bool]](p)

    verify_std_json(s1)
    verify_std_json(s2)
    verify_std_json(s3)
    verify_std_json(s4)

    println(s1)
    println(s2)
    println(s3)
    println(s4)
}
''')

expected_json_lines = [
    '{"id":42,"name":"alice","active":true}',
    '{"tag":"v1","owner":{"id":42,"name":"alice","active":true}}',
    '{}',
    '{"first":7,"second":false}',
]
expected_flagship = "\n".join(expected_json_lines) + "\n"

fl_tier0 = tmp / 'fl_tier0'
fl_rel = tmp / 'fl_rel'
fl_ll = tmp / 'fl_rel.ll'
fl_wasm = tmp / 'fl.wasm'

run([rayn, 'build', '--tier0', str(flagship_src), '-o', str(fl_tier0)])
run([rayn, 'build', '--release', str(flagship_src), '--emit-ir', str(fl_ll), '-o', str(fl_rel)])
run([rayn, 'build', '--target=wasm32', str(flagship_src), '-o', str(fl_wasm)])

out_tier0 = run([str(fl_tier0)]).stdout
out_rel = run([str(fl_rel)]).stdout
assert out_tier0 == expected_flagship, (out_tier0, expected_flagship)
assert out_rel == expected_flagship, (out_rel, expected_flagship)

# Python json.loads() validation
parsed_objs = [json.loads(line) for line in out_rel.strip().splitlines()]
assert parsed_objs == [
    {"id": 42, "name": "alice", "active": True},
    {"tag": "v1", "owner": {"id": 42, "name": "alice", "active": True}},
    {},
    {"first": 7, "second": False},
], parsed_objs

# Wasm32 (Node & Bun)
wasm_runner = tmp / 'run_wasi.mjs'
wasm_runner.write_text('''import fs from 'node:fs';
import { WASI } from 'node:wasi';
const bytes = fs.readFileSync(process.argv[2]);
const mod = new WebAssembly.Module(bytes);
const wasi = new WASI({ version: 'preview1', args: ['reflect'], env: {} });
const inst = new WebAssembly.Instance(mod, wasi.getImportObject());
wasi.start(inst);
''')
out_node = run(['node', str(wasm_runner), str(fl_wasm)]).stdout
assert out_node == expected_flagship, (out_node, expected_flagship)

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
assert shutil.which('bun'), 'bun is required for Wasm32 verification'
out_bun = run(['bun', str(bun_runner), str(fl_wasm)]).stdout
assert out_bun == expected_flagship, (out_bun, expected_flagship)

# ASan on flagship JSON serializer (str concat is arena/untracked in rayn_rt.c)
fl_asan_ll = tmp / 'fl_asan.ll'
fl_asan_ll.write_text(re.sub(r'^(define [^\n]*) \{$', r'\1 sanitize_address {', fl_ll.read_text(), flags=re.M))
run(['gcc', '-O1', '-fsanitize=address', '-D_POSIX_C_SOURCE=200809L', '-c', 'runtime/rayn_rt.c', '-o', str(tmp / 'rt.o')])
run(['clang', '-O1', '-fsanitize=address', '-c', str(fl_asan_ll), '-o', str(tmp / 'fl_asan.o')])
nm_out = run(['nm', '-u', str(tmp / 'fl_asan.o')]).stdout
assert '__asan_report' in nm_out, nm_out
fl_asan = tmp / 'fl_asan'
run(['gcc', '-no-pie', '-fsanitize=address', str(tmp / 'fl_asan.o'), str(tmp / 'rt.o'), '-lm', '-o', str(fl_asan)])
out_asan = run([str(fl_asan)], ASAN_OPTIONS='detect_leaks=0').stdout
assert out_asan == expected_flagship, (out_asan, expected_flagship)

# ASan + LSan (detect_leaks=1) on Vec-owning struct reflection + Vec[u8] JSON buffer (zero str heap allocs)
lsan_src = tmp / 'lsan_reflect.rn'
lsan_src.write_text(r'''trait WriteJson {
    fn write_json(self, mut buf: Vec[u8])
}

fn push_str(mut buf: Vec[u8], s: str) {
    for i in 0..s.len() { buf.push(s.byte_at(i)) }
}

impl WriteJson for i64 {
    fn write_json(self, mut buf: Vec[u8]) {
        if self == 0 { buf.push(b'0'); return }
        var tmp = Vec[u8].new()
        var n = self
        while n > 0 {
            tmp.push(u8.truncate(48 + (n % 10)))
            n = n / 10
        }
        var i = tmp.len() - 1
        while i >= 0 {
            buf.push(tmp[i])
            i -= 1
        }
    }
}

impl WriteJson for bool {
    fn write_json(self, mut buf: Vec[u8]) {
        if self { push_str(mut buf, "true") } else { push_str(mut buf, "false") }
    }
}

struct Nums {
    pub items: Vec[i64]
}

impl WriteJson for Nums {
    fn write_json(self, mut buf: Vec[u8]) {
        buf.push(b'[')
        for i in 0..self.items.len() {
            if i > 0 { buf.push(b',') }
            self.items[i].write_json(mut buf)
        }
        buf.push(b']')
    }
}

struct Bag {
    pub id: i64,
    pub ok: bool,
    pub nums: Nums
}

fn write_struct_json[T](x: ref T, mut buf: Vec[u8]) {
    buf.push(b'{')
    comptime for f in Type.fields[T]() {
        if f.index > 0 { buf.push(b',') }
        push_str(mut buf, comptime { "\"" + f.name + "\":" })
        x.(f).write_json(mut buf)
    }
    buf.push(b'}')
}

fn main() {
    var items = Vec[i64].new()
    items.push(10)
    items.push(20)
    let bag = Bag { id: 7, ok: true, nums: Nums { items: items } }
    var buf = Vec[u8].new()
    write_struct_json[Bag](bag, mut buf)
    let expected = "{\"id\":7,\"ok\":true,\"nums\":[10,20]}"
    assert(buf.len() == expected.len(), "len")
    for i in 0..buf.len() {
        assert(buf[i] == expected.byte_at(i), "byte")
    }
    println("lsan_ok")
}
''')
lsan_ll = tmp / 'lsan_reflect.ll'
lsan_inst_ll = tmp / 'lsan_reflect_inst.ll'
run([rayn, 'build', '--release', str(lsan_src), '--emit-ir', str(lsan_ll), '-o', str(tmp / 'lsan_rel')])
lsan_inst_ll.write_text(re.sub(r'^(define [^\n]*) \{$', r'\1 sanitize_address {', lsan_ll.read_text(), flags=re.M))
run(['clang', '-O1', '-fsanitize=address', '-c', str(lsan_inst_ll), '-o', str(tmp / 'lsan.o')])
lsan_bin = tmp / 'lsan_bin'
run(['gcc', '-no-pie', '-fsanitize=address', str(tmp / 'lsan.o'), str(tmp / 'rt.o'), '-lm', '-o', str(lsan_bin)])
out_lsan = run([str(lsan_bin)], ASAN_OPTIONS='detect_leaks=1').stdout
assert out_lsan == "lsan_ok\n", out_lsan

# ---------------------------------------------------------------------------
# 2. Type.{name,field_count,size,align} cross-arch exact layout + comptime +
#    mutable field write + IR constant folding proof
# ---------------------------------------------------------------------------
layout_src = tmp / 'layout_reflect.rn'
layout_src.write_text('''struct Empty {}

struct Padded {
    pub a: u8,
    b: i64,
    pub c: u8
}

soa struct S3 {
    x: i64,
    y: i64,
    z: i64
}

enum Color { Red, Green, Blue }
enum Payload { None, Some(i64) }

struct Point {
    pub x: i64,
    pub y: i64
}

struct User {
    pub id: i64,
    name: str,
    pub active: bool
}

fn checked_size(n: i64) -> i64
    requires n == Type.size[Padded]()
{
    n
}

fn main() {
    println("i64=" + Type.name[i64]() + "," + i64_to_str(Type.size[i64]()) + "," + i64_to_str(Type.align[i64]()))
    println("f64=" + Type.name[f64]() + "," + i64_to_str(Type.size[f64]()) + "," + i64_to_str(Type.align[f64]()))
    println("u8=" + Type.name[u8]() + "," + i64_to_str(Type.size[u8]()) + "," + i64_to_str(Type.align[u8]()))
    println("bool=" + Type.name[bool]() + "," + i64_to_str(Type.size[bool]()) + "," + i64_to_str(Type.align[bool]()))
    println("str=" + Type.name[str]() + "," + i64_to_str(Type.size[str]()) + "," + i64_to_str(Type.align[str]()))
    println("vec=" + Type.name[Vec[i64]]() + "," + i64_to_str(Type.size[Vec[i64]]()) + "," + i64_to_str(Type.align[Vec[i64]]()))
    println("simd4=" + Type.name[Simd[i64, 4]]() + "," + i64_to_str(Type.size[Simd[i64, 4]]()) + "," + i64_to_str(Type.align[Simd[i64, 4]]()))
    println("empty=" + Type.name[Empty]() + "," + i64_to_str(Type.field_count[Empty]()) + "," + i64_to_str(Type.size[Empty]()) + "," + i64_to_str(Type.align[Empty]()))
    println("padded=" + Type.name[Padded]() + "," + i64_to_str(Type.field_count[Padded]()) + "," + i64_to_str(Type.size[Padded]()) + "," + i64_to_str(Type.align[Padded]()))
    println("enum0=" + Type.name[Color]() + "," + i64_to_str(Type.size[Color]()) + "," + i64_to_str(Type.align[Color]()))
    println("enum1=" + Type.name[Payload]() + "," + i64_to_str(Type.size[Payload]()) + "," + i64_to_str(Type.align[Payload]()))
    println("ref=" + Type.name[ref i64]() + "," + i64_to_str(Type.size[ref i64]()) + "," + i64_to_str(Type.align[ref i64]()))
    println("soa3=" + Type.name[Vec[soa S3]]() + "," + i64_to_str(Type.size[Vec[soa S3]]()) + "," + i64_to_str(Type.align[Vec[soa S3]]()))

    let ct_sz = comptime { Type.size[Padded]() * 2 }
    let csv_hdr = comptime {
        var s = ""
        comptime for f in Type.fields[User]() {
            if f.index > 0 { s += "," }
            s += f.name
        }
        s
    }
    let meta = comptime {
        var s = ""
        comptime for f in Type.fields[User]() {
            if f.index > 0 { s += ";" }
            s += f.name + ":" + f.type_name + ":" + (if f.is_pub { "pub" } else { "priv" })
        }
        s
    }
    println("ct_sz=" + i64_to_str(ct_sz))
    println("csv=" + csv_hdr)
    println("meta=" + meta)
    println("req=" + i64_to_str(checked_size(24)))

    var pt = Point { x: 1, y: 2 }
    comptime for f in Type.fields[Point]() {
        pt.(f) += 10
    }
    println("pt=" + i64_to_str(pt.x) + "," + i64_to_str(pt.y))

    // Backward compatibility: local variable named Type shadows built-in namespace
    let Type = 99
    println("shadow=" + i64_to_str(Type))
}
''')

expected_native_layout = "\n".join([
    "i64=i64,8,8",
    "f64=f64,8,8",
    "u8=u8,1,1",
    "bool=bool,1,1",
    "str=str,16,8",
    "vec=Vec[i64],24,8",
    "simd4=Simd[i64, 4],32,32",
    "empty=Empty,0,0,1",
    "padded=Padded,3,24,8",
    "enum0=Color,8,8",
    "enum1=Payload,16,8",
    "ref=ref i64,8,8",
    "soa3=Vec[soa S3],40,8",
    "ct_sz=48",
    "csv=id,name,active",
    "meta=id:i64:pub;name:str:priv;active:bool:pub",
    "req=24",
    "pt=11,12",
    "shadow=99",
]) + "\n"

expected_wasm_layout = "\n".join([
    "i64=i64,8,8",
    "f64=f64,8,8",
    "u8=u8,1,1",
    "bool=bool,1,1",
    "str=str,16,8",
    "vec=Vec[i64],24,8",
    "simd4=Simd[i64, 4],32,32",
    "empty=Empty,0,0,1",
    "padded=Padded,3,24,8",
    "enum0=Color,8,8",
    "enum1=Payload,16,8",
    "ref=ref i64,4,4",
    "soa3=Vec[soa S3],32,8",
    "ct_sz=48",
    "csv=id,name,active",
    "meta=id:i64:pub;name:str:priv;active:bool:pub",
    "req=24",
    "pt=11,12",
    "shadow=99",
]) + "\n"

lay_tier0 = tmp / 'lay_tier0'
lay_rel = tmp / 'lay_rel'
lay_ll = tmp / 'lay_rel.ll'
lay_wasm = tmp / 'lay.wasm'

run([rayn, 'build', '--tier0', str(layout_src), '-o', str(lay_tier0)])
run([rayn, 'build', '--release', str(layout_src), '--emit-ir', str(lay_ll), '-o', str(lay_rel)])
run([rayn, 'build', '--target=wasm32', str(layout_src), '-o', str(lay_wasm)])

assert run([str(lay_tier0)]).stdout == expected_native_layout
assert run([str(lay_rel)]).stdout == expected_native_layout
assert run(['node', str(wasm_runner), str(lay_wasm)]).stdout == expected_wasm_layout
assert run(['bun', str(bun_runner), str(lay_wasm)]).stdout == expected_wasm_layout

# Verify --emit-ir constant folding: folded constants present, no runtime reflection
fold_src = tmp / 'fold_reflect.rn'
fold_src.write_text('''struct User {
    pub id: i64,
    pub name: str,
    pub active: bool
}

fn main() {
    let hdr = comptime {
        var s = ""
        comptime for f in Type.fields[User]() {
            if f.index > 0 { s += "," }
            s += f.name + ":" + f.type_name + ":" + (if f.is_pub { "1" } else { "0" })
        }
        s
    }
    let sz = comptime { Type.size[User]() * 10 + Type.field_count[User]() }
    println(hdr)
    println(i64_to_str(sz))
}
''')
fold_ll = tmp / 'fold_reflect.ll'
fold_bin = tmp / 'fold_reflect'
run([rayn, 'build', '--release', str(fold_src), '--emit-ir', str(fold_ll), '-o', str(fold_bin)])
assert run([str(fold_bin)]).stdout == "id:i64:1,name:str:1,active:bool:1\n323\n"
ir_text = fold_ll.read_text()
assert 'id:i64:1,name:str:1,active:bool:1' in ir_text, 'folded reflection string missing from IR'
m_entry_call = re.search(r'define i32 @main\([^)]*\)[^{]*\{.*?call tailcc void (@[A-Za-z0-9_]+)\(\)', ir_text, re.S)
assert m_entry_call, 'missing entry call in @main IR'
entry_sym = m_entry_call.group(1)
m_main = re.search(r'define [^{]*' + re.escape(entry_sym) + r'\([^)]*\)[^{]*\{(.*?)\n\}', ir_text, re.S)
assert m_main, f'missing {entry_sym} in IR'
main_body = m_main.group(1)
assert '323' in main_body, 'folded Type.size*10+field_count missing in entry IR'
for line in main_body.splitlines():
    if 'call ' in line:
        assert '@rn_str_cat' not in line, ('unexpected runtime str_cat in folded reflection', line)
        assert '@rn_i64_to_str' in line or '@rn_println' in line, ('unexpected runtime call in folded main', line)

# Also verify flagship serializer IR has folded JSON key literals ("id":, "name":, "active":)
fl_ir = fl_ll.read_text()
assert '\\22id\\22:' in fl_ir or '"id":' in fl_ir, 'folded JSON key literal for id missing in flagship IR'
assert '\\22name\\22:' in fl_ir or '"name":' in fl_ir, 'folded JSON key literal for name missing in flagship IR'
assert '\\22active\\22:' in fl_ir or '"active":' in fl_ir, 'folded JSON key literal for active missing in flagship IR'

# ---------------------------------------------------------------------------
# 3. Negative diagnostics matrix (--format=json)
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

# Cross-module private field guard -> E0304
(tmp / 'vault_mod.rn').write_text('''pub struct Vault {
    pub label: str,
    pin: i64
}

pub fn make_vault() -> Vault {
    Vault { label: "main", pin: 1234 }
}
''')
expect_diag('priv_field', '''use vault_mod.{Vault, make_vault}

fn main() {
    let v = make_vault()
    comptime for f in Type.fields[Vault]() {
        let _ = v.(f)
    }
}
''', 'E0304', "private member 'pin'")

# Non-struct Type.fields -> E0806
expect_diag('fields_i64', '''fn main() {
    comptime for f in Type.fields[i64]() {
        println(f.name)
    }
}
''', 'E0806', "Type.fields requires a struct type, got 'i64'")

expect_diag('fields_enum', '''enum E { A, B }
fn main() {
    comptime for f in Type.fields[E]() {
        println(f.name)
    }
}
''', 'E0806', "Type.fields requires a struct type, got 'E'")

expect_diag('fields_vec', '''fn main() {
    comptime for f in Type.fields[Vec[i64]]() {
        println(f.name)
    }
}
''', 'E0806', "Type.fields requires a struct type, got 'Vec[i64]'")

# Non-struct Type.field_count -> E0806
expect_diag('fcount_i64', '''fn main() {
    let n = Type.field_count[i64]()
    println(i64_to_str(n))
}
''', 'E0806', "Type.field_count requires a struct type, got 'i64'")

# x.(f) outside comptime for -> E0806
expect_diag('field_access_outside', '''struct P { x: i64 }
fn main() {
    let p = P { x: 1 }
    let f = 0
    let _ = p.(f)
}
''', 'E0806', "field access '.(f)' requires a comptime for field variable")

# x.(f) mismatched struct -> E0806
expect_diag('field_access_mismatch', '''struct A { x: i64 }
struct B { x: i64 }
fn main() {
    let b = B { x: 2 }
    comptime for f in Type.fields[A]() {
        let _ = b.(f)
    }
}
''', 'E0806', "comptime field 'x' belongs to 'A', not 'B'")

# Immutable write p.(f) = 0 -> E0401
expect_diag('immutable_write', '''struct Point { x: i64, y: i64 }
fn main() {
    let p = Point { x: 1, y: 2 }
    comptime for f in Type.fields[Point]() {
        p.(f) = 0
    }
}
''', 'E0401', 'immutable')

# Direct call Type.fields outside comptime for -> E0806
expect_diag('fields_outside', '''struct Point { x: i64 }
fn main() {
    let _ = Type.fields[Point]()
}
''', 'E0806', 'Type.fields can only be used in comptime for')

# Bad type/value arg counts & unknown query -> E0806
expect_diag('size_no_targ', '''fn main() {
    let _ = Type.size()
}
''', 'E0806', 'Type.size requires exactly 1 type argument')

expect_diag('size_two_targs', '''fn main() {
    let _ = Type.size[i64, u8]()
}
''', 'E0806', 'Type.size requires exactly 1 type argument')

expect_diag('size_val_arg', '''fn main() {
    let _ = Type.size[i64](1)
}
''', 'E0806', 'Type.size takes no value arguments')

expect_diag('unknown_query', '''fn main() {
    let _ = Type.bogus[i64]()
}
''', 'E0806', 'Type.bogus is not a valid type query')

# Unknown field property & using f as runtime value -> E0806
expect_diag('unknown_prop', '''struct Point { x: i64 }
fn main() {
    comptime for f in Type.fields[Point]() {
        let _ = f.unknown
    }
}
''', 'E0806', "unknown comptime field property 'unknown'")

expect_diag('field_as_val', '''struct Point { x: i64 }
fn main() {
    comptime for f in Type.fields[Point]() {
        let y = f
        let _ = y
    }
}
''', 'E0806', "comptime field variable 'f' cannot be used as a runtime value")

# ---------------------------------------------------------------------------
# 4. Toolchain integration: fmt, lint, outline, test --affected --cache
# ---------------------------------------------------------------------------
fmt_src = tmp / 'fmt_reflect.rn'
fmt_src.write_text('''struct Point {
    pub x: i64,
    pub y: i64
}

fn main() {
    var p = Point { x: 1, y: 2 }
    comptime for f in Type.fields[Point]() {
        p.(f) += Type.size[i64]()
    }
    println(Type.name[Point]() + "=" + i64_to_str(p.x + p.y))
}
''')
run([rayn, 'fmt', '--check', str(fmt_src)])

# lint --deny-warnings on flagship serializer & cross-module imported reflection types
run([rayn, 'lint', '--deny-warnings', str(flagship_src)])

(tmp / 'imp_types.rn').write_text('''pub struct ImpEmpty {}
pub struct ImpData { pub x: i64 }
pub struct Box[T] { pub val: T }
pub struct Payload { pub v: i64 }
''')
lint_imp = tmp / 'lint_imp.rn'
lint_imp.write_text('''use imp_types.{ImpEmpty, ImpData, Box, Payload}

fn main() {
    let a = Type.size[Vec[ImpData]]()
    let b = Type.size[ref ImpData]()
    let c = Type.field_count[ImpEmpty]()
    let d = Type.size[Box[Payload]]()
    comptime for f in Type.fields[ImpEmpty]() {
        println(f.name)
    }
    comptime for f in Type.fields[Box[Payload]]() {
        println(f.name)
    }
    println(i64_to_str(a + b + c + d))
}
''')
run([rayn, 'lint', '--deny-warnings', str(lint_imp)])

# Generic type parameter named Type must shadow built-in Type.* namespace
tparam_src = tmp / 'tparam_type.rn'
tparam_src.write_text('''trait Tagged {
    fn tag(v: i64) -> i64
}

struct Widget { pub id: i64 }

impl Tagged for Widget {
    fn tag(v: i64) -> i64 { v + 1 }
}

fn call_via_tparam[Type: Tagged](x: i64) -> i64 {
    Type.tag(x)
}

fn main() {
    println(i64_to_str(call_via_tparam[Widget](76)))
}
''')
tparam_bin = tmp / 'tparam_type'
run([rayn, 'build', '--release', str(tparam_src), '-o', str(tparam_bin)])
assert run([str(tparam_bin)]).stdout == "77\n"

# outline --hashes: verify normal output and hash change on struct field edit
out_src = tmp / 'outline_reflect.rn'
out_src.write_text('''struct Item {
    pub id: i64
}

fn inspect() -> i64 {
    Type.size[Item]()
}

fn main() {
    println(i64_to_str(inspect()))
}
''')
o1 = json.loads(run([rayn, 'outline', '--hashes', '--format=json', str(out_src)]).stdout)
assert o1['ok'] is True, o1

out_src.write_text('''struct Item {
    pub id: i64,
    pub tag: str
}

fn inspect() -> i64 {
    Type.size[Item]()
}

fn main() {
    println(i64_to_str(inspect()))
}
''')
o2 = json.loads(run([rayn, 'outline', '--hashes', '--format=json', str(out_src)]).stdout)
assert o2['ok'] is True, o2
assert o1 != o2, 'outline hashes should change when struct fields change'

# test --affected --cache: struct field rename/type change & Empty field addition
aff_dir = tmp / 'aff'
aff_dir.mkdir()
(aff_dir / 'models.rn').write_text('''pub struct User {
    pub id: i64,
    pub name: str
}

pub struct Empty {}
''')
aff_test = aff_dir / 'suite.rn'
aff_test.write_text('''use models.{User, Empty}

test "reflect_user" {
    var names = ""
    comptime for f in Type.fields[User]() {
        names += f.name + ":" + f.type_name + ";"
    }
    assert(names.len() > 0, "nonempty")
}

test "reflect_empty" {
    comptime for f in Type.fields[Empty]() {
        let _ = f.name
    }
    assert(Type.field_count[Empty]() >= 0, "count")
}

test "unrelated" {
    assert(1 + 1 == 2, "two")
}
''')
cache_file = aff_dir / 'cache.json'
r1 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_test)]).stdout)
assert r1['passed'] == 3 and r1['skipped'] == 0, r1

r2 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_test)]).stdout)
assert r2['passed'] == 0 and r2['skipped'] == 3, r2

# Modify User field name & type -> only reflect_user re-runs
(aff_dir / 'models.rn').write_text('''pub struct User {
    pub uid: i64,
    pub active: bool
}

pub struct Empty {}
''')
r3 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_test)]).stdout)
assert r3['passed'] == 1 and r3['skipped'] == 2, r3
assert [t['name'] for t in r3['tests']] == ['reflect_user'], r3

# Add field to Empty -> only reflect_empty re-runs
(aff_dir / 'models.rn').write_text('''pub struct User {
    pub uid: i64,
    pub active: bool
}

pub struct Empty {
    pub flag: bool
}
''')
r4 = json.loads(run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_test)]).stdout)
assert r4['passed'] == 1 and r4['skipped'] == 2, r4
assert [t['name'] for t in r4['tests']] == ['reflect_empty'], r4

print('Slice 11A tests passed!')
PY

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
diff -u "$tmp/before" "$tmp/after"
