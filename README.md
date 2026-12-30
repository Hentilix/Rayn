# Rayn

Rayn is a self-hosting compiled language for agent-assisted programming. Its
compiler runs on x86-64 Linux and builds native executables and Wasm32 modules.
This guide covers the implementation at `d8c63e7`. [DESIGN.md](DESIGN.md)
also describes longer-term goals.

## Quick start

Use x86-64 Linux with glibc development files, Clang and LLD (including
`ld.lld` and `wasm-ld`). On Ubuntu, install the build and test tools with
`sudo apt-get install clang lld binutils time python3 python3-yaml`.
The benchmark runner needs Node.js 22+ and Python 3. The full suite also
needs Bun and GNU coreutils.

From the repository root, allow roughly 30 seconds for the initial build
on a development machine. The last command prints `19`.

```sh
sh bootstrap/bootstrap.sh
build/rayn2 check tests/stage4a/ir/simd.rn
build/rayn2 run tests/stage4a/ir/simd.rn
```

## Six implemented pillars

1. **Ownership and borrowing.** `take`, `mut`, `must` resources, reference
   provenance such as `ref T of(a, b)` and projected receivers such as
   `self.{mut x, y}` make ownership and field access visible at call boundaries.
2. **Effects and errors.** Typed `throws`, `?`, `handle` and effect operations
   (`sync`, `abort`, `ctl`) support explicit control flow. `with sim(seed)`
   supplies deterministic clock and random operations.
3. **Static proofs.** The prover tracks integer difference constraints with a
   difference-bound matrix. Contracts and checked conditions can prove an
   index safe, including a four-lane load inside `while i + 4 <= ps.len()`.
4. **Data layout and tail calls.** `Vec[soa Particle]` stores fields in columns.
   SIMD supports 2 or 4 lanes of `i64` and 16 or 32 lanes of `u8`.
   `become` requests a guaranteed tail call.
5. **Machine-readable tooling.** Versioned JSON diagnostics and a single-file
   outline expose errors and declarations without scraping source text.
6. **Self-hosting and multiple targets.** One front end drives a direct
   x86-64 object emitter and an LLVM IR backend for native and Wasm32 builds.

Scalar types are `i64`, `u8`, `bool`, `str` and `void`. Integer addition,
subtraction and multiplication wrap at 64 bits for `i64`. Division and
remainder guard against zero and signed division overflow.

## Architecture

`rayn0 → rayn1 → rayn2 == rayn3`. Clang compiles the C seed and runtime
objects. The seed builds the first Rayn compiler from `compiler/main.rn`.
Each of the next two generations rebuilds those sources with LLVM emission.
Bootstrap compares both the IR and executable bytes at the fixed point.

| Source | Lines | Role |
|---|---:|---|
| `bootstrap/rayn0.c` | 1773 | C11 seed compiler |
| `compiler/{lexer,ast,parser}.rn` | 926 | Tokens, syntax tree and module loading |
| `compiler/{checker,prover}.rn` | 3344 | Types, ownership and proofs |
| `compiler/effects.rn` | 1187 | Effect lowering |
| `compiler/{x64_backend,llvm_backend}.rn` | 2518 | ELF objects and textual LLVM IR |
| `compiler/{main,diag,outline}.rn` | 754 | Driver and tooling |
| `std/*.rn` | 913 | Four library modules |
| `runtime/rayn_rt.c` | 205 | Native runtime |
| `runtime/rayn_rt_wasm.c` | 131 | Wasm32 runtime |

The eleven compiler files total 8729 lines, measured with `wc -l`. The two
runtime line counts are frozen and checked in CI. Neither target uses a
tracing GC. The Wasm runtime uses a bump allocator for growing vectors and
strings, recycles continuation frames, and imports only
`wasi_snapshot_preview1.fd_write` and `proc_exit`. The compiler rejects
15 host-only builtins for Wasm32.

## CLI

| Command | Behavior |
|---|---|
| `check` | Load modules, type-check and prove contracts for `native` (default) or `wasm32`. |
| `outline` | Parse one file without resolving imports. Accepts no target or tier. |
| `build` | Native requires `-o FILE`. Wasm32 defaults to the input path with a `.wasm` extension. |
| `run` | Build and execute a temporary native program. Pass child arguments after `--`. |

Use `--format=text` (default) or `--format=json` once before the child
argument separator. JSON responses include `version`, `command`, `ok`,
`file` and `diagnostics`. A successful build also reports `output`.
A running child inherits stdout and stderr and supplies the exit status.

- Native `build` and `run` default to Tier 0. `--tier0` emits x86-64 ELF
  objects and links with `ld.lld`, glibc and startup objects including `Scrt1.o`.
  Use `--emit-obj FILE` on a Tier 0 build to keep the object.
- `--release` goes through LLVM IR and `clang -O2 -fuse-ld=lld`.
  On a build, `--emit-ir FILE` and `--emit-llvm FILE` are aliases that select
  LLVM and retain the IR. Choose at most one emission flag.
- `--target=wasm32` uses Clang and `wasm-ld` with `-O2 -mtail-call -msimd128
  -mbulk-memory`, exports `_start` and reserves a 1 MiB stack. It accepts
  LLVM emission and rejects `run`, `--tier0` and `--emit-obj`.
  Targets also accept the two-argument form `--target native`.

```sh
tmp=$(mktemp -d)
build/rayn2 outline --format=json std/json.rn
build/rayn2 check --target=wasm32 --format=json bench/soa_simd.rn
build/rayn2 build --tier0 bench/tail_call.rn -o "$tmp/tail" --emit-obj "$tmp/tail.o"
build/rayn2 build --release bench/soa_simd.rn -o "$tmp/soa" --emit-ir "$tmp/soa.ll"
build/rayn2 build --target=wasm32 bench/tail_call.rn -o "$tmp/tail.wasm"
node bench/run_wasm.cjs "$tmp/tail.wasm" 3
rm -rf "$tmp"
```

`RAYN_STD_PATH` overrides library discovery (the executable's sibling
`std/`, then its parent directory's `std/`). `RAYN_RT_PATH` and
`RAYN_WASM_RT_PATH` override the adjacent runtime object files
`rayn_rt.o` and `rayn_rt_wasm.o`.

## Standard library

All four modules are written in Rayn. Import selected names with
`use std.sort.{sort_i64, is_sorted_i64}`.

| Module | Selected API |
|---|---|
| [std.str](std/str.rn) | Checked byte access and slicing, `find`, `trim`, `split`, `join`, `cmp`, `parse_i64`, `StrErr` |
| [std.sort](std/sort.rn) | `sort_i64`, `sort_str`, `is_sorted_i64`, `is_sorted_str`, `binary_search_i64` (returns −1 on a miss) |
| [std.map](std/map.rn) | `StrMap` and `I64Map` with integer values, seeded constructors, `set`, `get_ref`, `get_or`, `remove` |
| [std.json](std/json.rn) | `parse`, `stringify`, `JsonObject.get` returning `ref Json`, `as_i64`, `as_bool`, `as_str`, `JsonErr` |

JSON supports null, booleans, strings, arrays, objects and signed 64-bit
integers. Fractional and exponent forms are rejected.

## Verification

Run the rows in order from the repository root. Stage 0 through 4B include
449 Rayn source fixtures, counting imported modules.

| Stage | Command | Coverage |
|---|---|---|
| 0–1 | `sh bootstrap/bootstrap.sh --verify` | Fixed point, language fixtures, diagnostics, isolated rebuild, OS and CLI behavior |
| 2 | `sh tests/stage2/test_tier0.sh` | ELF, relocations, Tier 0 fixed points, parity and latency |
| 3A | `sh tests/stage3a/test_slice3a.sh` | Provenance, projected borrows, resource consumption |
| 3B | `sh tests/stage3b/test_slice3b.sh` | Handlers, continuations, errors and simulation |
| 3C | `sh tests/stage3c/test_slice3c.sh` | Contracts, arithmetic proofs and generated guards |
| 4A | `sh tests/stage4a/test_slice4a.sh` | SoA, SIMD, tail calls, traps and stack limits |
| 4B | `sh tests/stage4b/test_slice4b.sh` | Library resolution, standard library, IR and memory checks |
| 5A | `sh tests/stage5a/test_slice5a.sh` | JSON diagnostics and outlines |
| 5B | `sh tests/stage5b/test_slice5b.sh` | Wasm32, Node/Bun parity, WASI and host restrictions |
| 6 | `sh tests/stage6/test_slice6.sh` | Runtime sizes, quick benchmarks, IR, stack, CLI examples and CI YAML |

## Benchmarks

```sh
sh bench/run_bench.sh --quick
sh bench/run_bench.sh --runs 3 --json /tmp/rayn_bench_full.json --md /tmp/rayn_bench_full.md
```

Full mode times compiler builds serially, then builds and runs each workload
with Rayn release, C11 Clang `-O2` and Wasm32 on Node. Quick mode times a
sort build, smoke-builds the compiler with Tier 0, and parallelizes workload
builds across up to four CPUs. It runs every workload once, serially.
Both modes require byte-identical stdout across targets and repetitions.

Native timings include process launch. Wasm timings cover only `_start()`,
including output capture, using one compiled module and a fresh instance per
sample. The first sample is included. Ratios divide elapsed times in the
order shown. Small differences can reflect host load or JIT warm-up.

- **soa_simd** updates 65,536 particles for 400 steps and sums position–velocity
  dot products using four-lane `i64` vectors in Rayn.
- **sort_introsort** sorts 200,000 SplitMix64 keys with duplicates. Both
  versions use median-of-three partitioning, insertion sort and a heap fallback.
- **json_roundtrip** parses a 17,259-byte array of 128 objects, queries fields
  by reference and checks the serialized bytes against the input 30 times.
  The Wasm instance reached 150,863,872 bytes of linear memory in a local
  probe. Deep copies during parsing accumulate in the bump allocator.
- **tail_call** executes four million data-dependent transitions across four
  mutually tail-recursive functions. The C version uses Clang's `musttail`.

Measured 2026-12-30T00:32:07Z on Linux-7.0.0-1022-gcp-x86_64-with-glibc2.39 at d8c63e7.
Intel(R) Xeon(R) CPU @ 2.20GHz (2 CPUs), Ubuntu clang version 18.1.3 (1ubuntu1), Node v24.24.0.
Mode full, median of 3 run(s).

| Build target | Tier 0 (ms) | Release (ms) | Release / Tier 0 |
|---|---:|---:|---:|
| compiler/main.rn | 321.037 | 9022.665 | 28.10× |

| Workload | Rayn release (ms) | C -O2 (ms) | Wasm32 Node (ms) | Rayn / C | Wasm / Rayn | Checksum |
|---|---:|---:|---:|---:|---:|---|
| soa_simd | 62.314 | 57.648 | 67.086 | 1.08× | 1.08× | 283835816600 -3200 -1973 |
| sort_introsort | 31.070 | 26.190 | 59.507 | 1.19× | 1.92× | -9223347813939615989 128 9223335633534536988 3782002492611682443 |
| json_roundtrip | 185.590 | 10.452 | 505.918 | 17.76× | 2.73× | 362160 517770 17259 |
| tail_call | 26.460 | 27.206 | 26.194 | 0.97× | 0.99× | 1711285465 998803 |
