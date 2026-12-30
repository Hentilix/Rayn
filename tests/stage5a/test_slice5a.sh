#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH
python3 - <<'PY'
import json
import os
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

compiler = 'build/rayn2'
tmp = TemporaryDirectory()
root = Path(tmp.name)
validator = root / 'validate'
source = root / 'validate.rn'
source.write_text('''
use std.json.{parse, as_bool, as_i64, as_str, stringify, JsonErr}

fn verify() throws JsonErr {
    let v = parse(read_stdin())?
    match v {
        .Object(o) => {
            assert(as_i64(o.get("version")?)? == 1, "version")
            let cmd = as_str(o.get("command")?)?
            assert(cmd == args_get(1), "command")
            let ok = as_bool(o.get("ok")?)?
            assert(ok == (args_get(2) == "0"), "ok")
            if ok {
                assert(as_str(o.get("file")?)? == args_get(3), "input")
                assert(stringify(o.get("diagnostics")?) == "[]", "diagnostics")
                if cmd == "outline" && args_get(3) == "std/json.rn" {
                    assert(stringify(o.get("functions")?) != "[]", "functions")
                }
            } else {
                assert(stringify(o.get("diagnostics")?) != "[]", "missing diagnostic")
            }
        }
        _ => panic("expected object")
    }
    println(stringify(v))
}

fn main() {
    handle { verify()? } with { throw(e: JsonErr) => panic("invalid response") }
}
''')
run([compiler, 'build', source, '-o', validator], check=True)

def invoke(args, status=0, **env):
    proc = run([compiler, *args], capture_output=True, env={**os.environ, **env})
    assert proc.returncode == status and not proc.stderr, (args, proc)
    return proc.stdout

def response(args, status=0, file='', **env):
    raw = invoke(args, status, **env)
    assert raw.endswith(b'\n') and raw.count(b'\n') == 1, raw
    run(['python3', '-m', 'json.tool'], input=raw, capture_output=True, check=True)
    cmd = args[0]
    checked = run([validator, cmd, str(status), file], input=raw, capture_output=True)
    assert checked.returncode == 0 and not checked.stderr and checked.stdout == raw, (args, checked)
    obj = json.loads(raw)
    assert obj['version'] == 1 and obj['command'] == cmd and obj['ok'] is (status == 0)
    if not status:
        assert obj['file'] == str(file) and obj['diagnostics'] == []
    return obj

def error(args, code, message, file='', line=0, col=0, status=1, **env):
    obj = response(args, status, **env)
    d, = obj['diagnostics']
    assert isinstance(d['hint'], str) and d['hint']
    assert d == dict(severity='error', code=code, message=message, file=str(file),
                     line=line, col=col, hint=d['hint']), (args, d)

fmt = '--format=json'
src = root / 'main.rn'
src.write_text('fn main() -> i64 { println(args_get(1)); 23 }\n')
out = root / 'program'
for args in (['check', fmt, src], ['check', src, fmt]):
    response(args, file=src)
assert invoke(['check', '--format=text', src]) == b''
assert response(['build', src, '-o', fmt, out], file=src)['output'] == str(out)
assert invoke(['--format=text', 'check', src]) == b''
for tier in ('--tier0', '--release'):
    obj = response(['build', src, '-o', out, tier, fmt], file=src)
    assert obj['output'] == str(out)
    prog = run([out, 'ok'], capture_output=True)
    assert (prog.returncode, prog.stdout, prog.stderr) == (23, b'ok\n', b'')
    assert invoke(['run', tier, fmt, src, '--', fmt], 23) == b'--format=json\n'
    assert invoke(['run', tier, src, '--', fmt], 23) == b'--format=json\n'
    error(['build', fmt, src, tier, '-o', out], 'E0005', 'linker failed', src, PATH='')
error(['run', fmt, src], 'E0005', 'linker failed', src, RAYN_RT_PATH=str(root/'missing.o'))
for args in (['check', fmt], ['check', fmt, '--format=text', src], ['check', fmt, src, fmt],
             ['check', '--format=xml', src, fmt], ['outline', fmt, '--tier0', src],
             ['build', src, fmt], ['build', src, '-o', out, '--emit-obj', out, fmt],
             ['build', src, '--release', '--tier0', fmt], ['unknown', src, fmt]):
    error(args, 'E0001', 'invalid command or arguments', status=2)
for args in (['check', '--format=xml', src], ['run', '--', fmt]):
    proc = run([compiler, *args], capture_output=True)
    assert proc.returncode == 2 and not proc.stdout and proc.stderr.startswith(b'usage:')
missing = root / 'missing'
error(['check', fmt, missing], 'E0002', 'No such file or directory', missing, 1, 1)
error(['check', root, fmt], 'E0002', 'Is a directory', root, 1, 1)
error(['build', src, fmt, '-o', src], 'E0003', 'output would overwrite input', src, 1, 4)
loop = root / 'loop'
loop.symlink_to(loop)
error(['build', src, fmt, '-o', loop], 'E0002', 'cannot resolve symbolic link: '+str(loop), loop, status=2)
artifact = missing / 'a.o'
error(['build', src, '-o', out, '--emit-obj', artifact, fmt], 'E0004', 'cannot write '+str(artifact), artifact)
print('PASS CLI, files, build/run, real linker failures and argument forwarding')

for stage, name, code, line, col, message in [
    ('0', 'syntax_error', 'E0201', 2, 10, 'expected identifier'),
    ('0', 'type_mismatch', 'E0301', 2, 25, 'type mismatch: expected i64, got bool'),
    ('0', 'duplicate_import', 'E0303', 3, 14, 'duplicate import'),
    ('0', 'private_field', 'E0304', 3, 32, "private member 'x'"),
    ('0', 'recursive_struct', 'E0305', 2, 8, "recursive value type 'A'"),
    ('0', 'break_outside_loop', 'E0306', 2, 13, 'break outside loop'),
    ('0', 'immutable_assign', 'E0401', 2, 24, 'immutable or non-addressable target'),
    ('0', 'missing_mut_call', 'E0401', 3, 26, 'expected mut argument'),
    ('3a', 'ref_mut_while_borrowed', 'E0402', 5, 7, 'target is still borrowed by r'),
    ('3a', 'ref_ambiguous_of', 'E0403', 2, 4, "ambiguous provenance: specify 'of(...)'"),
    ('3a', 'split_unprojected_field', 'E0404', 3, 42, 'access outside receiver projection'),
    ('3a', 'must_unconsumed_end', 'E0405', 6, 11, 'unconsumed must f'),
    ('3b', 'missing_try_qmark', 'E0501', 3, 23, 'throwing call requires ?'),
    ('3b', 'unhandled_random', 'E0501', 2, 28, 'unhandled effect Random'),
    ('3b', 'ref_in_ctl_op', 'E0502', 2, 16, 'ref in effect result'),
    ('3b', 'incomplete_handler', 'E0503', 2, 43, 'incomplete handler for Clock'),
    ('3b', 'resume_double_seq', 'E0503', 3, 64, 'resume called more than once'),
    ('3c', 'purity', 'E0601', 2, 38, 'impure expression in contract'),
    ('3c', 'index', 'E0602', 3, 31, 'precondition not proved'),
    ('3c', 'return', 'E0603', 2, 61, 'postcondition not proved'),
]:
    file = f'tests/stage{stage}/fail/{name}.rn'
    error(['check', fmt, file], code, message, file, line, col)
    if name == 'type_mismatch':
        error(['run', file, fmt], code, message, file, line, col)
        text = run([compiler, 'check', '--format=text', file], capture_output=True)
        assert text.returncode == 1 and not text.stdout
        assert text.stderr == f'{file}:{line}:{col}: error: {message}\n'.encode()
    if name == 'syntax_error':
        error(['outline', fmt, file], code, message, file, line, col)

cycle = 'tests/stage0/fail/cyclic_use_a.rn'
error(['check', cycle, fmt], 'E0203', 'cyclic use of '+cycle, 'tests/stage0/fail/cyclic_use_b.rn', 2, 5)
std = 'tests/stage4b/fail/missing_root.rn'
error(['check', fmt, std], 'E0002', 'cannot locate std library', std, 2, 5, RAYN_STD_PATH='')
odd = root / '引号"\\\t\b\f\r\n\x01\x1f.rn'
odd.write_bytes(src.read_bytes())
response(['check', fmt, odd], file=odd)
response(['outline', fmt, odd], file=odd)
for data, code, line, col, msg in [
    (b'// a\n  @', 'E0101', 2, 3, 'unexpected character'),
    (b'\n// \x00', 'E0101', 2, 4, 'NUL in source'),
    (b'\n "abc', 'E0102', 2, 2, 'unterminated literal'),
    (br'"\xgg"', 'E0102', 1, 1, 'expected hex digit'),
    (br'"\x1"', 'E0102', 1, 1, 'short hex escape'),
    (br'"\z"', 'E0102', 1, 1, 'unknown escape'),
    (b"b'xx'", 'E0102', 1, 1, 'expected one byte'),
    (b'fn main { }', 'E0201', 1, 9, "expected '('"),
    (b'use std.*', 'E0202', 1, 9, 'wildcard import forbidden'),
    (b'fn main() { let x = 1 + true }', 'E0301', 1, 25, 'type mismatch: expected i64, got bool'),
    (b'fn main() { foo() }', 'E0302', 1, 13, "unknown function 'foo'"),
    (b'fn foo() {}\nfn foo() {}\nfn main() {}', 'E0303', 2, 4, "duplicate 'foo'"),
    (b'fn f() {}', 'E0302', 1, 1, 'expected fn main() or fn main() -> i64'),
]:
    odd.write_bytes(data)
    error(['check', odd, fmt], code, msg, odd, line, col)
print('PASS diagnostics E0101-E0603, source locations, escaping, Python and Rayn round trips')

def named(items, name):
    item, = [x for x in items if x['name'] == name]
    return item

groups = ['imports', 'types', 'effects', 'functions', 'impls']
def outline(file):
    env = dict(RAYN_STD_PATH='')
    obj = response(['outline', fmt, file], file=file, **env)
    text = invoke(['outline', file], **env).decode()
    assert text == invoke(['outline', file, '--format=text'], **env).decode()
    assert text.startswith(f'// outline: {file}\n')
    source = Path(file).read_text().splitlines()
    for group in groups:
        for item in obj[group]:
            for row in [item, *item.get('methods', [])]:
                start, end = row['line'], row['end_line']
                assert 1 <= start <= end <= len(source)
                name = row.get('name') or row.get('target') or row['path']
                assert name in source[start-1], row
                if group != 'imports':
                    assert source[end-1].rstrip().endswith('}'), row
                suffix = f' // L{start}' + (f'-L{end}' if start != end else '')
                assert any(name in s and s.endswith(suffix) for s in text.splitlines()), row
    for body in ('SplitMix64', 'var depth =', 'while size >', 'depth_limit(n)',
                 'cursor.value(0)', 'Random.next_i64()', 'let argc =', 'body_sentinel'):
        assert body not in text and body not in json.dumps(obj)
    return obj, text

strings, _ = outline('std/str.rn')
assert named(strings['functions'], 'slice')['throws'] == 'StrErr'
sort, _ = outline('std/sort.rn')
assert sort['imports'] == [dict(path='std.str', alias='str', items=['cmp'], line=1, end_line=1), dict(path='std.cmp', alias='cmp', items=['Ord'], line=2, end_line=2)]
insert = named(sort['functions'], 'insert_i64')
assert insert['requires'] == ['lo >= 0 && lo <= hi && hi <= v.len()']
assert (insert['line'], insert['end_line']) == (24, 35)
assert insert['params'][0] == {'name':'v', 'mut':True, 'take':False, 'type':'Vec[i64]'}
maps, _ = outline('std/map.rn')
assert named(maps['impls'][0]['methods'], 'new_random')['effects'] == ['Random']
lib, text = outline('std/json.rn')
assert lib['imports'] == [
    dict(path='std.str', alias='str', items=['is_ascii_space','parse_i64'], line=1, end_line=1),
    dict(path='std.map', alias='map', items=['StrMap'], line=2, end_line=2)]
obj = named(lib['types'], 'JsonObject')
assert obj['pub'] and obj['kind'] == 'struct'
assert obj['fields'][1] == {'name':'values', 'type':'Vec[Json]', 'pub':False}
assert named(named(lib['types'], 'Json')['variants'], 'Array')['payload'] == ['Vec[Json]']
methods = lib['impls'][0]['methods']
assert named(methods, 'new')['receiver'] == ''
assert named(methods, 'get')['receiver'] == 'self.{values, index}'
assert named(methods, 'set')['receiver'] == 'mut self'
assert 'pub fn get(self.{values, index}, key: str) -> ref Json throws JsonErr // L22-L26' in text
parse = named(lib['functions'], 'parse')
assert (parse['throws'], parse['line'], parse['end_line']) == ('JsonErr', 249, 255)
main, _ = outline('compiler/main.rn')
assert named(main['functions'], 'main')['ret'] == 'i64'
print('PASS std and compiler outlines without std resolution')

fixture = root / 'all.rn'
fixture.write_text(r'''use missing.sub.{
    A, B
}
pub soa struct Row { pub x: i64, y: mod.T }
pub must struct Ticket { id: i64 }
pub enum Item { Empty, Pair(i64, str) }
pub effect Log {
    abort stop()
    sync info(msg: str)
    ctl ask() -> i64
}
impl Row {
    pub fn read(self) -> i64 { self.x }
    fn consume(take self) {}
    fn project(self.{mut x, y}, take t: Ticket) {}
}
pub fn pick(a: ref T, b: ref T, s: str, v: Vec[soa Row], lanes: Simd[i64, 4]) -> ref T of(a, b) throws mod.Err with Log, Clock
    requires s != "a\"b\\c\n"
    requires !(v[0].x < 2) && f((1 + 2) * 3, b'\n') != 4
    ensures result.x >= 5 - (2 - 1) {
    let body_sentinel = 0
    a
}
''')
all_items, text = outline(fixture)
assert all_items['imports'] == [dict(path='missing.sub', alias='sub', items=['A','B'], line=1, end_line=3)]
row, ticket, enum = all_items['types']
assert row['soa'] and not row['must'] and ticket['must'] and not ticket['soa']
assert row['fields'] == [{'name':'x','type':'i64','pub':True}, {'name':'y','type':'mod.T','pub':False}]
assert enum['variants'] == [dict(name='Empty',payload=[]),dict(name='Pair',payload=['i64','str'])]
effect, = all_items['effects']
assert effect == {'pub':True, 'name':'Log', 'line':7, 'end_line':11, 'ops':[
    dict(kind='abort',name='stop',params=[],ret='void'),
    dict(kind='sync',name='info',params=[{'name':'msg','type':'str'}],ret='void'),
    dict(kind='ctl',name='ask',params=[],ret='i64')]}
methods = all_items['impls'][0]['methods']
assert [m['receiver'] for m in methods] == ['self','take self','self.{mut x, y}']
assert methods[2]['params'] == [{'name':'t','type':'Ticket','take':True,'mut':False}]
fn, = all_items['functions']
assert fn['pub'] and fn['receiver'] == '' and fn['ret'] == 'ref T' and fn['provenance'] == ['a','b']
assert fn['throws'] == 'mod.Err' and fn['effects'] == ['Log','Clock']
assert [p['type'] for p in fn['params']] == ['ref T','ref T','str','Vec[soa Row]','Simd[i64, 4]']
assert fn['requires'] == [r's != "a\"b\\c\n"', r"!(v[0].x < 2) && f((1 + 2) * 3, b'\n') != 4"]
assert fn['ensures'] == ['result.x >= 5 - (2 - 1)']
assert '-> ref T of(a, b) throws mod.Err with Log, Clock requires ' + fn['requires'][0] in text
assert text.index('use missing.sub') < text.index('pub soa struct') < text.index('pub must struct') < text.index('pub enum') < text.index('pub effect') < text.index('impl Row') < text.index('pub fn pick')
fixture.write_text('')
empty, text = outline(fixture)
assert all(empty[k] == [] for k in groups) and text == f'// outline: {fixture}\n'
print('PASS single module, declarations, receivers, contracts, literal escapes and empty outline')
PY
