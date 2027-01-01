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

def run(cmd, status=0, **env):
    p = subprocess.run(cmd, capture_output=True, text=True, env={**os.environ, **env})
    assert p.returncode == status, (cmd, p.returncode, p.stdout, p.stderr)
    return p

def expect_error(path, code, substr):
    p = run([rayn, 'check', '--format=json', str(path)], status=1)
    data = json.loads(p.stdout)
    assert not data['ok'], data
    d = data['diagnostics'][0]
    assert d['code'] == code, (path.name, d, code)
    assert substr in d['message'], (path.name, d['message'], substr)

wasm_runner = tmp / 'run_wasi.mjs'
wasm_runner.write_text('''import fs from 'node:fs';
import { WASI } from 'node:wasi';
const bytes = fs.readFileSync(process.argv[2]);
const mod = new WebAssembly.Module(bytes);
const wasi = new WASI({ version: 'preview1', args: ['s11b'], env: {} });
const inst = new WebAssembly.Instance(mod, wasi.getImportObject());
wasi.start(inst);
''')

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

def verify_three_backends(src, tag, expected):
    t0 = tmp / f'{tag}_t0'
    rel = tmp / f'{tag}_rel'
    ll = tmp / f'{tag}_rel.ll'
    wasm = tmp / f'{tag}.wasm'
    run([rayn, 'build', '--tier0', str(src), '-o', str(t0)])
    run([rayn, 'build', '--release', str(src), '--emit-ir', str(ll), '-o', str(rel)])
    run([rayn, 'build', '--target=wasm32', str(src), '-o', str(wasm)])
    out_t0 = run([str(t0)]).stdout
    out_rel = run([str(rel)]).stdout
    out_node = run(['node', str(wasm_runner), str(wasm)]).stdout
    out_bun = run(['bun', str(bun_runner), str(wasm)]).stdout
    assert out_t0 == expected, (tag, 'tier0', out_t0, expected)
    assert out_rel == expected, (tag, 'release', out_rel, expected)
    assert out_node == expected, (tag, 'wasm-node', out_node, expected)
    assert out_bun == expected, (tag, 'wasm-bun', out_bun, expected)
    return ll

# ---------------------------------------------------------------------------
# 1. Feature A: pub(read) positive (three backends) + negative (E0304 / E0201)
# ---------------------------------------------------------------------------
pr_dir = tmp / 'pub_read'
pr_dir.mkdir()
(pr_dir / 'counter.rn').write_text('''pub struct Inner {
    pub x: i64,
}

impl Inner {
    pub fn inc(mut self) {
        self.x += 1
    }
}

pub struct Metrics {
    pub(read) hits: i64,
    pub(read) misses: i64,
}

impl Metrics {
    pub fn new(h: i64, m: i64) -> Metrics {
        Metrics { hits: h, misses: m }
    }
}

pub struct Counter {
    pub(read) count: i64,
    pub(read) inner: Inner,
    pub(read) items: Vec[i64],
    pub label: str,
}

fn bump_internal(mut n: i64) {
    n += 5
}

impl Counter {
    pub fn new(start: i64, label: str) -> Counter {
        var v = Vec[i64].new()
        v.push(start)
        Counter { count: start, inner: Inner { x: 1 }, items: v, label: label }
    }
    pub fn step(mut self) {
        self.count = self.count + 1
        self.count += 2
        bump_internal(mut self.count)
        self.inner.inc()
        self.items.push(self.count)
    }
}
''')

pr_main = pr_dir / 'main.rn'
pr_main.write_text('''use counter.{Counter, Metrics}

fn peek(r: ref i64) -> i64 { r }

fn main() {
    var c = Counter.new(10, "init")
    c.step()
    c.label = "done"
    let r = peek(ref c.count)
    println(i64_to_str(c.count))
    println(i64_to_str(r))
    println(i64_to_str(c.inner.x))
    println(i64_to_str(c.items.len()))
    println(c.label)
    let m = Metrics.new(3, 5)
    var sum = 0
    comptime for f in Type.fields[Metrics]() {
        assert(f.is_pub, "pub(read) field must have is_pub == true")
        sum += m.(f)
    }
    println("reflect:" + i64_to_str(sum))
}
''')
verify_three_backends(pr_main, 'pub_read', '18\n18\n2\n2\ndone\nreflect:8\n')

# Negative pub(read) tests (E0304)
pr_neg_cases = [
    ('direct_assign', 'use counter.{Counter}\nfn main() {\n    var c = Counter.new(1, "a")\n    c.count = 2\n}\n', 'cannot mutate pub(read) field'),
    ('compound_assign', 'use counter.{Counter}\nfn main() {\n    var c = Counter.new(1, "a")\n    c.count += 2\n}\n', 'cannot mutate pub(read) field'),
    ('mut_arg', 'use counter.{Counter}\nfn bump(mut x: i64) { x += 1 }\nfn main() {\n    var c = Counter.new(1, "a")\n    bump(mut c.count)\n}\n', 'cannot mutate pub(read) field'),
    ('mut_method_vec', 'use counter.{Counter}\nfn main() {\n    var c = Counter.new(1, "a")\n    c.items.push(9)\n}\n', 'cannot mutate pub(read) field'),
    ('mut_method_user', 'use counter.{Counter}\nfn main() {\n    var c = Counter.new(1, "a")\n    c.inner.inc()\n}\n', 'cannot mutate pub(read) field'),
    ('nested_field_assign', 'use counter.{Counter}\nfn main() {\n    var c = Counter.new(1, "a")\n    c.inner.x = 9\n}\n', 'cannot mutate pub(read) field'),
    ('reflect_assign', 'use counter.{Metrics}\nfn main() {\n    var m = Metrics.new(1, 2)\n    comptime for f in Type.fields[Metrics]() {\n        m.(f) = 9\n    }\n}\n', 'cannot mutate pub(read) field'),
    ('reflect_compound', 'use counter.{Metrics}\nfn main() {\n    var m = Metrics.new(1, 2)\n    comptime for f in Type.fields[Metrics]() {\n        m.(f) += 1\n    }\n}\n', 'cannot mutate pub(read) field'),
    ('reflect_mut_arg', 'use counter.{Metrics}\nfn bump(mut x: i64) { x += 1 }\nfn main() {\n    var m = Metrics.new(1, 2)\n    comptime for f in Type.fields[Metrics]() {\n        bump(mut m.(f))\n    }\n}\n', 'cannot mutate pub(read) field'),
    ('cross_mod_init', 'use counter.{Counter, Inner}\nfn main() {\n    let c = Counter { count: 1, inner: Inner { x: 1 }, items: Vec[i64].new(), label: "a" }\n    let _ = c.count\n}\n', 'cannot initialize pub(read) field'),
]
for name, code, msg in pr_neg_cases:
    f = pr_dir / f'neg_{name}.rn'
    f.write_text(code)
    expect_error(f, 'E0304', msg)

# Parser errors for pub(read) (E0201)
pr_parse_cases = [
    ('pub_read_fn', 'pub(read) fn f() {}\nfn main() {}\n', 'pub(read) is only allowed on struct fields'),
    ('pub_read_struct', 'pub(read) struct S { x: i64 }\nfn main() {}\n', 'pub(read) is only allowed on struct fields'),
    ('pub_read_enum', 'pub(read) enum E { A }\nfn main() {}\n', 'pub(read) is only allowed on struct fields'),
    ('pub_read_variant', 'enum E { pub(read) A }\nfn main() {}\n', 'pub(read) is only allowed on struct fields'),
    ('pub_read_method', 'struct S { x: i64 }\nimpl S { pub(read) fn m(self) {} }\nfn main() {}\n', 'pub(read) is only allowed on struct fields'),
    ('pub_crate', 'struct S { pub(crate) x: i64 }\nfn main() {}\n', "expected 'read' in pub(read)"),
]
for name, code, msg in pr_parse_cases:
    f = tmp / f'parse_{name}.rn'
    f.write_text(code)
    expect_error(f, 'E0201', msg)

# ---------------------------------------------------------------------------
# 2. Feature B: copy struct positive (three backends) + negative (E0305/E0201)
# ---------------------------------------------------------------------------
copy_src = tmp / 'copy_pos.rn'
copy_src.write_text('''copy struct Vec2 {
    pub x: f64,
    pub y: f64,
}

enum Tag {
    Num(i64),
    Flag(bool),
}

pub copy struct Pair[T] {
    pub a: T,
    pub b: T,
}

copy struct Wrapped {
    pub p: Vec2,
    pub t: Tag,
}

copy struct Block64 {
    pub a: i64, pub b: i64, pub c: i64, pub d: i64,
    pub e: i64, pub f: i64, pub g: i64, pub h: i64,
}

fn sum_vec2(v: Vec2) -> i64 {
    i64.truncate(v.x + v.y)
}

fn sum_block(b: Block64) -> i64 {
    b.a + b.b + b.c + b.d + b.e + b.f + b.g + b.h
}

fn main() {
    let v = Vec2 { x: 3.0, y: 4.0 }
    let v2 = v
    println(i64_to_str(sum_vec2(v) + sum_vec2(v2) + sum_vec2(v)))

    let p = Pair[i64] { a: 10, b: 20 }
    let p2 = p
    println(i64_to_str(p.a + p2.b))

    let w = Wrapped { p: v, t: .Num(5) }
    let w2 = w
    let extra = match w2.t { .Num(n) => n, .Flag(_) => 0 }
    println(i64_to_str(sum_vec2(w.p) + extra))

    let blk = Block64 { a: 1, b: 2, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8 }
    let blk2 = blk
    println(i64_to_str(Type.size[Block64]()))
    println(i64_to_str(sum_block(blk) + sum_block(blk2)))
}
''')
verify_three_backends(copy_src, 'copy_struct', '21\n30\n12\n64\n72\n')

copy_neg_cases = [
    ('too_big_72', 'copy struct Big {\n    a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: i64, i: i64,\n}\nfn main() {}\n', 'copy struct exceeds 64 bytes (got 72)'),
    ('has_vec', 'copy struct Bad { xs: Vec[i64] }\nfn main() {}\n', 'copy struct cannot contain non-copy field'),
    ('has_must', 'must struct M { x: i64 }\ncopy struct Bad { m: M }\nfn main() {}\n', 'copy struct cannot contain non-copy field'),
    ('has_noncopy_struct', 'struct Plain { x: i64 }\ncopy struct Bad { p: Plain }\nfn main() {}\n', 'copy struct cannot contain non-copy field'),
    ('has_str', 'copy struct Bad { s: str }\nfn main() {}\n', 'copy struct cannot contain non-copy field'),
    ('has_noncopy_enum', 'enum E { V(Vec[i64]) }\ncopy struct Bad { e: E }\nfn main() {}\n', 'copy struct cannot contain non-copy field'),
    ('generic_noncopy', 'copy struct Box[T] { v: T }\nfn main() {\n    let b = Box[Vec[i64]] { v: Vec[i64].new() }\n    let _ = b.v.len()\n}\n', 'copy struct cannot contain non-copy field'),
]
for name, code, msg in copy_neg_cases:
    f = tmp / f'copy_neg_{name}.rn'
    f.write_text(code)
    expect_error(f, 'E0305', msg)

copy_parse_cases = [
    ('copy_enum', 'copy enum E { A }\nfn main() {}\n', 'copy modifier applies only to struct'),
    ('copy_must', 'copy must struct S { x: i64 }\nfn main() {}\n', 'copy struct cannot be must'),
    ('must_copy', 'must copy struct S { x: i64 }\nfn main() {}\n', 'copy struct cannot be must'),
    ('copy_soa', 'copy soa struct S { x: i64 }\nfn main() {}\n', 'copy struct cannot be soa'),
    ('soa_copy', 'soa copy struct S { x: i64 }\nfn main() {}\n', 'copy struct cannot be soa'),
]
for name, code, msg in copy_parse_cases:
    f = tmp / f'copy_parse_{name}.rn'
    f.write_text(code)
    expect_error(f, 'E0201', msg)

# ---------------------------------------------------------------------------
# 3. Feature C: use mut positive (three backends + ASan/LSan) + negative (E0405)
# ---------------------------------------------------------------------------
use_src = tmp / 'use_mut_pos.rn'
use_src.write_text('''must struct Guard {
    pub id: i64,
}

impl Guard {
    pub fn open(id: i64) -> Guard {
        println("open:" + i64_to_str(id))
        Guard { id: id }
    }
    pub fn read(self) -> i64 {
        println("read:" + i64_to_str(self.id))
        self.id * 10
    }
    pub fn close(take self) {
        println("close:" + i64_to_str(self.id))
    }
}

must struct Tx {
    pub id: i64,
}

impl Tx {
    pub fn begin(id: i64) -> Tx {
        println("begin:" + i64_to_str(id))
        Tx { id: id }
    }
    pub fn finish(take self) {
        println("finish:" + i64_to_str(self.id))
    }
}

fn test_normal() {
    println("--normal--")
    use mut g1 = Guard.open(1)
    use mut g2 = Tx.begin(2)
    use mut g3 = Guard.open(3)
    let _ = g1.id + g2.id + g3.id
}

fn test_return() -> i64 {
    println("--return--")
    use mut g1 = Guard.open(10)
    use mut g2 = Guard.open(20)
    if true {
        return g2.read() + g1.id
    }
    0
}

fn test_loop() {
    println("--loop--")
    use mut outer = Guard.open(100)
    var i = 0
    while i < 3 {
        use mut inner = Guard.open(200 + i)
        i += 1
        if i == 1 { continue }
        if i == 2 { break }
        println("unreachable:" + i64_to_str(inner.id))
    }
    println("after_loop:" + i64_to_str(outer.id))
}

fn may_fail(flag: bool) -> i64 throws str {
    if flag { throw "boom" }
    42
}

fn test_unwind(flag: bool) -> i64 throws str {
    println("--unwind--")
    use mut g1 = Guard.open(301)
    use mut g2 = Tx.begin(302)
    let v = may_fail(flag)?
    use mut g3 = Guard.open(303)
    v + g1.id + g2.id + g3.id
}

must struct BufRes {
    pub id: i64,
    pub buf: Vec[i64],
}

impl BufRes {
    pub fn open(id: i64) -> BufRes {
        var v = Vec[i64].new()
        v.push(id)
        v.push(id * 10)
        BufRes { id: id, buf: v }
    }
    pub fn read(self) -> i64 {
        self.id + self.buf[0] + self.buf[1]
    }
    pub fn close(take self) {
        assert(self.id > 0, "id must not be zeroed")
        assert(self.buf.len() == 2, "buf len must remain 2")
        println("buf_close:" + i64_to_str(self.id) + ":" + i64_to_str(self.buf[0] + self.buf[1]))
    }
}

fn test_last_read() -> i64 {
    println("--last_read--")
    use mut r = BufRes.open(7)
    let s = r.read()
    println("read:" + i64_to_str(s))
    return r.read()
}

fn test_become(n: i64) -> i64 {
    use mut g = Guard.open(n)
    if n <= 1 { return g.id }
    become test_become(g.id - 1)
}

fn main() {
    test_normal()
    let rv = test_return()
    println("ret:" + i64_to_str(rv))
    test_loop()
    handle {
        let _ = test_unwind(true)?
    } with {
        throw(e) => println("caught:" + e)
    }
    let lr = test_last_read()
    println("last_read_ret:" + i64_to_str(lr))
    println("--become--")
    let br = test_become(2)
    println("become_ret:" + i64_to_str(br))
}
''')

expected_use = '\n'.join([
    '--normal--',
    'open:1',
    'begin:2',
    'open:3',
    'close:3',
    'finish:2',
    'close:1',
    '--return--',
    'open:10',
    'open:20',
    'read:20',
    'close:20',
    'close:10',
    'ret:210',
    '--loop--',
    'open:100',
    'open:200',
    'close:200',
    'open:201',
    'close:201',
    'after_loop:100',
    'close:100',
    '--unwind--',
    'open:301',
    'begin:302',
    'finish:302',
    'close:301',
    'caught:boom',
    '--last_read--',
    'read:84',
    'buf_close:7:77',
    'last_read_ret:84',
    '--become--',
    'open:2',
    'close:2',
    'open:1',
    'close:1',
    'become_ret:1',
]) + '\n'
verify_three_backends(use_src, 'use_mut', expected_use)

# ASan + LSan (detect_leaks=1) on Vec-owning must struct across normal/return/break/continue/?
asan_src = tmp / 'use_mut_asan.rn'
asan_src.write_text('''must struct HeapRes {
    pub id: i64,
    pub buf: Vec[i64],
}

impl HeapRes {
    pub fn open(id: i64) -> HeapRes {
        var v = Vec[i64].new()
        v.push(id)
        v.push(id + 1)
        HeapRes { id: id, buf: v }
    }
    pub fn read(self) -> i64 {
        self.id + self.buf[0] + self.buf[1]
    }
    pub fn close(take self) {
        assert(self.id > 0, "id intact")
        assert(self.buf.len() >= 2, "buf intact")
        assert(self.buf[0] == self.id, "buf[0] intact")
    }
}

fn fail_now() -> i64 throws i64 {
    throw 7
}

fn early_ret() -> i64 {
    use mut a = HeapRes.open(1)
    use mut b = HeapRes.open(2)
    a.buf.push(10)
    b.buf.push(20)
    return a.buf.len() + b.buf.len()
}

fn loop_paths() -> i64 {
    use mut outer = HeapRes.open(10)
    var total = 0
    var i = 0
    while i < 4 {
        use mut inner = HeapRes.open(20 + i)
        inner.buf.push(i)
        i += 1
        if i == 2 { continue }
        total += inner.buf.len()
        if i == 3 { break }
    }
    total + outer.buf.len()
}

fn unwind_paths() -> i64 throws i64 {
    use mut x = HeapRes.open(30)
    use mut y = HeapRes.open(31)
    x.buf.push(99)
    y.buf.push(100)
    let _ = fail_now()?
    0
}

fn last_read_ret() -> i64 {
    use mut r = HeapRes.open(40)
    return r.read()
}

fn become_heap(n: i64) -> i64 {
    use mut r = HeapRes.open(50 + n)
    if n <= 1 { return r.read() }
    become become_heap(n - 1)
}

fn main() {
    let r1 = early_ret()
    let r2 = loop_paths()
    var r3 = 0
    handle {
        let _ = unwind_paths()?
    } with {
        throw(e) => { r3 = e }
    }
    let r4 = last_read_ret()
    let r5 = become_heap(3)
    assert(r1 == 6, "r1")
    assert(r2 == 8, "r2")
    assert(r3 == 7, "r3")
    assert(r4 == 121, "r4")
    assert(r5 == 154, "r5")
}
''')
asan_ll = tmp / 'use_mut_asan.ll'
asan_rel = tmp / 'use_mut_asan_rel'
run([rayn, 'build', '--release', str(asan_src), '--emit-ir', str(asan_ll), '-o', str(asan_rel)])
asan_inst_ll = tmp / 'use_mut_asan_inst.ll'
asan_inst_ll.write_text(re.sub(r'^(define [^\n]*) \{$', r'\1 sanitize_address {', asan_ll.read_text(), flags=re.M))
run(['gcc', '-O1', '-fsanitize=address', '-D_POSIX_C_SOURCE=200809L', '-c', 'runtime/rayn_rt.c', '-o', str(tmp / 'rt.o')])
run(['clang', '-O1', '-fsanitize=address', '-c', str(asan_inst_ll), '-o', str(tmp / 'use_mut_asan.o')])
nm_out = run(['nm', '-u', str(tmp / 'use_mut_asan.o')]).stdout
assert '__asan_report' in nm_out, nm_out
asan_bin = tmp / 'use_mut_asan_bin'
run(['gcc', '-no-pie', '-fsanitize=address', str(tmp / 'use_mut_asan.o'), str(tmp / 'rt.o'), '-lm', '-o', str(asan_bin)])
run([str(asan_bin)], ASAN_OPTIONS='detect_leaks=1')

# Negative use mut tests (E0405)
use_neg_dir = tmp / 'use_neg'
use_neg_dir.mkdir()
(use_neg_dir / 'priv_res.rn').write_text('''pub must struct PrivRes {
    pub id: i64,
}
impl PrivRes {
    pub fn open() -> PrivRes { PrivRes { id: 1 } }
    fn close(take self) {}
}
''')
use_neg_cases = [
    ('non_must_i64', 'fn main() {\n    use mut x = 1\n}\n', 'use mut requires a must struct'),
    ('non_must_struct', 'struct S { x: i64 }\nfn main() {\n    use mut s = S { x: 1 }\n}\n', 'use mut requires a must struct'),
    ('missing_close', 'must struct M { x: i64 }\nfn main() {\n    use mut m = M { x: 1 }\n}\n', "use mut requires a 'close(take self)' or 'finish(take self)' method"),
    ('bad_close_sig_ref', 'must struct M { x: i64 }\nimpl M { fn close(self) {} }\nfn main() {\n    use mut m = M { x: 1 }\n}\n', "use mut requires a 'close(take self)' or 'finish(take self)' method"),
    ('bad_close_sig_arg', 'must struct M { x: i64 }\nimpl M { fn close(take self, n: i64) { let _ = n } }\nfn main() {\n    use mut m = M { x: 1 }\n}\n', "use mut requires a 'close(take self)' or 'finish(take self)' method"),
    ('private_close', 'use priv_res.{PrivRes}\nfn main() {\n    use mut r = PrivRes.open()\n}\n', "use mut finalizer 'close' is private"),
    ('manual_close', 'must struct M { x: i64 }\nimpl M { fn close(take self) {} }\nfn main() {\n    use mut m = M { x: 1 }\n    m.close()\n}\n', "cannot manually consume 'use mut' binding 'm'"),
    ('manual_take_arg', 'must struct M { x: i64 }\nimpl M { fn close(take self) {} }\nfn eat(take m: M) { m.close() }\nfn main() {\n    use mut m = M { x: 1 }\n    eat(take m)\n}\n', "cannot manually consume 'use mut' binding 'm'"),
]
for name, code, msg in use_neg_cases:
    f = use_neg_dir / f'neg_{name}.rn'
    f.write_text(code)
    expect_error(f, 'E0405', msg)

# ---------------------------------------------------------------------------
# 4. Toolchain integration: fmt, outline, lint, test --affected --cache
# ---------------------------------------------------------------------------
tool_src = tmp / 'toolchain.rn'
tool_src.write_text('''pub copy struct Vec2 {
    pub x: f64,
    pub y: f64,
}

pub struct Account {
    pub(read) balance: i64,
    pub owner: str,
}

must struct Handle {
    pub id: i64,
}

impl Handle {
    pub fn open(id: i64) -> Handle {
        Handle { id: id }
    }

    pub fn close(take self) {
        let _ = self.id
    }
}

fn main() {
    let v = Vec2 { x: 1.0, y: 2.0 }
    let a = Account { balance: 100, owner: "alice" }
    use mut h = Handle.open(1)
    let _ = i64.truncate(v.x + v.y) + a.balance + h.id
}
''')

# fmt --check
run([rayn, 'fmt', '--check', str(tool_src)])
fmt_out = run([rayn, 'fmt', str(tool_src)]).stdout
assert 'pub(read) balance: i64,' in fmt_out, fmt_out
assert 'pub copy struct Vec2 {' in fmt_out, fmt_out
assert 'use mut h = Handle.open(1)' in fmt_out, fmt_out

# lint --deny-warnings (0 warnings)
run([rayn, 'lint', '--deny-warnings', str(tool_src)])

# outline --hashes (text + json)
out_txt = run([rayn, 'outline', '--hashes', str(tool_src)]).stdout
assert 'pub copy struct Vec2' in out_txt, out_txt
assert 'pub(read) balance: i64' in out_txt, out_txt

out_json = json.loads(run([rayn, 'outline', '--format=json', '--hashes', str(tool_src)]).stdout)
types_by_name = {t['name']: t for t in out_json['types']}
assert types_by_name['Vec2']['copy'] is True, types_by_name['Vec2']
assert types_by_name['Account']['copy'] is False, types_by_name['Account']
fields_by_name = {f['name']: f for f in types_by_name['Account']['fields']}
assert fields_by_name['balance']['pub'] is True and fields_by_name['balance']['pub_read'] is True, fields_by_name['balance']
assert fields_by_name['owner']['pub'] is True and not fields_by_name['owner'].get('pub_read', False), fields_by_name['owner']

# test --affected --cache invalidation on pub <-> pub(read) and struct <-> copy struct
aff_dir = tmp / 'aff'
aff_dir.mkdir()
aff_file = aff_dir / 'suite.rn'
cache_file = aff_dir / 'cache.json'

def write_suite(field_vis, struct_mod):
    aff_file.write_text(f'''{struct_mod}struct Pt {{
    {field_vis} x: i64,
}}

test "pt_test" {{
    let p = Pt {{ x: 7 }}
    assert(p.x == 7, "x")
}}

test "unrelated" {{
    assert(1 + 1 == 2, "math")
}}
''')

write_suite('pub', '')
p1 = run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_file)])
d1 = json.loads(p1.stdout)
assert d1['passed'] == 2 and d1['skipped'] == 0, d1

# Second run with no changes -> both skipped
p2 = run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_file)])
d2 = json.loads(p2.stdout)
assert d2['passed'] == 0 and d2['skipped'] == 2, d2

# Change pub -> pub(read) -> must re-run pt_test, skip unrelated
write_suite('pub(read)', '')
p3 = run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_file)])
d3 = json.loads(p3.stdout)
assert d3['passed'] == 1 and d3['skipped'] == 1, d3

# Change struct -> copy struct -> must re-run pt_test, skip unrelated
write_suite('pub(read)', 'copy ')
p4 = run([rayn, 'test', '--affected', '--cache', str(cache_file), '--format=json', str(aff_file)])
d4 = json.loads(p4.stdout)
assert d4['passed'] == 1 and d4['skipped'] == 1, d4

print('slice11b ok')
PY

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
diff -u "$tmp/before" "$tmp/after"
