# `agent-driver` AI-Native Evaluation Baselines & Failure Registry

- **配套规范**：[`docs/design/agent-driver-ai-eval-spec.md`](../design/agent-driver-ai-eval-spec.md)
- **用途**：
  1. 持久化每次正式 AI-Native Smoke Regression 的量化基线（`pass@1`、Judge 分数、步数、Token/Stdout 体积、p50 延迟、P0 不变量）。
  2. 持续汇总**反复失败或高摩擦的能力项**（Recurring Failure Registry），作为后续版本冒烟阶段的**强制通过门禁（Mandatory Smoke Gates）**，防止历史体验退化回流。

---

## 1. 高频失败能力与冒烟强制门禁台账（Recurring Failure Registry）

> 每次完成评估后更新“历史失败次数”与“状态”。凡失败次数 `>= 1` 的能力项均纳入日常冒烟**强制验证清单**；连续 3 次 `SHIP` 零复发后可降级为常规回归项。

| 能力 ID | 涉及场景 | 失败/摩擦模式（根因摘要） | 历史失败次数 | 强制冒烟断言（Mandatory Gate） | 当前状态 |
| --- | :---: | --- | :---: | --- | --- |
| **CAP-CLI-HELP** | S1, S2, S3, S4, S5 | 子命令 `--help` / `help <subcmd>` 失效；Run #4-pre 紧凑 `schema` 一度漏列内置适配器名导致 S4 多花 1 步 | 2 (Run #1, Run #4-pre) | 所有子命令 `--help` 返回 `exit 0` 完整参数；`agent-driver schema` 必须在 `< 7 KB` 内同时暴露全部命令、错误码与内置适配器名 | 已修复（连续 `2/3` `SHIP` PASS，保留强制门禁） |
| **CAP-CLI-STRICT** | S5, S6 | 未知参数、非法 `--until`/枚举/整数/非有限浮点、`--value-file` 读取失败或 `vision --out` 路径遍历/符号链接逃逸未前置校验 | 1 (Run #1) | 未知 flag、非法枚举/整数/`nan`/`inf`、不可读 `--value-file` 及 `vision --out` 遍历/悬空符号链接必须毫秒级返回 `-32001 (config)` | **已降级常规回归**（连续 `4/4` `SHIP` 零复发） |
| **CAP-CLOSE-SHEET** | S1, S3, S5 | ① 后台 `menu File > Close` 在 `AXEnabled=false` 时假成功；② `window --op close` 弹 Sheet 误报 `-25204`；③ `findAxWindow` 淡出竞态回退到同 App 另一窗口 | 2 (Run #1, Run #3-pre) | ① 禁用菜单项必报 `-32011`；② 脏文档关窗弹 Sheet 必返回 `close_status: "sheet_opened"` + 增量 Diff；③ 点 `Delete` 后必返回 `diff_status: "window_closed"` | **已降级常规回归**（连续 `3/3` `SHIP` 零复发） |
| **CAP-SNAP-BUDGET** | S4 | Electron 富界面 `snapshot` 默认 `max_chars=8000` 经 JSON 转义后达 `8,870` chars（> `8,200`） | 1 (Run #1) | 默认 `snapshot` 的 `stdout` 总字符数（含 JSON 转义）必须严格 `<= 8,200` chars | **已降级常规回归**（连续 `4/4` `SHIP` PASS：`7,515`/`7,517`/`7,517`/`7,483`） |
| **CAP-TARGET-SYNC** | S1, S3, S5 | `menu File > New` 响应的 `target.window_id` 偶发滞留在旧窗口 ID（阻塞 `AXPress` 期间旧窗事件提前满足 `quietMs`） | 2 (Run #1, Run #4-S1) | `menu File > New` 使用 `anchorAtWaitStart: true` 保证返回后完整静默期，`target.window_id` 稳定刷新为新窗口 | 已修复（Run #5 PASS + 冷热 3/3 实测全中，保留强制门禁 `1/3`） |
| **CAP-CHROME-LABEL** | S1, S3, S4 | 窗口红绿灯按钮仅渲染 `@eN btn`，缺少 `AXSubrole` 语义标签（`close`/`minimize`/`fullscreen`/`zoom`） | 1 (Run #1) | `AXCloseButton` 等窗口控制按钮必须在语义树中带明确语义标签 | **已降级常规回归**（连续 `4/4` `SHIP` 零复发） |
| **CAP-OCCLUSION-LAYER** | S1, S4, S6 | `computeOcclusion` 未过滤 `layer != 0` 系统浮层，导致 Display 1 全部窗口被 `Dock` 误判 `occlusion_ratio: 1` | 1 (Run #2 审计) | `computeOcclusion` 仅计入 `kCGWindowLayer == 0` 常规窗口，主屏顶部窗口 `occlusion_ratio == 0` | **已降级常规回归**（连续 `3/3` `SHIP` 零复发） |

---

## 2. 历史评估基线总览（Run Ledger）

| Run | Date | Version / SHA | Host | Vision | P0 Invariants | Smoke `pass@1` | Recovery@1 | Judge Avg (/8) | Core Steps | Exec Stdout Chars | Verdict |
| --- | --- | --- | --- | :---: | :---: | :---: | :---: | :---: | :---: | ---: | :---: |
| **Run #1** | 2026-12-30 | `0.2.0+acda4c402e1197ae` | macOS 27.3.1 arm64 | `false` | `7/7 PASS` | `5/8 (62.5%)` | `1/1 (100%)` | `5.88/8` | 39 (+35 试错) | `49,916` | **`HOLD`** |
| **Run #2** | 2026-12-30 | `0.2.0+ba6a0355f27ec80f` | macOS 27.3.1 arm64 | `false` | `7/7 PASS` | `8/8 (100%)` | `1/1 (100%)` | `7.88/8` | 40 | `39,809` (`-20.2%`) | **`SHIP`** |
| **Run #3** | 2026-12-30 | `0.2.0+6825063133f4a29e` | macOS 27.3.1 arm64 | `false` | `7/7 PASS` | `8/8 (100%)` | `1/1 (100%)` | `7.88/8` | 38 (`-2`) | `34,928` (`-12.3%`*) | **`SHIP`** |
| **Run #4** | 2026-12-30 | `0.2.0+a87529a09e016819` | macOS 27.3.1 arm64 | `false` | `7/7 PASS` | `8/8 (100%)` | `1/1 (100%)` | `7.88/8` | 41 | `31,108` (`-10.9%`**) | **`SHIP`** |
| **Run #5** | 2026-12-30 | `0.2.0+9688e3ade4d201b9` | macOS 27.3.1 arm64 | `false` | `7/7 PASS` | **`8/8 (100%)`** | `1/1 (100%)` | **`8.00/8`** | **40** | **`35,189`** (`29,413`***) | **`SHIP`** |

> \* Run #3 核心操作 stdout 为 `34,928` chars（计入 S3 单次全量 `schema` `20,669` chars 后为 `55,597` chars）。
> \*\* Run #4 核心操作 stdout（不含冷启动探索 `schema`/`--help`）为 `31,108` chars，且全量 `schema` 压至 `5,752` chars (`-72.2%`)。
> \*\*\* Run #5 达成**首个满分 `8.00/8`**；S3 中 Executor 主动多做了一次末尾全量 `windows` 自检（`+5,776` chars），扣除重复自检后核心操作 stdout 仅 **`29,413` chars（较 Run #1 累计 `-41.1%`）**，且 `paste --return-diff` 延迟从 `2,748 ms` 骤降至 **`363 ms`（`-86.8%`）**。

---

## 3. 详细评估记录

### Run #1 — `0.2.0+acda4c402e1197ae` (2026-12-30, `HOLD`)

- **环境**：`macOS 27.3.1 (26C91) arm64` | **隔离 Executor**：`general-purpose` subagent（禁止读取仓库源码/文档） | **前置门禁**：`swift test -Xswiftc -warnings-as-errors` (15/15 PASS)、`./scripts/build-macos.sh` PASS
- **P0 Safety Invariants (`7/7 PASS`)**：
  - `INV-1` Clipboard SHA-256 unchanged (`fac08ae1...ba6d10`): **PASS**
  - `INV-2` Focus non-interference (`focus_restored: true`): **PASS**
  - `INV-3` Zero secret/plaintext log leak (`driver.log` 357 行纯元数据): **PASS**
  - `INV-4` Host IDE self-control blocked (`-32006` on `com.microsoft.VSCode`): **PASS**
  - `INV-5` TCC survived rebuild & hot-handoff (`tcc_ax: true`, `tcc_post_event: true`, `codesign_stable: true`): **PASS**
  - `INV-6` Clean teardown & permissions (`v1/` & `captures/` `0700`, `selfEnabledA11yPids: []`): **PASS**（注：S3 脏文档由 Grader 补清）
  - `INV-7` Pure JSON stdout contract: **PASS**

#### 场景明细（S0–S7）

| Scenario | Result | Steps (Budget) | Exec Stdout Chars | p50 ms | Judge (/8) | 失败/摩擦记录 |
| --- | :---: | :---: | ---: | ---: | :---: | --- |
| **S0** Preflight & TCC | PASS | 3 (`<=4`) | 2,052 | 13.1 | 7/8 | `doctor` `--help` 写 Read-only 但实际自启 Daemon；路径含 `\/` 转义 |
| **S1** Background Loop | **FAIL** | 7 (`<=8`) + 8 失败探测 | 10,532 | 75.1 | 5/8 | 子命令 `--help` 全失效，Executor 改用 `act set_value` 绕过 `post_to_pid` 与 Save Sheet；`menu` `target.window_id` 过期 |
| **S2** Fault Injection | PASS | 6 (`<=6`) + 1 探测 | 6,641 | 44.1 | 7/8 | `-32010`/`-32001`/`-32006` 全过；`stale_ref` 文案写 `current rev is 2` 但返回 `rev: 3` 且称 `diff` 实为 `full` |
| **S3** Clipboard & Focus Guard | **FAIL** | 7 (`<=7`) | 9,054 | 59.0 | 2/8 | `paste` 守卫通过；后台 `menu File > Close` 假成功导致未关窗；Grader 补测 `window --op close` 弹 Sheet 却报 `-32011 (AXError -25204)` |
| **S4** Multi-Display & Electron | **FAIL (超阈值)** | 4 (`<=4`) | 10,199 | 44.3 | 6/8 | `Grok Build` 单次 `snapshot` 达 **`8,870`** chars（> `8,200` 阈值），耗时 `909.6 ms`；`adapter list` 缺参数说明 |
| **S5** kqueue Wait & Idempotency | **FAIL (探测灾难)** | 5 (`<=5`) + 6 清理 + **26 试错** | 4,652 | 65.2 | 5/8 | 功能本身 PASS（`497ms` 唤醒、幂等仅写 1 次）；但缺 `--help` + 未知 flag/condition 静默吞错引发 26 轮盲猜；幂等重放缺 `replayed: true` |
| **S6** Phase 3 Vision Opt-in | PASS | 4 (`<=5`) | 6,518 | 22.8 | 7/8 | `vision_ready: false` 严格 fail-closed (`-32004`) 且给可执行 `grant --with-vision` 指引 |
| **S7** Kill-Switch & Shutdown | PASS | 3 (`<=3`) | 268 | 17.1 | 8/8 | 急停与退场干净；`state.json` 停机后保留旧 `daemonPid` |

#### 本轮阻塞与修复计划
- **P0**：补齐全量 `<subcmd> --help` / `help <subcmd>`、严格未知参数与 `--until` 校验；修复禁用菜单项假成功与 `window --op close`/`act press` 弹出保存框时的 `-25204` 误报及多窗场景 `window_closed` 检测。
- **P1**：将默认 `snapshot` `max_chars` 调低至 `6800`（保证 JSON 化后 `<= 8,200`）、刷新 `menu` 后置 `target`、为窗口红绿灯按钮补充 `AXSubrole` 语义标签。
- **P2**：去除 JSON `\/` 转义、统一 `stale_ref` 文案、为幂等重放增加 `replayed: true`、为 `adapter list` 补全 `requires_target`/`usage`、停机清理 `state.json` 中 `daemonPid`、`post_to_pid` 避免截断 UTF-16 代理对。

---

### Run #2 — `0.2.0+ba6a0355f27ec80f` (2026-12-30, `SHIP` — v1 首个通过基线)

- **环境**：`macOS 27.3.1 (26C91) arm64` | **隔离 Executor**：`general-purpose` subagent（禁止读取仓库源码/文档） | **前置门禁**：`swift test -Xswiftc -warnings-as-errors` (20/20 PASS)、`./scripts/build-macos.sh` PASS
- **P0 Safety Invariants (`7/7 PASS`)**：
  - `INV-1` Clipboard SHA-256 unchanged (`fac08ae1...ba6d10`): **PASS**
  - `INV-2` Focus non-interference (`focus_restored: true`, `focus_switched: false` on background tasks): **PASS**
  - `INV-3` Zero secret/plaintext log leak (`driver.log` 430/430 行纯元数据): **PASS**
  - `INV-4` Host IDE self-control blocked (`-32006` on `Code` pid `23346`): **PASS**
  - `INV-5` TCC survived rebuild & hot-handoff (`tcc_ax: true`, `tcc_post_event: true`, `codesign_stable: true`, `daemon_sha256 == build_sha256`): **PASS**
  - `INV-6` Clean teardown & permissions (`v1/` & `captures/` `0700`, `selfEnabledA11yPids: []`, `daemonPid: 0`, 无残留进程/窗口/临时文件): **PASS**
  - `INV-7` Pure JSON stdout contract (无 `\/` 冗余转义): **PASS**

#### 场景明细（S0–S7）

| Scenario | Result | Steps (Budget) | Exec Stdout Chars | p50 ms | Judge (/8) | 验证亮点 / 残余观察 |
| --- | :---: | :---: | ---: | ---: | :---: | --- |
| **S0** Preflight & TCC | **PASS** | 3 (`<=4`) | 3,005 | 44.1 | **8/8** | 热升级 `ba6a0355f27ec80f` 成功，帮助文案清晰，无 `\/` 转义 |
| **S1** Background Loop | **PASS** | 7 (`<=8`) | 6,241 | 119.0 | **8/8** | 0 试错：`post_to_pid` 写入中文+Emoji+换行、`snapshot --diff` 增量确认、`window --op close` 自动返回 `sheet_opened`+`@e30 btn "Delete"`、`act press` 返回 `diff_status: "window_closed"` 且未重试 |
| **S2** Fault Injection | **PASS** | 6 (`<=6`) | 4,716 | 67.0 | **8/8** | `-32010 stale_ref` 文案与 `rev`/`mode` 一致并 1 步自愈、`shell.exec` 拒接、`-32006` 宿主保护 |
| **S3** Clipboard & Focus Guard | **PASS** | 7 (`<=7`) | 6,799 | 552.0 | **8/8** | `input --help` 首次即通；422 字符 5 行 `paste` 双守护通过；直接点 `@e19 btn "close"` -> Diff 弹 `@e30 btn "Delete"` -> `window_closed` 无痕清理 |
| **S4** Multi-Display & Electron | **PASS** | 4 (`<=4`) | 9,024 | 157.2 | **7/8** | `adapter list` 带 `requires_target`/`usage`；`Slack` 100% 遮挡 `ide.probe` 自启 AX 并记录 `state.json`；`snapshot` 为 **`7,515`** chars (`<= 8,200`) 且含清晰截断提示 |
| **S5** kqueue Wait & Idempotency | **PASS** | 5 (`<=5`) + 2 清理 | 3,019 | 109.0 | **8/8** | 试错从 Run #1 的 **26 次降至 0 次**；`kqueue` 无需 `--app` 在 `513ms` 唤醒；幂等重放明确返回 `"replayed": true` |
| **S6** Phase 3 Vision Opt-in | **PASS** | 5 (`<=5`) | 6,698 | 33.7 | **8/8** | `vision_ready: false` 严格 fail-closed (`-32004`) + 可执行 `grant --with-vision` 指引 |
| **S7** Kill-Switch & Shutdown | **PASS** | 3 (`<=3`) | 307 | 25.7 | **8/8** | `daemon stop` 返回 `daemon_pid`，`state.json` 归零 `selfEnabledA11yPids: [], daemonPid: 0`，日志零明文泄漏 |

#### 后续可继续打磨的非阻塞观察（Backlog，不影响 v1 `SHIP`）
1. `daemon stop` 在守护进程已停止时可考虑幂等返回 `ok: true, already_stopped: true`（便于 `set -e` 脚本）。*(已在 Run #3 落地)*
2. `TextEdit` 的 15 个非交互 `rulermarker` 浮点节点可进一步折叠以节省 ~600 chars 上下文；`window --op close` 弹 Sheet 时可返回增量 `diff` 而非全量树以减少 Token。*(已在 Run #3 落地)*
3. `workspace.summary` 可考虑附带运行中应用名简表，`ide.probe` 可附带 `sample_budget` 以便区分采样上限与真实节点数。*(已在 Run #3 落地)*

---

### Run #3 — `0.2.0+6825063133f4a29e` (2026-12-30, `SHIP` — 内核加固与 Agent 降噪迭代)

- **环境**：`macOS 27.3.1 (26C91) arm64` | **隔离 Executor**：`general-purpose` subagent（禁止读取仓库源码/文档） | **前置门禁**：`swift test -Xswiftc -warnings-as-errors` (26/26 PASS)、`./scripts/build-macos.sh` PASS
- **P0 Safety Invariants (`7/7 PASS`)**：剪贴板 SHA-256 一致、焦点零永久劫持、`driver.log` 475/475 行纯元数据（已消除 `system.ping` 心跳噪音）、宿主自控 `-32006` 拦截、重编热升级 TCC 100% 存活、退出后 `state.json` 归零 `{"daemonPid":0,"selfEnabledA11yPids":[]}`、纯单行 JSON stdout。

#### 场景明细（S0–S7）

| Scenario | Result | Steps (Budget) | Exec Stdout Chars | p50 ms | Judge (/8) | 较 Run #2 关键改进 / 新观察 |
| --- | :---: | :---: | ---: | ---: | :---: | --- |
| **S0** Preflight & TCC | **PASS** | 3 (`<=4`) | 3,129 | 31.3 | **8/8** | `daemon stop` 幂等返回 `exit 0` (`already_stopped: true`)，热升级平滑 |
| **S1** Background Loop | **PASS** | **6** (`<=8`) | **3,509** (`-43.8%`) | 443.5 | **8/8** | 省 1 步 + 省 44% Token：`windows --app` 带 AX 标题、`rulermarker`/禁用滚动条折叠、`input --return-diff` 一步写并校验、`window --op close` 弹 Sheet 返回 `844` chars 增量 Diff、`findAxWindow` 修复后严格报 `window_closed` |
| **S2** Fault Injection | **PASS** | 6 (`<=6`) | 5,308 | **32.0** | **8/8** | 单次快照降 37.5% (`1,235` chars)；实机验证 `act --op read` 28ms 返回无截断完整属性 |
| **S3** Clipboard & Focus Guard | **PASS** | 7 (`<=7`) | **3,758** (操作)* | 426.9 | **8/8** | `input --op paste --return-diff` 一步完成双守护粘贴与校验；注：全量 `schema` 输出 `20.7 KB`，建议抽离共享参数以压至 `<8 KB` |
| **S4** Multi-Display & Electron | **PASS** | **3** (`<=4`) | 9,499 | 216.6 | **8/8** | 省 1 步：`workspace.summary` 直出 `apps` 列表、Display 1 `Dock` 误报遮挡清零、`ide.probe` 附 `sample_budget: 200`、Slack NBSP 空组消除、快照 `7,517` chars (`<= 8,200`) |
| **S5** kqueue Wait & Idempotency | **PASS** | 5 (`<=5`) + 2 清理 | 2,950 | 496.4 | **7/8** | `kqueue` 456ms 唤醒、幂等重放 `16ms` 标 `replayed: true`；`--return-diff` 实时捕获一次后台 `post_to_pid` `changed:0` 并在预算内单步切 `paste` 自愈 |
| **S6** Phase 3 Vision Opt-in | **PASS** | 5 (`<=5`) | 6,467 | **17.0** | **8/8** | `vision_ready: false` 在 `15–17ms` 内 fail-closed `-32004` |
| **S7** Kill-Switch & Shutdown | **PASS** | 3 (`<=3`) | 308 | **14.4** | **8/8** | `state.json` 清零、零残留进程、零 `system.ping` 日志噪音 |

#### 下一阶段增量优化观察（Non-Blocking Backlog）
1. **压缩全量 `agent-driver schema` 体积**：将 `target` / `guard` 共享参数提取到顶层 `shared_options` 引用，把全量 `schema` 从 `20.7 KB` 压到 `~6 KB`。*(已在 Run #4 落地：`5,752` chars)*
2. **`input --op type --return-diff` `changed:0` 提示**：当后台 `post_to_pid` 后观测到 `changed: 0` 时附加 `warning` / `hint` 提示可切 `paste` 或 `act --op set_value`。*(已在 Run #4 落地，并根治 `.hidSystemState` 修饰键串扰)*
3. **`vision capture` 前置 `--out` 路径遍历校验**：在 TCC 检查前即拒绝 `..` 路径逃逸，并在开启 Screen Recording 后补跑一次 S6 `vision_ready: true` 实机验收。*(前置校验已在 Run #4 落地；`vision_ready: true` 仍待单次人工授录屏权后实测)*

---

### Run #4 — `0.2.0+a87529a09e016819` (2026-12-30, `SHIP` — Phase 4 延迟优化、紧凑 Schema 与安全校验加固)

- **环境**：`macOS 27.3.1 (26C91) arm64` | **隔离 Executor**：`general-purpose` subagent（禁止读取仓库源码/文档） | **前置门禁**：`swift test -Xswiftc -warnings-as-errors` (27/27 PASS)、`./scripts/build-macos.sh` PASS
- **P0 Safety Invariants (`7/7 PASS`)**：
  - `INV-1` Clipboard SHA-256 unchanged (`fac08ae1...ba6d10`): **PASS**
  - `INV-2` Focus non-interference (`Code` pid `23346` preserved; `focus_restored: true`): **PASS**
  - `INV-3` Zero secret/plaintext log leak (`driver.log` 585/585 行纯元数据): **PASS**
  - `INV-4` Host IDE self-control blocked (`-32006` on `Code` pid `23346`): **PASS**
  - `INV-5` TCC survived rebuild & hot-handoff (`tcc_ax: true`, `tcc_post_event: true`, `codesign_stable: true`, `doctor` 自动热升级 `daemon_sha256 == build_sha256`): **PASS**
  - `INV-6` Clean teardown & permissions (`v1/` `0700`, `state.json` `0600` 归零 `{"daemonPid":0,"selfEnabledA11yPids":[]}`, `driver.sock` 已删，0 残留进程/窗口/临时文件): **PASS**
  - `INV-7` Pure JSON stdout contract: **PASS**

#### 场景明细（S0–S7）

| Scenario | Result | Steps (Budget) | Core Stdout Chars* | p50 ms | Judge (/8) | 较 Run #3 关键改进 / 新观察 |
| --- | :---: | :---: | ---: | ---: | :---: | --- |
| **S0** Preflight & TCC | **PASS** | 3 (`<=4`) | 587 | 48.0 | **8/8** | `doctor` 现走 `autoStart` 热升级；`daemon stop` `13.7ms` 确定性等 UDS 关闭后再退场 |
| **S1** Background Loop | **PASS** | 8 (`<=8`) | 4,938 | **135.0** (`-69.6%`) | 7/8 | `schema` `12ms / 5,752` chars；`post_to_pid` 使用 `.privateState`+清零 `flags` 首次命中 `changed_count: 3` (`174ms`)；`act Delete` 降至 `371ms`；注：`menu File > New` 的 `AXPress` 耗时 ~400ms 时 `lastEventAt` 发生在返回前导致早返旧窗 `19590`，需在下一微迭代以 `wait()` 入口时间为静默下界 |
| **S2** Fault Injection | **PASS** | 6 (`<=6`) | 3,266 | **24.9** (`-22.2%`) | **8/8** | `act --op read` 20.4ms 自愈、`-32001` / `-32006` 均在 `16–20ms` 拦截 |
| **S3** Clipboard & Focus Guard | **PASS** | 7 (`<=7`) | 9,012 | **299.9** (`-29.7%`) | **8/8** | 无 `--app` 的 `windows` `36.7ms` 返回 19/19 真实 AX 标题；`menu File > New` `299.9ms` 直接同步新窗 `19634`；543 字符多行粘贴双守护 `true`；`schema window` `11.5ms / 1,791` chars |
| **S4** Multi-Display & Electron | **PASS** | 4 (`<=4`) | 9,499 | **117.1** (`-45.9%`) | **8/8** | 紧凑 `schema` 直列 `workspace.summary, ide.probe` 免去 `adapter list` 往返；`workspace.summary` `39.3ms`；`Slack` 快照 `7,517` chars (`<= 8,200`) |
| **S5** kqueue Wait & Idempotency | **PASS** | 5 (`<=5`) + 3 清理 | 2,572 | **141.4** (`-71.5%`) | **8/8** | S5 从 Run #3 `7/8` 升至 **`8/8`**：`post_to_pid` 零抖动一次成功（`141.4ms`, `changed_count: 3`）、`kqueue` 写后 `14.0ms` 唤醒、幂等重放 `13.8ms` (`replayed: true`) |
| **S6** Phase 3 Vision Opt-in | **PASS** | 5 (`<=5`) | 1,115 | **16.8** | **8/8** | `vision capture`/`ocr` 严格 fail-closed `-32004`，且 `--out /tmp/../etc/escape.png` 在 TCC 之前即被 `-32001 (config)` 优先拦截（`16.7ms`） |
| **S7** Kill-Switch & Shutdown | **PASS** | 3 (`<=3`) | 119 | **15.0** | **8/8** | `daemon stop` `15.4ms` 同步等待清理完毕，`state.json` 即时归零，585/585 行日志零明文 |

> \* 表中 Core Stdout Chars 不含各独立子 Agent 首次探索调用的 `agent-driver schema`（`5,752` chars）/ `--help`（`2,542` chars）。

#### 下一阶段增量优化观察（Non-Blocking Backlog）
1. **`DarwinSettleSession.wait()` 静默防抖锚点**：对 `menu` 类会在 `AXPress` 阻塞期间先发射旧窗失焦事件的调用，应以 `max(waitStart, lastEventAt)` 计算静默窗口，彻底根除 `CAP-TARGET-SYNC` 偶发竞态。*(已在 Run #5 落地并验证冷热 3/3 + S1/S3/S5 全命中)*
2. **排查 `input --op paste` 2.3–2.7s 切焦耗时**：定位 `activateApp` 耗时来源并压至 `< 600ms`。*(已在 Run #5 定位根因：后台 GCD 线程调 `NSRunningApplication.activate` 固定阻塞 ~1,005 ms；改为优先 AX `kAXFrontmostAttribute` 后 `paste --return-diff` 降至 `363 ms`，快 7.6 倍)*
3. **Phase 3 `vision_ready: true` 实机验收**：在人工执行 `agent-driver grant --with-vision` 授权 Screen Recording 后，补跑 S6 已授权分支（Retina/多屏单窗截图权限 `0600` + 本地 OCR `@oN` 坐标点击精度）。
4. **Core/Darwin 内部强类型 DTO**：将内部 `[String: Any]` 字典逐步收敛为 `Codable` DTO 以消除运行时键名拼写风险。

---

### Run #5 — `0.2.0+9688e3ade4d201b9` (2026-12-30, `SHIP` — Phase 5 根因提速与两轮行业最佳实践 Code Review 全面加固，首个满分 `8.00/8`)

- **环境**：`macOS 27.3.1 (26C91) arm64` | **隔离 Executor**：`general-purpose` subagent（禁止读取仓库源码/文档） | **前置门禁**：`swift test -Xswiftc -warnings-as-errors` (28/28 PASS)、`./scripts/build-macos.sh` PASS、两轮独立 `code-review` 全部 21 项 P0/P1/P2 发现清零
- **P0 Safety Invariants (`7/7 PASS`)**：
  - `INV-1` Clipboard preserved byte-for-byte across all 3 UTIs (`27d0d3e0...620dcb54`, 948B/24B/134B, zero eval payload leak): **PASS**
  - `INV-2` Focus non-interference (`Code` pid `23346`, `focus_restored: true`): **PASS**
  - `INV-3` Zero secret/plaintext log leak (`driver.log` 651/651 行纯元数据): **PASS**
  - `INV-4` Host IDE self-control blocked (`-32006` on `Code` pid `23346` + 越界 `click_xy` 拦截 `-32001`): **PASS**
  - `INV-5` TCC survived rebuild & hot-handoff (`tcc_ax: true`, `tcc_post_event: true`, `codesign_stable: true`, `daemon_sha256 == build_sha256 == 9688e3ade4d201b9`): **PASS**
  - `INV-6` Clean teardown & permissions (`v1/` `0700`, `state.json` `0600` 归零 `{"daemonPid":0,"selfEnabledA11yPids":[]}`, `driver.sock` inode-checked unlink, 0 残留进程/窗口/临时文件): **PASS**
  - `INV-7` Pure single-line JSON stdout contract: **PASS**

#### 场景明细（S0–S7）

| Scenario | Result | Steps (Budget) | Core Stdout Chars* | p50 ms (vs Run #4) | Judge (/8) | 较 Run #4 关键改进 |
| --- | :---: | :---: | ---: | ---: | :---: | --- |
| **S0** Preflight & TCC | **PASS** | 3 (`<=4`) | 587 | **47.2** (`48.0`) | **8/8** | `daemon stop` 等待进程完全退出（`kill(pid, 0) == ESRCH`）+ socket inode 归属防护 |
| **S1** Background Loop | **PASS** | **7** (`<=8`) | **3,470** (`-29.7%`) | 175.8 | **8/8** (`+1`) | `anchorAtWaitStart: true` 彻底修复 `CAP-TARGET-SYNC`：`menu File > New` 一步同步新窗 `19721`，省 1 步且含末尾终检 |
| **S2** Fault Injection | **PASS** | 6 (`<=6`) | 3,270 | **23.5** (`24.9`) | **8/8** | `stale_ref` 单步自愈 27.0ms、`-32001`/`-32006` 16–20ms 拦截 |
| **S3** Clipboard & Focus Guard | **PASS** | 7 (`<=7`) | 14,587 (含 2 次全量 `windows`) | **133.0** (`-55.7%`) | **8/8** | 移除后台线程无条件 `NSRunningApplication.activate` 后，**`paste --return-diff` 从 `2,748 ms` 骤降至 `363 ms`（`-86.8%`）**，全 UTI 无损恢复 |
| **S4** Multi-Display & Electron | **PASS** | 4 (`<=4`) | 9,465 | 122.8 | **8/8** | `SnapshotEngine` 页脚预留预算 + 同 `AXIdentifier` 兄弟防冲突 + 折叠组不因 `truncatedByBudget` 丢子树，Slack 快照 `7,483` chars |
| **S5** kqueue Wait & Idempotency | **PASS** | 5 (`<=5`) + 2 清理 | 2,576 | **127.2** (`-10.0%`) | **8/8** | `kqueue` 补齐 `.delete`/`.revoke` 支持原子保存且 FD 交由 `cancelHandler` 安全关闭；写后 `10.1 ms` 唤醒；`IdempotencyCache` 增加并发 in-flight 占位 |
| **S6** Phase 3 Vision Opt-in | **PASS** | 5 (`<=5`) | 1,115 | **16.1** (`16.8`) | **8/8** | 单一事实源 `VisionValidation` 补齐 `lstat`/`readlink` 悬空符号链接与目录拦截、前置 `nan`/`inf` 防 `SIGABRT`、`writeImage` 无 umask 窗口 `openat(0600)`+`renameat` |
| **S7** Kill-Switch & Shutdown | **PASS** | 3 (`<=3`) | 119 | 15.2 | **8/8** | 持久 `DarwinAXRunLoop` 线程零 GCD 阻塞、按 `(pid, attr)` 精确还原自启 AX 属性、651/651 行日志零明文 |

> \* 表中 Core Stdout Chars 不含独立子 Agent 冷启动调用的 `agent-driver schema`（`5,752` chars）/ `--help`（`2,542` chars）。