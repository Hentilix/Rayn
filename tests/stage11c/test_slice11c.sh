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

EXPECTED_DIAG_7 = ['severity', 'code', 'file', 'line', 'col', 'message', 'hint']
EXPECTED_DIAG_SUG = EXPECTED_DIAG_7 + ['suggested_edits']
EXPECTED_DIAG_REL = EXPECTED_DIAG_7 + ['related']
EXPECTED_DIAG_BOTH = EXPECTED_DIAG_7 + ['suggested_edits', 'related']
EXPECTED_RELATED_KEYS = ['file', 'start_byte', 'end_byte', 'line', 'col', 'end_line', 'end_col', 'label']
EXPECTED_EDIT_KEYS = [
    'file', 'start_byte', 'end_byte', 'line', 'col', 'end_line', 'end_col',
    'replacement', 'description', 'applicability'
]

def run(*args, status=0, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status and not p.stderr, (args, p.returncode, p.stdout, p.stderr)
    return p.stdout

def run_text(*args, status=1, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status, (args, p.returncode, p.stdout, p.stderr)
    return p.stdout.decode('utf-8'), p.stderr.decode('utf-8')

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

def verify_related(rel_list, min_count=1):
    assert isinstance(rel_list, list) and len(rel_list) >= min_count, rel_list
    for r in rel_list:
        assert list(r) == EXPECTED_RELATED_KEYS, r
        assert isinstance(r['file'], str) and r['file'], r
        raw = Path(r['file']).read_bytes()
        assert 0 <= r['start_byte'] <= r['end_byte'] <= len(raw), (r, len(raw))
        sl, sc = offset_to_line_col(raw, r['start_byte'])
        el, ec = offset_to_line_col(raw, r['end_byte'])
        assert (r['line'], r['col']) == (sl, sc), (r, (sl, sc))
        assert (r['end_line'], r['end_col']) == (el, ec), (r, (el, ec))
        assert isinstance(r['label'], str) and r['label'], r

def verify_and_apply_edits(edits):
    by_file = defaultdict(list)
    for e in edits:
        assert list(e) == EXPECTED_EDIT_KEYS, e
        assert isinstance(e['file'], str) and e['file'], e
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

def check_related_error(path, code, msg_substr, expected_labels, expected_files=None):
    # Verify plain JSON stays strictly 7 keys
    plain = validate_json(run('check', '--format=json', str(path), status=1))
    assert list(plain['diagnostics'][0]) == EXPECTED_DIAG_7, plain
    # Verify --related JSON is strictly 8 keys
    rel_obj = validate_json(run('check', '--related', '--format=json', str(path), status=1))
    d = rel_obj['diagnostics'][0]
    assert list(d) == EXPECTED_DIAG_REL, d
    assert d['code'] == code and msg_substr in d['message'], d
    verify_related(d['related'], min_count=len(expected_labels))
    assert len(d['related']) == len(expected_labels), d['related']
    for r, lbl in zip(d['related'], expected_labels):
        assert lbl in r['label'], (lbl, r)
    if expected_files is not None:
        for r, ef in zip(d['related'], expected_files):
            assert Path(r['file']).resolve() == Path(ef).resolve(), (r, ef)
    # Verify text mode: plain has no 'note:', --related has exact note lines
    _, err_plain = run_text('check', str(path), status=1)
    assert '\nnote: ' not in err_plain, err_plain
    _, err_rel = run_text('check', '--related', str(path), status=1)
    expected_notes = ''.join(
        f"\nnote: {r['file']}:{r['line']}:{r['col']}: {r['label']}"
        for r in d['related']
    )
    assert err_rel.rstrip('\n') == err_plain.rstrip('\n') + expected_notes, (err_plain, err_rel, expected_notes)
    return d

# === 1. Related spans positive matrix: E0402, E0403, E0405, E0304 ===

# E0402: target is still borrowed by r
p_e0402_1 = make_file("""fn main() {
    var x = 1
    let r: ref i64 = x
    x = 2
    println(i64_to_str(r))
}
""")
d = check_related_error(p_e0402_1, 'E0402', 'target is still borrowed by r', [
    "borrow 'r' created here",
    "borrow 'r' later used here",
])
assert d['related'][0]['line'] == 3 and d['related'][1]['line'] == 5, d['related']

# E0402: target is borrowed by argument
p_e0402_2 = make_file("""fn take_both(r: ref i64, mut x: i64) -> i64 {
    x += 1
    r + x
}
fn main() {
    var a = 1
    let _ = take_both(a, mut a)
}
""")
d = check_related_error(p_e0402_2, 'E0402', 'target is borrowed by argument', [
    'conflicting borrow introduced here',
])
assert d['related'][0]['line'] == 7, d['related']

# E0402: cannot bind reference to temporary
p_e0402_3 = make_file("""fn main() {
    let r: ref i64 = 1 + 2
    println(i64_to_str(r))
}
""")
d = check_related_error(p_e0402_3, 'E0402', 'cannot bind reference to temporary', [
    'temporary value created here',
])
assert d['related'][0]['line'] == 2, d['related']

# E0403: provenance escape outside declared sources
p_e0403_1 = make_file("""fn bad(a: ref i64, b: ref i64) -> ref i64 of(a) {
    return b
}
fn main() {
    let x = 1
    let y = 2
    let _ = bad(x, y)
}
""")
d = check_related_error(p_e0403_1, 'E0403', 'provenance escape outside declared sources', [
    "reference originates from 'b' declared here",
    "return provenance constrained by 'bad'",
])
assert d['related'][0]['line'] == 1 and d['related'][1]['line'] == 1, d['related']

# E0403: provenance escape from block
p_e0403_2 = make_file("""fn main() {
    let r: ref i64 = {
        let local = 42
        local
    }
    println(i64_to_str(r))
}
""")
d = check_related_error(p_e0403_2, 'E0403', 'provenance escape from block', [
    "local binding 'local' does not live long enough",
])
assert d['related'][0]['line'] == 3, d['related']

# E0403: provenance escape from match arm
p_e0403_3 = make_file("""enum Boxed { Val(i64) }
fn main() {
    let b = Boxed.Val(7)
    let r: ref i64 = match b {
        .Val(v) => v
    }
    println(i64_to_str(r))
}
""")
d = check_related_error(p_e0403_3, 'E0403', 'provenance escape from match arm', [
    "local binding 'v' does not live long enough",
])
assert d['related'][0]['line'] == 5, d['related']

# E0403: take parameter cannot be provenance source
p_e0403_4 = make_file("""must struct Tok { id: i64 }
fn bad(take t: Tok) -> ref i64 of(t) {
    t.id
}
fn main() {}
""")
d = check_related_error(p_e0403_4, 'E0403', 'take parameter cannot be provenance source', [
    "parameter 't' is declared 'take' here",
])
assert d['related'][0]['line'] == 2, d['related']

# E0403: ambiguous provenance
p_e0403_5 = make_file("""fn pick(a: ref i64, b: ref i64) -> ref i64 {
    a
}
fn main() {}
""")
d = check_related_error(p_e0403_5, 'E0403', "ambiguous provenance: specify 'of(...)'", [
    "candidate provenance source 'a'",
    "candidate provenance source 'b'",
])
assert d['related'][0]['line'] == 1 and d['related'][1]['line'] == 1, d['related']

# E0405: unconsumed must
p_e0405_1 = make_file("""must struct Res { id: i64 }
fn main() {
    let r = Res { id: 1 }
}
""")
d = check_related_error(p_e0405_1, 'E0405', 'unconsumed must r', [
    "must value 'r' defined here",
])
assert d['related'][0]['line'] == 3, d['related']

# E0405: use of moved must
p_e0405_2 = make_file("""must struct Res { id: i64 }
impl Res {
    pub fn close(take self) { let _ = self.id }
}
fn consume(take r: Res) {
    r.close()
}
fn main() {
    let r = Res { id: 1 }
    consume(take r)
    consume(take r)
}
""")
d = check_related_error(p_e0405_2, 'E0405', 'use of moved must', [
    "must value 'r' defined here",
    'value previously moved here',
])
assert d['related'][0]['line'] == 9 and d['related'][1]['line'] == 10, d['related']

# E0405: must consumed inconsistently across branches
p_e0405_3 = make_file("""must struct Res { id: i64 }
impl Res {
    pub fn close(take self) { let _ = self.id }
}
fn consume(take r: Res) {
    r.close()
}
fn f(c: bool) {
    let r = Res { id: 1 }
    if c {
        consume(take r)
    }
}
fn main() { f(true) }
""")
d = check_related_error(p_e0405_3, 'E0405', 'must consumed inconsistently across branches', [
    "must value 'r' defined here",
    'consumed on one path here',
])
assert d['related'][0]['line'] == 9 and d['related'][1]['line'] == 11, d['related']

# E0405: cannot overwrite live must
p_e0405_4 = make_file("""must struct Res { id: i64 }
fn main() {
    var r = Res { id: 1 }
    r = Res { id: 2 }
}
""")
d = check_related_error(p_e0405_4, 'E0405', 'cannot overwrite live must', [
    "live must value 'r' defined here",
])
assert d['related'][0]['line'] == 3, d['related']

# E0405: cannot manually consume 'use mut' binding
p_e0405_5 = make_file("""must struct Guard { id: i64 }
impl Guard {
    pub fn close(take self) { let _ = self.id }
}
fn consume(take g: Guard) { g.close() }
fn main() {
    use mut g = Guard { id: 1 }
    consume(take g)
}
""")
d = check_related_error(p_e0405_5, 'E0405', "cannot manually consume 'use mut' binding 'g'", [
    "'use mut' binding 'g' declared here",
])
assert d['related'][0]['line'] == 7, d['related']

# E0304: cross-module private member, pub(read) mutate, pub(read) init + UTF-8 offsets
dep_mod = make_file("""// 中文模块注释：验证跨模块 UTF-8 字节偏移
pub struct Account {
    pub(read) balance: i64,
    pub name: str
}
impl Account {
    pub fn make(b: i64) -> Account { Account { balance: b, name: "账户" } }
}
fn secret() -> i64 { 99 }
""", name='vault.rn', subdir='xmod')

p_priv = make_file("""// 中文入口注释
use vault.{secret}
fn main() {
    let _ = secret()
}
""", name='priv_use.rn', subdir='xmod')
d = check_related_error(p_priv, 'E0304', "private member 'secret'", [
    "private member 'secret' defined here",
], expected_files=[dep_mod])
assert d['related'][0]['line'] == 9, d['related']

p_mut_pr = make_file("""// 中文入口注释
use vault.{Account}
fn main() {
    var a = Account.make(10)
    a.balance = 20
}
""", name='mut_pr.rn', subdir='xmod')
d = check_related_error(p_mut_pr, 'E0304', "cannot mutate pub(read) field 'balance'", [
    "field 'balance' declared 'pub(read)' here",
], expected_files=[dep_mod])
assert d['related'][0]['line'] == 3, d['related']

p_init_pr = make_file("""// 中文入口注释
use vault.{Account}
fn main() {
    let _ = Account { balance: 10, name: "测试" }
}
""", name='init_pr.rn', subdir='xmod')
d = check_related_error(p_init_pr, 'E0304', "cannot initialize pub(read) field 'balance' outside module", [
    "field 'balance' declared 'pub(read)' here",
], expected_files=[dep_mod])
assert d['related'][0]['line'] == 3, d['related']

# Multi-byte UTF-8 single-file E0402
p_utf8 = make_file("""// 顶部中文注释：多字节偏移
fn main() {
    let 标题 = "你好世界"
    var x = 1
    let r: ref i64 = x // 引用创建
    x = 2
    println(标题 + i64_to_str(r))
}
""".replace('标题', 'title'))
d = check_related_error(p_utf8, 'E0402', 'target is still borrowed by r', [
    "borrow 'r' created here",
    "borrow 'r' later used here",
])
assert d['related'][0]['line'] == 5 and d['related'][1]['line'] == 7, d['related']

# JSON key-order matrix (7 / 8 / 9 keys) & flag order invariance
p_both = make_file("""fn main() {
    let x = 1
    x = 2
}
""")
j7 = validate_json(run('check', '--format=json', str(p_both), status=1))
j8_sug = validate_json(run('check', '--suggest-edits', '--format=json', str(p_both), status=1))
j8_rel = validate_json(run('check', '--related', '--format=json', str(p_both), status=1))
j9_a = validate_json(run('check', '--suggest-edits', '--related', '--format=json', str(p_both), status=1))
j9_b = validate_json(run('check', '--related', '--suggest-edits', '--format=json', str(p_both), status=1))
assert list(j7['diagnostics'][0]) == EXPECTED_DIAG_7, j7
assert list(j8_sug['diagnostics'][0]) == EXPECTED_DIAG_SUG, j8_sug
assert list(j8_rel['diagnostics'][0]) == EXPECTED_DIAG_REL, j8_rel
assert list(j9_a['diagnostics'][0]) == EXPECTED_DIAG_BOTH, j9_a
assert j9_a == j9_b, (j9_a, j9_b)
assert j8_rel['diagnostics'][0]['related'] == [] and j9_a['diagnostics'][0]['related'] == [], j9_a

# Errors with and without a causal span under --related
for src, exp_code in [
    ("fn main() { let _ = @ }\n", 'E0101'),
    ("fn main() { let = 1 }\n", 'E0201'),
    ("fn main() { break }\n", 'E0306'),
    ("fn main() { let x: i64 = \"hi\"; let _ = x }\n", 'E0301'),
    ("fn pos(x: i64) requires x > 0 {}\nfn main() { pos(0) }\n", 'E0602'),
]:
    ep = make_file(src)
    obj = validate_json(run('check', '--related', '--format=json', str(ep), status=1))
    d = obj['diagnostics'][0]
    assert list(d) == EXPECTED_DIAG_REL and d['code'] == exp_code, d
    if exp_code in ('E0301', 'E0602'):
        verify_related(d['related'])
        continue
    assert d['related'] == [], d
    _, err_plain = run_text('check', str(ep), status=1)
    _, err_rel = run_text('check', '--related', str(ep), status=1)
    assert err_plain == err_rel, (err_plain, err_rel)

# CLI negative validation for --related
dummy = make_file("fn main() {}\n")
for argv in [
    ['build', '--related', str(dummy), '-o', str(tmp / 'out')],
    ['run', '--related', str(dummy)],
    ['test', '--related', str(dummy)],
    ['outline', '--related', str(dummy)],
    ['fmt', '--related', str(dummy)],
    ['check', '--related', '--related', str(dummy)],
    ['lint', '--related', '--related', str(dummy)],
]:
    raw = run(argv[0], '--format=json', *argv[1:], status=2)
    obj = validate_json(raw)
    assert obj['ok'] is False and obj['diagnostics'][0]['code'] == 'E0001', (argv, obj)

print('PASS 1: related spans (E0402/E0403/E0405/E0304, cross-module, UTF-8, key order, CLI negative)')

# === 2. W0003 full-matrix auto-fix closed loop ===
make_file("""pub fn a() -> i64 { 1 }
pub fn b() -> i64 { 2 }
pub fn c() -> i64 { 3 }
pub fn d() -> i64 { 4 }
""", name='libm.rn', subdir='w3m')

w3_cases = [
    ('whole.rn', "use libm\nfn main() {}\n", 1, []),
    ('single.rn', "use libm.{a}\nfn main() {}\n", 1, []),
    ('first.rn', "use libm.{a, b, c}\nfn main() { let _ = b() + c() }\n", 1, []),
    ('middle.rn', "use libm.{a, b, c}\nfn main() { let _ = a() + c() }\n", 1, []),
    ('last.rn', "use libm.{a, b, c}\nfn main() { let _ = a() + b() }\n", 1, []),
    ('multi_partial.rn', "use libm.{a, b, c, d}\nfn main() { let _ = b() }\n", 3, []),
    ('multi_all.rn', "use libm.{a, b, c}\nfn main() {}\n", 1, []),
    ('multiline_comments.rn', """use libm.{
    a, // unused first comment
    b, // keep b comment
    c, // unused c comment
    d // unused d comment
}
fn main() {
    let _ = b()
}
""", 3, ['// keep b comment']),
    ('multiline_trailing_comment.rn', """use libm.{
    a, // keep a comment
    b
}
fn main() {
    let _ = a()
}
""", 1, ['// keep a comment']),
    ('multiline_comment_multi_trailing_comma.rn', """use libm.{
    a, // keep a
    b,
    c,
}
fn main() {
    let _ = a()
}
""", 2, ['// keep a']),
    ('multiline_comment_trailing_comma_inline_comment.rn', """use libm.{
    a, // keep a
    b,
    c, // drop c
}
fn main() {
    let _ = a()
}
""", 2, ['// keep a', '// drop c']),
    ('multiline_comment_all_trailing_commas.rn', """use libm.{
    a, // keep a
    b, // drop b
    c, // drop c
}
fn main() {
    let _ = a()
}
""", 2, ['// keep a', '// drop b', '// drop c']),
    ('single_line_trailing_comma.rn', "use libm.{a, b, c,}\nfn main() { let _ = a() }\n", 2, []),
]

for fname, src, expected_edit_count, must_keep in w3_cases:
    p = make_file(src, name=fname, subdir='w3m')
    # Check lint --related and --suggest-edits --related key order too
    obj_rel = validate_json(run('lint', '--related', '--format=json', str(p), status=0))
    assert all(list(d) == EXPECTED_DIAG_REL and d['related'] == [] for d in obj_rel['diagnostics']), (fname, obj_rel)
    obj = validate_json(run('lint', '--suggest-edits', '--related', '--format=json', str(p), status=0))
    assert all(list(d) == EXPECTED_DIAG_BOTH and d['related'] == [] for d in obj['diagnostics']), (fname, obj)
    edits = [e for d in obj['diagnostics'] for e in d['suggested_edits']]
    assert len(edits) == expected_edit_count, (fname, edits)
    assert all(e['applicability'] == 'machine-applicable' for e in edits), (fname, edits)
    verify_and_apply_edits(edits)
    after_src = p.read_text(encoding='utf-8')
    for kw in must_keep:
        assert kw in after_src, (fname, kw, after_src)
    assert validate_json(run('check', '--format=json', str(p), status=0))['ok'] is True, (fname, after_src)
    clean = validate_json(run('lint', '--deny-warnings', '--format=json', str(p), status=0))
    assert clean['ok'] is True and clean['diagnostics'] == [], (fname, clean, after_src)

print('PASS 2: W0003 full-matrix auto-fix closed loop (13 variants)')

# === 3. W0004 auto-fix & mixed anti-overlap closed loop ===
w4_mixed = make_file("""enum Err { Fail }

fn f_ret() -> i64 {
    return 1
    let a = 2
    var b = 3
    let _ = a + b
    4
}

fn f_nested(c: bool) -> i64 {
    return 0
    if c {
        return 1
        let inner_dead = 9
        let _ = inner_dead
    }
    let outer_dead = 10
    outer_dead
}

fn f_loop(c: bool) {
    while c {
        break
        let dead_u = 1
        var dead_v = 2
        println(i64_to_str(dead_v))
    }
    while c {
        continue
        println("after continue")
    }
}

fn f_throw() throws Err {
    throw Err.Fail
    let after_t = 1
}

fn f_ifelse(c: bool) -> i64 {
    if c { return 1 } else { return 2 }
    let after_if = 99
    after_if
}

fn main() {
    let _ = f_ret()
    let _ = f_nested(true)
    f_loop(false)
    handle { f_throw()? } with { throw(_e) => {} }
    let _ = f_ifelse(true)
}
""")
w4_obj = validate_json(run('lint', '--suggest-edits', '--format=json', str(w4_mixed), status=0))
w4_edits = [e for d in w4_obj['diagnostics'] for e in d['suggested_edits']]
assert len(w4_edits) >= 6, w4_edits
verify_and_apply_edits(w4_edits)
assert validate_json(run('check', '--format=json', str(w4_mixed), status=0))['ok'] is True
clean_w4 = validate_json(run('lint', '--deny-warnings', '--format=json', str(w4_mixed), status=0))
assert clean_w4['ok'] is True and clean_w4['diagnostics'] == [], clean_w4

# Full W0001 + W0002 + W0003 + W0004 combined single-pass fix
make_file("pub fn keep() -> i64 { 1 }\npub fn drop1() -> i64 { 2 }\npub fn drop2() -> i64 { 3 }\n", name='mixdep.rn', subdir='mix')
mix_path = make_file("""// 中文混合清理测试
use mixdep.{drop1, keep, drop2}

fn helper() -> i64 {
    var k = keep()
    return k
    let dead_unused = 10
    var dead_mut = 20
    dead_mut
}

fn main() {
    let u = 1
    var m = 2
    println(i64_to_str(m + helper()))
}
""", name='mix_all.rn', subdir='mix')
mix_obj = validate_json(run('lint', '--suggest-edits', '--related', '--format=json', str(mix_path), status=0))
codes = {d['code'] for d in mix_obj['diagnostics']}
assert codes == {'W0001', 'W0002', 'W0003', 'W0004'}, codes
mix_edits = [e for d in mix_obj['diagnostics'] for e in d['suggested_edits']]
verify_and_apply_edits(mix_edits)
assert validate_json(run('check', '--format=json', str(mix_path), status=0))['ok'] is True
clean_mix = validate_json(run('lint', '--deny-warnings', '--format=json', str(mix_path), status=0))
assert clean_mix['ok'] is True and clean_mix['diagnostics'] == [], clean_mix
print('PASS 3: W0004 nested & W0001/W0002/W0003/W0004 mixed anti-overlap closed loop')
PY

# === 4. ASan memory safety on check --related --suggest-edits & lint --suggest-edits --related ===
gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
sed -E '/^define /s/ \{$/ sanitize_address {/' build/rayn2.ll >"$tmp/asan.ll"
clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
nm -u "$tmp/p.o" | grep -q __asan_report
gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$tmp/rayn2.asan"
export ASAN_OPTIONS=detect_leaks=0 RAYN_STD_PATH="$PWD/std" RAYN_RT_PATH="$PWD/build/rayn_rt.o" RAYN_WASM_RT_PATH="$PWD/build/rayn_rt_wasm.o"

mkdir -p "$tmp/asan_mod"
cat >"$tmp/asan_mod/dep.rn" <<'RN'
pub struct Box { pub(read) v: i64 }
impl Box { pub fn make(v: i64) -> Box { Box { v: v } } }
pub fn used_f() -> i64 { 1 }
pub fn unused_f() -> i64 { 2 }
RN
cat >"$tmp/asan_mod/err_e0304.rn" <<'RN'
use dep.{Box}
fn main() {
    var b = Box.make(1)
    b.v = 2
}
RN
cat >"$tmp/asan_mod/err_e0402.rn" <<'RN'
fn main() {
    var x = 1
    let r: ref i64 = x
    x = 2
    println(i64_to_str(r))
}
RN
cat >"$tmp/asan_mod/lint_mix.rn" <<'RN'
use dep.{used_f, unused_f}
fn main() {
    let u = 1
    var k = used_f()
    return
    let dead = k
    println(i64_to_str(dead))
}
RN

for f in "$tmp/asan_mod/err_e0304.rn" "$tmp/asan_mod/err_e0402.rn"; do
    set +e
    build/rayn2 check --related --suggest-edits --format=json "$f" >"$tmp/r2.json"
    rc2=$?
    "$tmp/rayn2.asan" check --related --suggest-edits --format=json "$f" >"$tmp/asan.json"
    rca=$?
    set -e
    test "$rc2" -eq 1 && test "$rca" -eq 1
    cmp "$tmp/r2.json" "$tmp/asan.json"
done

build/rayn2 lint --suggest-edits --related --format=json "$tmp/asan_mod/lint_mix.rn" >"$tmp/r2.lint.json"
"$tmp/rayn2.asan" lint --suggest-edits --related --format=json "$tmp/asan_mod/lint_mix.rn" >"$tmp/asan.lint.json"
cmp "$tmp/r2.lint.json" "$tmp/asan.lint.json"
echo 'PASS 4: ASan check --related & lint --suggest-edits --related parity'

# === 5. No leftover temporary directories ===
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
comm -13 "$tmp/before" "$tmp/after" >"$tmp/new"
if test -s "$tmp/new"; then cat "$tmp/new" >&2; exit 1; fi
echo 'PASS 5: No new temporary directories'
