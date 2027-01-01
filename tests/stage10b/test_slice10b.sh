#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"
build/rayn2 build tests/stage8a/validate.rn -o "$tmp/validate"

python3 -u - "$tmp" <<'PY'
from collections import defaultdict
import json
import os
from pathlib import Path
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()
validator = tmp / 'validate'

EXPECTED_TOP_KEYS = ['version', 'command', 'ok', 'file', 'diagnostics']
EXPECTED_ERR_TOP_KEYS = ['version', 'command', 'ok', 'diagnostics']
EXPECTED_DIAG_KEYS_PLAIN = ['severity', 'code', 'file', 'line', 'col', 'message', 'hint']
EXPECTED_DIAG_KEYS_SUGGEST = EXPECTED_DIAG_KEYS_PLAIN + ['suggested_edits']
EXPECTED_EDIT_KEYS = [
    'file', 'start_byte', 'end_byte', 'line', 'col', 'end_line', 'end_col',
    'replacement', 'description', 'applicability'
]

def run(*args, status=0, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status and not p.stderr, (args, p.returncode, p.stdout, p.stderr)
    return p.stdout

def run_text(*args, status=0, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status, (args, p.returncode, p.stdout, p.stderr)
    return p.stdout, p.stderr

def validate_json(data):
    obj = json.loads(data)
    v = subprocess.run([validator], input=data, capture_output=True)
    assert v.returncode == 0 and not v.stderr and v.stdout == data.rstrip(b'\n') + b'\n', (v, data)
    return obj

def offset_to_line_col(raw: bytes, offset: int):
    line = 1
    col = 1
    for b in raw[:offset]:
        if b == 10:
            line += 1
            col = 1
        else:
            col += 1
    return line, col

def verify_and_apply_edits(edits):
    by_file = defaultdict(list)
    for e in edits:
        assert list(e) == EXPECTED_EDIT_KEYS, e
        assert isinstance(e['file'], str) and e['file'], e
        assert isinstance(e['start_byte'], int) and isinstance(e['end_byte'], int), e
        assert isinstance(e['line'], int) and isinstance(e['col'], int), e
        assert isinstance(e['end_line'], int) and isinstance(e['end_col'], int), e
        assert isinstance(e['replacement'], str), e
        assert isinstance(e['description'], str) and e['description'], e
        assert e['applicability'] in ('machine-applicable', 'maybe-incorrect'), e
        by_file[e['file']].append(e)
    for path, items in by_file.items():
        raw = Path(path).read_bytes()
        ordered = sorted(items, key=lambda x: (x['start_byte'], x['end_byte']))
        for i, e in enumerate(ordered):
            assert 0 <= e['start_byte'] <= e['end_byte'] <= len(raw), (e, len(raw))
            sl, sc = offset_to_line_col(raw, e['start_byte'])
            el, ec = offset_to_line_col(raw, e['end_byte'])
            assert (e['line'], e['col']) == (sl, sc), (e, (sl, sc))
            assert (e['end_line'], e['end_col']) == (el, ec), (e, (el, ec))
            if i > 0:
                prev = ordered[i - 1]
                assert prev['end_byte'] <= e['start_byte'], (prev, e)
                assert not (prev['start_byte'] == prev['end_byte'] == e['start_byte'] == e['end_byte']), (prev, e)
        buf = bytearray(raw)
        for e in reversed(ordered):
            buf[e['start_byte']:e['end_byte']] = e['replacement'].encode('utf-8')
        Path(path).write_bytes(bytes(buf))

case_idx = 0

def make_file(src, name=None, subdir=None):
    global case_idx
    case_idx += 1
    base = tmp / subdir if subdir else tmp
    base.mkdir(parents=True, exist_ok=True)
    p = base / (name if name else f'case_{case_idx}.rn')
    p.write_text(src, encoding='utf-8')
    return p

def assert_true(cond, msg=''):
    assert cond, msg

def check_clean(src, name=None, subdir=None, extra_args=()):
    path = make_file(src, name=name, subdir=subdir)
    out_txt, err_txt = run_text('lint', *extra_args, '--deny-warnings', str(path), status=0)
    assert out_txt == b'' and err_txt == b'', (out_txt, err_txt)
    raw = run('lint', *extra_args, '--deny-warnings', '--format=json', str(path), status=0)
    obj = validate_json(raw)
    assert list(obj) == EXPECTED_TOP_KEYS, obj
    assert obj['version'] == 1 and obj['command'] == 'lint' and obj['ok'] is True, obj
    assert obj['file'] == str(path) and obj['diagnostics'] == [], obj

def check_lint_fix(src, expected_codes, name=None, subdir=None, extra_assert=None):
    path = make_file(src, name=name, subdir=subdir)
    # 1. Plain JSON without --suggest-edits (status 0, ok: true)
    plain_raw = run('lint', '--format=json', str(path), status=0)
    plain_obj = validate_json(plain_raw)
    assert list(plain_obj) == EXPECTED_TOP_KEYS, plain_obj
    assert plain_obj['ok'] is True and plain_obj['command'] == 'lint', plain_obj
    assert [d['code'] for d in plain_obj['diagnostics']] == expected_codes, plain_obj
    for d in plain_obj['diagnostics']:
        assert list(d) == EXPECTED_DIAG_KEYS_PLAIN, d
        assert d['severity'] == 'warning', d

    # 2. JSON with --deny-warnings --suggest-edits (status 1, ok: false)
    deny_raw = run('lint', '--deny-warnings', '--suggest-edits', '--format=json', str(path), status=1)
    deny_obj = validate_json(deny_raw)
    assert list(deny_obj) == EXPECTED_TOP_KEYS, deny_obj
    assert deny_obj['ok'] is False and deny_obj['command'] == 'lint', deny_obj
    assert len(deny_obj['diagnostics']) == len(plain_obj['diagnostics']), deny_obj
    edits = []
    for d, pd in zip(deny_obj['diagnostics'], plain_obj['diagnostics']):
        assert list(d) == EXPECTED_DIAG_KEYS_SUGGEST, d
        for k in EXPECTED_DIAG_KEYS_PLAIN:
            assert d[k] == pd[k], (k, d[k], pd[k])
        edits.extend(d['suggested_edits'])
    assert len(edits) >= 1, deny_obj
    assert all(e['applicability'] == 'machine-applicable' for e in edits), edits

    # 3. Text mode output check
    out_t, err_t = run_text('lint', '--suggest-edits', str(path), status=0)
    assert out_t == b'', out_t
    err_lines = err_t.decode('utf-8').splitlines()
    assert any(': warning[' in line for line in err_lines), err_lines
    assert any(line.startswith('help: ') for line in err_lines), err_lines

    # 4. Apply edits and verify check + lint --deny-warnings both pass
    verify_and_apply_edits(edits)
    if extra_assert is not None:
        extra_assert(path.read_text(encoding='utf-8'), edits)
    chk = validate_json(run('check', '--format=json', str(path), status=0))
    assert chk['ok'] is True and chk['diagnostics'] == [], chk
    clean = validate_json(run('lint', '--deny-warnings', '--format=json', str(path), status=0))
    assert clean['ok'] is True and clean['diagnostics'] == [], clean
    return deny_obj

# === 1. Positive cases for W0001-W0004 ===

# W0001: unused let, unused var (must NOT emit W0002), write-only var (no suggested_edits), shadowing
check_lint_fix("""fn main() {
    let unused = 1
}
""", ['W0001'])

check_lint_fix("""fn main() {
    var unused_mut = 1
}
""", ['W0001'])

wo_path = make_file("""fn main() {
    var z = 1
    z = 2
}
""")
wo_obj = validate_json(run('lint', '--suggest-edits', '--format=json', str(wo_path), status=0))
assert len(wo_obj['diagnostics']) == 1, wo_obj
assert wo_obj['diagnostics'][0]['code'] == 'W0001', wo_obj
assert wo_obj['diagnostics'][0]['suggested_edits'] == [], wo_obj

sh_obj = check_lint_fix("""fn main() {
    let a = 1
    let a = 2
    println(i64_to_str(a))
}
""", ['W0001'])
assert sh_obj['diagnostics'][0]['line'] == 2, sh_obj

# W0002: unnecessary mut + immutable ref borrow
check_lint_fix("""fn main() {
    var x = 1
    println(i64_to_str(x))
}
""", ['W0002'])

check_lint_fix("""fn main() {
    var x = 1
    let r: ref i64 = ref x
    let _ = r
}
""", ['W0002'])

# W0003: selective unused import, shadowed import, whole-module unused import
make_file("""pub fn used_fn() -> i64 { 1 }
pub fn unused_fn() -> i64 { 2 }
pub fn shadowed() -> i64 { 3 }
""", name='helper.rn', subdir='w3')

w3_sel = make_file("""use helper.{used_fn, unused_fn}
fn main() {
    let _ = used_fn()
}
""", name='sel.rn', subdir='w3')
w3_sel_obj = validate_json(run('lint', '--suggest-edits', '--format=json', str(w3_sel), status=0))
assert len(w3_sel_obj['diagnostics']) == 1, w3_sel_obj
assert w3_sel_obj['diagnostics'][0]['code'] == 'W0003', w3_sel_obj
assert w3_sel_obj['diagnostics'][0]['message'] == "unused import 'unused_fn'", w3_sel_obj
assert len(w3_sel_obj['diagnostics'][0]['suggested_edits']) == 1, w3_sel_obj
assert w3_sel_obj['diagnostics'][0]['suggested_edits'][0]['applicability'] == 'machine-applicable', w3_sel_obj
verify_and_apply_edits(w3_sel_obj['diagnostics'][0]['suggested_edits'])
assert validate_json(run('check', '--format=json', str(w3_sel), status=0))['ok'] is True
assert validate_json(run('lint', '--deny-warnings', '--format=json', str(w3_sel), status=0))['diagnostics'] == []

w3_shad = make_file("""use helper.{shadowed}
fn main() {
    let shadowed = 1
    let _ = shadowed
}
""", name='shad.rn', subdir='w3')
w3_shad_obj = validate_json(run('lint', '--format=json', str(w3_shad), status=0))
assert len(w3_shad_obj['diagnostics']) == 1 and w3_shad_obj['diagnostics'][0]['code'] == 'W0003', w3_shad_obj

w3_whole = make_file("""use helper
fn main() {}
""", name='whole.rn', subdir='w3')
w3_whole_obj = validate_json(run('lint', '--suggest-edits', '--format=json', str(w3_whole), status=0))
assert len(w3_whole_obj['diagnostics']) == 1, w3_whole_obj
assert w3_whole_obj['diagnostics'][0]['code'] == 'W0003', w3_whole_obj
assert w3_whole_obj['diagnostics'][0]['message'] == "unused module import 'helper'", w3_whole_obj
assert len(w3_whole_obj['diagnostics'][0]['suggested_edits']) == 1, w3_whole_obj
assert w3_whole_obj['diagnostics'][0]['suggested_edits'][0]['applicability'] == 'machine-applicable', w3_whole_obj
verify_and_apply_edits(w3_whole_obj['diagnostics'][0]['suggested_edits'])
assert validate_json(run('check', '--format=json', str(w3_whole), status=0))['ok'] is True
assert validate_json(run('lint', '--deny-warnings', '--format=json', str(w3_whole), status=0))['diagnostics'] == []

# W0004: return, break, continue, become, panic, throw, diverging if/else, only first in block
w4_path = make_file("""enum Err { Fail }

fn f_ret() -> i64 {
    return 1
    let a = 2
    let _ = a
    3
}

fn f_loop(cond: bool) {
    while cond {
        break
        println("after break")
        println("second after break")
    }
    while cond {
        continue
        println("after continue")
    }
}

fn f_match(x: i64) -> i64 {
    match x {
        0 => return 0,
        _ => return 1
    }
    println("after match")
    2
}

fn f_panic() {
    panic("boom")
    println("after panic")
}

fn f_throw() throws Err {
    throw Err.Fail
    println("after throw")
}

fn f_ifelse(cond: bool) -> i64 {
    if cond { return 1 } else { return 2 }
    println("after ifelse")
    0
}

fn main() {
    let _ = f_ret()
    f_loop(false)
    let _ = f_match(0)
    if false { f_panic() }
    handle { f_throw()? } with { throw(_e) => {} }
    let _ = f_ifelse(true)
}
""")
w4_obj = validate_json(run('lint', '--suggest-edits', '--format=json', str(w4_path), status=0))
assert [d['code'] for d in w4_obj['diagnostics']] == ['W0004'] * 7, w4_obj
assert all(len(d['suggested_edits']) == 1 and d['suggested_edits'][0]['applicability'] == 'machine-applicable' for d in w4_obj['diagnostics']), w4_obj
verify_and_apply_edits([e for d in w4_obj['diagnostics'] for e in d['suggested_edits']])
assert validate_json(run('check', '--format=json', str(w4_path), status=0))['ok'] is True
assert validate_json(run('lint', '--deny-warnings', '--format=json', str(w4_path), status=0))['diagnostics'] == []
print('PASS 1: W0001-W0004 positive cases & closed-loop edits')

# === 2. Zero false-positive negative cases ===

# Underscore bindings
check_clean("""fn main() {
    let _ = 1
    let _x = 2
    var _y = 3
}
""")

# W0002 guards: assign, compound assign, field assign, index assign, mut arg, mut self, field proj, Vec methods, trait static call
check_clean("""struct Counter { n: i64, m: i64 }
trait Bump { fn bump(mut self) }
impl Counter {
    fn inc_n(self.{mut n}) { self.n += 1 }
    fn inc_both(mut self) { self.n += 1; self.m += 1 }
}
impl Bump for Counter {
    fn bump(mut self) { self.n += 1 }
}
fn add_one(mut x: i64) { x += 1 }
fn main() {
    var a = 1
    a = 2
    let _ = a

    var b = 1
    b += 2
    let _ = b

    var c = Counter { n: 0, m: 0 }
    c.n = 1
    let _ = c.n

    var v = Vec[i64].new()
    v.push(10)
    v[0] = 20
    let _ = v[0]

    var v2 = Vec[i64].new()
    v2.push(1)
    let _ = v2.pop()

    var v3 = Vec[i64].new()
    v3.push(1)
    v3.set(0, 2)
    let _ = v3[0]

    var v4 = Vec[i64].new()
    v4.push(1)
    v4.clear()
    let _ = v4.len()

    var d = 1
    add_one(mut d)
    let _ = d

    var e = Counter { n: 0, m: 0 }
    e.inc_n()
    let _ = e.n

    var f = Counter { n: 0, m: 0 }
    f.inc_both()
    let _ = f.m

    var g = Counter { n: 0, m: 0 }
    Bump.bump(mut g)
    let _ = g.n
}
""")

# W0003 guards: uninstantiated generic, type annotations, implicit trait dispatch (normal + generic), struct init, enum variant, effect/handle, whole module
make_file("""pub struct Point { pub x: i64, pub y: i64 }
pub struct Boxed[T] { pub val: T }
pub enum Color { Red, Blue }
pub trait Show { fn show(self) -> i64 }
pub trait GenShow { fn gshow(self) -> i64 }
pub effect Ask { sync get() -> i64 }
pub fn helper_fn() -> i64 { 42 }
impl Show for Point { fn show(self) -> i64 { self.x } }
impl GenShow for Boxed[T] { fn gshow(self) -> i64 { 1 } }
""", name='lib.rn', subdir='w3_clean')

check_clean("""use lib.{Point, Boxed, Color, Show, GenShow, Ask, helper_fn}

fn uninstantiated[T](x: T) -> i64 {
    let _ = x
    helper_fn()
}

fn use_types(p: Point, b: Boxed[i64], c: Color) -> i64 with Ask {
    let _ = c
    let s = p.show() + b.gshow()
    s + Ask.get()
}

fn main() {
    let p = Point { x: 1, y: 2 }
    let b = Boxed { val: 3 }
    let c = Color.Red
    let out = handle { use_types(p, b, c) } with {
        Ask.get() => 10
    }
    let _ = out
}
""", name='sel_clean.rn', subdir='w3_clean')

check_clean("""use lib

fn main() {
    let p: lib.Point = lib.Point { x: 1, y: 2 }
    let _ = p.show() + lib.helper_fn()
}
""", name='whole_clean.rn', subdir='w3_clean')

# Whole-module import used ONLY via implicit trait dispatch
make_file("""pub struct Item { pub v: i64 }
pub trait Ping { fn ping(self) -> i64 }
impl Ping for Item { fn ping(self) -> i64 { self.v } }
""", name='traitmod.rn', subdir='w3_trait')

make_file("""use traitmod.{Item}
pub fn make_item() -> Item { Item { v: 7 } }
""", name='maker.rn', subdir='w3_trait')

check_clean("""use maker.{make_item}
use traitmod

fn main() {
    let it = make_item()
    let _ = it.ping()
}
""", name='main.rn', subdir='w3_trait')

# W0004 guards: single-branch if, while, check else
check_clean("""fn f(x: i64) -> i64 {
    if x < 0 { return 0 }
    var i = 0
    while i < x { i += 1 }
    check i >= 0 else { return -1 }
    i
}
fn main() { let _ = f(3) }
""")

# Shadowing chain, control-flow reads, multi-instantiation generic
check_clean("""fn poly[T](x: T, flag: bool) -> i64 {
    let v = 10
    if flag {
        let _ = x
        return v
    }
    0
}

fn main() {
    let x = 1
    let x = x + 1
    let _ = x
    let outer = 5
    var acc = 0
    for i in 0..3 {
        acc += outer + i
    }
    let res = match acc {
        0 => outer,
        _ => acc
    }
    let _ = res + poly(1, true) + poly("hi", false)
}
""")

# Imported module silence: noisy imported module must NOT emit warnings for main module
make_file("""pub fn noisy() -> i64 {
    let unused_in_dep = 1
    var unnecessary_mut_in_dep = 2
    return unnecessary_mut_in_dep
    let dead_in_dep = 3
    dead_in_dep
}
""", name='dep.rn', subdir='silence')

check_clean("""use dep.{noisy}
fn main() {
    let _ = noisy()
}
""", name='main.rn', subdir='silence')

# Multi-byte UTF-8 source: comments & strings preserved, byte offsets exact
check_lint_fix("""// 中文注释：测试多字节偏移
fn main() {
    let msg = "你好世界"
    let 未使用 = 1
    var 可变 = 2
    println(msg + i64_to_str(可变))
}
""".replace('未使用', 'unused_cn').replace('可变', 'mut_cn'), ['W0001', 'W0002'],
    extra_assert=lambda text, _e: (
        assert_true('// 中文注释：测试多字节偏移' in text, text),
        assert_true('"你好世界"' in text, text),
    ))
print('PASS 2: Zero false-positive guards, imported silence & UTF-8 spans')

# === 3. Deterministic sorting + batch closed-loop edits ===
make_file("pub fn dep_a() -> i64 { 1 }\npub fn dep_b() -> i64 { 2 }\n", name='m.rn', subdir='multi')
multi_path = make_file("""use m.{dep_b, dep_a}

fn g() -> i64 {
    var k = 10
    return k
    let dead = 1
    dead
}

fn main() {
    let u1 = 1
    var u2 = 2
    var m1 = 3
    println(i64_to_str(m1 + g()))
}
""", name='multi.rn', subdir='multi')

plain_multi = validate_json(run('lint', '--format=json', str(multi_path), status=0))
assert list(plain_multi) == EXPECTED_TOP_KEYS, plain_multi
assert all(list(d) == EXPECTED_DIAG_KEYS_PLAIN for d in plain_multi['diagnostics']), plain_multi

sug_multi = validate_json(run('lint', '--suggest-edits', '--format=json', str(multi_path), status=0))
assert all(list(d) == EXPECTED_DIAG_KEYS_SUGGEST for d in sug_multi['diagnostics']), sug_multi
keys = [(d['line'], d['col'], d['code'], d['message']) for d in sug_multi['diagnostics']]
assert keys == sorted(keys), keys
codes = [d['code'] for d in sug_multi['diagnostics']]
assert set(codes) == {'W0001', 'W0002', 'W0003', 'W0004'}, codes

all_edits = [e for d in sug_multi['diagnostics'] for e in d['suggested_edits']]
assert len(all_edits) == 6, all_edits
verify_and_apply_edits(all_edits)
chk_multi = validate_json(run('check', '--format=json', str(multi_path), status=0))
assert chk_multi['ok'] is True, chk_multi
after_multi = validate_json(run('lint', '--deny-warnings', '--format=json', str(multi_path), status=0))
assert after_multi['ok'] is True and after_multi['diagnostics'] == [], after_multi
print('PASS 3: Deterministic ordering & batch closed-loop edits')

# === 4. Compile errors take precedence over lint warnings ===
err_cases = [
    ("fn main() {\n    let unused = 1\n    let _ = @\n}\n", 'E0101', False),
    ("fn main() {\n    let unused = 1\n    let = 2\n}\n", 'E0201', False),
    ("fn main() {\n    let unused = 1\n    let x: i64 = \"bad\"\n    let _ = x\n}\n", 'E0301', False),
    ("fn main() {\n    let unused = 1\n    let x = 1\n    x = 2\n    let _ = x\n}\n", 'E0401', True),
    ("fn need_pos(x: i64) requires x > 0 {}\nfn main() {\n    let unused = 1\n    need_pos(0)\n}\n", 'E0602', False),
]
for src, exp_code, expect_edit in err_cases:
    ep = make_file(src)
    eraw = run('lint', '--suggest-edits', '--format=json', str(ep), status=1)
    eobj = validate_json(eraw)
    assert list(eobj) == EXPECTED_ERR_TOP_KEYS, eobj
    assert eobj['command'] == 'lint' and eobj['ok'] is False, eobj
    assert len(eobj['diagnostics']) == 1, eobj
    d = eobj['diagnostics'][0]
    assert d['severity'] == 'error' and d['code'] == exp_code, d
    if expect_edit:
        assert len(d['suggested_edits']) == 1 and d['suggested_edits'][0]['replacement'] == 'var', d
print('PASS 4: Compile errors take precedence without partial lint warnings')

# === 5. CLI negative cases ===
dummy = make_file("fn main() {}\n")
bad_cmds = [
    ['lint'],
    ['lint', '--deny-warnings', '--deny-warnings', str(dummy)],
    ['lint', '--suggest-edits', '--suggest-edits', str(dummy)],
    ['lint', '--tier0', str(dummy)],
    ['lint', '--release', str(dummy)],
    ['lint', '--hashes', str(dummy)],
    ['lint', '--check', str(dummy)],
    ['lint', '--write', str(dummy)],
    ['lint', '--affected', str(dummy)],
    ['lint', '--export-pub', str(dummy)],
    ['lint', '-o', str(tmp / 'out'), str(dummy)],
    ['lint', str(dummy), '--', 'arg'],
    ['check', '--deny-warnings', str(dummy)],
    ['build', '--deny-warnings', str(dummy), '-o', str(tmp / 'out')],
    ['run', '--deny-warnings', str(dummy)],
    ['test', '--deny-warnings', str(dummy)],
    ['outline', '--deny-warnings', str(dummy)],
    ['fmt', '--deny-warnings', str(dummy)],
]
for argv in bad_cmds:
    raw = run(argv[0], '--format=json', *argv[1:], status=2)
    obj = validate_json(raw)
    assert obj['ok'] is False and obj['diagnostics'][0]['code'] == 'E0001', (argv, obj)
print('PASS 5: CLI negative validation')

# === 6. Real codebase zero false-positive check + wasm32 --export-pub ===
for real_file in ('compiler/main.rn', 'tests/stage8a/validate.rn'):
    raw = run('lint', '--deny-warnings', '--format=json', real_file, status=0)
    obj = validate_json(raw)
    assert obj['ok'] is True and obj['diagnostics'] == [], (real_file, obj)

wasm_lib = make_file("""pub fn add(a: i64, b: i64) -> i64 {
    let sum = a + b
    sum
}
""")
wobj = validate_json(run('lint', '--deny-warnings', '--target=wasm32', '--export-pub', '--format=json', str(wasm_lib), status=0))
assert wobj['ok'] is True and wobj['diagnostics'] == [], wobj
print('PASS 6: Real codebase (compiler/main.rn, validate.rn) & wasm32 --export-pub clean')
PY

# === 7. ASan memory safety on lint (warnings with suggested_edits + clean) ===
gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
sed -E '/^define /s/ \{$/ sanitize_address {/' build/rayn2.ll >"$tmp/asan.ll"
clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
nm -u "$tmp/p.o" | grep -q __asan_report
gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$tmp/rayn2.asan"
export ASAN_OPTIONS=detect_leaks=0 RAYN_STD_PATH="$PWD/std" RAYN_RT_PATH="$PWD/build/rayn_rt.o" RAYN_WASM_RT_PATH="$PWD/build/rayn_rt_wasm.o"

cat >"$tmp/asan_warn.rn" <<'RN'
fn main() {
    let unused = 1
    var x = 2
    println(i64_to_str(x))
}
RN
cat >"$tmp/asan_clean.rn" <<'RN'
fn main() {
    let x = 2
    println(i64_to_str(x))
}
RN

build/rayn2 lint --suggest-edits --format=json "$tmp/asan_warn.rn" >"$tmp/rayn2.warn.json"
"$tmp/rayn2.asan" lint --suggest-edits --format=json "$tmp/asan_warn.rn" >"$tmp/asan.warn.json"
cmp "$tmp/rayn2.warn.json" "$tmp/asan.warn.json"

build/rayn2 lint --deny-warnings --format=json "$tmp/asan_clean.rn" >"$tmp/rayn2.clean.json"
"$tmp/rayn2.asan" lint --deny-warnings --format=json "$tmp/asan_clean.rn" >"$tmp/asan.clean.json"
cmp "$tmp/rayn2.clean.json" "$tmp/asan.clean.json"
echo 'PASS 7: Compiler ASan lint warning and clean paths'

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
comm -13 "$tmp/before" "$tmp/after" >"$tmp/new"
if test -s "$tmp/new"; then cat "$tmp/new" >&2; exit 1; fi
echo 'PASS 8: No new temporary directories'
