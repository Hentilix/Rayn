#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"
build/rayn2 build tests/stage8a/validate.rn -o "$tmp/validate"

# Exercise rejected spans that well-formed compiler diagnostics never produce.
cp compiler/diag.rn "$tmp/"
cat >"$tmp/spans.rn" <<'RN'
use diag.{SuggestedEdit, apply_safe_edits}
fn edit(start: i64, end: i64, text: str) -> SuggestedEdit {
    SuggestedEdit { file: args_get(1), start_byte: start, end_byte: end, replacement: text,
        description: "", applicability: "machine-applicable" }
}
fn main() {
    let path = args_get(1)
    let src = read_file(path)
    var v = Vec[SuggestedEdit].new()
    v.push(edit(4, 6, "!"))
    v.push(edit(1, 4, "X"))
    v.push(edit(1, 1, "A"))
    v.push(edit(1, 1, "B"))
    v.push(edit(2, 5, "C"))
    v.push(edit(-1, 0, "D"))
    v.push(edit(2, 1, "E"))
    v.push(edit(0, 7, "F"))
    var alias = edit(0, 1, "G")
    alias.file = args_get(2)
    v.push(alias)
    let r = apply_safe_edits(src, path, v)
    assert(r.content == "aAX!" && r.applied == 3 && r.skipped == 6 && r.changed, "overlap or range")
    v.clear()
    v.push(edit(0, 1, "a"))
    let same = apply_safe_edits(src, path, v)
    assert(!same.changed && same.applied == 1 && same.skipped == 0, "no-op")
}
RN
printf abcdef >"$tmp/src"
ln "$tmp/src" "$tmp/alias"
build/rayn2 build "$tmp/spans.rn" -o "$tmp/spans"
"$tmp/spans" "$tmp/src" "$tmp/alias"
echo 'PASS edit ordering, overlaps, duplicate insertions, bounds, inode aliases and no-op'

python3 -u - "$tmp" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()
keys = 'severity code file line col message hint'.split()

def file(name, src):
    p = tmp / name
    p.write_text(src)
    return p

def run(*args, rc=0, **env):
    p = subprocess.run([rayn, *args], capture_output=True, timeout=15, env={**os.environ, **env})
    assert p.returncode == rc, (args, rc, p.returncode, p.stdout, p.stderr)
    return p.stdout, p.stderr

def report(cmd, *args, **kwargs):
    out, err = run(cmd, '--format=json', *args, **kwargs)
    assert not err, err
    v = subprocess.run([tmp / 'validate'], input=out, capture_output=True)
    assert v.returncode == 0 and v.stdout == out and not v.stderr, (v, out)
    obj = json.loads(out)
    assert obj['version'] == 1 and obj['command'] == cmd and obj['ok'] == (kwargs.get('rc', 0) == 0), obj
    if cmd == 'fix' and 'applied' in obj:
        assert list(obj) == 'version command ok file dry_run check changed applied skipped edits diagnostics'.split()
        assert obj['dry_run'] == ('--dry-run' in args) and obj['check'] == ('--check' in args)
        assert obj['applied'] == len(obj['edits'])
        assert all(e['file'] == obj['file'] and e['applicability'] == 'machine-applicable' for e in obj['edits'])
        assert all(list(d) == keys for d in obj['diagnostics'])
    return obj

def codes(obj):
    return [d['code'] for d in obj['diagnostics']]

def span(s, raw):
    a, b = s['start_byte'], s['end_byte']
    assert 0 <= a <= b <= len(raw)
    for offset, prefix in [(a, ''), (b, 'end_')]:
        assert s[prefix+'line'] == 1 + raw.count(b'\n', 0, offset)
        assert s[prefix+'col'] == offset - raw.rfind(b'\n', 0, offset)
    return raw[a:b].decode()

file('dep.rn', 'pub fn keep() -> i64 { 1 }\npub fn drop1() {}\npub fn drop2() {}\n')
mix = file('mix.rn', '''// 中文
use dep.{
    drop1,
    keep, // 保留
    drop2,
}
fn nested(c: bool) -> i64 {
    if c {
        return 1
        let dead = 2
    } else { return 2 }
    let dead2 = 3
    var dead3 = 4
    dead3
}
fn main() {
    println("你好")
    let unused = 1
    var n = keep()
    println(i64_to_str(n + nested(true)))
}
''')
raw = mix.read_bytes()
mtime = mix.stat().st_mtime_ns
check = report('fix', '--check', mix, rc=1)
assert mix.read_bytes() == raw and check['changed']
dry = report('fix', '--dry-run', mix)
assert set(codes(dry)) == {'W0001','W0002','W0003','W0004'} and dry['edits'] == check['edits']
assert dry['applied'] > 0
out, err = run('fix', '--dry-run', mix)
assert not err and out.startswith(b'would apply ') and len(out.splitlines()) == dry['applied'] + 1
out, err = run('fix', '--check', mix, rc=1)
assert not out and b'fix(es) available' in err
assert mix.stat().st_mtime_ns == mtime and mix.read_bytes() == raw
expected = raw
for e in reversed(dry['edits']):
    span(e, raw)
    expected = expected[:e['start_byte']] + e['replacement'].encode() + expected[e['end_byte']:]
written = report('fix', mix, PATH='/nonexistent')
assert written['edits'] == dry['edits'] and mix.read_bytes() == expected and '// 保留' in mix.read_text()
run('check', mix)
run('lint', '--deny-warnings', mix)
os.utime(mix, (1, 1))
assert not report('fix', '--check', mix)['changed']
assert run('fix', mix) == (b'', b'') and mix.stat().st_mtime_ns == 10**9

good = file('good.rn', '''enum Err { Bad }
fn risky() -> i64 throws Err { 1 }
fn a() { let n = 1; n += 1 }
fn b() -> i64 throws Err { risky() }
fn main() {}
''')
before = good.read_bytes()
proposed = report('fix', '--check', good, rc=1)
assert good.read_bytes() == before and codes(proposed) == ['E0401','E0501']
assert [e['replacement'] for e in proposed['edits']] == ['var','?']
assert run('fix', good)[0].startswith(b'applied 2 ')
run('check', good)
more = file('more.rn', '''effect Log { sync write(x: i64) }
must struct Ticket { id: i64 }
impl Ticket { fn close(take self) { let _ = self.id } }
fn consume(take t: Ticket) { t.close() }
fn inc(mut x: i64) { x += 1 }
fn a() { let t = Ticket { id: 1 }; consume(t) }
fn b() { var x = 1; inc(x) }
fn c() { Log.write(1) }
fn d() { inc_local()? }
fn inc_local() {}
fn main() {}
''')
edits = report('fix', more)['edits']
assert [e['replacement'] for e in edits] == ['take ', 'mut ', ' with Log', ''], edits
run('check', more)
typo = file('typo.rn', 'fn main() { let number = 1; let _ = numbr }\n')
before = typo.read_bytes()
t = report('fix', typo, rc=1)
assert codes(t) == ['E0302'] and t['applied'] == 0 and t['skipped'] == 1 and not t['changed']
assert typo.read_bytes() == before
partial = file('partial.rn', 'fn a() { let x = 1; x = 2 }\nfn b() -> i64 { "hi" }\nfn main() {}\n')
p = report('fix', partial, rc=1)
assert p['applied'] == 1 and codes(p) == ['E0401','E0301'] and 'var x' in partial.read_text()
assert codes(report('check', partial, rc=1)) == ['E0301']
assert b'type mismatch' in run('fix', partial, rc=1)[1]
dep = file('baddep.rn', 'pub fn broken() { let x = 0; x = 1 }\n')
main = file('entry.rn', 'use baddep\nfn main() { baddep.broken() }\n')
before = dep.read_bytes(), main.read_bytes()
x = report('fix', main, rc=1)
assert x['applied'] == 0 and x['skipped'] == 1 and before == (dep.read_bytes(), main.read_bytes())
link = tmp / 'link.rn'
link.symlink_to(dep)
assert codes(report('fix', link, rc=1)) == ['E0004'] and before[0] == dep.read_bytes()
link.unlink()
link.symlink_to(mix)
assert codes(report('fix', link, rc=1)) == ['E0004']
run('fix', '--check', link)
link.unlink()
link.symlink_to(link)
assert codes(report('fix', link, rc=2)) == ['E0002']
assert codes(report('fix', tmp, rc=1)) == ['E0004']
assert codes(report('fix', mix, RAYN_STD_PATH=str(tmp), rc=1)) == ['E0004']

# Opening the imported FIFO synchronizes with the parser after it read the main file.
fifo = tmp / 'gate.rn'
os.mkfifo(fifo)
race = file('race.rn', 'use gate\nfn main() { let unused = 1 }\n')
with subprocess.Popen([rayn, 'fix', '--format=json', race], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
    try:
        subprocess.run(['sh', '-c', 'exec 3>"$1"; echo "// concurrent edit" >"$2"', 'sh', fifo, race],
                       check=True, timeout=10)
        out, err = proc.communicate(timeout=10)
    finally:
        if proc.poll() is None:
            proc.kill()
    assert proc.returncode == 1 and not err and codes(json.loads(out)) == ['E0004'], (out, err)
    assert subprocess.check_output([tmp / 'validate'], input=out) == out
    assert b'file changed during fix' in out and race.read_bytes() == b'// concurrent edit\n'

lib = file('lib.rn', 'pub fn answer() -> i64 { var n = 42; n }\n')
assert report('fix', '--checked-overflow', '--target=wasm32', '--export-pub', lib)['applied'] == 1
run('check', '--target=wasm32', '--export-pub', lib)
test = file('only.rn', 'test "only" { let unused = 1 }\n')
assert report('fix', test)['applied'] == 1
run('lint', '--deny-warnings', test)
for flags in ['--dry-run --check','--check --dry-run','--dry-run --dry-run','--check --check',
              '--write','--related','--suggest-edits','--deny-warnings','--tier0','--release',
              '--export-pub','--hashes','--affected','-o bin','--']:
    assert codes(report('fix', *flags.split(), mix, rc=2)) == ['E0001'], flags
print('PASS fix modes, UTF-8, W0001-W0004, compiler edits, file isolation, links, wasm32, tests and CLI')

multi = file('multi.rn', '''struct S { v: i64 }
fn a() -> i64 { "bad" }
impl S { fn b(self) { let _ = missing } }
fn c() { var x = 1; let r: ref i64 = x; x = 2; println(i64_to_str(r)) }
fn pos(x: i64) requires x > 0 {}
test "pre" { pos(0) }
fn e() -> i64 ensures result > 0 { return 0 }
fn main() {}
''')
expected_codes = ['E0301','E0302','E0402','E0602','E0603']
for flags, extra in [([], []), (['--related'], ['related']), (['--suggest-edits','--related'], ['suggested_edits','related'])]:
    obj = report('check', *flags, multi, rc=1)
    assert codes(obj) == expected_codes and [d['line'] for d in obj['diagnostics']] == [2,3,4,6,7], obj
    assert all(list(d) == keys + extra for d in obj['diagnostics'])
    out, err = run('check', *flags, multi, rc=1)
    assert not out and err.count(b': error: ') == 5 and (b'note: ' in err) == bool(flags)
    if flags:
        for d in obj['diagnostics']:
            for r in d['related']:
                assert f"note: {r['file']}:{r['line']}:{r['col']}: {r['label']}".encode() in err
assert report('check', '--related', '--suggest-edits', multi, rc=1) == obj
assert codes(report('fix', '--dry-run', multi, rc=1)) == expected_codes
for cmd in ['build','run','test','lint']:
    args = ['-o', tmp / 'out'] if cmd == 'build' else []
    out, err = run(cmd, multi, *args, rc=1)
    assert not out and err.count(b': error: ') == 1 and not (tmp / 'out').exists()
single = file('single.rn', 'fn main() { let x: i64 = "hi"; foo(); x = 1 }\n')
assert codes(report('check', single, rc=1)) == ['E0301']
generic = file('generic.rn', 'fn bad[T](x: T) { let y = 0; y = 1 }\nfn main() { bad(1); bad(true) }\n')
assert codes(report('check', generic, rc=1)) == ['E0401']
assert report('fix', generic)['applied'] == 1
run('check', generic)
stages = file('stages.rn', '''fn broken() -> i64 { "hi" }
fn pos(x: i64) requires x > 0 {}
fn ok_comptime() { let n = comptime { 5 }; pos(n) }
fn bad_proof() { pos(0) }
fn main() {}
''')
assert codes(report('check', stages, rc=1)) == ['E0301','E0602']
bad = file('bad.rn', '''fn caller() { bad_contract(0) }
fn bad_contract(x: i64) requires x + "s" {}
fn cond() { comptime if broken_helper() { unknown() } }
fn broken_helper() -> bool { "bad" }
fn fail_fold() { let _ = comptime { 1 / 0 } }
fn no_fold() { let _ = comptime { broken_helper() } }
fn another() { let _ = comptime { 1 % 0 } }
fn main() {}
''')
obj = report('check', bad, rc=1)
assert [(d['line'], d['code']) for d in obj['diagnostics']] == [(2,'E0301'),(4,'E0301'),(5,'E0804'),(7,'E0804')], obj
print('PASS sorted diagnostics, one per function, generic dedup, comptime isolation and fail-fast commands')

decl = file('api.rn', '''// 来自另一模块
pub fn other(arg: i64) requires arg >= 0 requires arg > 0 {}
''')
causes = file('causes.rn', '''use api
fn a() -> i64 { "错" }
fn b() -> bool { return 1 }
fn c() { println("字"); let x: Vec[i64] = "hi" }
fn d() { let x = if true { 42 } else { "hi" } }
fn e() { let x = match true { true => 1, false => "hi" } }
fn foo[T](x: T) {}
fn f() { foo[i64]("hi") }
fn g() { println(1) }
struct Thing { n: i64 }
fn h() { let _ = Thing { n: "hi" } }
fn i() { var x = 1; x = "hi" }
fn j() -> i64 ensures result >= 0 ensures result > 0 { 0 }
fn k() -> i64 ensures result > 0 { return 0 }
fn m() { api.other("hi") }
fn n() { api.other(0) }
trait A { fn f(self, x: i64) requires x > 0 }
impl A for i64 { fn f(self, y: i64) {} }
fn caller() { let x = 1; x.f(0) }
trait Id { fn id(self, x: i64) -> i64 ensures result == x }
impl Id for i64 { fn id(self, y: i64) -> i64 { 0 } }
effect Log { sync write(x: i64) }
fn log() with Log { Log.write("bad") }
fn pos(x: i64) requires x > 0 {}
fn local() { pos(0) }
fn missing() -> i64 { return }
fn nested() -> i64 { if 1 { 2 } else { 3 } }
fn main() { return 1 }
fn bare() ensures false { return }
fn view() { let x: ref i64 = "hi" }
''')
# Each tuple specifies the exact source line, bytes and label of a cause.
origins = {
    2: [(2, 'i64', "expected return type 'i64' declared here")],
    3: [(3, 'bool', "expected return type 'bool' declared here")],
    4: [(4, 'Vec[i64]', "expected type 'Vec[i64]' declared here")],
    5: [(5, '42', "expected 'i64' because of this branch")],
    6: [(6, '1', "expected 'i64' because of earlier match arm")],
    8: [(7, 'T', "parameter 'x' of 'foo' expects 'i64' here")],
    9: [],
    11: [(10, 'n', "field 'n' expects 'i64' here")],
    12: [(12, 'x', "assignment target has type 'i64' here")],
    13: [(13, 'ensures result > 0', "postcondition of 'j' declared here"), (13, 'j', "function 'j' declared here")],
    14: [(14, 'ensures result > 0', "postcondition of 'k' declared here"), (14, 'return', 'return statement here')],
    15: [(2, 'i64', "parameter 'arg' of 'other' expects 'i64' here")],
    16: [(2, 'requires arg > 0', "precondition of 'other' declared here")],
    19: [(17, 'requires x > 0', "precondition of 'f' declared here")],
    21: [(20, 'ensures result == x', "postcondition of 'id' declared here"), (21, 'id', "function 'id' declared here")],
    23: [(22, 'i64', "parameter 'x' of 'write' expects 'i64' here")],
    25: [(24, 'requires x > 0', "precondition of 'pos' declared here")],
    26: [(26, 'i64', "expected return type 'i64' declared here")],
    27: [],
    28: [(28, 'main', "expected return type 'void' declared here")],
    29: [(29, 'ensures false', "postcondition of 'bare' declared here"), (29, 'bare', "function 'bare' declared here")],
    30: [(30, 'ref i64', "expected type 'ref i64' declared here")],
}
ds = report('check','--related',causes,rc=1)['diagnostics']
assert [d['line'] for d in ds] == list(origins), ds
for d in ds:
    line = d['line']
    code = 'E0603' if line in [13,14,21,29] else 'E0602' if line in [16,19,25] else 'E0301'
    assert d['code'] == code, d
    path = decl if line in [15,16] else causes
    actual = []
    for s in d['related']:
        assert s['file'] == str(path)
        actual.append((s['line'], span(s, path.read_bytes()), s['label']))
    assert actual == origins[line], (d, actual, origins[line])
print('PASS E0301/E0602/E0603 origins, inherited contracts, cross-module and UTF-8 coordinates')
PY

gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
sed -E '/^define /s/ \{$/ sanitize_address {/' build/rayn2.ll >"$tmp/asan.ll"
clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
nm -u "$tmp/p.o" | grep -q __asan_report
gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$tmp/rayn2.asan"
export ASAN_OPTIONS=detect_leaks=0 RAYN_STD_PATH="$PWD/std" RAYN_RT_PATH="$PWD/build/rayn_rt.o" RAYN_WASM_RT_PATH="$PWD/build/rayn_rt_wasm.o"
cat >"$tmp/original" <<'RN'
fn main() {
    var n = 1
    let unused = "中文"
    println(i64_to_str(n))
    return
    let dead = 1
}
RN
parity() {
    expected=$1
    shift
    for compiler in build/rayn2 "$tmp/rayn2.asan"; do
        cp "$tmp/original" "$tmp/edit.rn"
        rc=0
        "$compiler" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
        cat "$tmp/err" >&2
        test "$rc" -eq "$expected"
        test ! -s "$tmp/err"
        "$tmp/validate" <"$tmp/out" >"$tmp/validated"
        cmp "$tmp/validated" "$tmp/out"
        if test "$compiler" = build/rayn2; then
            cp "$tmp/out" "$tmp/reference"
            cp "$tmp/edit.rn" "$tmp/result"
        else
            cmp "$tmp/reference" "$tmp/out"
            cmp "$tmp/result" "$tmp/edit.rn"
        fi
    done
}
for name in multi bad causes; do
    parity 1 check --format=json --related --suggest-edits "$tmp/$name.rn"
done
parity 0 fix --format=json --dry-run "$tmp/edit.rn"
cmp "$tmp/original" "$tmp/result"
parity 1 fix --format=json --check "$tmp/edit.rn"
cmp "$tmp/original" "$tmp/result"
parity 0 fix --format=json "$tmp/edit.rn"
build/rayn2 lint --deny-warnings "$tmp/edit.rn"
echo 'PASS ASan multi-error and fix byte parity'
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
comm -13 "$tmp/before" "$tmp/after" >"$tmp/new"
if test -s "$tmp/new"; then cat "$tmp/new" >&2; exit 1; fi
echo 'PASS no temporary directories left behind'
