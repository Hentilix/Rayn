#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"

cat >"$tmp/static.rn" <<'RN'
use std.option.{Option}
use std.result.{Result}

struct Data { a: i64, b: f64, c: bool, d: str, e: u8 }
struct Access { pub a: bool, pub(read) b: bool, c: bool }
enum Color { Red, Green, Blue }
enum Event { Ping, Code(i64), Pair(i64, str) }
enum EmptyEnum {}

fn dispatch(x: ref Data) -> i64 {
    var n = 0
    comptime for f in Type.fields[Data]() {
        comptime if f.type_name == "i64" { n += i64_to_str(x.(f)).len() }
        else if f.type_name == "f64" { n += x.(f).to_bits() }
        else comptime if f.type_name == "bool" { n += if !x.(f) { 10 } else { 0 } }
        else if f.type_name == "str" { n += x.(f).len() }
        else if f.type_name == "u8" { n += i64.from(x.(f)) }
        else { println("dead dispatch"); impossible() }
    }
    n
}

fn first() -> bool { even(4) }
fn pick[T]() -> i64 {
    comptime if !Type.is_struct[T]() { 7 }
    else if Type.field_count[T]() > 0 { 9 }
    else { 11 }
}

fn early() -> i64 {
    comptime if false { impossible() }
    comptime if true { return 1 }
}

fn jump() -> i64 {
    comptime if true { become early() } else { impossible() }
}

fn lookup[T](name: str) -> T {
    comptime for v in Type.variants[T]() {
        if v.name == name { return T.(v) }
    }
    panic("unknown")
}

fn main() {
    let x = Data { a: 29, b: 0.0, c: false, d: "foo", e: b'a' }
    assert(dispatch(x) == 112, "dispatch")
    let value = comptime if first() && generic[i64]() { 42 } else if missing() { "bad" }
    comptime if true { assert(value == 42, "chosen") } else { println("dead body marker") }
    let head: i64 = comptime if true { 1 } else if false { 2 } else if false { 3 }
    let middle: i64 = comptime if false { 1 } else if true { 2 } else if false { 3 }
    let last: i64 = comptime if false { 1 } else if false { 2 } else if true { 3 }
    let explicit: i64 = comptime if false { 1 } else comptime if true { 2 }
    assert(head == 1 && middle == 2 && last == 3 && explicit == 2, "no final else")
    comptime if false { missing() } else if false { missing() }
    let other = comptime if false { 42 } else { "ok" }
    assert(value == 42 && other == "ok", "heterogeneous")
    let nested = comptime {
        comptime if comptime { true } {
            comptime if Type.size[i64]() == 8 { 4 } else { missing() }
        } else { missing() }
    }
    assert(nested == 4 && jump() == 1, "control")
    var i = 0
    while i < 5 {
        i += 1
        if i < 3 { comptime if true { continue } }
        comptime if true { break }
    }
    assert(i == 3, "loop")
    assert(pick[i64]() == 7 && pick[Data]() == 9, "short circuit")
    comptime if Type.is_vec[Vec[bool]]() && Type.is_enum[Color]() && Type.variant_count[Color]() == 3 {
        assert(lookup[Color]("Green") == .Green, "generic")
    } else { missing() }
    comptime for v in Type.variants[Color]() {
        assert(Color.(v) == lookup[Color](v.name), "color")
    }
    let meta = comptime {
        var names = ""
        comptime for v in Type.variants[Event]() {
            names += i64_to_str(v.index) + v.name + ":" + i64_to_str(v.payload_count) + ":" + v.payload_type_name + ";"
        }
        names
    }
    println(meta)
    comptime for v in Type.variants[Event]() {
        comptime if !v.has_payload { assert(Event.(v) == .Ping, "event") }
        else { assert(v.index > 0, "payload") }
    }
    comptime for v in Type.variants[Option[i64]]() {
        comptime if v.has_payload { assert(v.payload_type_name == "i64", "some") }
        else { assert(Option[i64].(v) == .None, "none") }
    }
    comptime for v in Type.variants[Result[i64, str]]() {
        assert(v.payload_type_name == (if v.index == 0 { "i64" } else { "str" }), "result")
    }
    assert(Type.variant_count[EmptyEnum]() == 0, "empty")
    comptime for v in Type.variants[EmptyEnum]() { missing() }
    comptime for f in Type.fields[Access]() {
        comptime if helper[bool]() && f.index == 1 { assert(f.is_pub_read, "read") }
        assert(f.is_pub == (f.index < 2) && f.is_pub_read == (f.index == 1), "visibility")
    }
    let z = Type.zero[Data]()
    assert(z.a == 0 && z.b.to_bits() == 0 && !z.c && z.d.len() == 0 && i64.from(z.e) == 0, "zero")
    assert(Type.zero[str]() == "" && Type.zero[Color]() == .Red, "zero scalar")
    let r = Type.zero[Result[i64, str]]()
    match r { .Ok(n) => assert(n == 0, "payload"), .Err(e) => panic(e) }
}

fn even(n: i64) -> bool { if n == 0 { true } else { odd(n - 1) } }
fn odd(n: i64) -> bool { if n == 0 { false } else { even(n - 1) } }
fn generic[T]() -> bool { Type.name[T]() == "i64" }
fn helper[T]() -> bool { let f = Type.name[T](); f == "bool" }
RN

cat >"$tmp/zero.rn" <<'RN'
struct HasStr { pub s: str }
enum E { First(str), Second(i64) }
enum Multi { First(u8, HasStr, E, str), Other }
struct Nested { n: i64, e: Multi, last: HasStr }

fn check_empty(s: str) {
    assert(s.len() == 0, "length")
    assert(!file_exists(s), "empty path")
    assert(!has_env(s), "empty key")
    assert(get_env(s) == "", "empty environment value")
}

fn check_enum(e: E) {
    match e { .First(s) => check_empty(s), .Second(n) => panic("tag") }
}

fn main() {
    check_empty(Type.zero[str]())
    check_empty(Type.zero[HasStr]().s)
    check_enum(Type.zero[E]())
    let z = Type.zero[Nested]()
    assert(z.n == 0, "zero")
    match z.e {
        .First(tag, a, b, c) => {
            assert(i64.from(tag) == 0, "byte")
            check_empty(a.s)
            check_enum(b)
            check_empty(c)
        }
        .Other => panic("nested tag")
    }
    check_empty(z.last.s)
    println("zero ok")
}
RN

# Instrument the C boundary where null pointers violate libc's nonnull contract.
gcc -O1 -fsanitize=undefined -fno-sanitize-recover=undefined -c runtime/rayn_rt.c -o "$tmp/ubsan_rt.o"
build/rayn2 build --tier0 "$tmp/zero.rn" --emit-obj "$tmp/tier.o" -o "$tmp/tier"
build/rayn2 build --release "$tmp/zero.rn" --emit-ir "$tmp/zero.ll" -o "$tmp/llvm"
clang -O2 -c "$tmp/zero.ll" -o "$tmp/llvm.o"
for backend in tier llvm; do
    gcc -no-pie -fsanitize=undefined "$tmp/ubsan_rt.o" "$tmp/$backend.o" -lm -o "$tmp/zero_ubsan"
    "$tmp/zero_ubsan" >"$tmp/zero.out"
    printf 'zero ok\n' >"$tmp/zero.expected"
    cmp "$tmp/zero.expected" "$tmp/zero.out"
done
echo "Type.zero string pointers OK (Tier 0 / Release + UBSan)"

cat >"$tmp/roundtrip.rn" <<'RN'
use std.json.{to_json, from_json, from_json_value, write_json, parse, stringify, JsonErr}
use std.option.{Option}

pub enum Role { Reader, Admin }
struct User { pub id: i64, pub name: str, pub role: Role }
struct Pair[A, B] { pub left: A, pub right: B }
copy struct Point { pub x: i64, pub y: i64 }
struct Empty {}
struct ReadOnly { pub(read) version: i64 }

struct Record {
    pub id: i64,
    pub byte: u8,
    pub active: bool,
    pub pair: Pair[Point, Empty],
    pub names: Vec[str],
    pub users: Vec[User],
    pub groups: Vec[Vec[i64]],
    pub note: Option[str],
    pub owner: Option[User]
}

fn roundtrip() throws JsonErr {
    let user = User { id: 7, name: "沈阳😀", role: .Admin }
    var names = Vec[str].new()
    names.push("a\"b\\c\n中文😀")
    names.push("\0\x1f\x08\x0c\r\t")
    var users = Vec[User].new()
    users.push(user)
    var row = Vec[i64].new()
    row.push(-9223372036854775808)
    row.push(9223372036854775807)
    var groups = Vec[Vec[i64]].new()
    groups.push(row)
    groups.push(Vec[i64].new())
    let pair = Pair[Point, Empty] { left: Point { x: -2, y: 8 }, right: Empty {} }
    let r = Record { id: -100, byte: u8.truncate(255), active: true, pair: pair, names: names,
        users: users, groups: groups, note: .Some("ok"), owner: .Some(user) }
    let raw = to_json(r)
    var buf = Vec[u8].new()
    write_json(mut buf, r)
    assert(str_from_bytes(buf) == raw, "writer")
    let parsed = parse(raw)?
    assert(stringify(parsed) == raw, "std.json")
    let decoded = from_json[Record](raw)?
    assert(to_json(decoded) == raw, "record")
    assert(to_json(from_json_value[Record](parsed)?) == raw, "from value")
    println(raw)
    let absent = from_json[Pair[Option[str], Option[User]]]("{}")?
    let nulls = from_json[Pair[Option[str], Option[User]]]("{\"left\":null,\"right\":null}")?
    assert(absent.left == .None && absent.right == .None, "absent")
    assert(nulls.left == .None && nulls.right == .None, "null")
    println(to_json(absent))
    println(to_json(ReadOnly { version: 12 }))
}

fn error[T](s: str) -> str {
    handle { let _ = from_json[T](s)?; "accepted" } with {
        throw(e: JsonErr) => match e {
            .MissingKey => "missing", .TypeMismatch => "type", .UnexpectedEof => "eof",
            .InvalidNumber(i) => "number", _ => "other"
        }
    }
}

fn main() {
    handle { roundtrip()? } with { throw(_) => panic("roundtrip") }
    assert(error[User]("{}") == "missing", "required")
    assert(error[bool]("1") == "type", "bool")
    assert(error[u8]("-1") == "type" && error[u8]("256") == "type", "byte")
    assert(error[Role]("\"Guest\"") == "type", "role")
    assert(error[User]("[") == "eof" && error[i64]("1.5") == "number", "syntax")
    assert(error[Pair[Vec[i64], bool]]("{\"left\":[1],\"right\":1}") == "type", "unwind")
}
RN

cat >"$tmp/memory.rn" <<'RN'
use std.json.{Json, JsonObject, JsonErr, write_json, from_json, from_json_value}

struct Bag { pub flags: Vec[bool], pub ready: bool }

struct Numbers { pub ns: Vec[i64], pub tag: u8 }
fn numbers() {
    var ns = Vec[i64].new()
    ns.push(-9223372036854775808)
    ns.push(0)
    ns.push(9223372036854775807)
    let value = Numbers { ns: ns, tag: u8.truncate(255) }
    var out = Vec[u8].new()
    write_json(mut out, value)
    let expected = "{\"ns\":[-9223372036854775808,0,9223372036854775807],\"tag\":255}"
    assert(out.len() == expected.len(), "size")
    for i in 0..out.len() { assert(out[i] == expected.byte_at(i), "byte") }
}

fn exercise() throws JsonErr {
    numbers()
    let flags = from_json[Vec[bool]]("[false,true]")?
    let bag = Bag { flags: flags, ready: true }
    var buf = Vec[u8].new()
    write_json(mut buf, bag)
    let expected = "{\"flags\":[false,true],\"ready\":true}"
    assert(buf.len() == expected.len(), "length")
    for i in 0..buf.len() { assert(buf[i] == expected.byte_at(i), "byte") }

    let failed = handle { let _ = from_json[Vec[Vec[bool]]]("[[true],[false,0]]")?; false } with {
        throw(e: JsonErr) => e == .TypeMismatch
    }
    assert(failed, "partial array")

    var arr = Vec[Json].new()
    arr.push(.Bool(false))
    var obj = JsonObject.new()
    obj.set("flags", .Array(arr))
    obj.set("ready", .Bool(true))
    let good = Json.Object(obj)
    let copy = from_json_value[Bag](good)?
    assert(copy.flags.len() == 1 && !copy.flags[0] && copy.ready, "object")
    obj.set("ready", .Null)
    let bad = Json.Object(obj)
    let partial = handle { let _ = from_json_value[Bag](bad)?; false } with {
        throw(e: JsonErr) => e == .TypeMismatch
    }
    assert(partial, "release flags on later field failure")
}

fn main() {
    handle { exercise()? } with { throw(_) => panic("decode failed") }
    println("memory ok")
}
RN

cat >"$tmp/run.mjs" <<'JS'
import {readFileSync, writeSync} from 'node:fs';
const mod = new WebAssembly.Module(readFileSync(process.argv[2]));
const instance = new WebAssembly.Instance(mod, {
    wasi_snapshot_preview1: {
        proc_exit(code) { process.exit(code); },
        fd_write(fd, iovs, count, written) {
            const mem = instance.exports.memory.buffer;
            const view = new DataView(mem);
            let size = 0;
            for (let i = 0; i < count; i++) {
                const ptr = view.getUint32(iovs + i * 8, true);
                const len = view.getUint32(iovs + i * 8 + 4, true);
                size += writeSync(fd, new Uint8Array(mem, ptr, len));
            }
            view.setUint32(written, size, true);
            return 0;
        }
    }
});
instance.exports._start();
JS

python3 -u - "$tmp" <<'PY'
import json
import os
from pathlib import Path
import re
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()

def run(*cmd, status=0, **env):
    res = subprocess.run(cmd, capture_output=True, env={**os.environ, **env})
    assert res.returncode == status, (cmd, res.returncode, res.stdout, res.stderr)
    return res.stdout

def source(name, code):
    path = tmp / (name + '.rn')
    path.write_text(code + '\n')
    return path

def parity(stem, expected):
    src = tmp / (stem + '.rn')
    ll = tmp / (stem + '.ll')
    wasm = tmp / (stem + '.wasm')
    run(rayn, 'check', src)
    run(rayn, 'lint', '--deny-warnings', src)
    run(rayn, 'build', '--tier0', src, '-o', tmp / 'tier0')
    run(rayn, 'build', '--release', src, '--emit-ir', ll, '-o', tmp / 'release')
    run(rayn, 'build', '--target=wasm32', src, '-o', wasm)
    for cmd in [(tmp / 'tier0',), (tmp / 'release',), ('node', tmp / 'run.mjs', wasm),
                ('bun', tmp / 'run.mjs', wasm)]:
        actual = run(*cmd)
        assert actual == expected, (cmd, actual, expected)
    print(stem, 'Tier 0 / Release / Node / Bun byte parity OK')
    return ll.read_text()

def bodies(ir):
    return re.findall(r'^define tailcc [^\n]* \{\n(.*?)^\}', ir, re.M | re.S)

static = parity('static', b'0Ping:0:;1Code:1:i64;2Pair:2:i64, str;\n')
dispatch, = [b for b in bodies(static) if '@rn_i64_to_str(' in b]
assert '@rn_str_eq' not in dispatch and 'dead dispatch' not in static and 'dead body marker' not in static
assert 'c"f64"' not in static
assert re.search(r'\{ ptr @s\d+, i64 0 \}', static)

user = dict(id=7, name='沈阳😀', role='Admin')
records = [
    dict(id=-100, byte=255, active=True, pair=dict(left=dict(x=-2, y=8), right={}),
         names=['a"b\\c\n中文😀', '\0\x1f\b\f\r\t'], users=[user],
         groups=[[-2**63, 2**63-1], []], note='ok', owner=user),
    dict(left=None, right=None), dict(version=12)
]
expected = ''.join(json.dumps(r, ensure_ascii=False, separators=(',', ':')) + '\n' for r in records)
ir = parity('roundtrip', expected.encode())
assert [json.loads(line) for line in run(tmp / 'release').splitlines()] == records
# Locate the actual Record writer via references to its unique folded keys.
def key(name):
    match = re.search(r'^(@s\d+) = private constant .*? c"\\22' + name + r'\\22:"$', ir, re.M)
    assert match, name
    return match.group(1) + ','

groups = key('groups')
writer, = [b for b in bodies(ir) if groups in b]
assert key('id') in writer and key('byte') in writer
assert writer.count('store i8 44,') == len(records[0]) - 1
prefix = writer.split(key('id'))[0]
# Only the opening brace's Vec capacity check may branch before the first key.
assert prefix.count('br i1 ') == 1 and 'store i8 123,' in prefix and 'store i8 44,' not in prefix
assert '@rn_str_eq' not in writer and '@rn_str_concat' not in writer
print('IR pruning, folded keys and JSON roundtrip OK')

source('secret', '''pub struct Locked { hidden: i64 }
pub struct ReadOnly { pub(read) n: i64 }
pub struct Outer { pub inner: Locked }
pub enum Wrapped { First(Locked), Other }
enum Private { A }
pub fn private_value() -> Private { .A }
pub fn locked() -> Locked { Locked { hidden: 3 } }''')

def reject(code, body, message, decl=''):
    src = source('negative', decl + '\nfn main() { ' + body + ' }')
    data = json.loads(run(rayn, 'check', '--format=json', src, status=1))
    assert not data['ok'], data
    d = data['diagnostics'][0]
    assert d['code'] == code and message in d['message'], (body, d)
    assert d['line'] > 0 and d['col'] > 0 and d['hint'], d

reject('E0801', 'let flag = true; comptime if flag {}', 'cannot capture runtime variable')
reject('E0301', 'let n: i64 = comptime if false { 1 } else if false { 2 }', 'missing return value or expression')
reject('E0301', 'comptime if 42 {}', 'expected bool')
reject('E0801', 'comptime if bad()? {}', "cannot use '?'", 'fn bad() -> bool throws str { throw "bad" }')
reject('E0801', 'comptime if ping() {}', 'effectful',
       'effect Ping { sync ask() -> bool }\nfn ping() -> bool with Ping { Ping.ask() }')
reject('E0801', 'comptime if comptime { throw "bad" } {}', 'cannot use throw')
reject('E0804', 'comptime if 1 / 0 == 0 {}', 'division by zero')
reject('E0802', 'comptime if spin() {}', 'step limit', 'fn spin() -> bool { while true {} ; true }')
reject('E0803', 'comptime if cycle() {}', 'cycle in',
       'fn cycle() -> bool { comptime if cycle() { true } else { false } }')
reject('E0301', 'comptime if true { let n: bool = 42 }', 'expected bool')
reject('E0301', 'comptime if false {} else { let n: i64 = true }', 'expected i64')
reject('E0302', 'comptime for f in Type.fields[S]() { comptime if probe[i64]() {} }', "unknown variable 'f'",
       'struct S { i: i64 }\nfn probe[T]() -> bool { f.name == "i" }')
reject('E0806', 'comptime for v in Type.variants[i64]() {}', 'requires an enum')
reject('E0806', 'let _ = Type.variants[E]()', 'only be used in comptime for', 'enum E { A }')
reject('E0806', 'let _ = Type.variant_count[str]()', 'requires an enum')
for expr, detail in [('v', 'cannot be used as a runtime value'), ('v.bogus', 'unknown comptime variant property'),
                     ('E.(v)', 'has payload'), ('Other.(v)', 'belongs to'), ('x.(v)', 'requires enum type')]:
    reject('E0806', 'let x = 0; comptime for v in Type.variants[E]() { let _ = ' + expr + ' }',
           detail, 'enum E { A(i64) }\nenum Other { A }')
reject('E0304', 'reflect(private_value())', "private member 'Private'",
       '''use secret.{private_value}
fn reflect[T](x: T) { let _ = Type.zero[T]() }''')
reject('E0304', 'reflect(private_value())', "private member 'Private'",
       '''use secret.{private_value}
fn reflect[T](x: T) { comptime for v in Type.variants[T]() { let _ = T.(v) } }''')
for ty in ['ref i64', 'Resource', 'Empty']:
    reject('E0806', f'let _ = Type.zero[{ty}]()', 'Type.zero cannot construct',
           'must struct Resource { id: i64 }\nenum Empty {}')
reject('E0801', 'let _ = comptime { Type.zero[i64]() }', 'cannot use Type.zero')
reject('E0601', 'let _ = requires_nonzero(1)', 'impure expression in contract',
       'fn requires_nonzero(x: i64) -> i64\n    requires x != Type.zero[i64]()\n{ x }')
reject('E0806', 'let _ = Type.is_vec[i64, str]()', 'exactly 1 type argument')
reject('E0806', 'let _ = Type.zero[i64](1)', 'takes no value arguments')
for ty in ['Locked', 'Outer', 'Wrapped', 'ReadOnly']:
    reject('E0304', f'let _ = Type.zero[{ty}]()', 'pub(read)' if ty == 'ReadOnly' else 'private member',
           'use secret.{' + ty + '}')
reject('E0805', 'println(to_json[f64](1.0))', 'unsupported JSON type f64', 'use std.json.{to_json}')
reject('E0304', 'println(to_json(locked()))', 'private member', 'use secret.{locked}\nuse std.json.{to_json}')
for ty, decl, code, detail in [
    ('Payload', 'pub enum Payload { A, B(i64) }', 'E0805', 'unsupported JSON type'),
    ('Simd[i64, 4]', '', 'E0805', 'unsupported JSON type'),
    ('ReadOnly', 'use secret.{ReadOnly}', 'E0304', 'pub(read)'),
    ('Locked', 'use secret.{Locked}', 'E0304', 'private member')
]:
    reject(code, 'handle { let _ = from_json[' + ty + ']("{}")? } with { throw(_) => panic("bad") }',
           detail, 'use std.json.{from_json}\n' + decl)
print('negative diagnostics OK')

models = source('models', '''pub struct Imp { pub n: i64 }
pub enum Color { Red, Green }''')
fmt = source('format', '''use models.{Imp}

fn main() {
    comptime if Type.size[Imp]() > 0 { println("yes") }
    else if false { println("no") }
    else comptime if false { println("other") }
    else { println("never") }
}''')
run(rayn, 'fmt', '--check', fmt)
run(rayn, 'lint', '--deny-warnings', fmt)

def hashes(cond, arm, variant):
    src = source('outline', 'enum E { A, ' + variant + ' }\nfn main() { comptime if ' +
                 cond + ' { println("yes") } else { println("' + arm + '") } }')
    data = json.loads(run(rayn, 'outline', '--hashes', '--format=json', src))
    assert data['ok'], data
    return data['functions'][0]['body_hash'], data['types'][0]['sig_hash']

body, sig = hashes('true', 'no', 'B')
assert (body, sig) == hashes('true', 'no', 'B')
assert hashes('false', 'no', 'B')[0] != body
assert hashes('true', 'other', 'B')[0] != body
assert hashes('true', 'no', 'C')[1] != sig

suite = source('suite', '''use models.{Color, Imp}

test "variants" {
    comptime for v in Type.variants[Color]() { assert(v.name.len() > 0, "name") }
}

test "condition" {
    comptime if Type.size[Imp]() > 0 { assert(true, "size") }
}

test "unrelated" { assert(1 + 1 == 2, "two") }''')

def affected(names):
    result = json.loads(run(rayn, 'test', '--affected', '--cache', tmp / 'cache.json', '--format=json', suite))
    assert result['passed'] == len(names) and result['skipped'] == 3 - len(names), result
    assert sorted(t['name'] for t in result['tests']) == sorted(names), result

affected(['variants', 'condition', 'unrelated'])
affected([])
models.write_text(models.read_text().replace('Green', 'Blue'))
affected(['variants'])
models.write_text(models.read_text().replace('n: i64', 'n: bool'))
affected(['condition'])
affected([])
print('fmt / lint / outline / affected cache OK')

# The runtime keeps allocated str bytes for the life of the process. Use
# literal object keys and boolean arrays to isolate owned Vec allocations,
# including a partially decoded object and a partially decoded nested array.
ll = tmp / 'memory.ll'
run(rayn, 'build', '--release', tmp / 'memory.rn', '--emit-ir', ll, '-o', tmp / 'memory')
assert run(tmp / 'memory') == b'memory ok\n'
instrumented = tmp / 'asan.ll'
instrumented.write_text(re.sub(r'^(define [^\n]*) \{$', r'\1 sanitize_address {', ll.read_text(), flags=re.M))
run('clang', '-O1', '-fsanitize=address', '-c', instrumented, '-o', tmp / 'asan.o')
assert b'__asan_report' in run('nm', '-u', tmp / 'asan.o')
run('gcc', '-O1', '-fsanitize=address', '-c', 'runtime/rayn_rt.c', '-o', tmp / 'rt.o')
run('gcc', '-no-pie', '-fsanitize=address', tmp / 'asan.o', tmp / 'rt.o', '-lm', '-o', tmp / 'asan')
PY

find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
diff -u "$tmp/before" "$tmp/after"
echo "Temporary directory cleanup OK"
ASAN_OPTIONS=detect_leaks=1 "$tmp/asan" >"$tmp/asan.out"
printf 'memory ok\n' >"$tmp/expected"
cmp "$tmp/expected" "$tmp/asan.out"
echo "Slice 12B tests passed!"
