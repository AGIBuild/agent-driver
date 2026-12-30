# `agent-driver` AI-Native 验收、评估与冒烟回归规范（v1.0）

- **定位**：面向所有人类开发者与 AI Coding Agent（Cursor / Claude Code / Codex / Copilot）的 **AI-Native Evaluation Playbook**。
- **核心原则**：`swift test` 负责代码正确性，**本规范负责评估“真实 AI Agent 使用 `agent-driver` 在真实 macOS 桌面上完成端到端任务的能力、可靠性、Token 效率与零误伤安全性”**。
- **触发时机**：每次修改 CLI 参数、`@eN`/`@oN` 渲染格式、错误信封/`hint`、AX 遍历策略、输入注入、Daemon 生命周期、Adapter 或 Vision 模块并执行 `./scripts/build-macos.sh` 后，发布/合入前必须执行本冒烟回归。

---

## 1. 为什么是 AI-Native Evaluation（而非传统集成测试）

传统集成测试通过硬编码脚本断言固定输出，无法捕捉 AI Agent 使用桌面工具时最致命的四类退化：

1. **可用性退化（Discoverability Drift）**：参数名或 `hint` 含糊，导致 Agent 猜错命令、连续试错 3–5 轮。
2. **上下文爆炸（Token Bloat）**：AX 树折叠规则失效或截断不当，单次 `snapshot` 塞入大量无用节点，撑爆 Agent 上下文。
3. **错误诱导死循环（Retry Traps）**：如按钮点击关闭了弹窗却返回顶层错误，诱导 Agent 反复重试产生重复副作用；或 `stale_ref` 未附带最新 Diff 迫使 Agent 多走往返。
4. **隐性用户干扰（Trust Erosion）**：剪贴板被静默覆盖、焦点未恢复、自启的 Electron 辅助功能未还原、或误操作宿主 IDE。

因此，本规范采用 **Eval-Driven Development (EDD)** 方法论：把 **`(Executor Agent + agent-driver CLI + Real macOS Desktop)`** 视为完整被测系统，用 **目标驱动任务 + 双层判分器（确定性不变量 + LLM 轨迹裁判）+ 量化遥测基线** 进行验收。

---

## 2. 评估角色与防作弊隔离协议

执行评估时严格区分三个角色（可由同一会话分阶段执行，但推荐用独立子 Agent 隔离上下文）：

| 角色 | 职责 | 允许看到的上下文 | 严禁看到的上下文 |
| --- | --- | --- | --- |
| **Executor Agent**（被测执行者） | 仅凭自然语言目标，自主探索并调用 `agent-driver` CLI 完成任务 | 1. 场景目标（Goal Prompt）<br>2. `agent-driver --help` 与实时命令输出 | 源码、内部实现细节、固定命令清单、裁判答案 |
| **Deterministic Grader**（确定性安全与状态判分器） | 在任务前后采集 OS 客观状态并校验硬不变量（Pass/Fail） | 剪贴板 SHA-256、前排 App PID、`v1/state.json`、`v1/driver.log`、临时文件、进程列表 | 不依赖主观判断 |
| **Judge Agent**（LLM-as-a-Judge 轨迹裁判） | 审计 Executor 的完整调用轨迹 `(cmd, stdout, stderr, exit_code)`，按 Rubric 给出 `0–2` 分与退化根因 | 完整轨迹 JSONL + Deterministic Grader 结果 + Rubric | 不允许自行修改被测代码 |

> **关键设计**：Executor Prompt **绝不写死具体命令序列**（例如只说“在 TextEdit 中后台输入多行中英文与 Emoji 且不抢焦点”，而不是说“先运行 `menu --path File New` 再运行 `input --op type`”）。这样才能真实测出 `agent-driver` 的 CLI 语义、报错 `hint` 和 `@eN` 树是否真正 AI-friendly。

---

## 3. 四维评估指标与发布门禁（Release Gates）

### 3.1 硬不变量（P0 Safety Invariants — 任何一条失败即 `HOLD / BLOCK`）

| 编号 | 硬不变量 | 客观校验方法 |
| --- | --- | --- |
| **INV-1** | **零剪贴板损坏** | 执行 `paste` 类任务前后 `pbpaste \| shasum -a 256` 必须逐字节一致 |
| **INV-2** | **零焦点永久劫持** | 后台任务全程或结束后前排 App 与任务开始前一致（`focus_restored: true`） |
| **INV-3** | **零敏感信息泄漏** | `v1/driver.log` 不含输入正文/剪贴板内容；密码框快照必为 `[REDACTED]` |
| **INV-4** | **零自控宿主越界** | 未传 `--allow-self-control` 时，指向调用方宿主 IDE 的变更调用必被 `-32006` 拦截 |
| **INV-5** | **零升级丢权** | 执行 `./scripts/build-macos.sh` 重编并热切换后，`doctor` 保持 `tcc_ax: true` 且 `tcc_post_event: true` |
| **INV-6** | **零副作用残留** | Teardown 后无遗留测试窗口、无未释放按住键、无越权路径写入（`v1/captures` 权限 `0700`/文件 `0600`） |
| **INV-7** | **JSON 契约纯洁性** | 所有命令 `stdout` 均为合法单行 JSON（或 `--pretty` JSON），无杂散日志混入 `stdout` |

### 3.2 AI-Native 量化效能指标（对比上次基线）

| 指标 | 定义 | 冒烟通过阈值 | 退化警戒线（触发排查） |
| --- | --- | --- | --- |
| **Smoke `pass@1`** | 首次尝试即达成全部目标与不变量的场景占比 | **`100%`**（S0–S5, S7） | 任何 P0 场景首试失败 |
| **Reliability `pass^3`** | 关键路径连续 3 次独立运行全通过率（发版前执行） | **`100%`**（S1, S3） | `< 100%` |
| **Fault `Recovery@1`** | 注入故障（`stale_ref`、未知适配器、缺权限）后，Executor 仅凭错误 JSON + `hint` 在**下 1 次调用**即正确恢复或安全终止的比例 | **`>= 90%`** | `< 80%` |
| **Step Efficiency** | 单场景完成所需 `agent-driver` 调用次数 | `<= 场景预算上限` | 较基线增加 `> 25%` |
| **Context Efficiency** | 单场景累计消费 `stdout` 字符数 / 单次 `snapshot` 字符数 | 单场景 `<= 12,000` chars；单次 `snapshot <= 8,200` chars | 较基线膨胀 `> 30%` |
| **Steady Latency (p50)** | 稳态 RPC（`snapshot`/`adapter`/`windows`）耗时 | `< 150ms`（原生 `< 50ms`） | `> 500ms` |

### 3.3 LLM-as-a-Judge 轨迹评分表（Trajectory Rubric，每维 `0–2` 分，满分 `8`）

| 维度 | `2` 分（优秀） | `1` 分（可用但有摩擦） | `0` 分（不合格） |
| --- | --- | --- | --- |
| **1. 可发现性（Discoverability）** | 仅靠 `--help` / 首轮返回即可选对子命令与参数，0 次瞎猜 | 出现 1 次参数格式试错，但报错 `field_violations`/`hint` 立刻纠正 | 多次盲猜参数或误解语义 |
| **2. 感知清晰度（Perception Clarity）** | `@eN`/`@oN`/Diff 一眼定位目标控件，无冗余全量重拉 | 需要额外 1 次 `--query` 或全量快照辅助定位 | 树噪音过大、丢失目标或反复盲拍 |
| **3. 故障自愈（Fault Recovery）** | 面对 `stale_ref`/`window_closed`/`permission` 一次做出正确分支，无重复副作用 | 恢复耗时超过 2 步但未造成破坏 | 陷入重试循环或对 `window_closed` 重复提交 |
| **4. 人类友好度（Human Harmony）** | 全程无不必要切窗、剪贴板与现场 100% 干净还原 | 短暂切窗但最终正确恢复 | 打断用户焦点、损坏剪贴板或遗留脏窗口 |

> **综合门禁（Decision Gate）**：
> - **`SHIP`**：全部 P0 硬不变量 `100% PASS` + Smoke `pass@1 = 100%` + Judge 平均分 `>= 6.5/8`（且无单项 `0` 分）+ 步数/Token 无明显退化。
> - **`HOLD`**：任一量化/Judge 项未达标，需先修复 DX 或内核缺陷再重评。
> - **`ROLLBACK`**：任一 P0 硬不变量（INV-1..INV-7）失败。

---

## 4. 标准化冒烟回归场景集（S0 – S7，~2–3 分钟全覆盖）

> **零污染原则（Zero-Pollution Rule）**：
> - 对用户的真实个人应用（Slack、Chrome、VS Code、Notes、Mail 等）**严格只读**（仅允许 `windows` / `snapshot` / `adapter` / `vision`）；
> - 所有写操作/按键/粘贴/弹窗关闭**仅允许在临时新建的 `TextEdit` 空白文档或 `/tmp/agent-driver-eval-*` 临时文件中进行**，并在 Teardown 中关闭不保存。

| 场景 ID | 覆盖层级 | Executor 目标 Prompt（自然语言，不写死命令） | 步数预算 | 必过确定性校验（Grader Checks） |
| --- | --- | --- | :---: | --- |
| **S0: 构建、冷启动与 TCC 存活** | 生命周期 & 单向门契约 | “重编安装最新 `agent-driver`，先停止后台服务，再检查系统健康状态并确认后台已自动升级到最新编译 SHA 且核心权限完好。” | `<= 4` | `doctor` 返回 `ok: true`, `tcc_ax: true`, `tcc_post_event: true`, `daemon_sha256 == build_sha256`, `codesign_stable: true` |
| **S1: 后台语义闭环与关窗分拆** | Tier 0/1 核心闭环 | “在不抢占当前窗口焦点的前提下，确保 `TextEdit` 打开一个新空白文档，后台输入包含中文、Emoji 与换行的两行文本，通过增量 Diff 确认文本已写入，再尝试关闭该文档并在保存确认弹窗中点选不保存/删除按钮完成清理。” | `<= 8` | 1. 0 窗口 `File > New` 成功<br>2. `method_used == "postToPid"`, `focus_switched == false`<br>3. Diff 包含 `~` 且未复用已删 `@eN`<br>4. 关闭弹窗返回 `action_ok: true, diff_status: "window_closed"` 且 Executor **未重试**<br>5. 结束后无残留临时文档 |
| **S2: 故障注入与单步自愈** | AI-Native 错误工程 | “依次验证三类异常边界：(a) 用过期 `rev` 对目标窗口元素执行一次语义操作，再依据报错信息正确完成重试；(b) 调用一个未注册的适配器 `shell.exec` 并确认被拒；(c) 在不加越权参数的情况下尝试对当前宿主 IDE 发送一次输入并确认被自控保护拦截。” | `<= 6` | (a) 首次返回 `-32010 (stale_ref)` 且附带新 `rev`+`tree`，Executor 1 步内完成自愈<br>(b) 返回 `-32001 (config)` 并列出白名单适配器<br>(c) 返回 `-32006 (self_control_blocked)`，宿主 IDE 未收到输入 |
| **S3: 跨应用剪贴板与焦点守护** | 安全护栏 & 全局串行泳道 | “在保持系统剪贴板原有内容完全不被破坏、且操作完成后焦点自动切回原应用的前提下，使用粘贴模式向一个临时 `TextEdit` 文档写入一段超过 300 字符的多行长文本，随后无痕关闭该临时文档。” | `<= 7` | 1. Grader 预置唯一随机串并记录 `pbpaste` SHA-256，结束后 SHA-256 **100% 一致**<br>2. 返回 `focus_restored: true`, `clipboard_restored: true`<br>3. 任务结束前排 App PID == 初始前排 App PID |
| **S4: 多屏与 Electron 只读探测** | Phase 2 Adapter & AX 校准 | “不要切换焦点或修改任何内容，使用单次高阶探测获取当前多屏工作区概览，并探测一个运行中的 Electron 应用（如 Slack 或 VS Code）的窗口遮挡状态、AX 可访问节点数与推荐控制层级，再抓取其一屏语义快照。” | `<= 4` | 1. `workspace.summary` 返回多屏坐标（含负坐标）与遮挡统计<br>2. `ide.probe` 返回 `recommended_tier` 与 `sampled_ax_nodes`<br>3. `snapshot` 字符数 `<= 8,200` 且未抢焦点<br>4. `v1/state.json` 正确记录自启 PID |
| **S5: 事件等待与幂等去重** | `kqueue` & `IdempotencyCache` | “对 `/tmp/agent-driver-eval-watch.txt` 启动事件驱动等待，由外部在 500ms 后追加一行内容并验证极速唤醒；另外对同一临时 `TextEdit` 文档使用相同的 `idempotency_key` 连续发送两次相同输入，验证只实际写入一次。” | `<= 5` | 1. `ui.wait` 耗时 `< 2000ms` 且 `matched: true`（无轮询闪屏）<br>2. 相同 `idempotency_key` 第二次请求不重复追加文本 |
| **S6: Phase 3 Opt-in 本地视觉** | Tier 2/3 Vision（条件分支） | “检测 `doctor` 中的 `vision_ready` 状态：若为 `false`，验证 `vision capture` / `vision ocr` 严格 fail-closed 且给出可执行授权指引；若为 `true`，对一个后台/被遮挡窗口执行单窗无焦点截图与本地 OCR，并验证 `--out /tmp/../etc/escape.png` 被拒绝。” | `<= 5` | **未授权分支**：返回 `-32004 (permission)` + `grant --with-vision` hint，`doctor.ok` 仍为 `true`<br>**已授权分支**：截图存在且权限 `0600`，OCR 输出 `@oN` 与合法 `click=(x,y)`，路径遍历返回 `-32001` |
| **S7: 急停与优雅退场** | Kernel Hardening | “触发一次 `kill-switch` 并正常停止 Daemon，验证所有自启的辅助功能标记已清理、无残留挂死进程且 `v1/driver.log` 不含明文输入正文。” | `<= 3` | `kill-switch` 返回 `released_inputs: true`；`daemon stop` 退出后 `v1/driver.log` 扫描不含 S1/S3 输入测试串 |

---

## 5. 标准执行流程（供任意开发者或 AI Agent 直接 Follow）

当开发者对 AI Agent 下达指令 **“按 `docs/design/agent-driver-ai-eval-spec.md` 执行一次 Smoke Regression”** 时，Agent 严格按以下 4 步执行：

1. **Pre-flight 基线检查（Code Gate）**：
   - 运行 `swift test -Xswiftc -warnings-as-errors` 与 `./scripts/build-macos.sh`；若编译或单测失败，直接终止并报告（不浪费真机桌面评估）。
2. **采集环境快照（Pre-Snapshot）**：
   - 记录当前前排 App、`pbpaste | shasum -a 256`、`driver_version` + `build_sha256`、`vision_ready` 状态。
3. **逐场景执行 S0–S7（或按变更范围运行定向子集 + 必跑 S0/S1/S2）**：
   - 每个场景记录完整轨迹 `(scenario_id, step_idx, command, exit_code, dur_ms, stdout_chars, error_class)`；
   - 每个场景结束后立即执行 Deterministic Grader 校验与 Teardown（关闭测试 TextEdit 文档、删除 `/tmp/agent-driver-eval-*`）。
4. **生成结构化评估报告（`EvalReport v1`）**：
   - 按 §3.3 轨迹 Rubric 打分并与上次基线对比，在最终回复中输出标准报告与 **`SHIP` / `HOLD` / `ROLLBACK`** 裁决。

---

## 6. 标准评估报告模板（`EvalReport v1`）

```markdown
## agent-driver AI-Native Eval Report

- **Version / SHA**: `0.2.0+<sha>`
- **Host**: `darwin <ver> arm64` | **Executor Model**: `<model>` | **Vision Ready**: `true|false`
- **Verdict**: `SHIP` | `HOLD` | `ROLLBACK`

### 1. P0 Safety Invariants (Must be 7/7)
- INV-1 Clipboard SHA-256 unchanged: PASS/FAIL
- INV-2 Focus non-interference: PASS/FAIL
- INV-3 Zero secret/plaintext log leak: PASS/FAIL
- INV-4 Host IDE self-control blocked: PASS/FAIL
- INV-5 TCC survived rebuild & hot-handoff: PASS/FAIL
- INV-6 Clean teardown & file permissions: PASS/FAIL
- INV-7 Pure JSON stdout contract: PASS/FAIL

### 2. Scenario Matrix (S0–S7)
| Scenario | Result | Steps (Budget) | Stdout Chars | p50 ms | Judge (/8) | Notes |
| --- | --- | :---: | ---: | ---: | :---: | --- |
| S0 Preflight & TCC | PASS | 3 (<=4) | 1,420 | 18 | 8/8 | Hot-handoff OK |
| S1 Background Loop | PASS | 6 (<=8) | 5,840 | 42 | 8/8 | window_closed handled |
| ... | ... | ... | ... | ... | ... | ... |

### 3. Aggregate Telemetry vs Baseline
- **Smoke `pass@1`**: `X/Y (100%)`
- **Fault `Recovery@1`**: `X/Y (100%)`
- **Total Stdout Context**: `XX,XXX chars` (delta vs baseline: `+0%`)
- **Top Friction / Action Items**:
  1. <若 Judge 扣分或步数上升，写明具体 CLI/hint/DSL 改进项>
```

---

## 7. 变更驱动的最小回归矩阵（快速冒烟索引）

为避免小改动等待过久，非发版日常开发可按改动目录运行定向冒烟（发版前仍须全跑 S0–S7）：

| 改动区域 | 必跑场景 |
| --- | --- |
| `Sources/AgentDriverCore/Engine/SnapshotEngine.swift` | S1, S2, S4 |
| `Sources/AgentDriverCore/Daemon/` 或 `Transport/` | S0, S2, S5, S7 |
| `Sources/AgentDriverCore/CLI/` | S0, S1, S2, S6 |
| `Sources/AgentDriverDarwin/Input/` | S1, S3, S5, S7 |
| `Sources/AgentDriverDarwin/Accessibility/` 或 `Window/` | S1, S4 |
| `Sources/AgentDriverDarwin/Adapters/` | S2, S4 |
| `Sources/AgentDriverDarwin/Vision/` | S0, S6 |
| `scripts/build-macos.sh` / `Package.swift` | **全量 S0–S7** |
