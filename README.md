# agent-driver

Native macOS desktop and application control CLI (pure Swift, zero third-party dependencies, Unix Domain Socket JSON-RPC 2.0) built for AI Coding Agents (Cursor / GitHub Copilot / Claude Code / Codex) and automation workflows.

- **Platform**: macOS 14+ Apple Silicon (`arm64`)
- **Output Contract**: compact single-line JSON on `stdout` by default (AI-Native); pass `--pretty` for indented output; smart defaults everywhere so you only pass overrides explicitly
- **Safety Invariants**: background-first control, lossless all-UTI clipboard restoration, automatic focus restoration, automatic yield on human input (`exit 5`), stable signature preserving TCC grants across rebuilds

---

## Installation

Prerequisites: Apple Silicon Mac (macOS 14+); Xcode Command Line Tools (`xcode-select --install`) are only required for building from source.

### 1. Prebuilt One-Line Install (GitHub Release, Recommended)

```bash
curl -fsSL https://github.com/AGIBuild/agent-driver/releases/latest/download/install.sh | bash
source ~/.zshrc
agent-driver grant
```

- Install a specific release: `curl -fsSL https://raw.githubusercontent.com/AGIBuild/agent-driver/main/scripts/install.sh | bash -s -- --version v0.2.0`
- Install and launch permission guidance immediately (with optional Vision): `curl -fsSL https://github.com/AGIBuild/agent-driver/releases/latest/download/install.sh | bash -s -- --with-vision`

### 2. Offline Install (CI Build Artifact)

Every CI run (`main` / PR) publishes an `agent-driver-darwin-arm64` artifact (containing `agent-driver-darwin-arm64.tar.gz`, `.sha256`, and `install.sh`). After downloading from [GitHub Actions](https://github.com/AGIBuild/agent-driver/actions):

```bash
tar -xzf agent-driver-darwin-arm64.tar.gz && ./install.sh
# Or verify SHA-256 and install directly from the archive:
./install.sh --archive agent-driver-darwin-arm64.tar.gz
```

### 3. Build from Source

```bash
git clone https://github.com/AGIBuild/agent-driver.git
cd agent-driver
./scripts/install.sh --grant
source ~/.zshrc
```

- Package a local release tarball: `./scripts/package-macos.sh` (outputs to `dist/`)
- Skip modifying shell profile: append `--no-path`

### Fixed File Paths

| Item | Path | Quick Locate |
| --- | --- | --- |
| App Bundle (TCC grant subject) | `~/Library/Caches/agibuild/agent-driver/AgentDriver.app` | `open -R "$HOME/Library/Caches/agibuild/agent-driver/AgentDriver.app"` |
| CLI Entrypoint | `~/.local/bin/agent-driver` | `which agent-driver` |
| Daemon Socket | `~/Library/Caches/agibuild/agent-driver/v1/driver.sock` | `agent-driver daemon` |
| Runtime Log | `~/Library/Caches/agibuild/agent-driver/v1/driver.log` | `tail -n 30 "$HOME/Library/Caches/agibuild/agent-driver/v1/driver.log"` |
| Captures Directory (`0600`) | `~/Library/Caches/agibuild/agent-driver/v1/captures` | `ls -la "$HOME/Library/Caches/agibuild/agent-driver/v1/captures"` |

---

## One-Time Permission Grant

```bash
agent-driver grant                # Required: Accessibility + Input Monitoring (default wait 120s, override via --wait-sec)
agent-driver grant --with-vision  # Optional: also add Screen Recording (local capture / Apple Vision OCR, zero cloud upload)
```

Automatically registers TCC prompts, reveals `AgentDriver.app` in Finder, opens the corresponding System Settings panes, streams compact NDJSON progress on `stderr`, and restarts the daemon once all requested permissions are granted.

| Permission | System Settings Path | Level |
| --- | --- | --- |
| Accessibility | `Privacy & Security → Accessibility` | Required |
| Input Monitoring | `Privacy & Security → Input Monitoring` | Required |
| Screen Recording | `Privacy & Security → Screen & System Audio Recording` | Optional |

### If `AgentDriver.app` Is Not Listed Automatically in System Settings

Choose either option:

1. **Drag & Drop**: Run `open -R "$HOME/Library/Caches/agibuild/agent-driver/AgentDriver.app"`, drag the selected `AgentDriver.app` into the permission list, and toggle it on.
2. **Go to Path**:
   ```bash
   printf '%s' "$HOME/Library/Caches/agibuild/agent-driver/AgentDriver.app" | pbcopy
   ```
   Click `+` in the permission list → press `⌘ + ⇧ + G` → `⌘ + V` to paste → Open → toggle on.

### Verify Readiness

```bash
agent-driver doctor
```

Ready when `{"ok":true,"tcc_ax":true,"tcc_post_event":true,"tcc_screen_recording":true,"vision_ready":true,...}` (`ok` remains `true` when optional `tcc_screen_recording` is `false`).

---

## Common Commands (Defaults First)

### Discovery & Perception

```bash
agent-driver apps                                        # Running GUI applications
agent-driver windows --app ChatGPT                       # Windows (multi-display negative coords, occlusion, minimized)
agent-driver adapter exec workspace.summary              # Multi-display workspace inventory + human idle ms
agent-driver adapter exec ide.probe --app ChatGPT        # Probe AX exposure & recommended tier (ax_semantic / vision_ocr)
agent-driver adapter exec web.probe --app "Google Chrome" # Probe browser URL, tabs, AXWebArea & attached sheets
agent-driver snapshot --app ChatGPT                      # Compact @eN semantic tree (<= 8,200 chars)
agent-driver snapshot --app "Google Chrome" --scope web  # Active AXWebArea only (omits browser chrome & ghost tabs)
agent-driver snapshot --app ChatGPT --query "Send" --role btn # Unpaginated keyword + role lookup
agent-driver snapshot --app ChatGPT --diff               # Incremental diff (includes live status/alert text)
```

### Semantic Actions, Fail-Fast Batching & Native Menus

```bash
agent-driver menu --app TextEdit --path File New              # Invoke menu bar (works with 0 windows; auto-rebinds target + windows_opened)
agent-driver act --app ChatGPT --rev 2 --ref @e80             # Defaults to --op press
agent-driver act --app @frontmost --match '{"role":"btn","label":"Send"}' # Zero-snapshot strict-unique semantic action
agent-driver act --app TextEdit --rev 1 --ref @e5 --value "Hi" # Defaults to --op set_value when --value is passed
agent-driver act --app TextEdit --rev 1 --ref @e5 --op read   # Explicit override: read full untruncated text
agent-driver batch --app TextEdit --steps-json '[
  {"cmd":"menu","path":["File","New"]},
  {"cmd":"input","op":"type","text":"Hello world"},
  {"cmd":"window","op":"close"},
  {"cmd":"act","match":{"role":"btn","label":"Delete","in_sheet":true},"op":"press"}
]'                                                            # Fail-fast 1..20 step batch with strict unique late-binding match
```

### Code-as-Action: Streaming `pipe` & Persistent Python UDS SDK (Zero Dependencies)

For complex multi-step, conditional, or cross-app workflows (eliminating inter-step process-spawn and LLM latency while retaining every daemon safety guard), either stream NDJSON commands over one persistent socket via `agent-driver pipe` (any language) or use [`sdk/python/agent_driver.py`](./sdk/python/agent_driver.py) directly over `driver.sock` (`~0.15 ms/RPC`):

```python
from sdk.python.agent_driver import AgentDriver

with AgentDriver(max_calls=100) as drv:
    snap = drv.snapshot({"app": "Google Chrome"}, scope="web")
    drv.act({"app": "Google Chrome"}, rev=snap["rev"], ref="@e4", op="press")
    drv.wait("text", target={"app": "Google Chrome"}, text="READY", timeout_ms=16000, return_diff=True)
```

### Input & Continuous Path Drawing

```bash
agent-driver input --app TextEdit --text "Hello world"        # Defaults to --op type (background post_to_pid)
agent-driver input --app TextEdit --keys cmd+s                # Defaults to --op hotkey
agent-driver input --app ChatGPT --op paste --text "Continue" --idempotency-key "t2" --return-diff
agent-driver input --app "Google Chrome" --coord-space normalized \
  --path-json '[[0.50,0.22],[0.62,0.78],[0.25,0.42],[0.75,0.42],[0.38,0.78],[0.50,0.22]]'
  # Defaults to --op draw_path with adaptive length-based interpolation (override via --steps / --duration-ms)
```

### Event-Driven Waits

```bash
agent-driver wait --app ChatGPT --text "ChatGPT said:" --return-diff # Auto-infers --until text & returns fresh rev+diff
agent-driver wait --app TextEdit --until window --return-diff        # Event-driven wait for a new window to open
agent-driver wait --watch-file /tmp/output.json                      # Auto-infers --until file_change (kqueue)
agent-driver wait --until human_idle                                 # Defaults to --idle-ms 3000, or pass --idle-ms 5000
agent-driver wait --app ChatGPT --until idle --idle-ms 2000 --return-diff # Wait for AX events to quiet & return diff
```

### Local Vision (Requires Screen Recording)

```bash
agent-driver vision capture --app ChatGPT                     # Saves PNG to v1/captures/ (0600, override via --out)
agent-driver vision ocr --app ChatGPT                         # Compact @oN tree with click=(x,y); pass --fast (~5x faster) or --include-blocks
```

### Emergency Stop & Daemon

```bash
agent-driver kill-switch        # Cancel in-flight waits/draw_path and release all held keys/buttons
agent-driver daemon             # Defaults to status (also supports restart / stop)
```

---

## AI Agent Integration Contract

```bash
agent-driver schema             # Full commands, options, error codes & exit codes (< 7 KB compact JSON)
agent-driver schema input       # Detailed definition for one command
```

| Exit Code | Status | Action |
| --- | --- | --- |
| `0` | `ok` | Consume JSON result |
| `1` | `error` | Branch on `error_class`: `permission` → `grant`; `stale_ref` → retry with refreshed `rev`/`tree`; `config` → fix args |
| `2` | `timeout` / `stalled` | Run `snapshot` to inspect state or increase `--timeout-ms` |
| `3` | `circuit_breaker` | Stop retry loop |
| `4` | `interactive_blocker` | Handle interactive prompt |
| `5` | `human_override` | Run `agent-driver wait --until human_idle`, re-verify context, then resume |

---

## Web Automation Division: `agent-driver` + Playwright CLI (Zero-MCP Enterprise Pattern)

`agent-driver` deliberately does **not** embed a CDP transport (Chrome 136+ blocks `--remote-debugging-port` on default user profiles, Chrome 144+ `chrome://inspect/#remote-debugging` requires manual per-session consent dialogs and may be disabled by enterprise MDM policies, and Safari / commercial Electron apps do not expose CDP).

For AI agents operating in **enterprise environments where MCP servers may be restricted or disabled**, combine two zero-MCP CLIs by workload boundary:

| Workload | Primary Tool | Why |
| --- | --- | --- |
| **Heavy pure-Web E2E, scraping, isolated SPAs, network/DOM assertions** | **Playwright CLI** (`npx playwright` / `playwright-cli` / scripted `node` / `python` Playwright runs) | Direct Blink/WebKit/Gecko DOM control in milliseconds, `setInputFiles()` without OS dialogs, zero MCP server required |
| **Daily-driver logged-in browsers (no debug port), Electron desktop apps (VS Code / Cursor / ChatGPT / Slack), native macOS apps, XPC `NSOpenPanel`/Keychain dialogs, cross-app flows** | **`agent-driver` CLI** (with `batch` + batched AX reads + `--scope web` + `--query`/`--role`) | Zero browser configuration, zero per-session consent dialogs, unified macOS Accessibility + Input + Vision contract |

Typical handoff rule for an orchestrating agent:
1. Default to **Playwright CLI** when launching a clean/isolated browser session for pure web testing or high-frequency DOM manipulation.
2. Default to **`agent-driver`** whenever you must reuse the user's untouched logged-in browser, drive Electron/native desktop apps, cross app boundaries, or interact with OS sheets (`NSOpenPanel`, system permissions, Finder) — and group deterministic multi-step sequences with `agent-driver batch` to minimize LLM round-trips.

---

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `command not found: agent-driver` | `~/.local/bin` not in `PATH` | `echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc && source ~/.zshrc` |
| Permissions granted but `doctor` still reports `false` | Running daemon holds old TCC cache | `agent-driver daemon restart && agent-driver doctor` |
| Toggle has no effect after reinstall | Stale entry in System Settings | Select `AgentDriver.app` in System Settings, click `-` to remove, then re-run `agent-driver grant` |
| `quarantine_present: true` | Downloaded bundle has quarantine xattr | `xattr -dr com.apple.quarantine "$HOME/Library/Caches/agibuild/agent-driver/AgentDriver.app"` |
| `self_control_blocked` | Host IDE self-control guard triggered | Target an external app, or explicitly pass `--allow-self-control` |
| `exit 5 (human_override)` | Human is actively using keyboard/mouse | `agent-driver wait --until human_idle` |

---

## Development & Verification

```bash
swift test -Xswiftc -warnings-as-errors            # Full unit test suite
./scripts/build-macos.sh                           # Build, stable-sign, and hot-deploy
python3 tools/evaluator/evaluator.py validate      # Validate evaluation catalog & runs
python3 -m unittest discover -s tools/evaluator/tests
python3 tools/evaluator/evaluator.py dashboard     # Local read-only dashboard (http://127.0.0.1:8765)
```

Related docs: [Agent Skill](./skills/agent-driver/SKILL.md) · [Product & Architecture Design](./docs/design/agent-driver-product-design.md) · [AI-Native Eval Spec](./docs/design/agent-driver-ai-eval-spec.md) · [Evaluator Guide](./docs/eval/README.md) · [RPC Schema](./schemas/rpc-v1.json)
