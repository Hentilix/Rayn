#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"

printf '  \tfn  f( ){1 ;} // note  \r\n' >"$tmp/basic.rn"
printf 'fn f() { 1; } // note\n' >"$tmp/expected"
build/rayn2 fmt "$tmp/basic.rn" >"$tmp/out"
cmp "$tmp/expected" "$tmp/out"

build/rayn2 build tests/stage8a/validate.rn -o "$tmp/validate"
python3 - "$tmp" <<'PY'
import difflib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2')

def run(*args, status=0, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status, p
    return p

def text(*args, status=0, out=b'', err=b'', **env):
    p = run(*args, status=status, **env)
    assert (p.stdout, p.stderr) == (out, err), p

def response(cmd, *args, status=0, error=None):
    p = run(cmd, '--format=json', *args, status=status)
    assert not p.stderr and p.stdout.endswith(b'\n') and p.stdout.count(b'\n') == 1, p
    subprocess.run([sys.executable, '-m', 'json.tool'], input=p.stdout, stdout=subprocess.DEVNULL, check=True)
    v = subprocess.run([tmp / 'validate'], input=p.stdout, capture_output=True, check=True)
    assert not v.stderr and v.stdout == p.stdout, (p, v)
    obj = json.loads(p.stdout)
    assert obj['version'] == 1 and obj['command'] == cmd and obj['ok'] is (status == 0), obj
    if error:
        assert list(obj) == ['version', 'command', 'ok', 'diagnostics'], obj
        d, = obj['diagnostics']
        assert list(d) == ['severity', 'code', 'file', 'line', 'col', 'message', 'hint'], d
        assert d['code'] == error and d['severity'] == 'error' and d['message'] and d['hint'], d
        return d
    return obj

def report(path, *flags, changed, formatted=None, status=0):
    obj = response('fmt', path, *flags, status=status)
    expected = dict(version=1, command='fmt', ok=status == 0, file=str(path), changed=changed)
    if formatted is not None:
        expected['formatted'] = formatted.decode()
    expected['diagnostics'] = []
    assert list(obj) == list(expected) and obj == expected and obj['changed'] is changed, obj

def golden(src, expected):
    path = tmp / 'golden.rn'
    path.write_bytes(src)
    p = run('fmt', path, RAYN_STD_PATH='')
    assert not p.stderr and path.read_bytes() == src, p
    assert p.stdout == expected, ''.join(difflib.unified_diff(
        expected.decode().splitlines(True), p.stdout.decode().splitlines(True)))
    text('fmt', '--write', path)
    assert path.read_bytes() == expected
    text('fmt', path, '--check')

dirty = rb'''  // syntax
use a . b . { C,D }


pub soa struct P{x:i64,y:i64}
pub must struct Ticket{ }
enum E{Bad(i64),Good}
trait Eq{fn eq(self,o:ref Self)->bool}
impl Eq for A{fn eq(self,o:ref Self)->bool{true}}
impl Trait for Type[T:B1+B2]{}
effect Ask{abort fail();sync now()->i64;ctl ask(x:i64)->i64}
impl P{fn go(self . { mut x ,y }){self.x+=self.y}}
fn pick(a:ref T,b:ref T)->ref T of (a,b) throws E with Clock,Random
requires(a!=b)
ensures result>=0
{
 // keep // both
let v:Vec[soa P]=Vec.new()
let lanes=Simd[f64,4].load(v.x,0)
let s="a\"b\\c\n";let t="// literal"// note
let c=b'\n';let x=0x80;let y=1.5e-10
check !(x==0) else throw . Bad(- 1)
for i in 0 ..= n{f[T](i)}
for j in lo+1 .. hi{}
let ref= - 2;let z=ref- - ~ x/2
let q=f( (a
- b)+
c,
g(
1,
2
))
if ((a&&
b)){return - x}
else{g()?.x}
if a{f()}
else{g()}
if a{
}
else{}
let r=if a{1}
else{2}
match r{.Good=>1,.Bad(k)=> - k}
become pick(a,b)
}
test "sample" throws E with Clock,Random{
with sim (seed){handle{Ask.ask(0)}with{Ask.ask(x)=>resume(x)}}
}
test "sample" with{ }{ }
fn empty( ){ }
fn f(){1;}
'''
expected = rb'''// syntax
use a.b.{C, D}

pub soa struct P { x: i64, y: i64 }
pub must struct Ticket {}
enum E { Bad(i64), Good }
trait Eq { fn eq(self, o: ref Self) -> bool }
impl Eq for A { fn eq(self, o: ref Self) -> bool { true } }
impl Trait for Type[T: B1 + B2] {}
effect Ask { abort fail(); sync now() -> i64; ctl ask(x: i64) -> i64 }
impl P { fn go(self.{mut x, y}) { self.x += self.y } }
fn pick(a: ref T, b: ref T) -> ref T of(a, b) throws E with Clock, Random
    requires (a != b)
    ensures result >= 0
{
    // keep // both
    let v: Vec[soa P] = Vec.new()
    let lanes = Simd[f64, 4].load(v.x, 0)
    let s = "a\"b\\c\n"; let t = "// literal" // note
    let c = b'\n'; let x = 0x80; let y = 1.5e-10
    check !(x == 0) else throw .Bad(-1)
    for i in 0..=n { f[T](i) }
    for j in lo + 1..hi {}
    let ref = -2; let z = ref - -~x / 2
    let q = f((a
        - b) +
            c,
        g(
            1,
            2
    ))
    if ((a &&
            b)) { return -x }
        else { g()?.x }
    if a { f() }
    else { g() }
    if a {
    }
    else {}
    let r = if a { 1 }
        else { 2 }
    match r { .Good => 1, .Bad(k) => -k }
    become pick(a, b)
}
test "sample" throws E with Clock, Random {
    with sim(seed) { handle { Ask.ask(0) } with { Ask.ask(x) => resume(x) } }
}
test "sample" with {} {}
fn empty() {}
fn f() { 1; }
'''
golden(b'\r\n\t' + dirty.replace(b'\n', b' \t\r\n\t'), expected)
golden(b'''fn f(){b'x'.tag();1.tag();"s".len()}''',
       b'''fn f() { b'x' .tag(); 1 .tag(); "s" .len() }\n''')
golden(b'', b'')
golden(b'  \t\r\n\n', b'')
golden(b'// a\n\n\n// b', b'// a\n\n// b\n')
golden(b'use missing.mod.{X}\nfn f(){\nx=1// note\n}', b'use missing.mod.{X}\nfn f() {\n    x = 1 // note\n}\n')
print('PASS golden syntax, comments, CRLF, offline imports and duplicate tests')

special = tmp / 'space "雪"\\\n.rn'
raw = b'fn f( ) { println("a\\n") }// x'
canonical = b'fn f() { println("a\\n") } // x\n'
special.write_bytes(raw)
text('fmt', special, '--format=text', out=canonical)
report(special, changed=True, formatted=canonical)
text('fmt', '--check', special, status=1, err=f'{special}: not formatted\n'.encode())
report(special, '--check', changed=True, status=1)
assert special.read_bytes() == raw
link = tmp / 'link.rn'
link.symlink_to(special.name)
alias = tmp / 'alias.rn'
alias.symlink_to(link)
report(alias, '--write', changed=True)
assert alias.is_symlink() and link.is_symlink() and special.read_bytes() == canonical
stamp = special.stat().st_mtime_ns
report(special, '--write', changed=False)
assert special.stat().st_mtime_ns == stamp
report(special, changed=False, formatted=canonical)
special.write_bytes(raw)
special.chmod(0o444)
d = response('fmt', '--write', special, status=1, error='E0004')
assert d['file'] == str(special) and d['message'] == f'cannot write {special}'
text('fmt', special, '--write', status=1, err=f'cannot write {special}\n'.encode())
assert special.read_bytes() == raw
special.chmod(0o644)

invalid = [[], [special, special], ['-'], ['--write', '--check', special],
           ['--check', special, '--check'], [special, '--write', '--write']]
for option in ['--tier0', '--release', '--target=wasm32', '--', '--unknown']:
    invalid.append([special, option])
for option in ['-o', '--filter', '--seed', '--emit-llvm', '--emit-ir', '--emit-obj', '--target']:
    invalid.append([special, option, 'native'])
cases = [['fmt', *args] for args in invalid]
for cmd in ['build', 'check', 'run', 'test', 'outline']:
    for flag in ['--check', '--write']:
        cases.append([cmd, flag, special])
for args in cases:
    p = run(*args, status=2)
    assert not p.stdout and p.stderr.startswith(b'usage:') and b'rayn fmt ' in p.stderr, p
    response(*args, status=2, error='E0001')
assert special.read_bytes() == raw

loop = tmp / 'loop.rn'
loop.symlink_to(loop.name)
for path, status in [(tmp / 'missing.rn', 1), (tmp, 1), (loop, 2)]:
    d = response('fmt', '--write', path, status=status, error='E0002')
    p = run('fmt', '--write', path, status=status)
    assert not p.stdout and d['message'].encode() in p.stderr
assert loop.is_symlink() and not (tmp / 'missing.rn').exists()

bad = tmp / 'bad.rn'
for source, code in [(b'// \0', 'E0101'), (b'@', 'E0101'), (b'fn f(){ "x', 'E0102'),
                     (br'fn f(){"\z"}', 'E0102'), (b'fn f( {', 'E0201'), (b'use a.*', 'E0202')]:
    bad.write_bytes(source)
    d = response('fmt', '--write', bad, status=1, error=code)
    assert d['file'] == str(bad) and d['line'] == 1 and d['col'] > 0
    text('fmt', bad, '--write', status=1, err=f"{bad}:1:{d['col']}: error: {d['message']}\n".encode())
    assert bad.read_bytes() == source
print('PASS text, JSON round trips, CLI errors, symlinks and failed writes')

# Compare per-line lexemes independently, including // inside quoted literals.
lexeme = re.compile(rb'''"(?:\\.|[^"\\])*"|b'(?:\\.|[^'\\])*'|//.*|[a-zA-Z_]\w*|0[xX][a-zA-Z0-9]+|\d+(?:\.\d+)?(?:[Ee][+-]?\d+)?[a-zA-Z0-9]*|\.\.=?|[-!+/*%<>=]=|->|=>|&&|\|\||<<|>>|\S''')
def signature(src):
    return [lexeme.findall(line.rstrip()) for line in src.split(b'\n') if line.strip()]

text('fmt', '--check', 'compiler/fmt.rn')
for folder in ['compiler', 'std', 'bench']:
    dest = tmp / folder
    dest.mkdir()
    sources = sorted(Path(folder).glob('*.rn'))
    assert sources
    for src in sources:
        path = dest / src.name
        original = src.read_bytes()
        path.write_bytes(original)
        p = run('fmt', src, RAYN_STD_PATH='')
        assert not p.stderr and signature(original) == signature(p.stdout), src
        text('fmt', '--write', path)
        assert path.read_bytes() == p.stdout, src
        text('fmt', path, out=p.stdout)
        text('fmt', '--check', path)
        report(path, '--check', changed=False)
    print(f'PASS {len(sources)} {folder} sources, lexemes, comments and idempotence')

(tmp / 'empty.rn').write_bytes(b'')
(tmp / 'comment.rn').write_bytes(b'// only')
(tmp / 'deep.rn').write_bytes(b'fn deep(){\n' + b'{\n' * 128 + b'1\n' + b'}\n' * 129)
PY

export RAYN_STD_PATH="$tmp/std"
export RAYN_RT_PATH="$PWD/build/rayn_rt.o"
build/rayn2 build --release "$tmp/compiler/main.rn" -o "$tmp/rayn_fmt_bin"
cmp build/rayn2 "$tmp/rayn_fmt_bin"
echo "PASS byte-identical compiler after formatting"
"$tmp/rayn_fmt_bin" test tests/stage8a/pass/suite.rn >"$tmp/out"
grep -Fx 'test result: ok. 7 passed; 0 failed; 0 filtered' "$tmp/out"
for src in bench/*.rn "$tmp"/bench/*.rn; do "$tmp/rayn_fmt_bin" check "$src"; done
echo 'PASS formatted compiler, suite and benchmarks'

gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
instrument() {
    sed -E '/^define /s/ \{$/ sanitize_address {/' "$1" >"$tmp/asan.ll"
    clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
    nm -u "$tmp/p.o" | grep -q __asan_report
    gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$2"
}
failed=0
for src in tests/stage8b/pass/fmt_memory.rn tests/stage7b/owners.rn tests/stage8a/pass/suite.rn; do
    name=$(basename "$src" .rn)
    file="$tmp/$name.rn"
    sed 's/^/    /' "$src" >"$file"
    build/rayn2 fmt --write "$file"
    build/rayn2 fmt --check "$file"
    if test "$name" = suite; then
        build/rayn2 test --release --emit-ir "$tmp/$name.ll" "$file"
        : >"$tmp/expected"
    else
        build/rayn2 build --release --emit-ir "$tmp/$name.ll" "$file" -o "$tmp/$name"
        if test "$name" = owners; then echo owners; else echo 'fmt memory'; fi >"$tmp/expected"
    fi
    instrument "$tmp/$name.ll" "$tmp/$name.asan"
    rc=0
    ASAN_OPTIONS=detect_leaks=1 "$tmp/$name.asan" >"$tmp/out" 2>"$tmp/err" || rc=$?
    if test "$rc" = 0 && test ! -s "$tmp/err" && cmp "$tmp/expected" "$tmp/out"; then
        echo "PASS ASan + LSan detect_leaks=1 $name"
    else
        echo "FAIL ASan + LSan $name (exit $rc)" >&2
        cat "$tmp/out" "$tmp/err" >&2
        failed=1
    fi
done

# Compiler strings live until process exit. Check its accesses with ASan.
instrument build/rayn2.ll "$tmp/rayn2.asan"
export ASAN_OPTIONS=detect_leaks=0
for src in compiler/*.rn std/*.rn "$tmp"/deep.rn "$tmp"/empty.rn "$tmp"/comment.rn; do
    build/rayn2 fmt "$src" >"$tmp/expected"
    "$tmp/rayn2.asan" fmt "$src" >"$tmp/out"
    cmp "$tmp/expected" "$tmp/out"
done
rc=0
"$tmp/rayn2.asan" fmt "$tmp/bad.rn" >"$tmp/out" 2>"$tmp/err" || rc=$?
test "$rc" = 1
test ! -s "$tmp/out"
printf '%s:1:7: error: wildcard import forbidden\n' "$tmp/bad.rn" | cmp - "$tmp/err"
echo 'PASS formatter ASan, nested blocks, empty file, comments and syntax error'
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
comm -13 "$tmp/before" "$tmp/after" >"$tmp/new"
test ! -s "$tmp/new" || { cat "$tmp/new" >&2; exit 1; }
echo 'PASS no new temporary directories'
exit "$failed"
