# agent-driver

macOS 原生桌面与应用控制 CLI（纯 Swift、零第三方依赖、底层 Unix Socket JSON-RPC 2.0），面向 AI Coding Agent（Cursor / GitHub Copilot / Claude Code / Codex）与自动化工作流。

- **平台**：macOS 14+ Apple Silicon（`arm64`）
- **输出契约**：`stdout` 默认单行紧凑 JSON（AI-Native），需要缩进阅读时加 `--pretty`；参数均提供合理默认值，仅在覆盖默认行为时显式传参
- **安全不变量**：后台操控优先、剪贴板全类型无损还原、焦点自动还原、人类输入自动退让（`exit 5`）、稳定签名跨重编保留 TCC 授权

---

## 安装

前置条件：Apple Silicon Mac（macOS 14+）；仅源码编译需要 Xcode Command Line Tools（`xcode-select --install`）。

### 1. 免源码一键安装（GitHub Release，推荐）

```bash
curl -fsSL https://github.com/AGIBuild/agent-driver/releases/latest/download/install.sh | bash
source ~/.zshrc
agent-driver grant
```

- 安装指定版本：`curl -fsSL https://raw.githubusercontent.com/AGIBuild/agent-driver/main/scripts/install.sh | bash -s -- --version v0.2.0`
- 安装并立即引导授权（含可选视觉）：`curl -fsSL https://github.com/AGIBuild/agent-driver/releases/latest/download/install.sh | bash -s -- --with-vision`

### 2. 免源码离线安装（CI 构建产物）

每次 CI（`main` / PR）都会产出 `agent-driver-darwin-arm64` 产物（含 `agent-driver-darwin-arm64.tar.gz`、`.sha256`、`install.sh`）。在 [GitHub Actions](https://github.com/AGIBuild/agent-driver/actions) 下载后执行：

```bash
tar -xzf agent-driver-darwin-arm64.tar.gz && ./install.sh
# 或校验 SHA-256 直接从压缩包安装：
./install.sh --archive agent-driver-darwin-arm64.tar.gz
```

### 3. 源码安装

```bash
git clone https://github.com/AGIBuild/agent-driver.git
cd agent-driver
./scripts/install.sh --grant
source ~/.zshrc
```

- 本地生成预编译安装包：`./scripts/package-macos.sh`（输出至 `dist/`）
- 仅安装不改 shell profile：追加 `--no-path`

### 固定文件路径

| 项目 | 路径 | 快速定位 |
| --- | --- | --- |
| App Bundle（TCC 授权主体） | `~/Library/Caches/agibuild/agent-driver/AgentDriver.app` | `open -R "$HOME/Library/Caches/agibuild/agent-driver/AgentDriver.app"` |
| CLI 入口 | `~/.local/bin/agent-driver` | `which agent-driver` |
| Daemon Socket | `~/Library/Caches/agibuild/agent-driver/v1/driver.sock` | `agent-driver daemon` |
| 运行日志 | `~/Library/Caches/agibuild/agent-driver/v1/driver.log` | `tail -n 30 "$HOME/Library/Caches/agibuild/agent-driver/v1/driver.log"` |
| 截图目录（`0600`） | `~/Library/Caches/agibuild/agent-driver/v1/captures` | `ls -la "$HOME/Library/Caches/agibuild/agent-driver/v1/captures"` |

---

## 一次性权限授权

```bash
agent-driver grant                # 必需：辅助功能 + 输入监控（默认等待 120s，可 --wait-sec 覆盖）
agent-driver grant --with-vision  # 可选：追加屏幕录制（本地视觉抓图 / OCR，零云端上传）
```

执行后：自动注册权限请求、在 Finder 选中 `AgentDriver.app`、依次打开对应系统设置页；`stderr` 输出 NDJSON 进度事件，全部授权后 `stdout` 返回 JSON 并自动重启守护进程。

| 权限 | 系统设置路径 | 级别 |
| --- | --- | --- |
| 辅助功能 | 隐私与安全性 → 辅助功能（`Privacy & Security → Accessibility`） | 必需 |
| 输入监控 | 隐私与安全性 → 输入监控（`Privacy & Security → Input Monitoring`） | 必需 |
| 屏幕录制 | 隐私与安全性 → 屏幕与系统音频录制（`Privacy & Security → Screen & System Audio Recording`） | 可选 |

### 系统设置未自动列出 `AgentDriver.app` 时的添加方式

任选其一：

1. **拖拽**：执行 `open -R "$HOME/Library/Caches/agibuild/agent-driver/AgentDriver.app"`，将 Finder 中选中的 `AgentDriver.app` 拖入权限列表并开启开关。
2. **路径直达**：
   ```bash
   printf '%s' "$HOME/Library/Caches/agibuild/agent-driver/AgentDriver.app" | pbcopy
   ```
   在权限列表点 `+` → 按 `⌘ + ⇧ + G` → `⌘ + V` 粘贴路径 → 打开 → 开启开关。

### 校验就绪

```bash
agent-driver doctor
```

返回 `{"ok":true,"tcc_ax":true,"tcc_post_event":true,"tcc_screen_recording":true,"vision_ready":true,...}` 即就绪（未开视觉时 `tcc_screen_recording` 为 `false`，`ok` 仍为 `true`）。

---

## 常用命令（默认参数优先）

### 发现与感知

```bash
agent-driver apps                                     # 运行中的 GUI 应用
agent-driver windows --app ChatGPT                    # 窗口列表（含多屏负坐标、遮挡率、最小化窗口）
agent-driver adapter exec workspace.summary           # 多屏工作区概览 + 人类空闲毫秒数
agent-driver adapter exec ide.probe --app ChatGPT     # 探测 AX 暴露度与推荐层级（ax_semantic / vision_ocr）
agent-driver snapshot --app ChatGPT                   # 紧凑 @eN 语义树（<= 8,200 字符）
agent-driver snapshot --app ChatGPT --query "Send"    # 关键字过滤定位
agent-driver snapshot --app ChatGPT --diff            # 增量 Diff
```

### 语义动作与原生菜单

```bash
agent-driver menu --app TextEdit --path File New              # 调用菜单栏（0 窗口可用）
agent-driver act --app ChatGPT --rev 2 --ref @e80             # 默认 --op press
agent-driver act --app TextEdit --rev 1 --ref @e5 --value "Hi" # 有 --value 时默认 --op set_value
agent-driver act --app TextEdit --rev 1 --ref @e5 --op read   # 显式覆盖：读取未截断全文
```

### 输入与连续轨迹绘画

```bash
agent-driver input --app TextEdit --text "Hello 你好"          # 默认 --op type（后台 post_to_pid，不抢焦点）
agent-driver input --app TextEdit --keys cmd+s                # 默认 --op hotkey
agent-driver input --app ChatGPT --op paste --text "继续" --idempotency-key "t2" --return-diff
agent-driver input --app "Google Chrome" --coord-space normalized \
  --path-json '[[0.50,0.22],[0.62,0.78],[0.25,0.42],[0.75,0.42],[0.38,0.78],[0.50,0.22]]'
  # 有 --path-json 时默认 --op draw_path，自动按线段长度平滑插值（可显式 --steps / --duration-ms 覆盖）
```

### 事件驱动等待

```bash
agent-driver wait --app ChatGPT --text "ChatGPT said:"        # 自动推导 --until text
agent-driver wait --watch-file /tmp/output.json               # 自动推导 --until file_change（kqueue）
agent-driver wait --until human_idle                          # 默认 --idle-ms 3000，或直接 --idle-ms 5000
agent-driver wait --app ChatGPT --until idle                  # 等待 AX 事件静默
```

### 本地视觉（需屏幕录制权限）

```bash
agent-driver vision capture --app ChatGPT                     # 默认 PNG 存入 v1/captures/（0600，可 --out 覆盖）
agent-driver vision ocr --app ChatGPT                         # 默认 en-US,zh-Hans，返回 @oN 与点击坐标
```

### 制动与守护进程

```bash
agent-driver kill-switch        # 终止进行中的 wait/draw_path 并释放所有按住的键鼠
agent-driver daemon             # 默认 status（支持 restart / stop）
```

---

## AI Agent 接入契约

```bash
agent-driver schema             # 全量命令、选项、错误码与退出码（< 7 KB 紧凑 JSON）
agent-driver schema input       # 单命令完整定义
```

| 退出码 | 状态 | 处理动作 |
| --- | --- | --- |
| `0` | `ok` | 消费 JSON 结果 |
| `1` | `error` | 按 `error_class` 分支：`permission` → `grant`；`stale_ref` → 用响应内新 `rev` 重试；`config` → 修正参数 |
| `2` | `timeout` / `stalled` | `snapshot` 检查状态或增大 `--timeout-ms` |
| `3` | `circuit_breaker` | 停止循环 |
| `4` | `interactive_blocker` | 处理交互卡片 |
| `5` | `human_override` | 执行 `agent-driver wait --until human_idle` 后重新校验上下文再继续 |

---

## 故障排查

| 现象 | 原因 | 修复命令 |
| --- | --- | --- |
| `command not found: agent-driver` | `~/.local/bin` 未在 `PATH` | `echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc && source ~/.zshrc` |
| 已勾选权限但 `doctor` 仍为 `false` | 守护进程沿用旧 TCC 缓存 | `agent-driver daemon restart && agent-driver doctor` |
| 重装后勾选无效 | 系统设置残留旧条目 | 在系统设置选中 `AgentDriver.app` 点 `-` 移除，再执行 `agent-driver grant` |
| `quarantine_present: true` | 下载包带隔离属性 | `xattr -dr com.apple.quarantine "$HOME/Library/Caches/agibuild/agent-driver/AgentDriver.app"` |
| `self_control_blocked` | 命中宿主 IDE 自控保护 | 改控外部应用，或显式传 `--allow-self-control` |
| `exit 5 (human_override)` | 用户正在操作键鼠 | `agent-driver wait --until human_idle` |

---

## 开发与验证

```bash
swift test -Xswiftc -warnings-as-errors            # 全量单元测试
./scripts/build-macos.sh                           # 编译、稳定签名并热部署
python3 tools/evaluator/evaluator.py validate      # 校验评估场景
python3 -m unittest discover -s tools/evaluator/tests
python3 tools/evaluator/evaluator.py dashboard     # 本地只读看板（http://127.0.0.1:8765）
```

相关文档：[架构设计](./docs/design/agent-driver-product-design.md) · [AI-Native 评估规范](./docs/design/agent-driver-ai-eval-spec.md) · [Evaluator 说明](./docs/eval/README.md) · [RPC Schema](./schemas/rpc-v1.json)
