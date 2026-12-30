#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/before"
build/rayn2 build tests/stage8a/validate.rn -o "$tmp/validate"

python3 - "$tmp" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

tmp = Path(sys.argv[1])
rayn = Path('build/rayn2').resolve()
root = Path('tests/stage8c')
prop = root / 'pass/prop.rn'
counter = root / 'fail/counterexample.rn'
unwind = root / 'fail/unwind_seed.rn'
trap = root / 'fail/wasm_trap_seed.rn'
wasm = '--target=wasm32'
backends = ['--tier0', '--release', wasm]
low, high = -2**63, 2**63 - 1

def run(*args, status=0, cwd=None, **env):
    p = subprocess.run([rayn, *args], capture_output=True, cwd=cwd, env={**os.environ, **env})
    assert p.returncode == status, p
    return p

def response(*args, **kwargs):
    p = run(*args, '--format=json', **kwargs)
    assert not p.stderr, p
    v = subprocess.run([tmp / 'validate'], input=p.stdout, capture_output=True)
    assert v.returncode == 0 and not v.stderr and v.stdout == p.stdout, (p, v)
    obj = json.loads(p.stdout)
    assert p.stdout == (json.dumps(obj, ensure_ascii=False, separators=(',', ':')) + '\n').encode(), p
    assert obj['ok'] is (p.returncode == 0) and obj['command'] == args[0], obj
    return obj

def report(file, backend, *args, seed=0, cases=8, failed=0, **kwargs):
    opts = ['--seed=-5'] if seed == -5 else ['--seed', str(seed)]
    obj = response('test', backend, file, *opts, '--cases', str(cases), *args,
                   status=int(failed > 0), **kwargs)
    tests = obj['tests']
    expected = dict(version=1, command='test', ok=failed == 0, file=str(file),
                    target='wasm32' if backend == wasm else 'native', seed=seed, cases=cases,
                    filter='', total=len(tests), passed=len(tests)-failed, failed=failed,
                    filtered=0, tests=tests, diagnostics=[])
    assert obj == expected and list(obj) == list(expected), obj
    assert sum(not t['ok'] for t in tests) == failed, obj
    for t in tests:
        assert list(t) == ['name', 'line', 'end_line', 'ok', 'status', 'seed', 'cases_run', 'stdout', 'stderr'], t
        assert t['ok'] is (t['status'] == 0) and 0 < t['line'] <= t['end_line'], t
    return tests

for seed, count in [(0, 16), (-5, 16), (high-1, 5)]:
    for backend in backends:
        opts = ['--emit-ir', tmp / 'prop.ll'] if backend == '--release' and seed == 0 else []
        tests = report(prop, backend, *opts, seed=seed, cases=count)
        assert [t['name'] for t in tests] == ['pure', 'clock', 'containers', 'both']
        assert [t['cases_run'] for t in tests] == [1, 1, count, count]
        assert all(t['seed'] == seed and not t['stdout'] and not t['stderr'] for t in tests)
        if backend == '--tier0':
            reference = tests
        assert tests == reference
print('PASS three backends, effect selection, properties and JSON roundtrip', flush=True)

# Count actual driver invocations and observe every native child, even those
# whose output is discarded. A later seed must never run after the failure.
probe = tmp / 'probe.rn'
probe.write_text('''test "probe" with Random {
    let x = Random.next_i64()
    assert(write_file(i64_to_str(x), i64_to_str(get_pid())), "record child")
    assert(x != -7541218347953203506, "stop")
}
''')
for backend in backends:
    work = tmp / backend
    work.mkdir()
    driver = 'ld.lld' if backend == '--tier0' else 'clang'
    wrapper = work / driver
    wrapper.write_text('#!/bin/sh\necho link >> links\nexec "$DRIVER" "$@"\n')
    wrapper.chmod(0o755)
    opts = dict(cwd=work, DRIVER=shutil.which(driver), PATH=str(work)+':'+os.environ['PATH'])
    if backend == wasm:
        report(counter.resolve(), backend, failed=2, **opts)
    else:
        t, = report(probe, backend, failed=1, **opts)
        assert (t['status'], t['seed'], t['cases_run']) == (1, 2, 3)
        draws = [f for f in work.iterdir() if f.name.lstrip('-').isdigit()]
        assert {int(f.name) for f in draws} == {-2152535657050944081, -7995527694508729151, -7541218347953203506}
        assert len({int(f.read_text()) for f in draws}) == 3
    assert (work / 'links').read_text() == 'link\n'
print('PASS one link per suite, distinct native children and immediate stop', flush=True)

for backend in backends:
    target = 'wasm32' if backend == wasm else 'native'
    for seed, failing, attempt, draw, last in [
        (0, 3, 4, 2092789425003139053, 7191089600892374487),
        (high-1, low, 3, 5196802822362493915, 6099647518701997872),
    ]:
        before, bad, fixed, after = report(counter, backend, seed=seed, failed=2)
        assert before['ok'] and before['stdout'] == 'before\n' and before['cases_run'] == 1
        assert (bad['status'], bad['seed'], bad['cases_run']) == (1, failing, attempt), bad
        assert (bad['stdout'], bad['stderr']) == (f'{draw}\n', 'draw\ncounterexample\n'), bad
        assert (fixed['status'], fixed['seed'], fixed['cases_run']) == (1, seed, 1)
        assert after['ok'] and after['seed'] == seed and after['cases_run'] == 8
        assert after['stdout'] == f'{last}\n' and not after['stderr'], after
        replay = response('test', backend, counter, '--filter', bad['name'], '--seed', str(bad['seed']), status=1)
        assert 'cases' not in replay and replay['seed'] == failing and replay['filtered'] == 3
        assert replay['tests'] == [{k: v for k, v in bad.items() if k not in ('cases_run', 'seed')}], replay
    p = run('test', backend, counter, '--cases=8', status=1)
    assert not p.stderr and p.stdout.decode() == f'''running 4 tests from {counter} (target={target}, seed=0, cases=8)
test "before" ... ok (1 case)
test "counterexample" ... FAILED (exit 1, seed 3, case 4/8)
  2092789425003139053
  draw
  counterexample
  replay: --seed 3
test "fixed" ... FAILED (exit 1, seed 0, case 1/1)
  fixed failure
test "after" ... ok (8 cases)

test result: FAILED. 2 passed; 2 failed; 0 filtered
''', p
    opts = ['--emit-ir', tmp / 'unwind_seed.ll'] if backend == '--release' else []
    t, = report(unwind, backend, *opts, failed=1)
    assert (t['seed'], t['cases_run'], t['status'], t['stderr']) == (3, 4, 1, 'unhandled throw: Payload\n')
print('PASS fail-fast, signed wrap, isolated streams, throw and exact replay', flush=True)

a, b, c = report(trap, wasm, '--emit-ir', tmp / 'trap.ll', seed=high, cases=2, failed=1)
assert a['ok'] and a['stdout'] == 'min\n' and a['seed'] == high and a['cases_run'] == 2
assert (b['status'], b['seed'], b['cases_run']) == (1, low, 2)
assert c['ok'] and c['stdout'] == 'after\n' and c['cases_run'] == 2
ir = (tmp / 'trap.ll').read_text()
assert 'define i64 @__rayn_run_test(i64 %idx)' in ir
assert 'define i64 @__rayn_run_test_seed(i64 %idx, i64 %seed)' in ir
print('PASS Wasm stack overflow isolation and IR signatures', flush=True)

for n in (1, 8):
    a = response('test', counter, '--filter=after', '--cases', str(n))
    b = response('test', counter, '--filter=after', f'--cases={n}')
    assert a == b and a['cases'] == a['tests'][0]['cases_run'] == n
empty = response('test', prop, '--cases', str(high), '--filter=none', PATH='')
assert empty['cases'] == high and empty['tests'] == [] and empty['filtered'] == 4

legacy = response('test', counter, '--filter=before')
assert list(legacy) == ['version', 'command', 'ok', 'file', 'target', 'seed', 'filter', 'total',
                        'passed', 'failed', 'filtered', 'tests', 'diagnostics']
assert list(legacy['tests'][0]) == ['name', 'line', 'end_line', 'ok', 'status', 'stdout', 'stderr']
assert run('test', counter, '--filter=before').stdout.decode() == f'''running 1 tests from {counter} (target=native, seed=0)
test "before" ... ok

test result: ok. 1 passed; 0 failed; 3 filtered
'''

def invalid(*args, message='invalid command or arguments'):
    d, = response(*args, status=2)['diagnostics']
    assert (d['code'], d['message']) == ('E0001', message), d
    p = run(*args, status=2)
    assert not p.stdout
    if message == 'invalid command or arguments':
        assert p.stderr.startswith(b'usage:') and b'[--cases <n>]' in p.stderr, p
    else:
        assert p.stderr.decode() == message + '\n', p

for raw in ['0', '00', '-1', str(low), '+1', '+', '-', '', 'abc', str(high+1), '99999999999999999999']:
    invalid('test', prop, '--cases', raw, message=f"invalid cases '{raw}'")
    invalid('test', prop, '--cases=' + raw, message=f"invalid cases '{raw}'")
for cmd in ['check', 'build', 'run', 'outline', 'fmt']:
    invalid(cmd, prop, '--cases=4')
for args in [('--cases',), ('--cases', '2', '--cases=4'), ('--cases', '4', '--tier0', wasm),
             ('--cases', '4', '--emit-obj', 'x')]:
    invalid('test', prop, *args)
odd = '@a "quoted" \t\n\' $(exit 1).rn'
(tmp / odd).write_text('test "odd" with Random { println("ok") }\n')
for backend in backends:
    opts = [] if backend == '--tier0' else ['--emit-ir', odd + '.ll']
    t, = report(odd, backend, *opts, cases=4, cwd=tmp)
    assert t['stdout'] == 'ok\n' and t['cases_run'] == 4
print('PASS CLI boundaries, no-tool empty selection, legacy reports and literal paths', flush=True)

# Corrupt a real Node batch after execution to exercise protocol errors and cleanup.
node = tmp / 'node'
node.write_text('''#!/bin/sh
set -eu
"$REAL_NODE" "$@"
if test "$BAD" = missing; then rm "$4/s_0"; else printf %s "$BAD" >"$4/s_0"; fi
''')
node.chmod(0o755)
for bad in ['missing', '0\n1', '0\n1\n1\n', 'x\n1\n1', f'0\n{high+1}\n1', '0\n1\n0', '0\n1\n-1']:
    d, = response('test', counter, wasm, '--cases=2', status=1, BAD=bad,
                  REAL_NODE=shutil.which('node'), PATH=str(tmp)+':'+os.environ['PATH'])['diagnostics']
    assert (d['code'], d['message']) == ('E0005', 'wasm32 test runner failed (exit 1)'), d
print('PASS malformed and missing Wasm metadata', flush=True)
PY

clang --target=wasm32-unknown-unknown -msimd128 -mtail-call -mbulk-memory -O0 -Xclang -llvm-verify-each \
    -nostdlib -Wl,--no-entry -Wl,--export=_start -Wl,--export=__rayn_run_test \
    -Wl,--export=__rayn_run_test_seed -Wl,-z,stack-size=1048576 \
    "$tmp/trap.ll" build/rayn_rt_wasm.o -o "$tmp/trap.wasm"
node - "$tmp/trap.wasm" <<'JS'
const assert = require('node:assert/strict')
const mod = new WebAssembly.Module(require('node:fs').readFileSync(process.argv[2]))
const imports = WebAssembly.Module.imports(mod)
assert.deepEqual(imports.map(i => i.name).sort(), ['fd_write', 'proc_exit'])
for (const i of imports) assert.equal(i.module, 'wasi_snapshot_preview1')
let output = ''
const { memory, _start, __rayn_run_test, __rayn_run_test_seed } = new WebAssembly.Instance(mod, {
    wasi_snapshot_preview1: {
        fd_write(fd, iov, count, written) {
            assert.equal(fd, 1)
            const view = new DataView(memory.buffer)
            let total = 0
            for (let i = 0; i < count; i++, iov += 8) {
                const ptr = view.getUint32(iov, true), len = view.getUint32(iov + 4, true)
                output += Buffer.from(memory.buffer, ptr, len).toString()
                total += len
            }
            view.setUint32(written, total, true)
            return 0
        },
        proc_exit(code) { assert.fail('unexpected exit ' + code) }
    }
}).exports
assert.equal(typeof _start, 'function')
assert.equal(__rayn_run_test(0n), 0n)
assert.equal(__rayn_run_test_seed(0n, 9223372036854775807n), 0n)
assert.equal(__rayn_run_test_seed(0n, -9223372036854775808n), 0n)
assert.equal(__rayn_run_test_seed(3n, 0n), 2n)
assert.equal(__rayn_run_test_seed(-1n, 0n), 2n)
assert.equal(output, 'max\nmax\nmin\n')
console.log('PASS LLVM verifier, WASI imports, standalone default and explicit seeds')
JS

gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
instrument() {
    sed -E '/^define /s/ \{$/ sanitize_address {/' "$1" >"$tmp/asan.ll"
    clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
    nm -u "$tmp/p.o" | grep -q __asan_report
    gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$2"
}
instrument "$tmp/prop.ll" "$tmp/prop.asan"
instrument "$tmp/unwind_seed.ll" "$tmp/unwind_seed.asan"
failed=0
for leaks in 0 1; do
    for test in all index positive min max unwind; do
        expected=0
        : >"$tmp/expected"
        case "$test" in
            all) set -- "$tmp/prop.asan" ;;
            index) set -- "$tmp/prop.asan" 0 ;;
            positive) set -- "$tmp/prop.asan" 2 10 ;;
            min) set -- "$tmp/prop.asan" 2 -9223372036854775808 ;;
            max) set -- "$tmp/prop.asan" 2 9223372036854775807 ;;
            unwind)
                set -- "$tmp/unwind_seed.asan" 0 3
                expected=1
                printf 'unhandled throw: Payload\n' >"$tmp/expected" ;;
        esac
        rc=0
        ASAN_OPTIONS=detect_leaks=$leaks "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
        if test "$rc" = "$expected" && test ! -s "$tmp/out" && cmp "$tmp/expected" "$tmp/err"; then
            echo "PASS ASan detect_leaks=$leaks $test"
        else
            echo "FAIL ASan detect_leaks=$leaks $test (exit $rc)" >&2
            cat "$tmp/out" "$tmp/err" >&2
            failed=1
        fi
    done
done

instrument build/rayn2.ll "$tmp/rayn2.asan"
export RAYN_STD_PATH="$PWD/std" RAYN_RT_PATH="$PWD/build/rayn_rt.o" RAYN_WASM_RT_PATH="$PWD/build/rayn_rt_wasm.o"
for backend in --tier0 --target=wasm32; do
    for file in pass/prop fail/counterexample; do
        expected=0
        if test "$file" = fail/counterexample; then expected=1; fi
        set -- test "$backend" --cases 8 --format=json "tests/stage8c/$file.rn"
        rc=0
        build/rayn2 "$@" >"$tmp/expected" || rc=$?
        test "$rc" = "$expected"
        rc=0
        ASAN_OPTIONS=detect_leaks=0 "$tmp/rayn2.asan" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
        if test -s "$tmp/err"; then cat "$tmp/err" >&2; exit 1; fi
        test "$rc" = "$expected"
        cmp "$tmp/expected" "$tmp/out"
        echo "PASS compiler ASan $backend $file"
    done
done
find /tmp -maxdepth 1 -type d -name 'rayn_??????' | sort >"$tmp/after"
comm -13 "$tmp/before" "$tmp/after" >"$tmp/new"
if test -s "$tmp/new"; then
    echo 'FAIL new temporary directories' >&2
    cat "$tmp/new" >&2
    exit 1
fi
echo 'PASS no new temporary directories'
exit "$failed"
