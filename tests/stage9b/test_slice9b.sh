#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"
build/rayn2 build tests/stage8a/validate.rn -o "$tmp/validate"
cp tests/stage9b/*.rn "$tmp/"

# Exercise the actual private streaming implementation against SipHash128
# reference vectors with an empty message, a full word and a partial tail.
cp compiler/ast.rn compiler/diag.rn compiler/depgraph.rn "$tmp/"
cat >>"$tmp/depgraph.rn" <<'RN'
fn main() {
    for count in 0..=15 {
        var h = Sip.new()
        for i in 0..count { h.put(i) }
        let digest = h.finish()
        if count == 0 { assert(digest == "a3817f04ba25a8e66df67214c7550293", "empty") }
        if count == 8 { assert(digest == "3b62a9ba6258f5610f83e264f31497b4", "word") }
        if count == 15 { assert(digest == "5493e99933b0a8117e08ec0f97cfc3d9", "tail") }
    }
}
RN
build/rayn0 build "$tmp/depgraph.rn" -o "$tmp/sip"
"$tmp/sip"
build/rayn2 run --tier0 "$tmp/depgraph.rn"
build/rayn2 run --release "$tmp/depgraph.rn"
echo 'PASS SipHash-2-4-128 vectors across Stage 0, Tier 0 and LLVM'

python3 -u - "$tmp" <<'PY'
import json
import os
from pathlib import Path
import re
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()
main = tmp/'main.rn'
leaf = tmp/'leaf.rn'
cache = tmp/'snapshot'
wasm = '--target=wasm32'
backends = ['--tier0', '--release', wasm]
original = main.read_text()
names = re.findall(r'^test "([^"]+)"', original, re.M)

def run(*args, status=0, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status and not p.stderr, p
    return p.stdout

def validate(data):
    obj = json.loads(data)
    v = subprocess.run([tmp/'validate'], input=data, capture_output=True)
    assert v.returncode == 0 and not v.stderr and v.stdout == data.rstrip(b'\n') + b'\n', (v, data)
    return obj

def response(*args, **kw):
    return validate(run(*args, '--format=json', **kw))

def check_snapshot(path):
    raw = path.read_bytes()
    subprocess.run(['python3', '-m', 'json.tool'], input=raw, stdout=subprocess.DEVNULL, check=True)
    s = validate(raw)
    assert list(s) == ['version','entry','target','symbols','tests'] and s['version'] == 1
    for table in ['symbols','tests']:
        keys = [r[0] for r in s[table]]
        assert keys == sorted(set(keys))
        for row in s[table]:
            assert len(row) == (3 if table == 'symbols' else 4)
            for h in row[1:]:
                assert re.fullmatch('[0-9a-f]{32}', h) or (table == 'symbols' and not h)
    return s

def report(expected, *args, state='hit', filtered=0, failed=0, count=len(names), **env):
    r = response('test', main, '--affected', '--cache', cache, *args, status=int(failed>0), **env)
    keys = ['version','command','ok','file','target','seed']
    keys += [k for k in ['cases','shrink','max_shrinks','replay'] if k in r]
    assert list(r) == keys + ['affected','cache','cache_status','filter','total','passed','failed',
                              'filtered','skipped','tests','diagnostics'], r
    assert r['affected'] is True and r['cache'] == str(cache) and r['cache_status'] == state, r
    assert r['total'] == len(expected) == r['passed'] + r['failed'] and r['failed'] == failed, r
    assert r['filtered'] == filtered and r['total'] + filtered + r['skipped'] == count, r
    assert [t['name'] for t in r['tests']] == expected, r
    return r

for backend in backends:
    cache.unlink(missing_ok=True)
    report(names, backend, state='miss')
    s = check_snapshot(cache)
    assert s['entry'] == str(main) and s['target'] == ('wasm32' if backend == wasm else 'native')
    assert any('/std/str.rn::trim' in r[0] for r in s['symbols'])
    assert any('leaf.rn::core' in r[0] for r in s['symbols'])
    before = cache.stat().st_mtime_ns
    report([], backend, PATH='')
    assert before == cache.stat().st_mtime_ns
    print('PASS miss, snapshot validation and PATH-empty hit', backend)
report(names, state='reset')
report(names, wasm, state='reset')
report(names, state='reset')
baseline = cache.read_bytes()

def outline(path):
    return response('outline', path, '--hashes')

def hashes(obj):
    if isinstance(obj, list):
        for item in obj:
            yield from hashes(item)
    if isinstance(obj, dict):
        if 'sig_hash' in obj:
            yield obj['sig_hash'], obj.get('body_hash')
        for v in obj.values():
            yield from hashes(v)

before = outline(main)
for group in ['types','traits','effects','impls','functions','tests']:
    assert all('sig_hash' in d for d in before[group])
for d in before['functions'] + before['tests'] + [m for b in before['impls'] for m in b['methods']]:
    assert 'body_hash' in d
main.write_text('// shifted\n\n' + original.replace(' { ', '   {   '))
assert list(hashes(before)) == list(hashes(outline(main)))
report([], PATH='')
assert cache.read_bytes() == baseline
main.write_text(original)
assert re.search(rb'// L\d+ \[sig=[a-f0-9]{32} body=[a-f0-9]{32}\]', run('outline',main,'--hashes'))
assert b'[sig=' not in run('outline',main)
print('PASS position and whitespace independent signatures and bodies')

def edit(old, new, expected, path=main):
    src = path.read_text()
    assert src.count(old) == 1, old
    path.write_text(src.replace(old,new))
    report(expected, **({} if expected else {'PATH':''}))
    assert cache.read_bytes() != baseline
    path.write_text(src)
    cache.write_bytes(baseline)

old = leaf.read_text()
sig = outline(leaf)['functions'][0]
leaf.write_text(old.replace('{ x }', '{ 3 }'))
now = outline(leaf)['functions'][0]
assert now['sig_hash'] == sig['sig_hash'] and now['body_hash'] != sig['body_hash']
report(['chain'])
leaf.write_text(old)
cache.write_bytes(baseline)
leaf.write_text(old.replace('x > 0','x > 1'))
assert outline(leaf)['functions'][0]['sig_hash'] != sig['sig_hash']
leaf.write_text(old)
edit('x > 0','x > 1',['chain'],leaf)
edit('result > 0','result >= 0',['chain'],leaf)
edit('21','22',[],leaf)
edit('self.n + 1','self.n + 2',['show B'])
edit('x.show()', 'Show.show(x) + 1',['show A','show B'])
edit('fn show(self) -> i64 }','fn show(self) -> i64 with Clock }',['show A','show B'])
edit('struct A { n:', 'struct A { pub n:', ['show A'])
edit('self.{x}', 'self.{mut x}', ['method'])
edit('x: i64, y: i64','y: i64, x: i64',['method'])
edit('children: Vec[Tree]', 'pub children: Vec[Tree]', ['tree'])
for spec in ['soa struct Label { n: i64 }','must struct Label { n: i64 }']:
    edit('struct Label { n: i64 }',spec,['phantom'])
edit('End, Num(i64)','Num(i64), End',['enum','throws'])
edit('End, Num(i64)','End(u8), Num(i64)',['enum','throws'])
# Hold the caller and implementation body fixed while changing throws/with.
edit('fn message() -> str', 'fn message() -> str with Clock', ['text'])
edit('fn checked() -> i64 throws Item','fn checked() -> i64 throws Label',['throws'])
edit('return false','return !true',['cycle'])
edit('use mod_a', 'use mod_b',['binding'])
edit('hello world','hello  world',['text'])
edit("b'7' == b'7'", "b'8' == b'8'",['text'])
edit('sync ask(input: i64)', 'sync ask(value: i64)', ['effect'])
main.write_text(original.replace('sync ask(', 'ctl ask(').replace('=> 4','=> resume(4)'))
report(['effect'])
main.write_text(original + '\ntest "added" {}\n')
cache.write_bytes(baseline)
report(['added'], count=len(names)+1)
main.write_text(original)
cache.write_bytes(baseline)
# A local copy keeps the standard module identity fixed while editing its body.
std = tmp/'std'
std.mkdir()
library = std/'str.rn'
library.write_bytes(Path('std/str.rn').read_bytes())
report(['text'], RAYN_STD_PATH=str(std))
library.write_text(library.read_text().replace('trim_end(trim_start(s))','trim_start(s)'))
report(['text'], RAYN_STD_PATH=str(std))
cache.write_bytes(baseline)
edit('test "independent" {', 'test "independent" with Random {', ['independent'])
edit('assert(true, "pure")', 'assert(true, "updated")', ['independent'])
edit('struct Label { n: i64 }','struct Label { n: u8 }',['phantom'])
edit('struct Label { n: i64 }','struct Label { value: i64 }',['phantom'])
# Both targets stay reachable, only the binding inside get[T] changes.
rebind = tmp/'rebind.rn'
source = """use mod_a
use mod_b
use mod_a.{f}
fn get[T](x: T) -> i64 { f() }
test "binding" { assert(get(1) == mod_a.f() && mod_b.f() == 2, "changed") }
"""
rebind.write_text(source)
assert response('test',rebind,'--affected')['passed'] == 1
rebind.write_text(source.replace('mod_a.{f}','mod_b.{f}'))
assert response('test',rebind,'--affected',status=1)['failed'] == 1
print('PASS body firewall, types, traits, methods, recursion, effects, imports, literals and new tests')

# Both methods are already reachable. Only the resolved call in get[i64] changes.
for trait, value in [('One', 1), ('Two', 2)]:
    (tmp/(trait.lower()+'.rn')).write_text(f"""pub trait {trait} {{ fn value(self) -> i64 }}
impl {trait} for i64 {{ fn value(self) -> i64 {{ {value} }} }}
""")
dispatch = tmp/'dispatch.rn'
caller = tmp/'caller.rn'
caller.write_text("""use dispatch.{get}
use one.{One}
use two.{Two}
struct Local {}
impl Local { pub fn value(self) -> i64 { 3 } }
test "dispatch" { let x = 0; assert(get(x) == One.value(x) && Two.value(x) == 2, "changed") }
test "unrelated" { assert(get(Local {}) == 3, "local") }
""")
for backend in backends:
    dispatch.write_text('use one.{One}\npub fn get[T](x: T) -> i64 { x.value() }\n')
    snap = tmp/('dispatch'+backend)
    args = ('test', caller, backend, '--affected', '--cache', snap)
    assert response(*args)['passed'] == 2
    before = snap.read_bytes()
    dispatch.write_text(dispatch.read_text().replace('one.{One}', 'two.{Two}'))
    full = response('test',caller,backend,status=1)
    r = response(*args,status=1)
    assert r['cache_status'] == 'hit' and r['failed'] == 1 and r['skipped'] == 1, r
    assert r['tests'] == [full['tests'][0]] and snap.read_bytes() == before
    print('PASS generic trait dispatch rebinding', backend)

shadow = tmp/'shadow.rn'
shadow.write_text("""use mod_a.{f}
fn id[T](f: T) -> T { f }
fn local[T](x: T) -> T { let f = x; f }
test "shadow" { assert(id(1) == 1, "id") }
test "local" { assert(local(2) == 2, "local") }
""")
assert response('test',shadow,'--affected')['passed'] == 2
shadow.write_text(shadow.read_text().replace('mod_a','mod_b'))
r = response('test',shadow,'--affected',PATH='')
assert r['cache_status'] == 'hit' and r['total'] == 0 and r['skipped'] == 2, r
print('PASS shadowed imports in generic parameters and locals')

# Invalid bytes use JSON escapes. The UTF-8 spelling of ÿ stays literal.
odd = tmp/os.fsdecode(b'path\xfe.rn')
odd.write_text(r'''test "bad\xff" {}
test "badÿ" {}
test "中文🌱\x01\xe2\x82" {}
''')
snap = Path(str(odd)+'.rayn-cache')
args = ('test', odd, '--affected', '--format=json')
raw = run(*args)
r = json.loads(raw)
assert r['cache_status'] == 'miss' and r['passed'] == 3
saved = snap.read_bytes()
assert len(json.loads(saved)['tests']) == 3
for data in [raw, saved]:
    assert b'path\\u00fe.rn' in data and b'bad\\u00ff' in data and 'badÿ'.encode() in data
    assert '中文🌱'.encode() + b'\\u0001\\u00e2\\u0082' in data
r = json.loads(run(*args, PATH=''))
assert r['cache_status'] == 'hit' and r['total'] == 0 and r['skipped'] == 3
assert snap.read_bytes() == saved
odd.write_text(odd.read_text().replace(r'"bad\xff" {}',r'"bad\xff" { assert(true, "ok") }'))
r = json.loads(run(*args))
assert r['total'] == 1 and r['skipped'] == 2
print('PASS byte escapes and UTF-8 in paths and test names')

for damaged in [b'', baseline[:-1], baseline.replace(b'dead',b'de\xffd'), baseline+b'!', baseline.replace(b'"version":1',b'"version":2'),
                baseline.replace(str(main).encode(),b'no.rn',1),
                re.sub(b'"[0-9a-f]{32}"',b'"G' + b'1'*31 + b'"',baseline,count=1),
                baseline.replace(b'"chain"',b'"cha\\qin"'), baseline.replace(b'"cycle"',b'"chain"')]:
    assert damaged != baseline
    cache.write_bytes(damaged)
    report(names, state='reset')
    assert cache.read_bytes() == baseline

def stamp():
    return cache.stat().st_mtime_ns, cache.read_bytes()

readonly = tmp/'no-write'
empty_filters = [('--filter', ''), ('--filter=',)]
for args in empty_filters + [('--filter', 'chain'), ('--replay=v1:0:17',)]:
    assert response('test',main,'--affected','--cache',readonly,*args)['cache_status'] == 'miss'
    assert not readonly.exists()
before = stamp()
main.write_text(original.replace('self.n + 1','self.n + 2'))
for args in empty_filters:
    report(['show B'], *args)
    assert stamp() == before
print('PASS empty filters never create or overwrite snapshots')
report(['show B'], '--filter', 'show', filtered=len(names)-2)
report([], '--filter=chain', filtered=len(names)-1, PATH='')
assert stamp() == before
main.write_text(original.replace('limit() -> i64 { 1000 }','limit() -> i64 { 17 }'))
for args in [('--seed','0','--cases','32','--shrink'), ('--cases=32','--max-shrinks=128')]:
    r = report(['random'], *args, failed=1)
    t, = r['tests']
    assert t['replay'] == 'v1:0:17' and t['stdout'] == '17\n' and t['shrink_steps'] > 0, t
    assert stamp() == before
replay = ('--replay', t['replay'])
r = report(['random'], '--filter=random', *replay, filtered=len(names)-1, failed=1)
assert r['tests'][0]['stdout'] == '17\n' and stamp() == before
main.write_text(original.replace('limit() -> i64 { 1000 }','limit() -> i64 { 999 }'))
report(['random'], *replay)
assert stamp() == before
main.write_text(original)
report([], *replay, PATH='')
for flag in ['--emit-ir','--emit-llvm']:
    ir = tmp/'empty.ll'
    report([], flag, ir)
    assert ir.read_text().startswith('source_filename = "rayn"') and 'define i32 @main(' in ir.read_text()
    ir.unlink()
assert run('test',main,'--affected','--cache='+str(cache),PATH='').decode() == (
    f'running 0 tests from {main} (target=native, seed=0, affected=hit)\n\n'
    f'test result: ok. 0 passed; 0 failed; 0 filtered; {len(names)} skipped\n')
print('PASS cache reset, failed/filtered/replayed baselines, shrinking, empty harness and text')

special = tmp/'@a "quoted" \t\n\' $(exit 1).rn'
special.write_bytes(Path('tests/stage8a/pass/sim.rn').read_bytes())
default = Path(str(special)+'.rayn-cache')
first = response('test',special,'--affected')
assert first['cache'] == str(default) and first['cache_status'] == 'miss'
assert check_snapshot(default)['tests'][0][0] == 'both "sim"\n'
assert response('test',special,'--affected',PATH='')['skipped'] == 3
plain = response('test',special)
assert list(plain) == ['version','command','ok','file','target','seed','filter','total','passed',
                       'failed','filtered','tests','diagnostics']
assert plain['tests'] == first['tests']
assert run('test',special,'--affected','--cache',tmp/'text.cache').replace(
    b', affected=miss',b'').replace(b'; 0 skipped',b'') == run('test',special)
print('PASS default path, escaped strings and unchanged plain test format')

def error(code, *args):
    r = response(*args, status=2 if code in ('E0001','E0002') else 1)
    assert r['diagnostics'][0]['code'] == code, r

for cmd, flags in [('check',['--affected']),('outline',['--cache',cache]),('test',['--hashes']),
                   ('outline',['--hashes','--hashes']),('test',['--affected','--affected']),
                   ('test',['--cache',cache]),('test',['--affected','--cache',cache,'--cache=x']),
                   ('test',['--affected','--cache','']),('test',['--affected','--cache=']),
                   ('test',['--affected','--cache']),('test',['--affected','--cache',cache,'--emit-ir',cache])]:
    error('E0001',cmd,main,*flags)
loop = tmp/'loop'
loop.symlink_to(loop)
alias = tmp/'alias'
alias.symlink_to(leaf)
hard = tmp/'hard'
os.link(main,hard)
for path,code in [(loop,'E0002'),(hard,'E0003'),(main,'E0003'),(alias,'E0003'),(leaf,'E0003'),
                  ('build/rayn_rt.o','E0003'),('build/rayn_rt_wasm.o','E0003'),(tmp,'E0004'),(tmp/'missing/file','E0004')]:
    error(code,'test',main,'--affected','--cache',path)
error('E0003','test',main,wasm,'--affected','--cache','build/rayn_rt_wasm.o')
for code,src in [('E0301','test "bad" { let x: i64 = true }'),
                 ('E0405','must struct Ticket { id: i64 }\ntest "bad" { let t = Ticket { id: 2 } }'),
                 ('E0602','fn need(x: i64) requires x > 0 {}\ntest "bad" { need(0) }'),
                 ('E0501','test "bad" { let _ = Random.next_i64() }')]:
    main.write_text(original+'\n'+src+'\n')
    error(code,'test',main,'--affected','--cache',cache,'--filter=independent')
    assert stamp() == before
main.write_text(original)
print('PASS CLI and output guards, type, ownership, proof and effect diagnostics')
PY

gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
sed -E '/^define /s/ \{$/ sanitize_address {/' build/rayn2.ll >"$tmp/asan.ll"
clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
nm -u "$tmp/p.o" | grep -q __asan_report
gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$tmp/rayn2.asan"
export ASAN_OPTIONS=detect_leaks=0 RAYN_STD_PATH="$PWD/std" RAYN_RT_PATH="$PWD/build/rayn_rt.o" RAYN_WASM_RT_PATH="$PWD/build/rayn_rt_wasm.o"
for backend in --tier0 --release --target=wasm32; do
    set -- test "$backend" --affected --cache "$tmp/asan.cache" --format=json tests/stage8a/pass/suite.rn
    for bin in build/rayn2 "$tmp/rayn2.asan"; do
        rm -f "$tmp/asan.cache"
        name=${bin##*/}
        "$bin" "$@" >"$tmp/$name.miss"
        PATH='' "$bin" "$@" >"$tmp/$name.hit"
        cp "$tmp/asan.cache" "$tmp/$name.cache"
    done
    for suffix in miss hit cache; do cmp "$tmp/rayn2.$suffix" "$tmp/rayn2.asan.$suffix"; done
    echo "PASS compiler ASan $backend snapshot and miss/hit output"
done
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
comm -13 "$tmp/before" "$tmp/after" >"$tmp/new"
if test -s "$tmp/new"; then cat "$tmp/new" >&2; exit 1; fi
echo 'PASS no new temporary directories'
