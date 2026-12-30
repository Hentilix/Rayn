#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
build/rayn2 build tests/stage8a/validate.rn -o "$tmp/validate"

python3 - "$tmp" <<'PY'
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()
root = Path('tests/stage8a')
suite = root / 'pass/suite.rn'
sim = root / 'pass/sim.rn'
isolation = root / 'fail/isolation.rn'
unwind = root / 'fail/unwind.rn'
lib, app = root / 'lib/lib.rn', root / 'lib/app.rn'
wasm = '--target=wasm32'
backends = ['--tier0', '--release', wasm]

def run(*args, status=0, cwd=None, **env):
    p = subprocess.run([rayn, *args], capture_output=True, cwd=cwd, env={**os.environ, **env})
    assert p.returncode == status, p
    return p

def response(*args, **kwargs):
    p = run(args[0], '--format=json', *args[1:], **kwargs)
    assert not p.stderr and p.stdout.endswith(b'\n') and p.stdout.count(b'\n') == 1, p
    obj = json.loads(p.stdout)
    v = subprocess.run([tmp / 'validate'], input=p.stdout, capture_output=True)
    assert v.returncode == 0 and not v.stderr and v.stdout == p.stdout, (p, v)
    assert obj['version'] == 1 and obj['command'] == args[0] and obj['ok'] is (p.returncode == 0), obj
    return obj

def report(file, *args, failed=0, filtered=0, seed=0, pattern='', **kwargs):
    obj = response('test', file, *args, status=int(failed > 0), **kwargs)
    tests = obj['tests']
    target = 'wasm32' if wasm in args or 'wasm32' in args else 'native'
    assert obj == dict(version=1, command='test', ok=failed == 0, file=str(file), target=target,
                       seed=seed, filter=pattern, total=len(tests), passed=len(tests)-failed,
                       failed=failed, filtered=filtered, tests=tests, diagnostics=[]), obj
    assert sum(not t['ok'] for t in tests) == failed
    for t in tests:
        assert list(t) == ['name', 'line', 'end_line', 'ok', 'status', 'stdout', 'stderr'], t
        assert t['ok'] is (t['status'] == 0) and 0 < t['line'] <= t['end_line'], t
    return tests

def error(args, code, message, file='', line=0, col=0, status=1, **kwargs):
    obj = response(*args, status=status, **kwargs)
    d, = obj['diagnostics']
    assert d['severity'] == 'error' and d['hint'] and 'tests' not in obj
    assert (d['code'], d['message'], d['file'], d['line'], d['col']) == (code, message, str(file), line, col), d
    if line:
        p = run(*args, status=status, **kwargs)
        assert not p.stdout and p.stderr.decode() == f'{file}:{line}:{col}: error: {message}\n', p

for target in ['native', 'wasm32']:
    for file in [suite, sim, app]:
        run('check', '--target', target, file)
expected = ['helper', 'containers', 'generic throws', 'resources', 'columns', 'tail', 'bounds']
for backend in backends:
    opts = [] if backend == '--tier0' else ['--emit-ir', tmp / ('wasm.ll' if backend == wasm else 'suite.ll')]
    tests = report(suite, backend, *opts)
    assert [t['name'] for t in tests] == expected
    assert all(not t['stdout'] and not t['stderr'] for t in tests)
    if backend == '--tier0':
        reference = tests
    assert tests == reference
    tests = report(isolation, backend, failed=4)
    cases = [('pass_first', 0, 'first\n', ''), ('assert_fail', 1, '', 'boom\n'),
             ('throws_fail', 1, '', 'unhandled throw: Oops\n'),
             ('trap_div_zero', 1, '', 'division by zero\n'),
             ('panic_with_stdout', 1, 'diag\n', 'stop\n'), ('pass_last', 0, 'last\n', '')]
    assert tests == [dict(name=name, line=i, end_line=i, ok=rc == 0, status=rc, stdout=out, stderr=err)
                     for i, (name, rc, out, err) in enumerate(cases, 2)], tests
    opts = ['--emit-llvm', tmp / 'unwind.ll'] if backend == '--release' else []
    bad, after = report(unwind, backend, *opts, failed=1)
    assert bad['status'] == 1 and bad['stderr'] == 'unhandled throw: Payload\n'
    assert after['ok'] and after['stdout'] == 'after\n'
for backend in ['--tier0', '--release']:
    first, signal, last = report(root / 'fail/signal.rn', backend, failed=1)
    assert first['stdout'] == 'one\n' and signal['status'] == 143 and last['stdout'] == 'alive\n'
first, overflow, last = report(root / 'fail/wasm_stack.rn', wasm, failed=1)
assert first['ok'] and first['stdout'] == 'before\n'
assert overflow['name'] == 'stack_overflow' and overflow['status'] == 1
assert last['ok'] and last['stdout'] == 'after\n'
print('PASS Tier 0 / release / wasm32, std, ownership, effects and failure isolation', flush=True)

randoms = set()
for seed in [0, 42, -1, -2**63, 2**63-1]:
    for backend in backends:
        opts = ['--seed', str(seed)] if backend == '--tier0' else [f'--seed={seed}']
        tests = report(sim, backend, *opts, seed=seed)
        clock, random, both = tests
        assert not clock['stdout'] and random['stdout'] == both['stdout']
        if backend == '--tier0':
            reference = tests
            randoms.add(int(random['stdout']))
        assert tests == reference
assert len(randoms) == 5
for args in [('--filter', 'pass'), ('--filter=pass',)]:
    tests = report(isolation, *args, filtered=4, pattern='pass')
    assert [t['name'] for t in tests] == ['pass_first', 'pass_last']
assert report(isolation, '--filter=none', filtered=6, pattern='none', PATH='') == []
empty = tmp / 'empty.rn'
empty.write_text('fn f() {}\n')
assert report(empty, wasm, PATH='') == []
for backend in ['--release', wasm]:
    assert report(empty, backend, '--emit-ir', tmp / 'empty.ll') == []
    assert ('@__rayn_run_test' in (tmp / 'empty.ll').read_text()) == (backend == wasm)
p = run('test', isolation, '--seed=42', '--format=text', status=1)
assert not p.stderr and p.stdout.decode() == f'''running 6 tests from {isolation} (target=native, seed=42)
test "pass_first" ... ok
test "assert_fail" ... FAILED (exit 1)
  boom
test "throws_fail" ... FAILED (exit 1)
  unhandled throw: Oops
test "trap_div_zero" ... FAILED (exit 1)
  division by zero
test "panic_with_stdout" ... FAILED (exit 1)
  diag
  stop
test "pass_last" ... ok

test result: FAILED. 2 passed; 4 failed; 0 filtered
'''
outline = response('outline', sim)
assert list(outline)[-8:] == ['imports', 'types', 'effects', 'functions', 'impls', 'traits', 'tests', 'diagnostics']
assert outline['tests'] == [
    dict(name='clock', throws='', effects=['Clock'], line=2, end_line=6),
    dict(name='random', throws='', effects=['Random'], line=7, end_line=7),
    dict(name='both "sim"\n', throws='Err', effects=['Clock', 'Random'], line=8, end_line=11)]
text = run('outline', sim).stdout.decode()
assert 'test "both \\"sim\\"\\n" throws Err with Clock, Random // L8-L11' in text
assert 'test "helper" // L16-L20' in run('outline', suite).stdout.decode()
for body in ['fresh clock', 'next_i64', 'Clock.sleep']:
    assert body not in text and body not in str(outline)
print('PASS deterministic i64 seeds, filter, empty harness, text and JSON outlines', flush=True)

run('check', lib)
assert response('outline', lib)['tests'][0]['name'] == 'answer'
assert report(lib)[0]['stdout'] == 'library only\n'
for args in [(), ('--target', 'wasm32')]:
    t, = report(app, *args)
    assert t['stdout'] == 'app only\n'
assert run('run', app).stdout == b'main only\n'
# Production symbols are arena-indexed. Removing test declarations must
# leave IR and binaries unchanged even when tests precede ordinary functions.
(tmp / 'lib.rn').write_text(lib.read_text().split('test "')[0])
(tmp / 'app.rn').write_text('use lib.{answer}\nfn main() { println("main only") }\n')
for backend in backends:
    for name, file in [('mixed', app), ('plain', tmp / 'app.rn')]:
        bin = tmp / name
        opts = [] if backend == '--tier0' else ['--emit-ir', tmp / (name + '.ll')]
        run('build', backend, file, '-o', bin, *opts)
        if backend != wasm:
            assert subprocess.check_output([bin]) == b'main only\n'
    assert (tmp / 'mixed').read_bytes() == (tmp / 'plain').read_bytes()
    if backend != '--tier0':
        ir = (tmp / 'mixed.ll').read_text()
        assert ir == (tmp / 'plain.ll').read_text()
        for name in ['__test_', '__rayn_run_test', 'app only', 'library only']:
            assert name not in ir
print('PASS private access, imports, mixed main, production IR and binary identity', flush=True)

invalid = tmp / 'invalid.rn'
for source, code, line, col, msg in [
    ('pub test "a" {}', 'E0201', 1, 5, 'test cannot be pub'),
    ('test foo {}', 'E0201', 1, 6, 'expected test name string'),
    ('test "" {}', 'E0201', 1, 6, 'test name cannot be empty'),
    ('test "dup" {}\ntest "dup" {}', 'E0303', 2, 6, "duplicate test 'dup'"),
    ('effect CustomEff { sync run() }\ntest "e" with CustomEff {}', 'E0502', 2, 15,
     "test effect 'CustomEff' is not supported (only Clock and Random)"),
    ('test "dup" with Random, Random {}', 'E0502', 1, 25, 'duplicate effect'),
    ('test "bad" with Missing {}', 'E0502', 1, 17, "unknown effect 'Missing'"),
    ('test "u" with Clock { let _ = Random.next_i64() }', 'E0501', 1, 46, 'unhandled effect Random'),
    ('test "ret" { return 1 }', 'E0301', 1, 14, 'unexpected return value'),
    ('must struct Ticket { id: i64 }\ntest "leak" { let t = Ticket { id: 2 } }',
     'E0405', 2, 13, 'unconsumed must t'),
    ('fn f(x: i64) requires x > 0 {}\ntest "proof" { f(0) }', 'E0602', 2, 17, 'precondition not proved'),
    ('test "host" { let s = read_file("x") }', 'E0701', 1, 23, "builtin 'read_file' is not supported on target wasm32"),
    ('test "u" { let v = Vec[i64].new(); v.push(1) }', 'E0401', 1, 36, 'immutable or non-addressable target'),
]:
    invalid.write_text(source + '\n')
    for args in [['test', '--filter=no_such_test'], ['check']]:
        error([*args, wasm, invalid], code, msg, invalid, line, col)
for args in [['build', sim, '-o', tmp / 'no-main'], ['run', sim], ['check', empty]]:
    error(args, 'E0302', 'expected fn main() or fn main() -> i64', args[1], 1, 1)
for seed in ['abc', '99999999999999999999', '9223372036854775808', '-9223372036854775809', '+', '-', '']:
    args = ['test', sim, '--seed', seed]
    msg = f"invalid seed '{seed}'"
    error(args, 'E0001', msg, status=2)
    assert run(*args, status=2).stderr.decode() == msg + '\n'
for args in [['check', '--filter', 'x'], ['run', '--seed=2'], ['build', '--seed', '1', '-o', 'x'],
             ['test', '-o', 'x'], ['test', '--emit-obj', 'x'], ['test', '--'],
             ['test', '--tier0', '--emit-ir', 'x'], ['test', '--tier0', '--release'],
             ['test', '--seed=0', '--seed', '1'], ['test', '--filter=', '--filter=x']]:
    error([args[0], sim, *args[1:]], 'E0001', 'invalid command or arguments', status=2)
error(['test', wasm, '--tier0', sim], 'E0001', '--tier0 is not supported with --target=wasm32', status=2)
print('PASS syntax, ownership, proof, effect, main, target and CLI diagnostics', flush=True)

def dirs():
    return set(Path('/tmp').glob('rayn_??????'))

before = dirs()
odd = '@a "quoted" \t\n\' $(exit 1).rn'
(tmp / odd).write_text('test "odd" { println("ok") }\n')
for backend in backends:
    opts = [] if backend == '--tier0' else ['--emit-ir', odd + '.ll']
    t, = report(odd, backend, *opts, cwd=tmp)
    assert t['stdout'] == 'ok\n'
    assert report(odd, backend, '--filter=$(exit 1)', pattern='$(exit 1)', filtered=1, cwd=tmp) == []
alias = tmp / 'alias.ll'
alias.symlink_to(sim.resolve())
error(['test', sim, '--emit-ir', alias], 'E0003', 'output would overwrite input', sim, 1, 6)
error(['test', sim, '--emit-ir', 'build/rayn_rt.o'], 'E0003', 'output would overwrite runtime input', sim, 1, 1)
error(['test', sim, '--emit-ir', tmp], 'E0004', 'cannot write ' + str(tmp), tmp)
error(['test', sim], 'E0005', 'linker failed', sim, RAYN_RT_PATH='missing.o')
error(['test', sim, wasm], 'E0005', 'linker failed', sim, RAYN_WASM_RT_PATH='missing.o')
error(['test', sim, wasm], 'E0005', 'linker failed', sim, PATH='')
# Keep a functioning clang + wasm-ld so the missing-node test reaches the runner.
tools = tmp / 'tools'
tools.mkdir()
for tool in ['clang', 'wasm-ld']:
    (tools / tool).symlink_to(shutil.which(tool))
for ld in Path(shutil.which("wasm-ld")).parent.glob("wasm-ld-*"):
    (tools / ld.name).symlink_to(ld)
error(['test', sim, wasm], 'E0005', 'wasm32 test runner failed (exit 127)', sim, PATH=str(tools))
report(isolation, wasm, failed=4)
report(isolation, failed=4)
assert not dirs() - before, dirs() - before
print('PASS literal paths, overwrite protection, real link/Node failures and cleanup', flush=True)

many = tmp / 'many.rn'
many.write_text(''.join(f'test "case {i}" with Clock {{ assert(Clock.now() == 0, "clock") }}\n' for i in range(64)))
assert [t['name'] for t in report(many)] == [f'case {i}' for i in range(64)]
for file in ['suite.ll', 'wasm.ll']:
    ir = (tmp / file).read_text()
    assert ('define i64 @__rayn_run_test(i64 %idx)' in ir) == (file == 'wasm.ll')
    bodies = dict(re.findall(r'^define [^\n]*?(@m0_f\d+)\(.*?\) \{\n(.*?)^\}', ir, re.M | re.S))
    marker, = re.findall(r'^(@s\d+) = .*c"sum"', ir, re.M)
    body, = [b for b in bodies.values() if marker in re.findall(r'@s\d+', b)]
    bounds = set(re.findall(r'^(@s\d+) = .*c"index out of bounds"', ir, re.M))
    assert bounds and not bounds.intersection(re.findall(r'@s\d+', body))
    assert 'getelementptr inbounds i64' in body and 'call void @drop' in body
    tail, = [name for name, b in bodies.items() if re.search(r'musttail call (?:tailcc )?i64 ' + name + r'\(', b)]
    if file == 'wasm.ll':
        assert 'define void @_start()' in ir
        subprocess.run(['clang', '--target=wasm32-unknown-unknown', '-msimd128', '-mtail-call', '-O0',
                        '-Xclang', '-llvm-verify-each', '-S', tmp / file, '-o', tmp / 'test.s'], check=True)
        assert re.search(r'\breturn_call\s+' + tail[1:] + r'\b', (tmp / 'test.s').read_text())
print('PASS 64 wrappers, DBM, drop, LLVM verifier and return_call', flush=True)
PY

clang --target=wasm32-unknown-unknown -O0 -msimd128 -mtail-call -mbulk-memory -nostdlib \
    -Wl,--no-entry -Wl,--export=_start -Wl,--export=__rayn_run_test -Wl,-z,stack-size=1048576 \
    "$tmp/wasm.ll" build/rayn_rt_wasm.o -o "$tmp/test.wasm"
node - "$tmp/test.wasm" <<'JS'
const assert = require('node:assert/strict')
const mod = new WebAssembly.Module(require('node:fs').readFileSync(process.argv[2]))
const imports = WebAssembly.Module.imports(mod)
assert.deepEqual(imports.map(i => i.name).sort(), ['fd_write', 'proc_exit'])
for (const i of imports) assert.equal(i.module, 'wasi_snapshot_preview1')
const exit = Symbol()
const { _start, __rayn_run_test } = new WebAssembly.Instance(mod, {wasi_snapshot_preview1: {
    fd_write() { assert.fail('unexpected guest output') },
    proc_exit(code) { assert.equal(code, 0); throw exit }
}}).exports
assert.equal(__rayn_run_test(0n), 0n)
assert.equal(__rayn_run_test(7n), 2n)
assert.throws(_start, e => e === exit)
console.log('PASS Wasm imports, exports and standalone _start')
JS

gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
for name in suite unwind; do
    sed -E '/^define /s/ \{$/ sanitize_address {/' "$tmp/$name.ll" >"$tmp/asan.ll"
    clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
    nm -u "$tmp/p.o" | grep -q __asan_report
    gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$tmp/$name.asan"
done
export ASAN_OPTIONS=detect_leaks=1
failed=0
for case in all containers unwind; do
    expected=0
    : >"$tmp/expected"
    case "$case" in
        all) set -- "$tmp/suite.asan" ;;
        containers) set -- "$tmp/suite.asan" 1 ;;
        unwind)
            set -- "$tmp/unwind.asan" 0
            expected=1
            printf 'unhandled throw: Payload\n' >"$tmp/expected" ;;
    esac
    rc=0
    "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
    if test "$rc" = "$expected" && test ! -s "$tmp/out" && cmp "$tmp/expected" "$tmp/err"; then
        echo "PASS ASan + LSan $case"
    else
        echo "FAIL ASan + LSan $case (exit $rc)" >&2
        cat "$tmp/out" "$tmp/err" >&2
        failed=1
    fi
done
exit "$failed"
