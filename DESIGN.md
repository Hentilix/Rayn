# Rayn — Language Design Specification

> **定位**：一门**专为智能体编程（Agent Coding）而生**的编译型、零 GC、100% 自举通用编程语言。  
> **核心目标**：以**签名即契约**的模块化静态保证、**亚毫秒级直出原生码**的开发闭环、**数据导向 + 证明驱动优化**的极限性能，全面超越 Blood 与 Grace。

---

## 1. 设计哲学与核心矛盾的工程解法

将 Rust、汇编、C++、Python、Java、TypeScript 的优点融合在一门语言里，本质上存在 5 组经典张力。Rayn 不做堆砌，而是用**正交原语**逐一化解：

| 经典矛盾 | 传统语言的妥协 | Rayn 的正交解法 |
|---|---|---|
| **Rust 级内存安全 vs. Python 级简洁** | 要么写满 `'a` 生命周期注解，要么引入 GC | **无 `'a` 的模块化 Provenance（`ref T of(a, b)`）+ 字段拆分借用（`self.{mut x}`）**。单源借用自动省略（覆盖 ~95% 签名）；无分号冗余、前导点枚举 `.Some(x)`、局部类型推断 |
| **汇编级迅捷 vs. 默认内存安全** | 性能代码退回大量 `unsafe` / C FFI | **零开销值语义 + `soa struct` 布局原语 + 一等 `Simd[T, N]` + `become` 强制尾调用 + 静态证明消除越界/溢出检查**；普通安全代码即可逼近手写汇编，仅在受 `cap` 管控的 `unsafe` 块允许裸指针/内联汇编 |
| **C++ 级表达力 vs. Agent 低幻觉率** | C++ 一件事有 8 种写法，LLM 极易写错 | 保留 **泛型单态化、值语义、`comptime` 反射、运算符 Trait**，但强制 **Canonical Form（规范唯一写法）**：禁止隐式拷贝、禁止隐式窄化转换、禁止通配符导入、用 `Vec[T]` 消除 `< >` 语法二义性 |
| **Java 级工程扎实 vs. 冗长样板** | 大量接口/DI/DTO 样板代码 | **目录即模块 + 两级可见性 + 显式 `use` + 内置工具链**（`check/test/run/build/fmt/lint/outline/bench`），同时用**代数效应**取代 DI 框架，用 **`comptime` 反射**取代运行时反射与代码生成器 |
| **TypeScript 级全栈一致 vs. 编译型零 GC** | 前后端割裂或全栈承受 JS/GC 开销 | **多目标同源编译**：后端直出原生机器码，前端零 `wasm-ld` 直出 Wasm32 + 自动生成 `.d.ts`/ESM 绑定，共享数据模型、校验逻辑与编译期 `html {}` / RPC 契约 |

---

## 2. 为什么 Rayn 能比 Grace 更快（架构级加速依据）

“比 Grace 快 100 倍”不能靠口号，必须拆解到 **开发编译速度（Edit -> Verdict）** 与 **运行时吞吐（Execution Speed）** 两个维度，并给出可验证的底层机制：

### 2.1 编译与验证速度：目标比 Grace 默认路径快 **50×–100×**
- **Grace 的瓶颈**：Grace 默认 `build`/`run` 需要把代码生成为文本 LLVM IR（`.ll`），再 fork 外部 `clang` 进程解析、优化并调用链接器，单次增量运行通常在 **80ms–300ms**。
- **Rayn 的解法（Tier 0 Direct Native Backend）**：
  1. **零外部进程 Dev 后端**：Rayn 编译器内部集成轻量级线性扫描寄存器分配器（Linear Scan）与 **x86-64 机器码直接发射器**，直接生成可执行 ELF-64（或 `mmap` 内存直跑），**不启动 `clang`、不启动 `ld`、不落盘中间文本 IR**，实现 **1ms–5ms** 级增量检查与执行。
  2. **签名哈希防火墙（BLAKE3 Interface Hash）**：所有权（Provenance）、副作用、前置条件全部由函数签名封闭表达。修改函数体只要签名不变，**零调用方重查、零下游重编**。
  3. **Flat-SoA 内存布局编译器**：编译器自身的 Token、AST、Symbol、Type、IR 全部采用扁平数组（Structure of Arrays）与 Arena 一次性分配，零指针追踪、零逐节点释放，L1/L2 缓存命中率最大化。

### 2.2 运行时速度：目标在核心基准上比 Grace 快 **2×–10×+**
- **Grace 的瓶颈**：Grace 有约 850KB 的 C 运行时（`runtime/*.c`）承载容器、JSON/TOML/YAML、哈希表与字符串操作，跨 FFI 边界阻断了 LLVM 的内联、标量替换（SROA）和循环向量化。
- **Rayn 的解法（Tier 1 Release Backend + 语言级 DOD）**：
  1. **纯 Rayn 零边界标准库**：热路径容器（`Vec`, `Str`, `Map`, `Arena`, `Sort`, `Json`）全部用纯 Rayn 编写，**彻底消除跨 C ABI 边界**，允许 LLVM `-O3` + ThinLTO 全程内联与逃逸分析。
  2. **语言级 `soa struct` 与显式 SIMD**：内置 `soa Vec[Entity]` 自动将结构体数组转置为列式存储，直接契合 AVX2/FMA 向量化。
  3. **Proof-Guided Optimization（证明驱动优化）**：静态关系验证器（Octagon/DBM）证出的 `0 <= i < len`、`d != 0`、`noalias` 结论，不仅在 IR 层直接消除 bounds/overflow 检查，还发射 LLVM `llvm.assume` / `inbounds` / `nuw` / `nsw` 元信息喂给优化器。
  4. **逃逸分析 + 栈拆箱 + Scratch Arena**：短生命周期 `Vec`/`Str` 在未逃逸时直接栈分配或走 O(1) Arena Bump，零 `malloc`/`free`。

---

## 3. 专为 Agent Coding 而生的 6 大原生特性

1. **机器优先的结构化诊断（`--format=json`）**  
   每条错误包含：稳定错误码（如 `E0301`）、精确字节/行列范围、因果链路（如借用冲突的源绑定与可变借用点）、以及可直接应用的 `suggested_edits`（精确替换补丁），最大化降低 Agent 试错轮次。
2. **上下文预算友好的模块大纲（`rayn outline`）**  
   一键导出任意模块/包的完整签名契约（类型、Provenance、字段投影、Effect、Error、`requires`/`ensures`），Agent **无需读取函数体源码**即可准确调用，节省 80%+ 上下文 Token。
3. **亚秒级 Reaching-Test 闭环（`rayn test --affected`）**  
   维护函数级调用依赖图，修改任意函数后仅重跑可达测试；配合 Tier 0 直出机器码，形成“改代码 → 5ms 级反馈”的高频自验证循环。
4. **内置 Property Testing + 自动缩减（Shrinking）+ `--replay`**  
   测试失败时自动将随机输入缩减至最小反例并打印确定性重放令牌，直接把最小复现塞给 Agent。
5. **原生确定性仿真（`with sim(seed)`）**  
   时钟、随机数、并发任务调度、文件系统、网络全部由代数效应驱动，同一份业务代码在原生机器码下可 100% 确定性复现并发竞争与边界场景。
6. **唯一规范格式（Canonical Grammar + `rayn fmt`）**  
   无二义 LL(1)/Pratt 文法、无隐式转换、无通配符导入，让 LLM 的代码生成空间收敛到唯一正确形态。

---

## 4. 语言核心架构（7 大支柱）

### 支柱 1：模块化所有权与无 `'a` Provenance
- **绑定与传参模式**：
  - `let x = 1` 不可变；`var x = 1` 可变。
  - 参数默认共享借用（`x: T`）；独占可变借用显式写 `mut x: T`（调用处 `f(mut x)`，方法接收者自动推导）；转移所有权显式写 `take x: T`（调用处 `f(take x)`，临时值与 `copy` 类型省略）。
- **无 `'a` 的模块化 Provenance**：
  ```rayn
  // 单源借用自动省略 provenance：返回值默认 of(s)
  pub fn trim_head(s: str) -> ref str { ... }

  // 多源借用显式声明来源集合（无 'a 生命周期变量）
  pub fn pick(a: str, b: str, first: bool) -> ref str of(a, b) {
      if first { a } else { b }
  }
  ```
- **模块化字段拆分借用（Split-Borrow Projection）**：
  ```rayn
  impl Game {
      pub fn tick(self.{mut score, level}) {
          self.score += u64.from(self.level) * 10
      }
  }
  ```
  调用方在持有 `g.name` 借用的同时调用 `g.tick()` 合法且完全模块化，修改函数体绝不破坏调用方。
- **三层资源模型（零 `_linear` API 重复）**：
  1. `copy struct`：按位拷贝值类型（默认 `<= 64B`）。
  2. 普通 `struct`（Affine RAII）：唯一所有权，NLL 末次使用即自动释放（含 `Vec`, `Str`, `Map`, `Shared`, `Mutex`, `Channel`）。
  3. `must struct`（协议义务）：如 `File`、`Tx`、`Task[T]`，必须被 `take self` 终结方法显式消费；泛型容器自动继承元素的 `must` 约束，搭配 `use mut f = File.open(p)?` 自动执行带错误传播的 LIFO 关闭。

### 支柱 2：统一类型化代数效应（Algebraic Effects）
用一套正交原语统一错误处理、依赖注入、生成器与并发：
- `abort`（如 `Fail[E]`，语法糖 `throws E1 | E2`）：编译为双返回值（Tagged Result ABI），热路径 **0 ns** 额外开销。
- `sync`（如 `Clock`, `Fs`, `Log`, `Random`）：静态可知处理器时全单态化内联（**0 ns**），多态时走 Evidence Vector 单次间接调用。
- `ctl`（如 `Yield[T]`, `Async`）：线性单次续体（One-Shot Continuation，保证与零 GC 所有权 100% 兼容），编译为无栈状态机（Wasm 友好）。
- 纯函数默认 `with {}`，保证引用透明、可缓存、可在 `comptime` 执行。

### 支柱 3：Zero-Silent-Clone 与安全默认
- `v.get(i)` / `m.get(k)` 返回 `Option[ref T]`（O(1) 零分配）；`v[a..b]` / `s[a..b]` 永远返回借用切片；深拷贝只能显式 `.clone()`。
- `Map[K, V]` 默认使用带随机种子的 keyed hash（防 HashDoS），在 `with sim(seed)` 下自动继承仿真种子以保证确定性。
- 算术默认溢出检查（静态证明通过时自动消除）；显式 `.wrapping_add` / `@overflow(wrap)`；数值转换严格区分 `from`（无损）、`try_from`（检查）、`truncate`/`saturate`（显式有损）。
- 强制尾调用：`become f(...)`，在 Tier 0/Tier 1（LLVM `musttail`）/Wasm（`return_call`）均保证 O(1) 栈空间。

### 支柱 4：数据导向（DOD）与一等 SIMD
- `soa struct Particle { x: f32, y: f32, vx: f32, vy: f32 }`：`Vec[soa Particle]` 在内存中按列连续排布，循环自动满足 AVX2/FMA 向量化条件。
- 一等定宽向量 `Simd[f32, 8]` / `Simd[u8, 32]`，直接映射到目标架构 SIMD 指令（x86-64 AVX2 / ARM64 NEON / Wasm SIMD128）。

### 支柱 5：轻量级静态关系验证器（Octagon / DBM，无 SMT）
- 在微秒级静态追踪变量间差分约束（`x - y <= c`、`0 <= i < v.len()`、`d != 0`）。
- 支持 `requires` / `ensures` 静态前置/后置契约（支持 Trait 与 Effect 方法）；不可静态证明的边界显式写 `check cond else throw .Err`，一次运行时检查即向后续控制流注入静态证明。
- 所有证明结果直接传递到代码生成层，消除冗余边界/溢出检查。

### 支柱 6：纯 `comptime` 与全栈多目标编译
- **纯 `comptime`**：编译期可求值纯函数与类型反射（`comptime for field in Type.fields(T)`），自动实现零样板 JSON/二进制序列化、SQL/路由校验，结果内容寻址缓存。
- **三档编译后端**：
  - **Tier 0 (`rayn run` / `rayn test`)**：编译器直出 x86-64 ELF-64 / 内存可执行代码，毫秒级冷启动。
  - **Tier 1 (`rayn build --release`)**：发射强元信息 LLVM IR，调用 `clang 18 -O3 -march=native -flto=thin -fuse-ld=lld` 生成极限性能原生二进制。
  - **Tier 2 (`rayn build --target wasm32`)**：纯 Rayn 直出极小 WebAssembly 1.0 二进制 + 自动生成 `.d.ts` / ESM 绑定，支持同构 `html {}` 与前端交互。

### 支柱 7：模块、包与最小权限能力沙箱
- **目录即模块**，显式 `use pkg.mod.{A, B}`，禁止 `use *`。
- **两级可见性**：默认包内私有、`pub` 公开导出（结构体字段额外支持 `pub(read)`）。
- **零环境权限（Zero Ambient Authority）**：所有包默认 `caps: []`（纯计算），文件/网络/时钟/FFI 必须显式授权并支持细粒度衰减（如 `fs.scoped_dir("/tmp/work", .ReadOnly)`）。

---

## 5. 自举架构与物理工具链（基于本机真实环境）

本机已确认具备：`clang 18.1.3`、`lld 18.1.3`、`wasm-ld 18.1.3`、Intel Xeon x86-64（支持 `AVX2` / `FMA` / `BMI2` / `AES` / `POPCNT`）。

### 三阶段不动点自举路径（Fixed-Point Bootstrap）
1. **Stage 0 (`bootstrap/rayn0.c` -> `build/rayn0`)**  
   用极简、零第三方依赖的标准 C11 编写最小引导编译器 `rayn0`（仅覆盖编写 Rayn 编译器所需的 Core 子集：Lexer、Pratt Parser、Type/Ownership 基础检查、LLVM IR / C-ABI 发射器），由 `clang -O2` 一秒内编译出 `build/rayn0`。
2. **Stage 1 (`compiler/*.rn` -> `build/rayn1`)**  
   用纯 Rayn 编写完整自举编译器（词法、语法、Flat-SoA AST、模块化 Provenance 检查、代数效应、DBM 证明器、Tier 0 x86-64 直出后端、Tier 1 LLVM IR 后端、Tier 2 Wasm32 后端、CLI & JSON 诊断），使用 `build/rayn0` 编译 `compiler/*.rn` 得到 `build/rayn1`。
3. **Stage 2 & 不动点验证 (`build/rayn1` 编译自身 -> `build/rayn2` -> `build/rayn3`)**  
   - 用 `build/rayn1` 编译 `compiler/*.rn` 产出 `build/rayn2`；
   - 用 `build/rayn2` 编译 `compiler/*.rn` 产出 `build/rayn3`；
   - 强制校验 **`sha256(rayn2) == sha256(rayn3)`**（比特级完全一致，证明自举闭环无宿主污染）。

---

## 6. 执行契约（开发前确认基准）

### 6.1 目标与非目标
- **目标**：
  1. 实现 100% 比特级不动点自举的 `rayn` 编译型语言（Stage 0 -> Stage 1 -> Stage 2 == Stage 3）。
  2. 实现 Tier 0 直出 x86-64 后端（毫秒级 `run`/`test`）与 Tier 1 LLVM `-O3` 后端（极致运行性能），以及 Tier 2 直出 Wasm32 + TS 绑定。
  3. 实现模块化 Provenance、字段拆分借用、统一代数效应（`abort`/`sync`/`ctl`）、`must` 义务、DBM 静态证明器、`soa`/SIMD、以及 Agent 专用工具链（`--format=json`、`rayn outline`、增量缓存与属性测试）。
  4. 建立透明、可复现的自动化基准测试套件，与 C (`clang -O3`) 及 Grace 同台实测编译耗时与运行吞吐。
- **非目标（首期不做）**：
  - 不自研桌面 GPU/窗口 GUI 框架（聚焦语言内核、标准库、CLI、Web/Wasm 与后端性能）。
  - 不引入重型外部 SMT 求解器（如 Z3）。
  - 不把核心数据结构/标准库热路径塞进巨型 C runtime 里“作弊提速”。

### 6.2 仓库目录与接口契约
```text
/home/henti/projects/rayn/
├── DESIGN.md               # 本设计文档
├── bootstrap/
│   ├── rayn0.c             # Stage 0 最小 C11 引导编译器
│   └── bootstrap.sh        # 一键 Stage0 -> Stage1 -> Stage2 == Stage3 不动点验证脚本
├── compiler/               # 100% 纯 Rayn 自举编译器
│   ├── main.rn             # CLI 入口 (check/run/build/test/outline/fmt/bench)
│   ├── lexer.rn            # UTF-8 词法器
│   ├── ast.rn              # Flat-SoA AST & Arena 符号表
│   ├── parser.rn           # LL(1) + Pratt 解析器
│   ├── checker.rn          # 类型 + 模块化 Provenance + 效应 + must 检查
│   ├── prover.rn           # Octagon/DBM 静态关系证明器
│   ├── x64_backend.rn      # Tier 0 零 clang 直出 x86-64 ELF-64 后端
│   ├── llvm_backend.rn     # Tier 1 强元信息 LLVM IR 后端
│   ├── wasm_backend.rn     # Tier 2 直出 Wasm32 + .d.ts 后端
│   └── diag.rn             # 人类可读 + --format=json 机读诊断与补丁
├── std/                    # 纯 Rayn 零 FFI 边界标准库 (core/vec/str/map/arena/simd/io/json/test)
├── runtime/                # 极薄 OS syscall / 入口垫片（严格限制在最小启动与 OS 桥接）
├── tests/                  # 单元测试、负例编译测试（所有权/效应/DBM）、自举测试
└── bench/                  # 与 C / Grace 同口径对比的编译速度与运行速度基准
```

### 6.3 垂直切片开发路线
- **Slice 0 — Stage 0 引导编译器与最小可运行闭环**：完成 `bootstrap/rayn0.c`，支持核心子集（函数、结构体、枚举、数组/`Vec`、字符串、控制流、文件 I/O），产出可执行原生程序并跑通基础测试集。
- **Slice 1 — 100% 比特级自举闭环（Stage 1 -> Stage 2 == Stage 3）**：用纯 Rayn 重写编译器（`lexer`/`ast`/`parser`/`checker`/`llvm_backend`/`main`），跑通 `bootstrap/bootstrap.sh`，达成 `sha256(rayn2) == sha256(rayn3)`。
- **Slice 2 — Tier 0 零 Clang 直出 x86-64 后端（编译速度突破）**：实现 `x64_backend.rn`，使 `rayn run`/`rayn test` 跳过 `clang`/`ld` 直出 ELF-64，实测单文件编译+运行耗时压至 **< 5ms**。
- **Slice 3 — 核心安全与表达力引擎**：落地模块化 Provenance（`ref T of(...)`）、字段拆分借用（`self.{mut f}`）、`must` 义务、统一代数效应（`abort`/`sync`/`ctl` + `with sim(seed)`）及 DBM 静态越界/溢出消除。
- **Slice 4 — 性能核武器与纯 Rayn 标准库**：落地 `soa struct`、一等 `Simd[T, N]`（AVX2）、`become` 强制尾调用、Proof-Guided LLVM 元信息注入，以及纯 Rayn 零边界 `std/`（`Vec`/`Str`/`Map`/`Json`/`Sort`）。
- **Slice 5 — 全栈 Wasm32 + Agent 工具链**：落地 `wasm_backend.rn`（零 `wasm-ld` 直出 `.wasm` + `.d.ts`）、`--format=json` 诊断补丁、`rayn outline`、签名哈希增量缓存与 Reaching-Test + Property Shrinking。
- **Slice 6 — 实测对标与极限压榨**：运行 `bench/`，同机同口径对比 `clang -O3`、Grace 与 Rayn 的**编译耗时**与**运行吞吐**，按实测热点持续迭代优化。

### 6.4 可执行验收标准（每切片均须终端实测通过）
- 自举不动点验收：`sh bootstrap/bootstrap.sh --verify` 返回 `0` 且输出 `STAGE2_SHA256 == STAGE3_SHA256`。
- 编译/负例/全量测试：`./build/rayn test tests/` 全部通过（含所有权拒绝、借用逃逸拒绝、效应缺失拒绝、DBM 越界证明通过等正反用例）。
- 编译速度验收：`./build/rayn run --tier0 bench/hello.rn` 实测墙钟耗时 `< 10ms`（目标 `< 5ms`）。
- 运行性能验收：`bench/run_bench.sh` 在数值计算、排序、哈希表、JSON 解析、尾递归 VM 等核心项上生成真实可复现数据，不造假、不跳测。
- 全栈 Wasm 验收：`./build/rayn build --target wasm32 examples/math.rn` 产出合法 `.wasm` + `.d.ts` 并由本机 `bun` 加载执行通过。

### 6.5 禁止事项
1. **严禁伪自举**：不得让 `rayn1`/`rayn2` 在运行时悄悄调用 `rayn0` 或隐藏的 Python/Go 脚本。
2. **严禁把标准库热路径藏进巨型 C runtime 刷跑分**：`runtime/` 仅保留极薄 OS/syscall 启动垫片，核心数据结构与算法必须用纯 Rayn 实现。
3. **严禁跳过负例测试或静默吞错**：所有权/效应/DBM 检查器必须用真实会报错的负例验证拒绝行为。
4. **严禁造假基准数据**：所有性能对比数据必须由当前机器上的真实命令输出生成。
