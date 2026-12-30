#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH PYTHONOPTIMIZE
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

test "$(wc -l < runtime/rayn_rt.c)" -le 215
test "$(wc -l < runtime/rayn_rt_wasm.c)" -le 220
start=$(date +%s%N)
sh bench/run_bench.sh --quick --json "$tmp/quick.json" --md "$tmp/quick.md" >"$tmp/out"
elapsed=$(( $(date +%s%N) - start ))
echo "Quick benchmark: $elapsed ns"
test "$elapsed" -lt 15000000000
cmp "$tmp/quick.md" "$tmp/out"
python3 - "$tmp" <<'PY'
from datetime import datetime
import json
import math
from pathlib import Path
import re
import subprocess
import sys

tmp = Path(sys.argv[1])
report = json.loads((tmp/'quick.json').read_text())
md = (tmp/'quick.md').read_text()
assert report['version'] == 1 and report['mode'] == 'quick'
assert report['git_commit'] == subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
datetime.strptime(report['timestamp_utc'], '%Y-%m-%dT%H:%M:%SZ')
env = report['environment']
assert env['cores'] >= 1 and all(env[key] for key in ('os', 'cpu', 'clang', 'node'))
build = report['compile_benchmark']
assert build['target'] == 'bench/sort_introsort.rn' and build['runs'] == 1
assert build['tier0_ms'] > 0 and build['release_ms'] > 0
assert math.isclose(build['speedup'], build['release_ms']/build['tier0_ms'])
assert '| Build target |' in md and '| Workload |' in md
assert '| {target} | {tier0_ms:.3f} | {release_ms:.3f} | {speedup:.2f}× |'.format(**build) in md
rows = report['runtime_benchmarks']
widths = {'soa_simd': 3, 'sort_introsort': 4, 'json_roundtrip': 3, 'tail_call': 2}
assert sorted(row['name'] for row in rows) == sorted(widths)
for row in rows:
    name = row['name']
    assert row['runs'] == 1 and row['parity'] is True
    assert re.fullmatch(r'-?\d+( -?\d+)+', row['checksum'])
    values = list(map(int, row['checksum'].split()))
    assert len(values) == widths[name]
    rayn, c, wasm = (row[k] for k in ('rayn_release_ms', 'c_o2_ms', 'wasm32_node_ms'))
    assert all(math.isfinite(t) and t > 0 for t in (rayn, c, wasm))
    assert math.isclose(row['rayn_vs_c_ratio'], rayn/c)
    assert math.isclose(row['wasm_vs_rayn_ratio'], wasm/rayn)
    assert (f'| {name} | {rayn:.3f} | {c:.3f} | {wasm:.3f} | '
            f'{rayn/c:.2f}× | {wasm/rayn:.2f}× | {row["checksum"]} |') in md
    if name == 'json_roundtrip':
        assert 16384 <= values[2] <= 24576 and values[1] == 30 * values[2]
    if name == 'tail_call':
        assert 0 < values[1] < 4000000
        (tmp/'expected').write_text(row['checksum'] + '\n')
print('PASS quick timings, Markdown, JSON and checksum parity')
PY

build/rayn2 build --release bench/soa_simd.rn --emit-ir "$tmp/soa.ll" -o "$tmp/soa"
grep -Fq 'load <4 x i64>' "$tmp/soa.ll"
grep -Fq 'store <4 x i64>' "$tmp/soa.ll"
if grep -F 'index out of bounds' "$tmp/soa.ll"; then exit 1; fi
build/rayn2 build --release bench/tail_call.rn --emit-ir "$tmp/tail.ll" -o "$tmp/tail"
build/rayn2 build --target=wasm32 bench/tail_call.rn --emit-ir "$tmp/wasm.ll" -o "$tmp/tail.wasm"
test "$(grep -c 'musttail call tailcc' "$tmp/tail.ll")" -ge 4
test "$(grep -c 'musttail call' "$tmp/wasm.ll")" -ge 4
build/rayn2 build --tier0 bench/tail_call.rn -o "$tmp/tier0"
clang -std=c11 -O2 bench/tail_call.c -o "$tmp/c"
for exe in tail tier0 c; do
    (ulimit -s 1024 && "$tmp/$exe") >"$tmp/result"
    cmp "$tmp/expected" "$tmp/result"
done
echo 'PASS SIMD window, native and Wasm musttail, 1 MiB stack'

python3 - "$tmp" <<'PY'
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys
import yaml

readme = Path('README.md').read_text()
assert not re.search(r'\brayn(?:2)?\s+(?:test|fmt|lint|bench)\b|--emit-dts', readme)
seen = set()
for block in re.findall(r'^```[^\n]*\n(.*?)^```', readme, re.M | re.S):
    for line in block.splitlines():
        if 'build/rayn2' not in line:
            continue
        argv = shlex.split(line.replace('$tmp', sys.argv[1]))
        assert argv[0] == 'build/rayn2', line
        result = subprocess.check_output(argv)
        if '--format=json' in argv:
            assert json.loads(result)['ok'] is True
        seen.add(argv[1])
assert seen == {'check', 'build', 'run', 'outline'}, seen
print('PASS README compiler examples')

workflow = yaml.safe_load(Path('.github/workflows/ci.yml').read_text())
assert workflow['on'] == {'push': {'branches': ['main']}, 'pull_request': {}}
job = workflow['jobs']['verify']
assert job['runs-on'] == 'ubuntu-latest'
scripts = []
for step in job['steps']:
    for path in re.findall(r'\bsh\s+(\S+)', step.get('run', '')):
        assert Path(path).is_file(), path
        scripts.append(path)
assert scripts[:10] == ['bootstrap/bootstrap.sh', 'tests/stage2/test_tier0.sh'] + [
    f'tests/stage{s}/test_slice{s}.sh' for s in ('3a','3b','3c','4a','4b','5a','5b','6')]
print('PASS workflow YAML and all referenced scripts')
PY
