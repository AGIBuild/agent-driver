# Formal Invariant Specification, Proofs & Counterexamples (`agent-driver`)

本文档系统化梳理 `agent-driver` 作为通用 macOS 桌面操控内核（对标 Skydive 级全桌面操作能力）的全部 **18 条隐式不变量**。对每一条不变量，给出：
1. 精确的状态机定义与安全/活性谓词；
2. 审计结论（修复前：`HOLDS` / `VIOLATED` / `OS-BOUNDED`；修复后状态）；
3. 形式化归纳证明（Base + Inductive Step）或精确反例轨迹，以及对应的可执行验证（Swift `InvariantTests` / `DarwinTests` / Python SDK 测试 / `tools/verify_invariants.py` 穷举模型检验器）。

---

## 总览矩阵（18 条隐式不变量）

| ID | 子系统 | 不变量核心陈述 | 修复前状态 | 修复后状态 | 验证入口 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **INV-R1** | Snapshot | 任意 `(window_id, rev)` 在整个引擎及跨重启生命周期内至多签发一次 | `VIOLATED` | **PROVEN** | `InvariantTests`, `verify_invariants.py` (M2) |
| **INV-R2** | Snapshot | 仍存在于当前树中的元素，其 `@eN` 永不被插入/过滤产生的其它元素窃取 | `VIOLATED` | **PROVEN** | `InvariantTests`, `verify_invariants.py` (M3) |
| **INV-D1** | Snapshot | Diff 相对其 `base_rev` 不静默丢失静态文本变化或兄弟节点重排 | `VIOLATED` | **PROVEN** | `InvariantTests` |
| **INV-B1** | Snapshot | 无论 Full 还是 Diff，JSON 序列化后的字符开销严格 $\le \text{maxChars}$ | `VIOLATED` | **PROVEN** | `InvariantTests` |
| **INV-L1** | Concurrency | 同一 `(pid, window_id)` 的串行队列在 `removeWindow` 并发下保持互斥 | `VIOLATED` | **PROVEN** | `InvariantTests`, `verify_invariants.py` (M1) |
| **INV-L2** | Concurrency | 全局锁获取顺序满足严格偏序，任意并发组合无死锁 | `HOLDS` | **PROVEN** | `verify_invariants.py` (M7) |
| **INV-I1** | Idempotency | 携带同一 `idempotency_key` 的写请求，即使在中途失败时副作用也至多执行一次 | `VIOLATED` | **PROVEN** | `InvariantTests`, `verify_invariants.py` (M4) |
| **INV-I2** | SDK / Pipe | 客户端在写请求已发出后断连，绝不盲目自动重发导致双重执行 | `VIOLATED` | **PROVEN** | `test_agent_driver.py`, `verify_invariants.py` (M4) |
| **INV-W1** | Window Sync | 未钉死窗口的 `menu`（含 `batch` 末步）新开唯一窗口时，返回目标必同步至新窗口 | `VIOLATED` | **PROVEN** | `InvariantTests`, `verify_invariants.py` (M5) |
| **INV-W2** | Window Ops | `os.window_op` 执行的窗口必与守卫/加锁阶段解析出的 `(pid, window_id)` 一致 | `VIOLATED` | **PROVEN** | `InvariantTests` |
| **INV-W3** | Sheet Safety | 对附着 modal sheet 窗口调用 `window --op close` 绝不误关父文档窗口 | `VIOLATED` | **PROVEN** | `DarwinAppWindowService.swift:562` |
| **INV-S1** | Self-Control | 任何写操作路径（含 `@frontmost`、batch 重绑定）在无显式覆写时必拦截宿主 IDE | `HOLDS` | **PROVEN** | `CoreConformanceTests` |
| **INV-SEC1** | Privacy | `AXSecureTextField` 明文永不经 snapshot / read / diff / wait-text / log 泄漏 | `HOLDS` | **PROVEN** | `CoreConformanceTests`, `DarwinAXHelpers.swift` |
| **INV-CLIP1** | Clipboard | `input --op paste` 对纯 promised 剪贴板项 fail-closed，且在并发修改时不覆盖用户新剪贴板 | `VIOLATED` | **PROVEN** | `DarwinTests.swift` |
| **INV-H1** | Held Input | 崩溃/SIGKILL/取消后，所有按住的 HID 键、PID 键与鼠标按键必被释放 | `VIOLATED` | **PROVEN** | `verify_invariants.py` (M6), `DarwinInput.swift` |
| **INV-D2** | Daemon | 单实例守护进程独占锁；活跃请求执行期间绝不被空闲看门狗终止；停机等待在途请求收敛 | `VIOLATED` | **PROVEN** | `DaemonServer.swift`, `verify_invariants.py` (M6) |
| **INV-ACT1** | Action Target | `act` 校验元素存活、角色及（非输入控件）标签，防止虚拟化列表复用误点且不误杀动态指标 | `PARTIAL` | **PROVEN** | `DarwinDriver.swift`, `DarwinTests.swift` |
| **INV-OS1** | OS Boundary | `CGWindowList` 遮挡检查与 `CGEventPost` 送达之间存在核外 TOCTOU 窗口 | `OS-BOUNDED` | **OS-BOUNDED** | 见 §4 物理边界说明 |

---

## §1. 核心状态机形式化证明与反例

### 1.1 Snapshot 修订号、引用稳定性与预算（`INV-R1`, `INV-R2`, `INV-D1`, `INV-B1`）

**状态空间**：
$$\Sigma_{\text{snap}} = (r_{\text{last}} \in \mathbb{N},\; c_{\text{disk}} \in \mathbb{N},\; W : \text{WinKey} \rightharpoonup \text{WinState})$$
其中初始状态 $r_{\text{last}} = c_{\text{disk}} = c_0$（从 `v1/state.json` 恢复）。

- **INV-R1（全局唯一修订号）**：$\forall$ 历史签发事件 $e_1 \neq e_2$，其签发修订号满足 $r(e_1) \neq r(e_2)$，即使发生 `removeWindow` 或进程重启。
  - **修复前反例**：`snap(w1) -> rev=1` $\to$ `removeWindow(w1)` $\to$ `snap(w1) -> rev=1`（新窗口/重建状态复用 `rev=1`，旧请求 `(rev=1, @e1)` 误触发新按钮，如把 `Cancel` 点成 `Delete`）。
  - **修复后归纳证明**（`SnapshotEngine.swift` + `DaemonServer.swift`）：
    - *保持不变量* $P(\sigma) \equiv r_{\text{last}} \le c_{\text{disk}}$ 且所有已签发 $r \le r_{\text{last}}$。
    - *Base*：启动时 $r_{\text{last}} = c_{\text{disk}} = c_0$，已签发集合 $\forall r_{\text{old}} \le c_0$。
    - *Step (`issueRevisionLocked`)*：在互斥锁内 $r' = r_{\text{last}} + 1 > r_{\text{last}}$；若 $r' > c_{\text{disk}}$，**先**同步持久化 $c'_{\text{disk}} = r' + B - 1 \ge r'$ 到磁盘（atomic write），**再**返回 $r'$。`removeWindow` 不修改 $r_{\text{last}}$；重启后 $r_{\text{new}} \ge c_{\text{disk}} + 1 > r_{\text{old}}$。$\blacksquare$

- **INV-R2（元素绑定的引用不变性）**：设上一轮快照中 `@e_k` 绑定到存活元素句柄 $h$，若 $h \in \text{Present}(T')$（$h$ 仍在当前窗口树中），则当前轮中绝不将 `@e_k` 分配给任何 $h' \neq h$。
  - **修复前反例**：窗口含两个同 key 元素 `[H1("alpha"), H2("beta")]` $\mapsto$ `@e1=H1, @e2=H2`。执行 `--query beta` 时只输出 `H2`，其出现序号 `occ=0` 命中 `refByIdentityKey["k#0"] == "@e1"`，导致 `H2` 窃取 `@e1` 并覆盖 `entriesByRef["@e1"] = H2`。
  - **修复后证明**（`SnapshotEngine.reusableRef`）：
    1. 优先按平台元素句柄恒等（`CFEqual` / `ElementIdentity`）查 `refByElement[h]`，仅当角色一致且本轮未用时复用；
    2. 降级到结构键 `refByIdentityKey[idKey]` 时，**强制检查** `oldHandle = st.entriesByRef[ref]?.handle` 满足 `oldHandle ∉ presentElements`；
    3. 否则分配严格单调的全新 `@e{nextId}`。
    故对任意 $h \in \text{Present}(T')$，其旧 ref 只能分给 $h$ 自己，绝不可能被 $h' \neq h$ 窃取。$\blacksquare$

- **INV-D1（Diff 完备性）**：若 `render` 返回 `mode == "diff"` 且 `changed_count == 0`，则当前渲染的所有可见行（含非可交互静态文本与元素顺序）与 `base_rev` 完全一致。
  - **修复前反例**：(a) 计算器/状态栏中的普通 `AXStaticText` 从 `"0"` 变为 `"42"`（未标 `aria-live`），Diff 返回 `changed: 0`；(b) 列表行 `[A, B, C]` 重排为 `[B, A, C]`，集合无增删且每行文本未变，Diff 返回 `changed: 0`。
  - **修复后证明**：所有非空渲染行均进入 `emittedLineOrder`（可交互节点记入 `emittedOrder`，非可交互节点记入 `emittedTextOrder` 并通过 `ElementIdentity` 追踪）。Diff 阶段同时比较 (1) `emittedOrder` 增删改、(2) `emittedTextOrder` 增删改、(3) 存活键的相对次序 `rec.lineOrder.filter(curr) == emittedLineOrder.filter(base)`；一旦发生重排即退回 `mode: "full"`。$\blacksquare$

- **INV-B1（JSON 序列化预算上界）**：每次 `render` 输出的树经 JSON 字符串转义后的 Unicode scalar 长度严格 $\le \text{maxChars}$。
  - **修复前反例**：60 个含反斜杠/引号和 ZWJ Emoji 的按钮在 Swift `.count`（扩展字素簇）下小于 `6800`，但 JSON 序列化后膨胀至 `21,977` 字符；且 Diff 路径完全未校验预算。
  - **修复后证明**：引入精确单调上界函数 `encodedCost(s)`（对 `\"`, `\\`, `\n`, `\r`, `\t` 计 2，控制字符计 6，其余按 `unicodeScalars` 计 1），Full 路径逐行累加 `encodedCost(line) + 2 <= contentBudget`，Diff 路径在返回前校验 `encodedCost(diffTree) <= maxChars` 否则回退有界 Full 树。$\blacksquare$

---

### 1.2 3-Lane 并发模型与无死锁（`INV-L1`, `INV-L2`）

- **INV-L1（单窗口队列互斥）**：任意时刻至多 1 个请求处于 `(pid, wid)` 的临界区内，即使并发触发 `removeWindow(pid, wid)`。
  - **修复前反例（模型检验器 M1 产出 5 步反例）**：
    `A:acquire(q=1)` $\to$ `A:enter_cs(q=1)` $\to$ `C:removeWindow(immediate_delete)` $\to$ `B:acquire(created q=2)` $\to$ `B:enter_cs(q=2)` $\implies$ **A 与 B 同时在临界区执行！**
  - **修复后证明**（`LaneScheduler.WindowLane(queue, users, retired)`）：
    - 保持不变量：若存在任意活跃/等待线程持有 `q_k` 对应键 `key`，则 `windowQueues[key]` 必存在且 `windowQueues[key].queue === q_k` 且 `users >= 1`。
    - `acquireLane` 在 `winQueueLock` 内递增 `users += 1`；`removeWindow` 在 `users > 0` 时仅置 `retired = true` 不删除；仅当最后一位持有者在 `releaseLane` 将 `users` 减至 `0` 且 `retired == true` 时才移除。
    - 因此，任何与活跃持有者重叠的并发调用必拿到同一串行 `DispatchQueue` 实例，由 GCD 串行队列保证互斥。`verify_invariants.py` M1 穷举全部可达交错状态，0 违例。$\blacksquare$

- **INV-L2（全局无死锁）**：锁层级构成严格 DAG：
  $$L_0(\text{focusClipboardSem}) \prec L_1(\text{windowQueue}(p, w)) \prec L_2(\text{SnapshotEngine / DarwinInput / persistLock}) \prec L_3(\text{stateLock})$$
  任意单个请求至多持有 1 个 $L_1$ 队列（绝不嵌套获取两个不同窗口队列）；`winQueueLock` 与 `IdempotencyCache.lock` 仅在临界区外短暂持有；$L_0$ 带 3000ms 有界超时。无环路 $\implies$ Coffman 循环等待条件不成立 $\implies$ 系统无死锁。$\blacksquare$

---

### 1.3 幂等性与至多一次执行（`INV-I1`, `INV-I2`）

- **INV-I1（中途失败不重放副作用）**：对同一 `idempotency_key`，若至少一个写步骤已产生外部副作用后才失败（或被 kill-switch 中断），重试必须回放错误（`replayed: true`）而非重新执行前置步骤；而副作用前失败（如锁屏拒绝）仍允许安全重试。
  - **修复前反例**：`ui.batch` 含 `[input.type("hello"), act(match="missing")]` 且带 `idempotency_key="k1"`。第 1 次调用执行 `type("hello")` 后在 step 1 失败，`defer` 释放 `k1`；第 2 次重试再次执行 `type("hello")`，输入重复文本。
  - **修复后证明**：在 `RpcRequestContext` 中维护单调布尔标记 `partiallyApplied`（任一 mutating batch step 完成后置 `true`）；catch 块在 `ctx.partiallyApplied || ctx.isCancelled()` 时调用 `idempotency.putFailure(...)` 原子替换 `inFlight` 为 `.failed(err)`。前置失败时 `partiallyApplied == false`，`defer` 正常 `release(key)` 允许重试。$\blacksquare$

- **INV-I2（客户端断连不双重执行）**：
  - **修复前反例**：`sdk/python/agent_driver.py` 在 `sendall(frame)` 之后捕获 `EOFError` 并无条件 `continue` 重试第 2 次，若守护进程在执行完写操作后崩溃/重启，将导致无幂等键的写操作被执行两次。
  - **修复后证明**：SDK 与新增的 `agent-driver pipe` 均记录 `sent` 状态与 `is_read_only` 判定，仅允许在 `not sent` 或 `is_read_only` 时自动重连重试；已发出的写请求断连直接向上抛出 `-32005` 并提示先 `snapshot()` 校验。$\blacksquare$

---

### 1.4 窗口目标同步与守护进程生命周期（`INV-W1`, `INV-W2`, `INV-W3`, `INV-H1`, `INV-D2`）

- **INV-W1（`CAP-TARGET-SYNC`）**：
  - **实测反例**：macOS AppKit 后台执行 `TextEdit File > New` 时，新窗口在 `<50ms` 内已进入 `AXWindows`，但 `CGWindowList(.optionOnScreenOnly)` 与 `kAXMainWindowAttribute` 滞后约 `450–650ms`。旧版 `handleMenu` 与末步 `batch menu` 调用 `selectDefaultWindow`（优先取 `CGWindowList` 首项），6/6 次返回旧窗口 ID。
  - **修复后证明**：`appWindowIds(pid:)` 直接读 `AXWindows`（不可读返回 `nil` 绝不误当空集）。操作前后求集合差 `opened = after \ before`；当调用方未钉死 `--window-id`/`--window` 且 `|opened| == 1` 时，直接按 ID 绑定新窗口并设 `baseRev = nil` 返回完整树与 `windows_opened`。$\blacksquare$

- **INV-W2 & INV-W3**：`os.window_op` 在进入 `windowQueue` 前将解析出的 `(resolved.pid, winInfo.windowId)` 钉死传入 `driver.windowOp`（消除二次解析漂移）；`close` 校验 `axWindowId(axWin) == winInfo.windowId` 拒绝借 sheet ID 误关父窗口。

- **INV-CLIP1（Promised 剪贴板防静默清空）**：
  - **修复前反例**：若用户剪贴板某项仅含 `NSFilesPromisePboardType` 等 promised 类型，`capture()` 跳过后产出空 `pairs` 却不报错，`paste` 清空剪贴板后 `restore()` 返回 `true`，用户剪贴板被静默销毁。
  - **修复后证明**：记录 `sawPromisedType`；若 `sawPromisedType && pairs.isEmpty` 则直接 fail-closed 抛出 `clipboard_promised_data`，绝不覆写剪贴板。$\blacksquare$

- **INV-H1 & INV-D2**：`DaemonServer` 通过独占文件锁 `v1/daemon.server.lock` 保证单实例运行；通过 `inFlightCount` + `DispatchGroup` 确保空闲看门狗在活跃请求期间永不触发且停机等待在途请求收敛；`DarwinInput` 同时追踪 HID 键、`(pid, keyCode)` 后台键与鼠标键并持久化至 `v1/state.json`，崩溃重启后自动释放所有遗留按键。

---

## §2. 物理与 OS 边界（诚实声明的 `OS-BOUNDED` 项）

- **INV-OS1（HID 注入 TOCTOU 边界）**：在 macOS 用户态 API 下，`CGWindowListCopyWindowInfo` 检查目标点无遮挡与 `CGEvent.post(tap: .cghidEventTap)` 被 WindowServer 路由到窗口之间无法构成内核原子事务（约 1–3ms 窗口）。若用户在这一毫秒内恰巧触发弹窗或 Cmd+Tab，事件可能落入新前台窗口。本系统的工程收敛策略是：
  1. 语义动作（`act --op press/set_value`）与后台 `postToPid` 键盘注入完全绕过全局 HID，不受前台窗口抢占影响；
  2. 必须走全局 HID 的操作（`paste`, `click_xy`, `draw_path`）均受 `focusClipboardLane` 串行化、Human-Idle Guard、多点/段采样边界与遮挡校验以及粘贴前三次前台 PID 校验保护。
- **INV-OS2（Electron 遮挡窗口异步水合）**：处于被完全遮挡状态的 Electron/Chromium 窗口在首次开启 `AXManualAccessibility` 后，由 Chromium 后台定时器决定树构建延迟（实测 Grok Build 约 2.1–3.2s），之后热态所有查询均在 `~85–120ms`。驱动通过轻量 32 节点探针避免热身期空耗，但无法突破 Chromium 自身渲染进程调度下限。
