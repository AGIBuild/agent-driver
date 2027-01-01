---
name: "agent-driver"
description: "Automate native macOS apps, Electron/IDE windows (Cursor, VS Code, ChatGPT, Slack), native OS sheets (NSOpenPanel/Save dialogs), and untouched daily-driver browsers on Apple Silicon macOS via the agent-driver CLI. Use when asked to control a desktop app, inspect UI trees, click/type/paste/draw in another window, upload files through macOS file pickers, or wait for UI/file/human-idle events. Do NOT use for heavy multi-step isolated web scraping/testing where Playwright CLI (npx playwright / playwright-cli) handles pure DOM workflows directly without MCP."
---

# `agent-driver` — Native macOS Desktop Automation

Use `agent-driver` for deterministic, focus-safe macOS desktop control over Unix Domain Socket JSON-RPC 2.0 (`stdout` is compact single-line JSON; omit `--pretty` to save context tokens).

## Division of Labor (Zero-MCP Enterprise Pattern)

- **Use `agent-driver`** for native macOS apps, Electron/IDE apps, multi-display/occluded windows, macOS system sheets (`NSOpenPanel` / Save dialogs), clipboard-safe paste, continuous canvas drawing, and driving an existing user browser without `--remote-debugging-port`.
- **Use Playwright CLI** (`npx playwright` / `playwright-cli`, zero MCP) for heavy multi-page pure-Web DOM workflows, network interception, and isolated E2E browser testing.
- **Hybrid handoff**: When a browser flow triggers a native macOS dialog (file upload sheet, certificate prompt, desktop app handoff), execute the native step in one `agent-driver batch` call.

## Preflight & Target Discovery

1. Check readiness once per session if uncertain:
   ```bash
   agent-driver doctor
   ```
   Core automation requires `tcc_ax: true` and `tcc_post_event: true`. `vision` commands additionally require `tcc_screen_recording: true` (`agent-driver grant --with-vision`).
2. Discover targets without dumping background daemons:
   ```bash
   agent-driver apps
   agent-driver windows --app "<App>"
   ```
   Address multi-instance apps (e.g., an isolated Chrome) strictly by `--pid <pid>` and `--window-id <id>`.

## 1-Turn-Per-Intent Patterns (Minimize LLM Round-Trips)

### 1. Targeted Perception (`snapshot`)
Prefer push-down filters on dense trees instead of dumping unbounded snapshots:
```bash
agent-driver snapshot --app "<App>" --window-id <wid>                    # Full paginated @eN tree (<= 8,200 chars)
agent-driver snapshot --pid <pid> --scope web                            # Active browser AXWebArea only
agent-driver snapshot --app "<App>" --role btn,tf,ta                     # Push-down role filter (faster than full)
agent-driver snapshot --app "<App>" --query "Submit"                     # Unpaginated keyword lookup
agent-driver snapshot --app "<App>" --diff                               # Incremental diff against current rev
```
If `ax_blind_suspected: true` appears on a cold IDE/browser, run `agent-driver adapter exec --name ide.probe --app "<App>"` (IDE/Electron) or `--name web.probe --pid <pid>` (browsers). For truly canvas-only / AX-blind windows, fall back to `agent-driver vision ocr --app "<App>"` (`@oN` refs with `click=(x,y)`).

### 2. Fail-Fast Multi-Step Execution (`batch` + Late-Binding `match`)
Collapse deterministic single-window sequences (`act`, `input`, `menu`, `window`, `wait`, `sleep` — 1..20 steps) into **one** RPC with a single final diff and `--idempotency-key`. For controls that appear dynamically mid-batch (e.g., a confirmation sheet button), use strict unique `match` (`count == 1` required; fails closed on 0 or >1 matches):
```bash
# Multi-field form fill + submit
agent-driver batch --pid <pid> --rev <rev> --idempotency-key "form-1" --steps-json '[
  {"cmd":"act","ref":"@e1","op":"set_value","value":"v2.0"},
  {"cmd":"act","ref":"@e2","op":"set_value","value":"ops@example.com"},
  {"cmd":"act","ref":"@e3","op":"press"}
]'

# Native NSOpenPanel file upload in 1 call
agent-driver batch --pid <pid> --steps-json '[
  {"cmd":"input","op":"hotkey","keys":"cmd+shift+g"},
  {"cmd":"sleep","ms":150},
  {"cmd":"input","op":"type","text":"/tmp/artifact.txt"},
  {"cmd":"input","op":"key_press","keys":"return"},
  {"cmd":"sleep","ms":150},
  {"cmd":"input","op":"key_press","keys":"return"}
]'

# Full TextEdit open -> type -> close -> click Delete sheet in 1 call (zero --rev needed)
agent-driver batch --app TextEdit --steps-json '[
  {"cmd":"menu","path":["File","New"]},
  {"cmd":"input","op":"type","text":"Hello world"},
  {"cmd":"window","op":"close"},
  {"cmd":"act","match":{"role":"btn","label":"Delete","in_sheet":true},"op":"press"}
]'
```
Only batch deterministic branch-free single-window sequences. If `window close` closes the window outright, `batch` short-circuits safely with `diff_status: "window_closed"`.

### 3. Cross-App, Streaming Pipe & Conditional Chaining (`pipe` or Code-as-Action UDS SDK)
- **Simple cross-app chains without branching**: Chain CLI calls in one shell command with `&&`, or use `--app @frontmost` to act on whichever GUI app is currently frontmost (self-control guard still enforced).
- **Zero-fork NDJSON streaming from any language**: Keep one persistent socket open via `agent-driver pipe` (reads one `{"id":1,"method":"ui.snapshot","params":{...}}` line per request, responds with one compact JSON line, `~0.15 ms` transport overhead).
- **Complex multi-step / conditional / data-passing workflows**: Run a short Python script using `sdk/python/agent_driver.py` (`with AgentDriver(max_calls=100) as drv:`), talking directly to `driver.sock` (`~0.15 ms/RPC`) while preserving every daemon safety guard (mutating calls never unsafe-retry after wire send):
```python
from sdk.python.agent_driver import AgentDriver
with AgentDriver(max_calls=60) as drv:
    snap = drv.snapshot({"pid": pid}, scope="web")
    res = drv.act({"pid": pid}, rev=snap["rev"], ref="@e4", op="press")
    drv.wait("text", target={"pid": pid}, text="DONE", timeout_ms=16000, return_diff=True)
```

### 4. Single-Action Semantics (`act`, `input`, `menu`, `window`)
- Prefer `act --rev <N> --ref @eN` (`--op` defaults to `press`, or `set_value` when `--value` is given; `--op read` returns untruncated text). For a known unique button/field, skip `snapshot` entirely via `act --app "<App>" --match '{"role":"btn","label":"Send"}'` (strict-unique, waits up to `--timeout-ms`).
- `menu --app TextEdit --path File New` automatically rebinds `target.window_id` to the newly created window and emits `windows_opened` (zero follow-up `windows` call needed).
- Prefer `input --op type` for background UTF-8/Emoji/newline typing (`focus_switched: false`).
- Use `input --op paste --text "..."` for Electron/rich inputs that ignore `post_to_pid`; system clipboard and prior frontmost app are restored automatically.
- Use `input --op draw_path --coord-space normalized --path-json '[[x,y],...]'` for smooth vertex-preserving canvas drags.
- Use `window --op close` (not `menu --path File Close`, which macOS disables in the background).

### 5. Event-Driven Waits Without Extra Snapshots (`wait --return-diff`)
Attach `--return-diff` so a completed wait immediately returns the fresh `rev` and incremental diff in the same turn:
```bash
agent-driver wait --pid <pid> --until text --text "DONE" --timeout-ms 16000 --return-diff
agent-driver wait --app TextEdit --until window --timeout-ms 5000 --return-diff
agent-driver wait --app ChatGPT --until idle --idle-ms 2000 --timeout-ms 45000 --return-diff
agent-driver wait --until human_idle --idle-ms 3000 --timeout-ms 30000
agent-driver wait --until file_change --watch-file /tmp/out.json --timeout-ms 10000
```
For faster visual fallback on AX-blind windows, pass `--fast` to `agent-driver vision ocr --app "<App>" --fast` (~4–6× faster local Vision OCR).

## Safety Rules & Error Recovery

- **Never bypass** `agent-driver` with `osascript`, `pbcopy`, or `pbpaste`.
- **Self-control guard (`-32006`)**: Never mutate the caller's own IDE unless the user explicitly authorizes `--allow-self-control`.
- **Stale refs (`-32010`)**: Read the refreshed `rev` and `tree` already included in the error payload and retry immediately without an extra `snapshot`.
- **Human override (`exit 5` / `-32015`)**: Back off via `wait --until human_idle`, then re-verify the active title/context before resuming.
- **Window closed (`diff_status: "window_closed"`)**: Treat the action as succeeded (`action_ok: true`); do not retry.
- **Emergency stop**: Run `agent-driver kill-switch` to abort in-flight waits/strokes and release held modifiers.
- **Flag details**: Run `agent-driver schema <command>` only for the single command you need (avoid dumping full `schema` repeatedly).
