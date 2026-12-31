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
root = Path('tests/stage9a')
choices = root / 'choices.rn'
wasm = '--target=wasm32'
backends = ['--tier0', '--release', wasm]
low, high = -2**63, 2**63-1

def run(*args, status=0, **env):
    p = subprocess.run([rayn, *args], capture_output=True, env={**os.environ, **env})
    assert p.returncode == status and not p.stderr, p
    return p.stdout

def report(*args, status=1, **env):
    raw = run(*args, '--format=json', status=status, **env)
    v = subprocess.run([tmp / 'validate'], input=raw, capture_output=True)
    assert v.returncode == 0 and not v.stderr and v.stdout == raw, (raw, v)
    obj = json.loads(raw)
    assert raw == (json.dumps(obj, ensure_ascii=False, separators=(',', ':')) + '\n').encode(), raw
    assert obj['version'] == 1 and obj['command'] == args[0] and obj['ok'] is (status == 0)
    if status == 2:
        return obj
    keys = ['version', 'command', 'ok', 'file', 'target', 'seed']
    item = ['name', 'line', 'end_line', 'ok', 'status']
    if 'cases' in obj:
        keys.append('cases')
    if 'shrink' in obj:
        keys.extend(['shrink', 'max_shrinks'])
        assert obj['shrink'] is True
        item.append('seed')
        if 'cases' in obj:
            item.append('cases_run')
        item.extend(['shrink_steps', 'replay'])
    if 'replay' in obj:
        keys.append('replay')
    assert list(obj) == keys + ['filter','total','passed','failed','filtered','tests','diagnostics'], obj
    assert obj['target'] == ('wasm32' if wasm in args else 'native')
    assert len(obj['tests']) == obj['total'] == obj['passed'] + obj['failed']
    assert obj['failed'] == sum(not t['ok'] for t in obj['tests']) and not obj['diagnostics']
    for t in obj['tests']:
        assert list(t) == item + ['stdout', 'stderr'] and t['ok'] is (t['status'] == 0), t
    return obj

def replay(file, backend, t):
    token = t['replay']
    r = report('test', file, backend, '--filter', t['name'], '--replay', token)
    assert r['replay'] == token and r['seed'] == t['seed'] and r['filter'] == t['name']
    assert r['tests'] == [{k:v for k,v in t.items() if k not in ('seed','cases_run','shrink_steps','replay')}], r

for backend in backends:
    # Observe the actual link and Node invocations for the entire search.
    work = tmp / backend
    work.mkdir()
    tools = ['ld.lld'] if backend == '--tier0' else ['clang']
    if backend == wasm:
        tools.append('node')
    for name in tools:
        wrapper = work / name
        wrapper.write_text('#!/bin/sh\necho '+name+' >> "$LOG"\nexec "'+shutil.which(name)+'" "$@"\n')
        wrapper.chmod(0o755)
    obj = report('test', choices, backend, '--cases', '32', '--shrink',
                 PATH=str(work)+':'+os.environ['PATH'], LOG=str(work/'log'))
    assert (work/'log').read_text().splitlines() == tools
    assert obj['cases'] == 32 and obj['max_shrinks'] == 128 and obj['failed'] == 8
    # Only the target label differs.
    del obj['target']
    if backend == '--tier0':
        reference = obj
    assert obj == reference, obj
    scalar, either, negative, pairs, nested, empty, pure, clock, passing = obj['tests']
    for t, value in [(scalar,17), (either,10), (negative,-10)]:
        assert t['replay'] == f'v1:0:{value}' and t['stdout'] == f'{value}\n' and t['shrink_steps'] > 0, t
    assert scalar['stderr'] == 'ge17\n' and scalar['status'] == 1
    n, a, b = map(int, pairs['replay'].split(':')[2].split(','))
    assert n == 2 and a+b == 150 and pairs['stdout'] == '2\n150\n', pairs
    assert nested['replay'] == 'v1:0:5' and nested['stdout'] == '4824385676517010403\n15\n', nested
    assert empty['replay'] == 'v1:0:' and empty['shrink_steps'] == 0 and empty['stderr'] == 'empty\n'
    assert passing['cases_run'] == 32 and passing['ok']
    assert all(t['cases_run'] == 1 for t in obj['tests'][:-1])
    assert all(t['shrink_steps'] == 0 and not t['replay'] for t in [pure, clock, passing])
    for t in obj['tests'][:6]:
        replay(choices, backend, t)

    # Use a later failing seed to check that the trace, token and case number
    # refer to the first failure, not the start of the search.
    counter = Path('tests/stage8c/fail/counterexample.rn')
    t, = report('test', counter, backend, '--filter=counterexample', '--cases=8', '--max-shrinks=1')['tests']
    assert (t['seed'], t['cases_run'], t['replay']) == (3, 4, 'v1:3:2092789425003139053')
    replay(counter, backend, t)
    # Compare intermediate results as well as the final minimum.
    partial = [report('test', choices, backend, '--filter=pairs', f'--max-shrinks={n}')['tests'][0]
               for n in [1, 8, 16, 32]]
    if backend == '--tier0':
        prefixes = partial
    assert partial == prefixes and partial[0]['stdout'] != pairs['stdout'], partial

    # This seed's first SplitMix64 draw is exactly INT64_MIN.
    opts = ('test', choices, backend, '--seed=3453682501520545093', '--filter=negative')
    assert report(*opts)['tests'][0]['stdout'] == f'{low}\n'
    t, = report(*opts, '--shrink')['tests']
    assert t['replay'] == 'v1:3453682501520545093:-10'
    replay(choices, backend, t)
    for x in (low, high):
        t, = report('test', choices, backend, f'--replay=v1:{low}:{x}', '--filter=either')['tests']
        assert t['stdout'] == f'{x}\n'
    unwind = root / 'unwind.rn'
    opts = ['--emit-ir', tmp/'unwind.ll'] if backend == '--release' else []
    t, = report('test', unwind, backend, '--shrink', *opts)['tests']
    assert t['replay'] == 'v1:0:17' and t['stderr'] == 'unhandled throw: Payload\n'
    replay(unwind, backend, t)

    long = root / 'long.rn'
    t, = report('test', long, backend, '--max-shrinks=1')['tests']
    assert len(t['replay'].split(':')[2].split(',')) == 256 and t['shrink_steps'] <= 1
    assert t['stdout'].splitlines()[-1] == report('test', long, backend)['tests'][0]['stdout'].splitlines()[-1]
    replay(long, backend, t)
    one = report('test', choices, backend, '--filter=scalar', '--max-shrinks', '1', '--shrink')
    t, = one['tests']
    assert one['max_shrinks'] == 1 and t['shrink_steps'] == 0 and t['replay'] == 'v1:0:727', t
    replay(choices, backend, t)
    print('PASS', backend, 'one link, scalar, signed, Vec, nested sim, throw, cap and exact replay', flush=True)

trap = root / 'trap.rn'
t, = report('test', trap, wasm, '--shrink', '--emit-ir', tmp/'trap.ll')['tests']
assert t['replay'] == 'v1:0:17' and t['status'] == 1 and t['stdout'] == '17\n' and not t['stderr']
replay(trap, wasm, t)
print('PASS Wasm trap retains trace', flush=True)

protocol = tmp / 'protocol.rn'
protocol.write_text('''test "argc" with Random {
    let x = Random.next_i64()
    assert(args_len() == 4, "argc")
    assert(args_get(3) == i64_to_str(x), "tape")
}
test "corrupt" with Random {
    let x = Random.next_i64()
    if args_len() == 5 {
        if get_env("BAD") == "missing" { assert(remove_file(args_get(4)), "remove") }
        else { assert(write_file(args_get(4), get_env("BAD")), "corrupt") }
    }
    panic("failure")
}
test "mismatch" with Random {
    let x = Random.range(0, 1000)
    if args_len() == 5 {
        if get_env("CHANGE") == "stdout" { println("recording") }
        if get_env("CHANGE") == "stderr" { eprintln("recording") }
    }
    if get_env("CHANGE") == "status" && args_len() == 4 && args_get(3) != "" { return }
    panic("failure")
}
''')

def runner_error(backend, name, message, **env):
    before = set(Path('/tmp').glob('rayn_??????'))
    raw = run('test', protocol, backend, '--shrink', '--filter', name, '--format=json', status=1, **env)
    obj = json.loads(raw)
    d, = obj['diagnostics']
    assert (d['code'], d['message']) == ('E0005', message), obj
    assert 'tests' not in obj and b'v1:' not in raw, obj
    assert not set(Path('/tmp').glob('rayn_??????')) - before

for backend in backends[:2]:
    t, = report('test', protocol, backend, '--filter=argc', '--replay=v1:0:0', status=0)['tests']
    assert t['status'] == 0 and not t['stderr'], t
    for bad in ['n1', '', 'x1\n', 'n\n', 'r-1\n', 'n0\n'*257]:
        runner_error(backend, 'corrupt', 'invalid or incomplete test trace', BAD=bad)
    runner_error(backend, 'corrupt', 'cannot read test trace', BAD='missing')
    for field in ['status','stdout','stderr']:
        runner_error(backend, 'mismatch', 'test replay did not reproduce the recorded failure', CHANGE=field)
print('PASS native four-argument replay, final verification and malformed trace cleanup', flush=True)

probe = tmp / 'probe.rn'
probe.write_text('''test "probe" with Random {
    let x = Random.range(0, 1000)
    let path = get_env("PROBE")
    let draw = i64_to_str(args_len()) + ":" + i64_to_str(x)
    assert(write_file(path, read_file(path) + draw + "\\n"), "probe")
    assert(x < 17, "ge17")
}
''')
log = tmp / 'draws'
log.touch()
report('test', probe, '--max-shrinks=1', PROBE=str(log))
assert log.read_text().splitlines() == ['4:727','5:727','5:0','4:727']  # search, record, one candidate, final replay
text = run('test', choices, '--filter=scalar', '--cases=32', '--max-shrinks=2', status=1).decode()
assert text == f'''running 1 tests from {choices} (target=native, seed=0, cases=32, shrink=2)
test "scalar" ... FAILED (exit 1, seed 0, case 1/32, shrunk in 1 step)
  363
  ge17
  replay: --replay v1:0:363

test result: FAILED. 0 passed; 1 failed; 8 filtered
''', text
assert b'seed=-5, replay=v1:-5:17)' in run('test', choices, '--filter=scalar', '--replay=v1:-5:17', status=1)
for backend in backends:
    for flag in ['--shrink', '--replay=v1:3:', f'--max-shrinks={high}']:
        assert report('test', choices, backend, '--filter=none', flag, status=0, PATH='')['total'] == 0

def invalid(cmd, *args, message='invalid command or arguments'):
    d, = report(cmd, choices, *args, status=2)['diagnostics']
    assert (d['code'], d['message']) == ('E0001', message), d

for name, values in [('max-shrinks',['0','-1','+1','abc',str(high+1),'']),
                     ('replay',['','v2:0:','v1:','v1:abc:','v1:+1:','v1:0:,1','v1:0:1,','v1:0:1,,2',
                                'v1:0:+1','v1:0: ','v1:0:1:2',f'v1:{low-1}:',f'v1:0:{high+1}',
                                'v1:0:'+','.join(['0']*257)])]:
    for raw in values:
        for args in [(f'--{name}',raw), (f'--{name}={raw}',)]:
            invalid('test', *args, message=f"invalid {name} '{raw}'")
token = '--replay=v1:1:'
for flag in ['--seed=1','--cases=2','--shrink','--max-shrinks=3',token]:
    invalid('test', token, flag)
    invalid('test', flag, token)
for flag in ['--shrink','--max-shrinks=1',token]:
    invalid('test', flag, flag)
    for cmd in ['check','build','run','fmt','outline']:
        invalid(cmd, flag)
invalid('test', '--shrink', wasm, '--tier0', message='--tier0 is not supported with --target=wasm32')
print('PASS budget, text, CLI validation, empty filter and std.json roundtrip')
PY

clang --target=wasm32-unknown-unknown -msimd128 -mtail-call -mbulk-memory -O0 -Xclang -llvm-verify-each \
    -nostdlib -Wl,--no-entry -Wl,--export=_start -Wl,--export=__rayn_run_test_seed \
    -Wl,--export=__rayn_test_tape_push -Wl,--export=__rayn_test_trace_enable \
    -Wl,--export=__rayn_test_trace_len -Wl,--export=__rayn_test_trace_kind -Wl,--export=__rayn_test_trace_val \
    -Wl,-z,stack-size=1048576 "$tmp/trap.ll" build/rayn_rt_wasm.o -o "$tmp/trap.wasm"
node - "$tmp/trap.wasm" <<'JS'
const assert = require('node:assert/strict')
const mod = new WebAssembly.Module(require('node:fs').readFileSync(process.argv[2]))
const imports = WebAssembly.Module.imports(mod)
assert.deepEqual(imports.map(i => i.name).sort(), ['fd_write', 'proc_exit'])
for (const i of imports) assert.equal(i.module, 'wasi_snapshot_preview1')
const guest = new WebAssembly.Instance(mod, {wasi_snapshot_preview1: {
  fd_write(fd, iov, n, written) {
    const view = new DataView(guest.memory.buffer)
    assert.equal(n, 1)
    view.setUint32(written, view.getUint32(iov+4,true), true)
    return 0
  },
  proc_exit(code) { assert.fail('unexpected exit ' + code) }
}}).exports
guest.__rayn_test_tape_push(1012n)
guest.__rayn_test_trace_enable()
assert.equal(guest.__rayn_run_test_seed(0n,0n), 0n)
assert.equal(guest.__rayn_test_trace_len(), 1n)
assert.equal(guest.__rayn_test_trace_kind(0n), 1n)
assert.equal(guest.__rayn_test_trace_val(0n), 12n)
console.log('PASS LLVM verifier, WASI imports and tape exports')
JS

# Track runtime allocations including the recording path, even on hosts
# where LeakSanitizer cannot suspend the process.
cat >"$tmp/alloc.c" <<'C'
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
void *__real_malloc(size_t);
void __real_free(void *);
static void *live[1024];
static size_t count, total;
void *__wrap_malloc(size_t size) {
    void *p = __real_malloc(size);
    assert(p && count < sizeof(live) / sizeof(*live));
    live[count++] = p;
    ++total;
    return p;
}
void __wrap_free(void *p) {
    for (size_t i = 0; i < count; i++) {
        if (live[i] == p) {
            live[i] = live[--count];
            break;
        }
    }
    __real_free(p);
}
__attribute__((destructor)) static void report(void) {
    assert(total > 0);
    printf("outstanding=%zu\n", count);
}
C
clang -O1 "$tmp/unwind.ll" build/rayn_rt.o "$tmp/alloc.c" -Wl,--wrap=malloc,--wrap=free -o "$tmp/unwind.track"
for choice in 16 17; do
    rc=0
    "$tmp/unwind.track" 0 0 "$choice" "$tmp/trace" >"$tmp/out" 2>"$tmp/err" || rc=$?
    test "$(cat "$tmp/out")" = "outstanding=0"
    printf 'r%s\n' "$choice" >"$tmp/expected"
    cmp "$tmp/expected" "$tmp/trace"
    if test "$choice" = 16; then
        test "$rc" = 0 && test ! -s "$tmp/err" || exit 1
    else
        test "$rc" = 1
        printf 'unhandled throw: Payload\n' >"$tmp/expected"
        cmp "$tmp/expected" "$tmp/err"
    fi
    echo "PASS native record --wrap=malloc,--wrap=free choice=$choice outstanding=0"
done

gcc -O1 -fsanitize=address -D_POSIX_C_SOURCE=200809L -c runtime/rayn_rt.c -o "$tmp/rt.o"
instrument() {
    sed -E '/^define /s/ \{$/ sanitize_address {/' "$1" >"$tmp/asan.ll"
    clang -O1 -fsanitize=address -c "$tmp/asan.ll" -o "$tmp/p.o"
    nm -u "$tmp/p.o" | grep -q __asan_report
    gcc -no-pie -fsanitize=address "$tmp/p.o" "$tmp/rt.o" -o "$2"
}
instrument "$tmp/unwind.ll" "$tmp/unwind.asan"
failed=0
for leaks in 0 1; do
    for choice in 16 17; do
        expected=0
        : >"$tmp/expected"
        if test "$choice" = 17; then
            expected=1
            printf 'unhandled throw: Payload\n' >"$tmp/expected"
        fi
        for mode in replay record; do
            set -- 0 0 "$choice,-9223372036854775808,1,2,3,4,5,6,7,8"
            if test "$mode" = record; then
                : >"$tmp/trace"
                set -- "$@" "$tmp/trace"
            fi
            rc=0
            ASAN_OPTIONS=detect_leaks=$leaks "$tmp/unwind.asan" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
            if test "$mode" = record; then
                printf 'r%s\n' "$choice" >"$tmp/expected-trace"
                cmp "$tmp/expected-trace" "$tmp/trace"
            fi
            if test "$rc" = "$expected" && test ! -s "$tmp/out" && cmp "$tmp/expected" "$tmp/err"; then
                echo "PASS native $mode ASan detect_leaks=$leaks choice=$choice"
            else
                echo "FAIL native $mode ASan detect_leaks=$leaks choice=$choice (exit $rc)" >&2
                cat "$tmp/out" "$tmp/err" >&2
                failed=1
            fi
        done
    done
done

instrument build/rayn2.ll "$tmp/rayn2.asan"
export RAYN_STD_PATH="$PWD/std" RAYN_RT_PATH="$PWD/build/rayn_rt.o" RAYN_WASM_RT_PATH="$PWD/build/rayn_rt_wasm.o"
for backend in --tier0 --release --target=wasm32; do
    for option in --shrink --replay=v1:0:17; do
        set -- test "$backend" "$option" --format=json tests/stage9a/unwind.rn
        rc=0
        build/rayn2 "$@" >"$tmp/expected" || rc=$?
        test "$rc" = 1
        rc=0
        ASAN_OPTIONS=detect_leaks=0 "$tmp/rayn2.asan" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
        if test -s "$tmp/err"; then cat "$tmp/err" >&2; exit 1; fi
        test "$rc" = 1
        cmp "$tmp/expected" "$tmp/out"
        echo "PASS compiler ASan $backend $option"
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
