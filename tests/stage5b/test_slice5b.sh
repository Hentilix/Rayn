#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Exercise the actual frame allocator independently of compiler optimizations.
wasm-ld --no-entry --export=rn_alloc --export=rn_free --export=rn_soa_col \
    build/rayn_rt_wasm.o -o "$tmp/allocator.wasm"
node - "$tmp/allocator.wasm" <<'JS'
const assert = require('node:assert/strict')
const bytes = require('node:fs').readFileSync(process.argv[2])
let error = ''
const { memory, rn_alloc, rn_free, rn_soa_col } = new WebAssembly.Instance(
    new WebAssembly.Module(bytes), { wasi_snapshot_preview1: {
        fd_write(fd, iov, count, written) {
            assert.equal(fd, 2)
            assert.equal(count, 1)
            const view = new DataView(memory.buffer)
            const ptr = view.getUint32(iov, true)
            const size = view.getUint32(iov + 4, true)
            error += new TextDecoder().decode(new Uint8Array(memory.buffer, ptr, size))
            view.setUint32(written, size, true)
            return 0
        },
        proc_exit(code) { throw Error('exit ' + code) }
    }}).exports
const p = rn_alloc(70001n)
assert.ok(p && p % 32 === 0)
new Uint8Array(memory.buffer, p, 70001).fill(255)
rn_free(p)
const q = rn_alloc(70001n)
assert.equal(q, p)
assert.ok(new Uint8Array(memory.buffer, q, 70001).every(x => x === 0))
const col = rn_soa_col(0, 0n, 8n, 32n)
assert.ok(col && col % 32 === 0 && col >= q + 70001)
assert.throws(() => rn_alloc(4294967296n), /^Error: exit 1$/)
assert.equal(error, 'allocation failed\n')
error = ''
assert.throws(() => rn_soa_col(0, 0n, 536870912n, 8n), /^Error: exit 1$/)
assert.equal(error, 'Vec size overflow\n')
JS

cat > "$tmp/run.cjs" <<'JS'
const assert = require('node:assert/strict')
const { readFileSync, writeSync } = require('node:fs')
const bytes = readFileSync(process.argv[2])
assert.equal(bytes.subarray(0, 8).toString('hex'), '0061736d01000000')
assert.ok(WebAssembly.validate(bytes))
const mod = new WebAssembly.Module(bytes)
const imports = WebAssembly.Module.imports(mod)
for (const entry of imports) {
    assert.equal(entry.module, 'wasi_snapshot_preview1')
    assert.equal(entry.kind, 'function')
    assert.ok(['fd_write', 'proc_exit'].includes(entry.name))
}
if (process.argv[3] === 'wasi') {
    assert.deepEqual(imports.map(x => x.name).sort(), ['fd_write', 'proc_exit'])
    const { WASI } = require('node:wasi')
    const wasi = new WASI({ version: 'preview1' })
    process.exitCode = wasi.start(new WebAssembly.Instance(mod, wasi.getImportObject()))
} else {
    // Limit writes to three bytes so every longer string requires a retry.
    const { memory, _start } = new WebAssembly.Instance(mod, { wasi_snapshot_preview1: {
        fd_write(fd, iov, count, written) {
            assert.equal(count, 1)
            assert.ok(fd === 1 || fd === 2)
            const view = new DataView(memory.buffer)
            const ptr = view.getUint32(iov, true)
            const size = Math.min(3, view.getUint32(iov + 4, true))
            const n = writeSync(fd, new Uint8Array(memory.buffer, ptr, size))
            view.setUint32(written, n, true)
            return 0
        },
        proc_exit(code) {
            assert.ok(code >= 0 && code <= 255)
            process.exit(code)
        }
    }}).exports
    assert.ok(memory instanceof WebAssembly.Memory)
    _start()
}
JS

python3 - "$tmp" <<'PY'
import json
import os
import sys
from pathlib import Path
from subprocess import run

root = Path(sys.argv[1]).resolve()
compiler = Path('build/rayn2').resolve()
tests = Path('tests').resolve()
os.chdir(root)
wasm = '--target=wasm32'
fmt = '--format=json'

def invoke(*args, status=0, **env):
    p = run([compiler, *args], check=False, capture_output=True, env={**os.environ, **env})
    assert p.returncode == status and not p.stderr, p
    if fmt not in args:
        assert not p.stdout, p
        return
    obj = json.loads(p.stdout)
    assert obj['ok'] is (status == 0) and obj['command'] == args[0], obj
    if status:
        d, = obj['diagnostics']
        return d
    assert obj['diagnostics'] == [], obj
    return obj

src = Path('main.rn')
src.write_text('''
fn fib(n: i64) -> i64 {
    if n < 2 { return n }
    fib(n - 2) + fib(n - 1)
}
fn main() -> i64 {
    var total = 0
    for i in 0..10 { total += fib(i) }
    println(i64_to_str(total))
    println(i64_to_str(-9223372036854775808))
    eprintln("hello wasm")
    23
}
''')
assert invoke('check', wasm, fmt, src)['file'] == str(src)
assert invoke('build', src, '--target', 'wasm32', fmt)['output'] == 'main.wasm'
Path('out.wasm').write_text('--invalid-clang-flag')
assert invoke('build', fmt, '-o', '@out.wasm', '--emit-ir', 'out.ll', wasm, src)['output'] == '@out.wasm'
run(['cmp', 'main.wasm', '@out.wasm'], check=True)
assert Path('out.wasm').read_text() == '--invalid-clang-flag'
ir = Path('out.ll').read_text()
assert 'target triple = "wasm32-unknown-unknown"' in ir
assert 'target datalayout = "e-m:e-p:32:32-' in ir
assert 'tailcc' not in ir and '@rn_rt_init' not in ir

def verify_tail(path, count):
    invoke('build', wasm, path, '--emit-ir', 'tail.ll', '-o', 'tail.wasm')
    assert Path('tail.ll').read_text().count('musttail call ') == count
    # Verify before -O2 can fold mutual recursion into loops and hide invalid IR.
    run(['clang', '--target=wasm32-unknown-unknown', '-mtail-call', '-O0',
         '-Xclang', '-llvm-verify-each', '-S', 'tail.ll', '-o', 'tail.s'], check=True)
    asm = Path('tail.s').read_text().splitlines()
    assert sum(line.split()[:1] == ['return_call'] for line in asm) == count

verify_tail(tests / 'stage4a/pass/dispatch.rn', 3)
verify_tail(tests / 'stage4a/pass/context.rn', 2)
print('PASS verified Wasm musttail and return_call across different signatures')

def execute(*args):
    p = run(args, check=False, capture_output=True, timeout=30)
    return p.stdout, p.stderr, p.returncode

def parity(path, status=0):
    invoke('build', '--release', path, '-o', 'native')
    invoke('build', path, '-o', 'a.wasm', wasm)
    expected = execute('./native')
    assert expected[2] == status, (path, expected)
    if status == 1:
        assert expected[1], path
    for engine in ('node', 'bun'):
        actual = execute(engine, 'run.cjs', 'a.wasm')
        assert actual == expected, (path, engine, actual, expected)
    return expected

expected = parity(src, 23)
assert expected == (b'88\n-9223372036854775808\n', b'hello wasm\n', 23)
assert execute('node', '--no-warnings', 'run.cjs', 'main.wasm', 'wasi') == expected
Path('entry.rn').write_text('''
fn main() -> i64 { become start(true) }
fn start(ok: bool) -> i64 { if ok { become done(17, 25) } else { 0 } }
fn done(x: i64, y: i64) -> i64 { x + y }
''')
verify_tail('entry.rn', 2)
parity('entry.rn', 42)
for code in (7, -1, 256):
    Path('exit.rn').write_text(f'fn main() {{ exit({code}) }}')
    parity('exit.rn', code & 255)
print('PASS wasm module, determinism, short writes, exit codes and node:wasi')

for folder, cases in [
    ('1', 'bounds aggregate'),
    ('3a/pass', 'ref_multi_source ref_stride split_borrow_method must_lifecycle'),
    ('3b/pass', 'abort_and_throws sync_basic_and_state ctl_deep_recursion sim_determinism'),
    ('3c/pass', 'relations'),
    ('4a/pass', 'dispatch context layout value vectors mixed rows'),
    ('4b/pass', 'str sort map json'),
    ('4b/ir', 'json_readonly std_proofs'),
    ('0/runtime_fail', 'assert_fail div_zero vec_oob'),
    ('3c/runtime_fail', 'overflow'),
    ('4a/runtime_fail', 'col_read'),
]:
    for name in cases.split():
        parity(tests / ('stage' + folder) / (name + '.rn'), 1 if 'runtime_fail' in folder else 0)
    print('PASS native/Node/Bun', cases)

invoke('build', '--target=native', '-o', 'explicit', src, RAYN_WASM_RT_PATH='missing.o')
invoke('build', src, '-o', 'default')
run(['cmp', 'explicit', 'default'], check=True)
invoke('build', '--emit-obj', 'native.o', '-o', 'tier0', src)
assert execute('./tier0') == expected
Path('no_suffix').write_bytes(src.read_bytes())
assert invoke('build', wasm, 'no_suffix', '--emit-llvm', 'alias.ll', fmt)['output'] == 'no_suffix.wasm'
assert Path('no_suffix.wasm').is_file() and Path('alias.ll').read_text() == ir
invoke('build', wasm, src, '--emit-ir', '@program.ll', '-o', 'second.wasm', RAYN_RT_PATH='missing.o')
assert Path('@program.ll').read_text() == ir
run(['cmp', 'main.wasm', 'second.wasm'], check=True)

def error(*args, status=2, code='E0001', **env):
    d = invoke(*args, fmt, status=status, **env)
    assert d['code'] == code, (args, d)
    return d

error('check', wasm, tests / 'stage3c/fail/index.rn', status=1, code='E0602')
error('check', wasm, tests / 'stage3a/fail/ref_mut_while_borrowed.rn', status=1, code='E0402')
for target in ('arm64', ''):
    d = error('check', src, '--target=' + target)
    assert d['message'] == f"unsupported target '{target}' (expected 'native' or 'wasm32')"
for name, args in [
    ('run', ('run', wasm, src)),
    ('--tier0', ('build', wasm, src, '--tier0')),
    ('--emit-obj', ('build', wasm, '--emit-obj', 'bad.o', src)),
]:
    message = name + ' is not supported with --target=wasm32'
    assert error(*args)['message'] == message
    assert execute(compiler, *args) == (b'', (message + '\n').encode(), 2)
for args in [
    ('outline', src, wasm), ('outline', '--target=native', src),
    ('check', wasm, src, '--target', 'native'), ('check', src, '--target'),
    ('build', '--target=native', src), ('build', wasm, src, '-o'),
    ('build', wasm, '-o', 'a', src, '-o', 'b'),
    ('build', wasm, '--emit-ir', 'a', src, '--emit-llvm', 'b'),
    ('build', '--tier0', src, '-o', 'a', '--emit-ir', 'b'),
]:
    error(*args)
for option in ('-o', '--emit-ir'):
    error('build', wasm, src, option, '', status=1, code='E0004')
    error('build', wasm, src, option, src, status=1, code='E0003')
    Path('alias.o').symlink_to(compiler.parent / 'rayn_rt_wasm.o')
    error('build', wasm, src, option, 'alias.o', status=1, code='E0003')
    Path('alias.o').unlink()
for env in ({'RAYN_WASM_RT_PATH': 'missing.o'}, {'PATH': ''}):
    before = set(Path('/tmp').glob('rayn_??????'))
    error('build', wasm, src, '-o', 'missing.wasm', status=1, code='E0005', **env)
    assert not Path('missing.wasm').exists()
    assert not set(Path('/tmp').glob('rayn_??????')) - before
print('PASS CLI, native defaults, path protection and linker cleanup')

calls = ['read_stdin()', 'args_len()', 'args_get(0)', 'get_env("x")', 'has_env("x")',
         'mktemp_dir("x")', 'get_pid()', 'read_link("x")', 'same_inode("x", "y")',
         'file_exists("x")', 'read_file("x")', 'write_file("x", "y")', 'remove_file("x")',
         'remove_dir("x")', 'exec("x", Vec[str].new())']
for call in calls:
    name = call.split('(')[0]
    assert '@rn_' + name + '(' not in ir
    Path('host.rn').write_text('fn main() {\n    ' + call + ';\n}\n')
    invoke('check', '--target', 'native', 'host.rn')
    msg = f"builtin '{name}' is not supported on target wasm32"
    for cmd in ('check', 'build'):
        args = [cmd, wasm, 'host.rn']
        d = error(*args, status=1, code='E0701')
        assert (d['file'], d['line'], d['col'], d['message']) == ('host.rn', 2, 5, msg), d
        assert d['hint'] == 'Remove host OS calls or build for --target=native.'
        p = run([compiler, *args], check=False, capture_output=True)
        assert p.returncode == 1 and not p.stdout and p.stderr == f'host.rn:2:5: error: {msg}\n'.encode(), p
        assert not Path('host.wasm').exists()
print('PASS all 15 host-only builtins (check/build, text/JSON)')
PY
