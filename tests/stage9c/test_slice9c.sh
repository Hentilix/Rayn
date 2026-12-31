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

def run_text(*args, status=1, **env):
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

def make_file(src, name=None):
    global case_idx
    case_idx += 1
    p = tmp / (name if name else f'case_{case_idx}.rn')
    p.write_text(src, encoding='utf-8')
    return p

def assert_true(cond, msg=''):
    assert cond, msg

def check_fix(src, code, msg_substr, applicability='machine-applicable', name=None, extra_assert=None):
    path = make_file(src, name=name)
    # Verify plain mode without --suggest-edits strictly keeps 7 keys
    plain_raw = run('check', '--format=json', str(path), status=1)
    plain_obj = validate_json(plain_raw)
    assert list(plain_obj) == ['version', 'command', 'ok', 'diagnostics'], plain_obj
    pd, = plain_obj['diagnostics']
    assert list(pd) == EXPECTED_DIAG_KEYS_PLAIN, pd

    # Run with --suggest-edits --format=json
    raw = run('check', '--suggest-edits', '--format=json', str(path), status=1)
    obj = validate_json(raw)
    assert list(obj) == ['version', 'command', 'ok', 'diagnostics'], obj
    assert obj['version'] == 1 and obj['command'] == 'check' and obj['ok'] is False, obj
    d, = obj['diagnostics']
    assert list(d) == EXPECTED_DIAG_KEYS_SUGGEST, d
    assert d['code'] == code and msg_substr in d['message'], d
    # All 7 base fields must match plain mode identically
    for k in EXPECTED_DIAG_KEYS_PLAIN:
        assert d[k] == pd[k], (k, d[k], pd[k])
    edits = d['suggested_edits']
    assert len(edits) >= 1, d
    assert all(e['applicability'] == applicability for e in edits), edits

    # Verify text mode includes help line
    _, err_plain = run_text('check', str(path), status=1)
    _, err_sug = run_text('check', '--suggest-edits', str(path), status=1)
    assert err_sug.startswith(err_plain.rstrip(b'\n') + b'\nhelp: '), (err_plain, err_sug)

    # Apply edits and re-verify check passes with ok: true, diagnostics: []
    verify_and_apply_edits(edits)
    if extra_assert is not None:
        extra_assert(path.read_text(encoding='utf-8'), edits)
    ok_raw = run('check', '--format=json', str(path), status=0)
    ok_obj = validate_json(ok_raw)
    assert ok_obj['ok'] is True and ok_obj['diagnostics'] == [], ok_obj
    return edits

def check_no_fix(src, code, msg_substr, name=None):
    path = make_file(src, name=name)
    raw = run('check', '--suggest-edits', '--format=json', str(path), status=1)
    obj = validate_json(raw)
    d, = obj['diagnostics']
    assert list(d) == EXPECTED_DIAG_KEYS_SUGGEST, d
    assert d['code'] == code and msg_substr in d['message'], d
    assert d['suggested_edits'] == [], d
    # Text mode with --suggest-edits and no suggestions must match plain text mode
    _, err_plain = run_text('check', str(path), status=1)
    _, err_sug = run_text('check', '--suggest-edits', str(path), status=1)
    assert err_plain == err_sug, (err_plain, err_sug)

# === 5.1 Positive closed-loop cases ===

# 1. throwing call requires ? (single-line + multi-line)
check_fix("""
enum Err { Bad }
fn risky(a: i64, b: i64) -> i64 throws Err { a + b }
fn caller() -> i64 throws Err { risky(1, 2) }
fn main() {}
""", 'E0501', 'throwing call requires ?')

check_fix("""
enum Err { Bad }
fn risky(a: i64, b: i64) -> i64 throws Err { a + b }
fn caller() -> i64 throws Err {
    risky(
        1,
        2
    )
}
fn main() {}
""", 'E0501', 'throwing call requires ?')
print('PASS 1: throwing call requires ? (single-line & multi-line)')

# 2. ? requires throwing call (non-throwing call + non-call expr)
check_fix("""
fn safe() -> i64 { 42 }
fn main() { let _ = safe()? }
""", 'E0501', '? requires throwing call')

check_fix("""
fn main() { let _ = 1? }
""", 'E0501', '? requires throwing call')
print('PASS 2: ? requires throwing call (call & non-call)')

# 3. expected mut argument (normal call + trait static call)
check_fix("""
fn inc(mut x: i64) { x += 1 }
fn main() {
    var a = 1
    inc(a)
}
""", 'E0401', 'expected mut argument')

check_fix("""
trait Bump { fn bump(mut self) }
struct Counter { n: i64 }
impl Bump for Counter { fn bump(mut self) { self.n += 1 } }
fn main() {
    var c = Counter { n: 0 }
    Bump.bump(c)
}
""", 'E0401', 'expected mut argument')
print('PASS 3: expected mut argument (normal & trait static call)')

# 4. expected non-mut argument (single space, multi-space, cross-line comment preserved)
check_fix("""
fn read_val(x: i64) -> i64 { x }
fn main() {
    var a = 1
    let _ = read_val(mut a)
}
""", 'E0401', 'expected non-mut argument')

check_fix("""
fn read_val(x: i64) -> i64 { x }
fn main() {
    var a = 1
    let _ = read_val(mut   a)
}
""", 'E0401', 'expected non-mut argument')

check_fix("""
fn read_val(x: i64) -> i64 { x }
fn main() {
    var a = 1
    let _ = read_val(mut // keep this comment
        a)
}
""", 'E0401', 'expected non-mut argument',
    extra_assert=lambda text, _e: assert_true('// keep this comment' in text, text))

print('PASS 4: expected non-mut argument (spaces & comment preservation)')

# 5. expected take argument / unexpected take argument
check_fix("""
must struct Ticket { id: i64 }
impl Ticket { fn close(take self) { let _ = self.id } }
fn consume(take t: Ticket) { t.close() }
fn main() {
    let t = Ticket { id: 1 }
    consume(t)
}
""", 'E0405', 'expected take argument')

check_fix("""
must struct Ticket { id: i64 }
impl Ticket { fn close(take self) { let _ = self.id } }
fn peek(t: Ticket) -> i64 { t.id }
fn consume(take t: Ticket) { t.close() }
fn main() {
    let t = Ticket { id: 1 }
    let _ = peek(take t)
    consume(take t)
}
""", 'E0405', 'unexpected take argument')

check_fix("""
must struct Ticket { id: i64 }
impl Ticket { fn close(take self) { let _ = self.id } }
fn peek(t: Ticket) -> i64 { t.id }
fn consume(take t: Ticket) { t.close() }
fn main() {
    let t = Ticket { id: 1 }
    let _ = peek(take // keep take comment
        t)
    consume(take t)
}
""", 'E0405', 'unexpected take argument',
    extra_assert=lambda text, _e: assert_true('// keep take comment' in text, text))

check_fix("""
must struct Ticket { id: i64 }
impl Ticket { fn close(take self) { let _ = self.id } }
trait Use { fn finish(take self) }
impl Use for Ticket { fn finish(take self) { self.close() } }
fn main() {
    let t = Ticket { id: 1 }
    Use.finish(t)
}
""", 'E0405', 'expected take argument')

# P0 regression: take passed to mut param (must replace 'take' with 'mut', never emit 'mut take')
check_fix("""
fn inc(mut x: i64) { x += 1 }
fn main() {
    var a = 1
    inc(take a)
}
""", 'E0401', 'expected mut argument',
    extra_assert=lambda text, _e: assert_true('inc(mut a)' in text and 'mut take' not in text, text))

# P0 regression: mut passed to take param (two-step repair: remove 'mut', then add 'take'; never emit 'take mut' or E0201)
p0_sym = make_file("""
must struct Ticket { id: i64 }
impl Ticket { fn close(take self) { let _ = self.id } }
fn consume(take t: Ticket) { t.close() }
fn main() {
    var t = Ticket { id: 1 }
    consume(mut t)
}
""")
r1 = validate_json(run('check', '--suggest-edits', '--format=json', str(p0_sym), status=1))
verify_and_apply_edits(r1['diagnostics'][0]['suggested_edits'])
assert 'take mut' not in p0_sym.read_text(encoding='utf-8')
r2 = validate_json(run('check', '--suggest-edits', '--format=json', str(p0_sym), status=1))
assert r2['diagnostics'][0]['code'] == 'E0405', r2
verify_and_apply_edits(r2['diagnostics'][0]['suggested_edits'])
ok_sym = validate_json(run('check', '--format=json', str(p0_sym), status=0))
assert ok_sym['ok'] is True and ok_sym['diagnostics'] == [], ok_sym
print('PASS 5: expected/unexpected take argument (normal, comment, trait static & mut/take conflict)')

# 6. immutable or non-addressable target (assign, Vec.push, mut arg)
check_fix("""
fn main() {
    let x = 1
    x = 2
}
""", 'E0401', 'immutable or non-addressable target')

check_fix("""
fn main() {
    let v = Vec[i64].new()
    v.push(1)
}
""", 'E0401', 'immutable or non-addressable target')

check_fix("""
fn inc(mut x: i64) { x += 1 }
fn main() {
    let a = 0
    inc(mut a)
}
""", 'E0401', 'immutable or non-addressable target')
print('PASS 6: immutable or non-addressable target (let -> var)')

# 7. unhandled effect <Eff> (plain fn, existing with, throws+requires, test)
check_fix("""
fn helper() -> i64 { Random.next_i64() }
fn main() {}
""", 'E0501', 'unhandled effect Random')

check_fix("""
fn helper() -> i64 with Clock {
    let _ = Clock.now()
    Random.next_i64()
}
fn main() {}
""", 'E0501', 'unhandled effect Random')

check_fix("""
enum Err { Bad }
fn helper(x: i64) -> i64 throws Err
    requires x > 0
{
    if x < 0 { throw Err.Bad }
    Random.next_i64()
}
fn main() {}
""", 'E0501', 'unhandled effect Random',
    extra_assert=lambda text, _e: assert_true('throws Err with Random\n    requires x > 0' in text, text))

check_fix("""
test "t" { let _ = Random.next_i64() }
""", 'E0501', 'unhandled effect Random',
    extra_assert=lambda _text, edits: assert_true(
        edits[0]['description'] == "declare effect 'Random' on test 't'" and '__test_' not in edits[0]['description'],
        edits))

# P2 regression: user fn named __test_foo is NOT mistaken for a test block; custom effect is suggested
check_fix("""
effect Log { sync write(x: i64) }
fn __test_foo() { Log.write(1) }
fn main() {}
""", 'E0501', 'unhandled effect Log',
    extra_assert=lambda text, edits: assert_true(
        'fn __test_foo() with Log' in text and edits[0]['description'] == "declare effect 'Log' on '__test_foo'",
        (text, edits)))
print('PASS 7: unhandled effect (plain, existing with, throws+requires, test & __test_foo)')

# 8. Typo suggestions (variable, function, generic function, struct field, soa field)
check_fix("""
fn main() {
    let count = 10
    let _ = cuont + 1
}
""", 'E0302', "unknown variable 'cuont'", applicability='maybe-incorrect')

check_fix("""
fn helper(x: i64) -> i64 { x + 1 }
fn main() { let _ = helpr(5) }
""", 'E0302', "unknown function 'helpr'", applicability='maybe-incorrect')

check_fix("""
fn helper[T](x: T) -> T { x }
fn main() { let _ = helpr[i64](5) }
""", 'E0302', "unknown function 'helpr'", applicability='maybe-incorrect',
    extra_assert=lambda text, _e: assert_true('helper[i64](5)' in text, text))

check_fix("""
struct Player { score: i64 }
fn main() {
    let p = Player { score: 7 }
    let _ = p.scroe
}
""", 'E0302', "unknown member 'scroe'", applicability='maybe-incorrect')

check_fix("""
soa struct Point { score: i64 }
fn main() {
    var v = Vec[soa Point].new()
    v.push(Point { score: 3 })
    let _ = v.scroe.len()
}
""", 'E0302', "unknown member 'scroe'", applicability='maybe-incorrect')
print('PASS 8: typo suggestions (var, fn, generic fn, struct field, soa field)')

# === 5.2 Negative & guard cases ===

# 1. unhandled effect in fn main()
check_no_fix("""
fn main() { let _ = Random.next_i64() }
""", 'E0501', 'unhandled effect Random')

# 2. unhandled effect in with {} pure function
check_no_fix("""
fn pure_fn() -> i64 with {} { Random.next_i64() }
fn main() {}
""", 'E0501', 'unhandled effect Random')

# 3. unhandled effect in trait impl method
check_no_fix("""
trait Gen { fn gen(self) -> i64 }
struct R {}
impl Gen for R { fn gen(self) -> i64 { Random.next_i64() } }
fn main() {}
""", 'E0501', 'unhandled effect Random')

# 4. immutable target on fn param, for loop var, ref binding
check_no_fix("""
fn f(x: i64) { x = 1 }
fn main() {}
""", 'E0401', 'immutable or non-addressable target')

check_no_fix("""
fn main() {
    for i in 0..3 { i = 1 }
}
""", 'E0401', 'immutable or non-addressable target')

check_no_fix("""
fn main() {
    var x = 1
    let r: ref i64 = ref x
    r = 2
}
""", 'E0401', 'immutable or non-addressable target')

# 5. typo tie
check_no_fix("""
fn main() {
    let foo1 = 1
    let foo2 = 2
    let _ = foo1 + foo2 + foo3
}
""", 'E0302', "unknown variable 'foo3'")

# 6. typo distance too large (> 2)
check_no_fix("""
fn main() {
    let alpha_beta = 1
    let _ = alpha_beta + zzzzzz
}
""", 'E0302', "unknown variable 'zzzzzz'")

# P2 regression: discard binding '_' must never be suggested as a typo candidate
check_no_fix("""
fn main() {
    let _ = 1
    let x = a
}
""", 'E0302', "unknown variable 'a'")

# 7. lexer, parser, prover errors still emit suggested_edits: []
check_no_fix("fn main() { @ }\n", 'E0101', 'unexpected character')
check_no_fix("fn main( {\n", 'E0201', 'expected')
check_no_fix("""
fn need(x: i64) requires x > 0 {}
fn main() { need(0) }
""", 'E0602', 'precondition not proved')

# 8. invalid CLI flag combinations
valid_file = make_file("fn main() {}\n")
for cmd, flags in [
    ('build', ['--suggest-edits', '-o', str(tmp / 'out')]),
    ('run', ['--suggest-edits']),
    ('test', ['--suggest-edits']),
    ('outline', ['--suggest-edits']),
    ('fmt', ['--suggest-edits']),
    ('check', ['--suggest-edits', '--suggest-edits']),
]:
    raw = run(cmd, *flags, '--format=json', str(valid_file), status=2)
    obj = validate_json(raw)
    d, = obj['diagnostics']
    assert list(d) == EXPECTED_DIAG_KEYS_PLAIN and d['code'] == 'E0001', (cmd, flags, d)

print('PASS 5.2: all negative guards, error stages and CLI rejections')

# === 5.3 Boundary & regression cases ===

# 1. Multi-byte UTF-8 and multi-line span
check_fix("""// 中文注释：测试 UTF-8 字节偏移
fn main() {
    let msg = "你好世界"
    let count = msg.len()
    let _ = cuont + 1 // 行尾中文注释
}
""", 'E0302', "unknown variable 'cuont'", applicability='maybe-incorrect',
    extra_assert=lambda text, _e: assert_true('你好世界' in text and '行尾中文注释' in text and 'count + 1' in text, text))

# 2. Multi-module + special filename characters (quotes, spaces, Chinese)
mod_dir = tmp / 'mods'
mod_dir.mkdir()
(mod_dir / 'helper.rn').write_text("pub struct Boxed { pub score: i64, secret: i64 }\n", encoding='utf-8')
# Private field 'secret' from another module must NOT be suggested for typo 'secrt'
special_no_priv = mod_dir / 'special "中文" file.rn'
special_no_priv.write_text("""use helper.{Boxed}
fn main() {
    let b = Boxed { score: 1, secret: 2 }
    let _ = b.secrt
}
""", encoding='utf-8')
# Note: Boxed init cannot set private field from another module; construct via helper fn instead
(mod_dir / 'helper.rn').write_text("""pub struct Boxed { pub score: i64, secret: i64 }
pub fn make_boxed() -> Boxed { Boxed { score: 1, secret: 2 } }
""", encoding='utf-8')
special_no_priv.write_text("""use helper.{make_boxed}
fn main() {
    let b = make_boxed()
    let _ = b.secrt
}
""", encoding='utf-8')
raw_priv = run('check', '--suggest-edits', '--format=json', str(special_no_priv), status=1)
obj_priv = validate_json(raw_priv)
assert obj_priv['diagnostics'][0]['suggested_edits'] == [], obj_priv

# Public field 'score' from another module IS suggested in special-named file
special_pub = mod_dir / 'quote "中文" ok.rn'
special_pub.write_text("""use helper.{make_boxed}
fn main() {
    let b = make_boxed()
    let _ = b.scroe
}
""", encoding='utf-8')
raw_pub = run('check', '--suggest-edits', '--format=json', str(special_pub), status=1)
obj_pub = validate_json(raw_pub)
edits_pub = obj_pub['diagnostics'][0]['suggested_edits']
assert len(edits_pub) == 1 and edits_pub[0]['file'] == str(special_pub), edits_pub
verify_and_apply_edits(edits_pub)
ok_pub = validate_json(run('check', '--format=json', str(special_pub), status=0))
assert ok_pub['ok'] is True and ok_pub['diagnostics'] == [], ok_pub

# Multi-module: error in imported module reports imported module's file in suggested_edits
(mod_dir / 'badmod.rn').write_text("pub fn bad() -> i64 { Random.next_i64() }\n", encoding='utf-8')
importer = mod_dir / 'importer.rn'
importer.write_text("use badmod.{bad}\nfn main() { let _ = bad() }\n", encoding='utf-8')
raw_imp = run('check', '--suggest-edits', '--format=json', str(importer), status=1)
obj_imp = validate_json(raw_imp)
edits_imp = obj_imp['diagnostics'][0]['suggested_edits']
assert len(edits_imp) == 1 and Path(edits_imp[0]['file']).resolve() == (mod_dir / 'badmod.rn').resolve(), edits_imp
verify_and_apply_edits(edits_imp)
assert 'with Random' in (mod_dir / 'badmod.rn').read_text(encoding='utf-8')
print('PASS 5.3: UTF-8 spans, special paths, multi-module & private field visibility')
PY

# 5.3.5 ASan memory safety check on error (with suggested_edits) and success paths
gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
sed -E '/^define /s/ \{$/ sanitize_address {/' build/rayn2.ll >"$tmp/asan.ll"
clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
nm -u "$tmp/p.o" | grep -q __asan_report
gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$tmp/rayn2.asan"
export ASAN_OPTIONS=detect_leaks=0 RAYN_STD_PATH="$PWD/std" RAYN_RT_PATH="$PWD/build/rayn_rt.o" RAYN_WASM_RT_PATH="$PWD/build/rayn_rt_wasm.o"

cat >"$tmp/asan_err.rn" <<'RN'
fn main() {
    let count = 1
    let _ = cuont
}
RN
cat >"$tmp/asan_ok.rn" <<'RN'
fn main() {
    let count = 1
    let _ = count
}
RN

set +e
build/rayn2 check --suggest-edits --format=json "$tmp/asan_err.rn" >"$tmp/rayn2.err.json"
rc1=$?
"$tmp/rayn2.asan" check --suggest-edits --format=json "$tmp/asan_err.rn" >"$tmp/asan.err.json"
rc2=$?
set -e
test "$rc1" -eq 1 && test "$rc2" -eq 1
cmp "$tmp/rayn2.err.json" "$tmp/asan.err.json"

build/rayn2 check --suggest-edits --format=json "$tmp/asan_ok.rn" >"$tmp/rayn2.ok.json"
"$tmp/rayn2.asan" check --suggest-edits --format=json "$tmp/asan_ok.rn" >"$tmp/asan.ok.json"
cmp "$tmp/rayn2.ok.json" "$tmp/asan.ok.json"
echo 'PASS compiler ASan suggested_edits error and ok paths'

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
comm -13 "$tmp/before" "$tmp/after" >"$tmp/new"
if test -s "$tmp/new"; then cat "$tmp/new" >&2; exit 1; fi
echo 'PASS no new temporary directories'
