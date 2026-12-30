#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
ln -s "$(command -v ld.lld)" "$tmp/bin/ld.lld"

cat >"$tmp/run.cjs" <<'JS'
const assert = require('node:assert/strict')
const fs = require('node:fs')
const mod = new WebAssembly.Module(fs.readFileSync(process.argv[2]))
const imports = WebAssembly.Module.imports(mod)
assert.deepEqual(imports.map(x => x.name).sort(), ['fd_write', 'proc_exit'])
for (const entry of imports) {
    assert.equal(entry.module, 'wasi_snapshot_preview1')
    assert.equal(entry.kind, 'function')
}
const {memory, _start} = new WebAssembly.Instance(mod, {wasi_snapshot_preview1: {
    fd_write(fd, iov, count, written) {
        assert.equal(count, 1)
        const view = new DataView(memory.buffer)
        const ptr = view.getUint32(iov, true)
        const size = view.getUint32(iov + 4, true)
        view.setUint32(written, fs.writeSync(fd, new Uint8Array(memory.buffer, ptr, size)), true)
        return 0
    },
    proc_exit(code) { process.exit(code) }
}}).exports
_start()
JS

python3 - "$tmp" <<'PY'
import json
import math
import os
from pathlib import Path
import random
import re
import struct
from subprocess import run
import sys

tmp = Path(sys.argv[1])
root = Path('tests/stage7a')
compiler = Path('build/rayn2').resolve()

def execute(*args, status=0, stderr=b'', **env):
    p = run(args, capture_output=True, timeout=30, env={**os.environ, **env})
    assert p.returncode == status and p.stderr == stderr, p
    return p.stdout

def bits(x):
    return struct.unpack('<q', struct.pack('<d', float(x)))[0]

def parity(src, values, trap=False):
    name = src.stem
    tier0 = tmp/name
    obj = tmp/(name+'.o')
    native = tmp/(name+'.native')
    wasm = tmp/(name+'.wasm')
    ir = tmp/(name+'.ll')
    wir = tmp/(name+'.wasm.ll')
    execute(compiler, 'check', src)
    execute(compiler, 'build', '--tier0', src, '--emit-obj', obj, '-o', tier0, PATH=str(tmp/'bin'))
    execute(compiler, 'build', '--release', src, '--emit-ir', ir, '-o', native)
    execute(compiler, 'build', '--target=wasm32', src, '--emit-ir', wir, '-o', wasm)
    assert 'libm.so' not in execute('readelf', '-d', native).decode()
    expected = ''.join(f'{n}\n' for n in values).encode()
    for cmd in [(tier0,), (native,), ('node', tmp/'run.cjs', wasm), ('bun', tmp/'run.cjs', wasm)]:
        out = execute(*cmd, status=int(trap), stderr=b'float to int overflow\n' if trap else b'')
        assert out == expected, (cmd, out, expected)
    execute('clang', '--target=wasm32-unknown-unknown', '-msimd128', '-mtail-call', '-O0',
            '-Xclang', '-llvm-verify-each', '-S', wir, '-o', tmp/(name+'.s'))
    print('PASS Tier 0 / Release / Node / Bun', name)
    return [ir.read_text(), wir.read_text()], execute('objdump', '-dr', obj).decode()

def instructions(asm, names):
    for op in names.split():
        assert re.search(r'\b'+op+r'\b', asm), op

# The compiler itself has no floating-point code or intrinsic declarations.
for line in Path('build/rayn2.ll').read_text().splitlines():
    if line.startswith('declare '):
        assert 'double' not in line and 'f64' not in line, line

literals = [
    '0.0', '0e999', '-0.0', '0.1', '0.2', '0.3', '3.141592653589793', '1e6',
    '1.5e-10', '1.0E+20', '5e-324', '2.5e-324', '2.5000000000000001e-324',
    '2.225073858507201e-308', '2.2250738585072014e-308', '1.7976931348623157e308',
    '9007199254740993.0', '9007199254740995.0', '1e-999999999999999999999',
    '0.' + '0'*1500 + '1e1501', '1' + '0'*1500 + 'e-1500',
]
# 2.5e-324 is above the midpoint. Use the exact decimal for 2^-1075.
assert bits('2.5e-324') == 1
for m in (1, 3, 2**53 - 1):
    for d in (-1, 0, 1):
        literals.append(str(m * 5**1075 + d) + 'e-1075')
rng = random.Random(7)
for _ in range(80):
    n = rng.randrange(1, 400)
    literals.append(str(rng.randrange(10**(n-1), 10**n)) + 'e' + str(rng.randrange(-323, 309)-n))
src = tmp/'literals.rn'
src.write_text('fn main() {\n' + ''.join(f'println(i64_to_str(({s}).to_bits()))\n' for s in literals) + '}\n')
irs, _ = parity(src, list(map(bits, literals)))
for ir in irs:
    assert '@llvm.fabs' not in ir and '@llvm.sqrt' not in ir and '@llvm.vector.reduce' not in ir
print('PASS', len(literals), 'decimal encodings against Python binary64')

expected = [bits(((0.1+0.2)-0.1)*4/2), bits(math.sqrt(2)), bits(math.inf), bits(-math.inf)]
irs, asm = parity(root/'pass/scalar.rn', expected + [0x7ff8000000000000]*4)
instructions(asm, 'movsd addsd subsd mulsd divsd sqrtsd ucomisd setnp setp cvtsi2sd cvttsd2si')
for ir in irs:
    for op in ['fadd', 'fsub', 'fmul', 'fdiv', 'fneg', 'fcmp oeq', 'fcmp une', 'fcmp olt',
               'fcmp ole', 'fcmp ogt', 'fcmp oge', 'bitcast', 'fptosi']:
        assert op + ' double ' in ir, op
    for token in ['sitofp i64', 'uitofp i8', 'bitcast i64', '@llvm.sqrt.f64', '@llvm.fabs.f64',
                  '0xC3E0000000000000', '0x43E0000000000000', 'float to int overflow']:
        assert token in ir, token
    assert 'division by zero' not in ir and 'division overflow' not in ir

irs, asm = parity(root/'ir/window.rn', [bits(-6), bits(6), bits(-0.0), bits(3)])
instructions(asm, 'addpd subpd mulpd divpd addsd sqrtsd movdqu')
assert 'rn_panic' not in asm
for ir in irs:
    for width in (2, 4):
        assert re.search(rf'load <{width} x double>, ptr .*, align 8', ir)
        assert re.search(rf'store <{width} x double> .*, ptr .*, align 8', ir)
    for op in ['fadd', 'fsub', 'fmul', 'fdiv', 'fneg']:
        assert op + ' <4 x double>' in ir, op
    assert '@llvm.vector.reduce.fadd.v4f64(double 0x8000000000000000,' in ir
    assert 'reassoc' not in ir and '@llvm.fabs' not in ir
    assert 'index out of bounds' not in ir and 'call void @rn_panic' not in ir
print('PASS DBM window, SIMD reductions, SSE2 and intrinsic declarations')

mixed = root/'pass/mixed.rn'
irs, _ = parity(mixed, [bits(200004)])
for ir in irs:
    assert '@llvm.vector.reduce.fadd.v2f64(double 0x8000000000000000,' in ir
    assert ir.count('musttail call ') == 2
assert len(re.findall(r'^\s*return_call\s', (tmp/'mixed.s').read_text(), re.M)) == 2
outline = json.loads(execute(compiler, 'outline', '--format=json', mixed))
assert outline['ok'] and not outline['diagnostics']
assert outline['types'][0]['fields'][0]['type'] == 'f64'
assert outline['impls'][0]['methods'][1]['ret'] == 'ref f64'
assert next(f for f in outline['functions'] if f['name']=='go')['ret'] == 'Simd[f64, 4]'
assert [o['ret'] for o in outline['effects'][0]['ops']] == ['f64', 'f64']
print('PASS outline, effects, borrows, Wasm return_call')

for src in sorted((root/'runtime_fail').glob('*.rn')):
    parity(src, [], trap=True)

failures = sorted((root/'fail').glob('*.rn'))
for src in failures:
    expected = src.read_text().splitlines()[0].split('// EXPECT_ERROR: ')[1]
    obj = json.loads(execute(compiler, 'check', '--format=json', src, status=1))
    assert not obj['ok']
    d, = obj['diagnostics']
    assert d['file'] == str(src) and d['code'] == 'E0301' and d['message'] == expected, d
    error = f"{src}:{d['line']}:{d['col']}: error: {expected}\n"
    assert execute(compiler, 'check', src, status=1, stderr=error.encode()) == b''
print('PASS', len(failures), 'exact text and JSON diagnostics')
PY
