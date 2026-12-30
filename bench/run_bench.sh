#!/bin/sh
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
unset RAYN_STD_PATH RAYN_RT_PATH RAYN_WASM_RT_PATH
python3 - "$tmp" "$(dirname "$0")/.." "$@" <<'PY'
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import re
from statistics import median
import subprocess
import sys
from time import perf_counter_ns

tmp = Path(sys.argv[1]).resolve()
cli = argparse.ArgumentParser(prog='sh bench/run_bench.sh', allow_abbrev=False)
cli.add_argument('--quick', action='store_true')
cli.add_argument('--runs', type=int)
cli.add_argument('--json', type=Path)
cli.add_argument('--md', type=Path)
args = cli.parse_args(sys.argv[3:])
runs = args.runs if args.runs is not None else (1 if args.quick else 3)
if runs < 1 or (args.quick and runs != 1):
    cli.error('runs must be positive and quick mode requires one run')
json_path = args.json and args.json.resolve()
md_path = args.md and args.md.resolve()
if json_path and json_path == md_path:
    cli.error('JSON and Markdown need different paths')
os.chdir(sys.argv[2])

def output(*cmd):
    return subprocess.check_output(cmd, text=True).strip()

env = dict(os=platform.platform(),
           cpu=next(line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines()
                    if line.startswith('model name')),
           cores=int(output('nproc')), clang=output('clang', '--version').splitlines()[0],
           node=output('node', '--version'))
report = dict(version=1, mode='quick' if args.quick else 'full',
              git_commit=output('git', 'rev-parse', 'HEAD'),
              timestamp_utc=datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
              environment=env, runtime_benchmarks=[])

def measure(cmd):
    samples = []
    for i in range(runs):
        start = perf_counter_ns()
        data = subprocess.check_output(cmd)
        samples.append(perf_counter_ns() - start)
        if i and data != first:
            sys.exit(f'{cmd}: stdout changed on run {i+1}')
        first = data
    return first, median(samples) / 1e6

compiler = ['build/rayn2', 'build']
target = 'bench/sort_introsort.rn' if args.quick else 'compiler/main.rn'
tier0 = measure([*compiler, '--tier0', target, '-o', tmp/'fast'])[1]
release = measure([*compiler, '--release', target, '-o', tmp/'optimized'])[1]
report['compile_benchmark'] = dict(target=target, runs=runs, tier0_ms=tier0,
                                   release_ms=release, speedup=release/tier0)
if args.quick:
    subprocess.run([*compiler, '--tier0', 'compiler/main.rn', '-o', tmp/'compiler'], check=True)

names = ['soa_simd', 'sort_introsort', 'json_roundtrip', 'tail_call']
jobs = []
# Start the two longest builds first. Time execution only after all builds finish.
for name in sorted(names, key=lambda name: name != 'json_roundtrip'):
    src = 'bench/' + name
    jobs.extend([
        [*compiler, '--release', src+'.rn', '-o', tmp/name],
        [*compiler, '--target=wasm32', src+'.rn', '-o', tmp/(name+'.wasm')],
        ['clang', '-std=c11', '-O2', src+'.c', '-o', tmp/(name+'.c-bin')],
    ])
with ThreadPoolExecutor(max_workers=min(4, env['cores']) if args.quick else 1) as pool:
    list(pool.map(subprocess.check_call, jobs))

for name in names:
    native, rayn = measure([tmp/name])
    reference, c = measure([tmp/(name+'.c-bin')])
    result = json.loads(subprocess.check_output(
        ['node', 'bench/run_wasm.cjs', tmp/(name+'.wasm'), str(runs)]))
    wasm = result['median_ns'] / 1e6
    if native != reference or native != result['stdout'].encode():
        sys.exit(f"{name}: stdout mismatch: {native!r}, {reference!r}, {result['stdout']!r}")
    if not re.fullmatch(rb'-?[0-9]+( -?[0-9]+)+\n', native):
        sys.exit(f'{name}: invalid checksum: {native!r}')
    report['runtime_benchmarks'].append(dict(
        name=name, runs=runs, parity=True, checksum=native.decode().rstrip('\n'),
        rayn_release_ms=rayn, c_o2_ms=c, wasm32_node_ms=wasm,
        rayn_vs_c_ratio=rayn/c, wasm_vs_rayn_ratio=wasm/rayn))

lines = [
    f"Measured {report['timestamp_utc']} on {env['os']} at {report['git_commit'][:7]}.",
    f"{env['cpu']} ({env['cores']} CPUs), {env['clang']}, Node {env['node']}.",
    f"Mode {report['mode']}, median of {runs} run(s).", '',
    '| Build target | Tier 0 (ms) | Release (ms) | Release / Tier 0 |',
    '|---|---:|---:|---:|',
    f'| {target} | {tier0:.3f} | {release:.3f} | {release/tier0:.2f}× |', '',
    '| Workload | Rayn release (ms) | C -O2 (ms) | Wasm32 Node (ms) | Rayn / C | Wasm / Rayn | Checksum |',
    '|---|---:|---:|---:|---:|---:|---|',
]
for row in report['runtime_benchmarks']:
    lines.append(('| {name} | {rayn_release_ms:.3f} | {c_o2_ms:.3f} | {wasm32_node_ms:.3f} | '
                  '{rayn_vs_c_ratio:.2f}× | {wasm_vs_rayn_ratio:.2f}× | {checksum} |').format(**row))
md = '\n'.join(lines) + '\n'
if json_path:
    json_path.write_text(json.dumps(report, indent=2) + '\n')
if md_path:
    md_path.write_text(md)
sys.stdout.write(md)
PY
