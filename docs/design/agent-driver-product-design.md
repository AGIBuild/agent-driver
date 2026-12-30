# `agent-driver` 产品与架构设计方案

- **状态**：v2.0 — Phase 1–3 已实现、SwiftPM Multi-Target 六边形重构完成并实机验证（`darwin 27.3.0 arm64`）
- **版本**：v2.0（演进自 v1.3 封版设计）
- **仓库定位**：独立仓库 `agent-driver`（与 `agi-skills` 解耦，设计文档与 AI-Native 评估标准存本仓 `docs/design/`，不随轻 Skill 分发）
- **配套文档**：[`docs/design/agent-driver-ai-eval-spec.md`](./agent-driver-ai-eval-spec.md)（AI-Native 验收、冒烟回归与评估规范，所有开发者与 AI Agent 变更后统一遵循）
- **平台支持**：仅支持 **macOS 14+ Apple Silicon (`arm64`)**（当前与未来均不支持 macOS Intel `x86_64`）；架构通过 7-Port 编译期隔离预留 Windows (`UIAutomation`) / Linux (`AT-SPI2`) 扩展。

---

## 1. 产品定位、JTBD 与使用边界

### 1.1 背景与核心 JTBD（Job To Be Done）

`agent-driver` 是面向 **AI Coding Agent（Cursor、Copilot、Claude Code、Codex）与开发者**的通用桌面与应用控制底座，解决 **Shell CLI 和网页 Playwright/CDP 覆盖不到的原生/桌面 GUI 断层**：

1. **跨应用桌面配置与原生弹窗**：原生 macOS 应用、系统面板、Open/Save Sheet 弹窗等无 CLI/API 场景，通过 `AXMenuBar` + `@eN` 语义树实现零适配器确定性操控。
2. **无本地 API 的桌面 Electron/AppKit 客户端**：操作已登录桌面客户端（Slack、VS Code、Linear、Notes 等），无需 OAuth/MCP 审批，提供 `<50ms` 语义快照与增量 Diff，并支持 AX 盲区的 Opt-in 本地视觉 OCR 兜底。
3. **多窗口/多屏工作区编排与上层 Skill 共享底座**：统一窗口几何（含多屏负坐标）、20×20 遮挡率、`postToPid` 定向输入、白名单进程内适配器（`AdapterPort`）与人类让权，为 `agent-controller` 等上层编排器提供稳定底座。

> **冲突仲裁优先级（End User > Caller > Operator）**：发生冲突时，**人类桌面不被打断、不误输入错误窗口、不损坏用户剪贴板**（End User）永远高于 AI 调用便捷性（Caller）与运维便利（Operator）。

### 1.2 核心产品决策

| 决策项 | 选择 | 理由 |
| --- | --- | --- |
| **仓库形态** | **独立 Repo（`agent-driver`）** | 原生二进制产品与轻 Skill 仓库生命周期、CI/CD、Release Tag 完全独立。 |
| **主交互界面** | **CLI-First**（内部采用 Unix Socket JSON-RPC 2.0） | 零配置适配一切带 Shell 工具的 Agent，无 MCP 全量 Schema 常驻 Token 税。 |
| **智能边界** | **零内置大模型（Model-Free）** | 规划归调用方 Agent，驱动本体专注确定性感知、结构化 Diff、本地 Apple Vision OCR 与可靠执行。 |
| **构建与语言** | **Pure Swift + SwiftPM Multi-Target（零第三方依赖），仅 `arm64`** | 编译器级强制隔离平台无关核心与 Apple 框架，单二进制双模式，稳态延迟 ~5–20ms。 |
| **跨平台扩展模式** | **7-Port 六边形端口抽象 + `schemas/rpc-v1.json` + `MockPlatformDriver` 一致性套件** | Core 层零 OS 句柄泄漏，Windows / Linux 实现可直接复用全部 CLI、Router、Snapshot/Diff 与一致性测试。 |
| **签名与分发** | **固定路径 + 稳定 Designated Requirement Ad-hoc 签名 + `install.sh`（SHA-256 + 去 quarantine）** | 无 Developer ID 时保证一次授权跨重编/升级保留；成熟后平滑切 Developer ID + 公证。 |

### 1.3 使用边界（In Scope / Out of Scope）

| 维度 | 明确支持（In Scope） | 明确不支持或路由出去（Out of Scope） |
| --- | --- | --- |
| **目标平台** | macOS 14+ Apple Silicon (`arm64`)；预留 Windows / Linux 扩展 | macOS Intel (`x86_64`)（永久不支持）；无头容器环境 |
| **应用类型** | AppKit/SwiftUI 原生应用、Electron/Chromium 桌面应用、系统文件选择框/Sheet | 网页内部 DOM → Playwright / CDP；纯文件/URL 打开 → `/usr/bin/open` |
| **AX 盲区应用** | Phase 3 Opt-in Tier 2/3：`ScreenCaptureKit` 单窗抓取 + Apple `Vision` 本地 OCR（`@oN`） | 3D 游戏 / Pointer-Lock / DRM 反作弊窗口 |

---

## 2. 总体架构与 SwiftPM Multi-Target 分层

### 2.1 两层解耦与编译期强制隔离

```text
┌────────────────────────────────────────────────────────────────────────────┐
│ Layer 2: 调用方与上层 Skill（Cursor / Claude Code / Codex / agi-skills）    │
│  ├─ CLI (`agent-driver <cmd>`) 或直连 Unix Socket (`v1/driver.sock`)       │
│  └─ 网页自动化路由给 Playwright / CDP；纯命令行任务走 Shell                 │
└───────────────────────────────────┬────────────────────────────────────────┘
                                    │ 4-byte LE uint32 length + UTF-8 JSON-RPC 2.0
┌───────────────────────────────────▼────────────────────────────────────────┐
│ Layer 1: SwiftPM Multi-Target 原生单二进制（Zero Third-Party Dependencies） │
│                                                                            │
│  Target 1: `AgentDriverCore` (纯 Foundation + Darwin POSIX；CI 禁 OS UI 框架)│
│  ├─ Contract/   BuildInfo, Models (DTO/ErrorClass/ExitCode), 7 Ports       │
│  ├─ Transport/  RpcFraming (8 MiB cap), DaemonTransport (flock hot-handoff)│
│  ├─ Engine/     SnapshotEngine (@eN/Diff), LaneScheduler, IdempotencyCache │
│  ├─ Daemon/     DaemonServer (SIGTERM/SIGINT + state pruning), RpcRouter   │
│  └─ CLI/        CliArgs, CliClient (16 RPCs + doctor/grant/daemon)         │
│                                   │ 7 Platform-Neutral Ports               │
│  Target 2: `AgentDriverDarwin` (唯一允许链接 AppKit/AX/CG/SCK/Vision 的层)  │
│  ├─ Session/        DarwinSessionGuard (TCC, Lock, Idle, LOCAL_PEERPID)    │
│  ├─ Accessibility/  DarwinAXHelpers (AX遍历/折叠/活体角色/双标记A11y管理)   │
│  ├─ Window/         DarwinAppWindowService (App/Window解析、20x20遮挡)     │
│  ├─ Input/          DarwinClipboardGuard (8MiB/500ms) + DarwinInput        │
│  ├─ Events/         DarwinEventWaiter (AXObserver + kqueue)                │
│  ├─ Adapters/       DarwinAdapterRegistry (Phase 2 白名单进程内适配器)      │
│  ├─ Vision/         DarwinVisionService (Phase 3 Opt-in SCK + Vision OCR)  │
│  └─ DarwinDriver.swift (薄 Facade，组合全部 7 个服务实现 PlatformDriver)    │
│                                                                            │
│  Target 3: `agent-driver` (Executable 入口：注册 DarwinDriver，分派双模式)  │
└────────────────────────────────────────────────────────────────────────────┘
```

### 2.2 核心 7-Port 协议契约（`Sources/AgentDriverCore/Contract/Ports.swift`）

Core 层严格仅依赖以下 7 个端口组合而成的 `PlatformDriver` 协议（严禁 `AXUIElement`/`CGEvent`/`SCWindow` 泄漏进 Core）：

1. **`SessionGuardPort`**：`permissionStatus`、`isScreenLocked`、`detectCallerHost`、`assertNotSelfControl`
2. **`AppLifecyclePort`**：`listApps`、`resolveApp`、`appOp`
3. **`WindowManagerPort`**：`listWindows`、`resolveWindow`、`windowOp`
4. **`SemanticTreePort`**：`captureRawTree`、`performSemanticAction`、`invokeMenuBar`、`waitPostActionSettle`、`exportSelfEnabledA11yPids`、`importSelfEnabledA11yPids`、`restoreSelfEnabledA11y`
5. **`InputInjectorPort`**：`humanIdleMs`、`waitForHumanIdle`、`performInput`、`releaseAllHeld`
6. **`EventWaitPort`**：`waitForEvent`
7. **`AdapterPort`（Phase 2）**：`listAdapters`、`adapterIsMutating`、`executeAdapter`（进程内白名单闭包，**禁止**执行任意 shell 命令）
8. **`VisionPort`（Phase 3 Opt-in）**：`captureWindow`、`ocrWindow`（组合在 `PlatformDriver` 中，未授 Screen Recording 时严格 fail-closed）

> 注：以上组合构成统一 `PlatformDriver` 协议，`PlatformDriverRegistry` 按平台注册实现；`Tests/AgentDriverCoreTests/MockPlatformDriver.swift` 提供零 GUI 内存实现，支撑跨平台 Conformance 测试。

### 2.3 控制阶梯（Tier 0 – Tier 3 全覆盖）

| 层级 | 状态 | 能力机制 | 权限需求 |
| --- | --- | --- | --- |
| **Tier 0** | **已实现** | OS 原生 API（`NSWorkspace`、窗口几何与 20×20 遮挡、`AXMenuBar` 直调） | Accessibility（部分零权限） |
| **Tier 1** | **已实现** | 通用语义树引擎（`@eN` 紧凑树 + Revision/Diff + `AXObserver`/`kqueue` + `postToPid`） | Accessibility + Input Monitoring |
| **Tier 1.5 (Adapter)** | **已实现 (Phase 2)** | 白名单进程内适配器（`workspace.summary`、`ide.probe`）减少多轮往返 | 同 Tier 0/1 |
| **Tier 2 / 3 (Vision)** | **已实现 (Phase 3 Opt-in)** | `ScreenCaptureKit` 单窗无焦点抓取 + Apple `Vision` 本地 OCR（`@oN` + 屏幕 `click=(x,y)`） | Opt-in Screen Recording |

---

## 3. macOS 内核实现、实机校准与强化机制

### 3.1 单二进制双模式、统一目录与热升级

所有运行时产物统一落在 **`~/Library/Caches/agibuild/agent-driver/`**：

```text
~/Library/Caches/agibuild/agent-driver/
├── AgentDriver.app/Contents/MacOS/agent-driver   # 固定无版本号路径（单向门 TCC 契约，LSUIElement=1）
├── driver.version                                # .app 外部版本标记（避免破坏签名）
└── v1/
    ├── driver.sock                               # Unix Domain Socket（目录 0700，Socket 0600）
    ├── daemon.lock                               # flock 文件锁（串行化启动与 SHA 热交接）
    ├── state.json                                # 持久化 daemon_pid 与 self_enabled_a11y_pids（自动清理死 PID）
    ├── driver.log                                # 结构化 key=value 日志（严禁记录正文/剪贴板/密码）
    └── captures/                                 # Phase 3 临时截图目录（0700，文件 0600，1 小时自动过期清理）
```

- **Daemon 模式标志**：使用独立内部标志 `--daemon-server`（避免与用户命令 `agent-driver daemon status|stop|restart` 冲突）。
- **三泳道并发模型**：
  1. **Control Lane**（带外高优队列）：`system.ping`、`system.kill_switch`、`system.shutdown` 永不被阻塞；
  2. **Global Serial `DesktopFocusClipboardLane`**（互斥锁，3000ms 超时返回 `busy`）：串行化抢焦点、剪贴板与鼠标指针操作；
  3. **Per-Window Serial AX Queue + 无锁 `AXObserver`/`kqueue` 等待**：同 `(pid, window_id)` 串行防止 `rev`/`@eN` 竞态。
- **优雅退出与崩溃自愈（Kernel Hardening）**：
  - `DaemonServer` 监听 `SIGTERM` / `SIGINT`（`DispatchSource.makeSignalSource`），退出前强制 `releaseAllHeld()` 并还原仅由本驱动开启的辅助功能标记；
  - 读取/写回 `v1/state.json` 时通过 `kill(pid, 0)` 自动剔除已退出 PID；
  - `performSemanticAction` 在执行前通过 `liveShortRole(of:)` 校验 AX 句柄活体性与角色一致性，防止句柄复用导致的误操作。

### 3.2 实机校准记录（macOS `27.3.0 arm64` 实测闭环）

以下是真机验证中发现并已固化进内核的平台校准（未来维护者严禁回退）：

1. **Electron/Chromium 双属性按需激活**：部分 Electron 应用（如 Slack）仅设置 `AXEnhancedUserInterface` 不足以暴露深层树，必须同时按需设置 `AXManualAccessibility` + `AXEnhancedUserInterface`；且**仅记录由本驱动从 `false` 改为 `true` 的 PID**（不破坏 VoiceOver 等既有状态），在 `idle`/`manual`/`SIGTERM` 时精确还原，热升级（`upgrade`）时通过 `v1/state.json` 移交所有权。
2. **无头 `LSUIElement` 进程的前排应用检测与切回**：后台 Daemon 无活跃 AppKit RunLoop，`NSWorkspace.shared.frontmostApplication` 会返回过期缓存且协作式 `activate(options: [])` 会被忽略；统一改用 System-Wide `kAXFocusedApplicationAttribute` 获取实时前排 PID，并使用 `kAXFrontmostAttribute` + `activate` 精准恢复焦点。
3. **`doctor` 冷启动 TCC 探测口径**：终端内直接调用 `AXIsProcessTrusted()` / `CGPreflightScreenCaptureAccess()` 测到的是父进程（如 Cursor/Terminal）的 TCC 而非 `AgentDriver.app`；因此 `doctor` 在 `AgentDriver.app` 存在时必须通过 LaunchServices 拉起并向 Daemon 查询真实 TCC 状态。
4. **0 窗口应用菜单调用与标题回填**：`ui.menu` 支持先尝试解析窗口、无窗口时自动降级到 `resolveApp`（支持 TextEdit 0 窗口直接执行 `File > New`）；当未授 Screen Recording 导致 `CGWindowName` 被脱敏为空时，自动用窗口 `AXTitle` 回填。
5. **Electron 伪容器折叠**：无标题且仅含布局包装的空 `AXGroup`（即便错误声明了 `AXPress`）自动折叠，避免深度缩进与无效 `@eN` 噪音消耗 Token。
6. **macOS 15+ Screen Recording TCC 提示**：Accessibility 与 Input Monitoring 权限经实测在稳定 designated requirement 重编后 100% 保留；Screen Recording（`kTCCServiceScreenCapture`）在 macOS 15+ 策略更严格，须确保在 **Privacy & Security → Screen & System Audio Recording** 中勾选 `~/Library/Caches/agibuild/agent-driver/AgentDriver.app` 并在授权后重启 Daemon（`grant --with-vision` 自动完成高亮、引导与重启）。

### 3.3 显式默认行为与安全不变量

| 行为项 | 默认值 | 覆盖方式 |
| --- | --- | --- |
| 宿主 IDE 自控保护（`LOCAL_PEERPID` 祖先链鉴权） | 开启（拒绝控制宿主 Cursor / VS Code / Grok Build） | `--allow-self-control` |
| 破坏性关闭（`quit` / `close`） | 拒绝 | `--force` |
| `ui.act` / `ui.menu` 后置 Diff 与 Settle | `return_diff: true`，有界 settle 上限 `250ms` | `--no-diff` / `--settle-ms` |
| AX 快照预算分离 | `--max-nodes 250`、`--max-chars 8000`、`--visit-budget 12000`、`--max-val-chars 120` | CLI / RPC 参数 |
| `ui.input` 注入策略 | `<=256` 字符优先 `postToPid`（20 UTF-16 分块，`\n`→Return）；长文本/`paste` 走焦点+剪贴板保护（8 MiB / 500ms / `changeCount` 并发校验） | `--no-restore-focus` / `--no-focus-fallback` |
| Human-Idle Guard | `800ms` 阈值 / `2500ms` 上限，仅拦焦点/指针操作，超时 exit `5` | `--ignore-human-idle` |
| 密码框脱敏 | `AXSecureTextField` 强制输出 `[REDACTED]` | 硬规则，不可覆盖 |
| Phase 3 Vision 存储与路径校验 | 默认存 `v1/captures/<uuid>.png`（`0600`），自定义 `--out` 仅允许 `v1/captures` 与 `/tmp`，拒绝 `..` 与空字节，单图 `<=16 MiB` | `--out` / `--max-dim`（钳制 `256..4096`） |

---

## 4. AI-Native 契约规范（v1 全集 — 16 个 RPC）

正式机器可读契约见 [`schemas/rpc-v1.json`](../../schemas/rpc-v1.json)。线协议为 Unix Domain Socket + `uint32` 小端长度前缀 + UTF-8 JSON-RPC 2.0（单帧上限 `8 MiB`）。

### 4.1 全部 16 个 JSON-RPC 2.0 方法

| 阶段/分组 | Method | 核心参数 | 说明 |
| --- | --- | --- | --- |
| **Control** | `system.ping` | — | 版本、SHA、平台、TCC 权限、idle ms、日志路径 |
| | `system.shutdown` | `reason?` | `upgrade`（移交 a11y 所有权）/ `idle` / `manual` |
| | `system.kill_switch` | — | 带外急停：中止所有 `ui.wait` 并 `release_all` |
| **Tier 0: OS** | `os.apps` | `running_only?` | 列出 GUI 应用 |
| | `os.app` | `target`, `op`, `force?`, `idempotency_key?` | `launch` / `activate` / `hide` / `unhide` / `quit` |
| | `os.windows` | `target?` | 窗口列表、状态、20×20 `occlusion_ratio`、`bounds`、`display_id` |
| | `os.window_op` | `target`, `op`, `rect?`, `force?`, `idempotency_key?` | `focus` / `raise` / `move` / `resize` / `minimize` / `unminimize` / `close` |
| **Tier 1: UI** | `ui.snapshot` | `target`, `scope?`, `offset?`, `base_rev?`, `diff?`, `query?`, 预算参数 | `@eN` 全量树或增量 Diff；`--scope`/`--query` 不破坏兄弟节点 ref |
| | `ui.act` | `target`, `rev`, `ref`, `op`, `value?`, `return_diff?`, `settle_ms?`, `idempotency_key?` | 活体角色校验 + 动作 + settle + Diff（拆分 `action_ok` 与 `diff_status`） |
| | `ui.menu` | `target`, `path[]`, `return_diff?`, `settle_ms?`, `idempotency_key?` | 菜单栏路径直调（支持 0 窗口与 `...`/`…` 宽容匹配） |
| | `ui.input` | `target`, `op`, `text?`/`key?`/`mods?`/`x,y?`, `idempotency_key?` | 后台优先输入 + 焦点/剪贴板保护回显 |
| | `ui.wait` | `target`, `until`, `timeout_ms?`, `stall_ms?`, `watch_file?`, `text?` | `AXObserver` + `kqueue` 事件等待 |
| **Phase 2: Adapter** | `adapter.list` | — | 列出已注册的白名单进程内适配器 |
| | `adapter.exec` | `name`, `target?`, `args?`, `idempotency_key?` | 执行白名单适配器（内置 `workspace.summary`、`ide.probe`） |
| **Phase 3: Vision** | `vision.capture` | `target`, `format?`, `output_path?`, `max_dim?` | Opt-in `ScreenCaptureKit` 单窗无焦点截图（需 Screen Recording） |
| | `vision.ocr` | `target`, `languages?`, `keep_image?`, `min_confidence?` | Opt-in Apple `Vision` 本地 OCR，输出 `@oN` 紧凑行与屏幕 `click=(x,y)` |

### 4.2 错误码与确定性退出码

- **退出码**：`0`（成功）、`1`（常规/配置/权限/目标/过期/锁屏/自控拦截/忙错误）、`2`（`timeout`/`stalled`）、`3`（`circuit_breaker`）、`4`（`interactive_blocker`）、`5`（`human_override`）。
- **错误码段**：`-32001` (`config`)、`-32002` (`target_not_found`)、`-32003` (`ambiguous`)、`-32004` (`permission`)、`-32005` (`driver_unavailable`)、`-32006` (`self_control_blocked`)、`-32007` (`screen_locked`)、`-32008` (`busy`)、`-32010` (`stale_ref`)、`-32011` (`action_failed`)、`-32012` (`timeout`)、`-32013` (`stalled`)、`-32015` (`human_override`)、`-32016` (`circuit_breaker`)、`-32017` (`interactive_blocker`)。
- **`doctor` 权限语义**：`tcc_ax && tcc_post_event` 满足即 `ok: true`；`tcc_screen_recording` 独立反映在 `vision_ready` 字段，绝不阻塞 Tier 0/1 就绪判定。

### 4.3 `@eN` 语义树与 `@oN` 本地 OCR DSL

- **语义树（`@eN`）**：保留 6 条不变量（`~` 同身份稳定 ref、`-`/`+` 单调递增新 ID、非破坏性局部读取、单行转义与 `120` 字符值截断、空容器折叠、AX 盲区 `visited_nodes <= 7 && emitted_nodes <= 2` 告警、密码 `[REDACTED]`、超过 60% 变化回退全量）。
- **本地 OCR（`@oN`，Phase 3）**：按阅读顺序（行分桶从上到下、从左到右）输出紧凑单行，直接携带窗口相对框与可直接传给 `input --op click_xy` 的屏幕绝对中心坐标：
  ```text
  # win:4174 app:com.tinyspeck.slackmacgap ocr_blocks:2
  @o1 "Send" [1740,980,68,28] click=(1774,-56)
  @o2 "Thread" [320,120,74,22] click=(357,-919)
  ```

---

## 5. 分发、单向门 TCC 契约与 CI/CD

1. **单向门 TCC 契约**：固定 Bundle ID `com.agibuild.agent-driver` + 固定路径 `~/Library/Caches/agibuild/agent-driver/AgentDriver.app` + 稳定 designated requirement（`designated => identifier "com.agibuild.agent-driver"`），版本元数据外置 `driver.version`。
2. **构建与安装脚本**：
   - `scripts/build-macos.sh`：生成 `BuildInfo.generated.swift` → `swift build -c release --arch arm64 -Xswiftc -warnings-as-errors` → 通过 `--show-bin-path` 拷贝二进制 → 组装 `AgentDriver.app` 并签名 → 软链 `~/.local/bin/agent-driver`。
   - `scripts/install.sh`：校验 `Darwin arm64` → HTTPS (TLS 1.2+) 下载 Release tarball 与 `.sha256` → 强校验 SHA-256 → `xattr -dr com.apple.quarantine` → 原子目录替换。
3. **GitHub Actions**：
   - `.github/workflows/ci.yml`：`macos-15` 检查 `AgentDriverCore` 零平台 UI 框架导入 → `swift test -Xswiftc -warnings-as-errors` → `swift build -c release --arch arm64 -Xswiftc -warnings-as-errors` → 校验 `schemas/rpc-v1.json` 与 `bash -n scripts/*.sh`。
   - `.github/workflows/release.yml`：推 tag `v*` 自动测试、打包 `agent-driver-darwin-arm64.tar.gz` + `.sha256` 并发布 Release。

---

## 6. 仓库目录结构（当前实际布局）

```text
agent-driver/
├── Package.swift                                    # SwiftPM Multi-Target 清单（零外部依赖）
├── docs/design/
│   ├── agent-driver-product-design.md               # 本架构与产品设计文档（v2.0）
│   └── agent-driver-ai-eval-spec.md                 # AI-Native 验收、评估与冒烟回归规范（v1.0）
├── Sources/
│   ├── AgentDriverCore/                             # 平台无关内核（Contract/Transport/Engine/Daemon/CLI）
│   ├── AgentDriverDarwin/                           # macOS arm64 实现（Session/Accessibility/Window/Input/Events/Adapters/Vision）
│   └── agent-driver/main.swift                      # 双模式可执行入口
├── Tests/
│   ├── AgentDriverCoreTests/                        # MockPlatformDriver + RpcRouter/Snapshot/Framing 一致性测试
│   └── AgentDriverDarwinTests/                      # KeyCode / 路径遍历防护 / 剪贴板并发恢复测试
├── drivers-future/                                  # 预留 Windows / Linux 驱动目录
├── schemas/rpc-v1.json                              # 16 RPC 机器可读契约
├── scripts/
│   ├── build-macos.sh
│   └── install.sh
└── .github/workflows/
    ├── ci.yml
    └── release.yml
```

---

## 7. 阶段进展

| 阶段 | 状态 | 核心交付 |
| --- | --- | --- |
| **Gate 0 + Phase 1** | **已完成 & 实机验证** | Pure Swift 双模式单二进制、12 核心原语、`@eN` Snapshot/Diff、`postToPid`+多屏+剪贴板/焦点保护、`kqueue`、TCC 跨重编验证 |
| **架构重构 & 内核强化** | **已完成 & 实机验证** | SwiftPM Multi-Target 编译期隔离、`SIGTERM`/`SIGINT` 优雅退出、死 PID 清理、`liveShortRole` 防句柄复用、`doctor` 冷启动 TCC 校准 |
| **Phase 2（协议与适配层）** | **本仓已完成** | `AdapterPort` + `workspace.summary`/`ide.probe`、`MockPlatformDriver` 一致性测试、`schemas/rpc-v1.json`、`install.sh`、CI/Release（上层 `agi-skills/agent-controller` 接入待单独排期） |
| **Phase 3（Opt-in 本地视觉）** | **代码完成（待录屏 TCC 生效后实测）** | `VisionPort` + `ScreenCaptureKit` 单窗截图 + Apple `Vision` 本地 OCR（`@oN`）+ 路径遍历/配额安全防护 + `grant --with-vision` |

---

## 8. 验收与持续回归门禁（AI-Native Evaluation）

传统单元测试（`swift test`）仅保证代码逻辑与协议编码不崩，**不足以**证明 AI Agent 在真实桌面上能够低成本、零误伤地自主完成任务。每次内核、CLI、DSL、错误提示或适配器变更后，所有开发者与 AI Agent 必须遵循专门的 AI-Native 评估标准执行冒烟回归：

- 详见 **[`docs/design/agent-driver-ai-eval-spec.md`](./agent-driver-ai-eval-spec.md)**（涵盖：目标驱动黑盒任务集 S0–S7、硬不变量安全判分器、Token/步数/自恢复遥测、LLM-as-a-Judge 轨迹评分表、以及 `Ship / Hold / Rollback` 发布门禁）。
