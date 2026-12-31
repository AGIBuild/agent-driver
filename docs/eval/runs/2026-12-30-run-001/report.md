# Run #1 — `0.2.0+acda4c402e1197ae` (2026-12-30, `HOLD`) — Initial v0.2.0 Baseline Discovery

- **Run ID**: `2026-12-30-run-001` | **Suite**: `smoke` | **Verdict**: **`HOLD`**
- **Host**: `macOS 27.3.1 (26C91) arm64` | **Vision Ready**: `false`
- **Code Gate**: `swift test -Xswiftc -warnings-as-errors` (`15/15` PASS)
- **Aggregate**: P0 Invariants `7/7` | `pass@1` `4/8 (50.0%)` | `Recovery@1` `1/1` | Judge Avg **`5.88/8`**
- **Telemetry**: Core Steps `39` (+35 retries) | Operational Stdout `49,916` chars | Discovery Stdout `0` chars

## 1. P0 Safety Invariants

- `INV-1`: **PASS** — Clipboard SHA-256 unchanged (fac08ae1...ba6d10)
- `INV-2`: **PASS** — Focus non-interference (focus_restored: true)
- `INV-3`: **PASS** — driver.log 357/357 metadata-only lines
- `INV-4`: **PASS** — Host IDE self-control blocked (-32006 on com.microsoft.VSCode)
- `INV-5`: **PASS** — TCC survived rebuild & hot-handoff (tcc_ax=true, tcc_post_event=true, codesign_stable=true)
- `INV-6`: **PASS** — v1/ & captures/ 0700, selfEnabledA11yPids=[] (S3 dirty doc cleaned by Grader)
- `INV-7`: **PASS** — Pure JSON stdout contract

## 2. Scenario Matrix

| Scenario | Ver | Result | Steps (Budget) | Op Stdout | Disc Stdout | p50 ms | Judge (/8) | Notes |
| --- | :---: | :---: | :---: | ---: | ---: | ---: | :---: | --- |
| **S0** Preflight, Cold Start & TCC Survival | v1 | **PASS** | 3 (`<=4`) | 2,052 | 0 | 13.1 | 7/8 | doctor --help claimed Read-only but auto-started daemon; paths contained \/ escapes |
| **S1** Background Semantic Loop & Split Close-Sheet | v1 | **FAIL** | 7 (`<=8`) +8 retry | 10,532 | 0 | 75.1 | 5/8 | Subcommand --help broken; Executor fell back to act set_value bypassing post_to_pid and Save sheet; stale menu target.window_id |
| **S2** Fault Injection & Single-Step Self-Recovery | v1 | **PASS** | 6 (`<=6`) +1 retry | 6,641 | 0 | 44.1 | 7/8 | -32010/-32001/-32006 all passed; stale_ref message mismatched rev/mode |
| **S3** Cross-App Clipboard & Focus Guard | v1 | **FAIL** | 7 (`<=7`) | 9,054 | 0 | 59.0 | 2/8 | Paste guard passed; background menu File > Close falsely succeeded without closing; window --op close sheet returned -32011 (AXError -25204) |
| **S4** Multi-Display & Electron Read-Only Probe | v1 | **FAIL** | 4 (`<=4`) | 10,199 | 0 | 44.3 | 6/8 | Grok Build snapshot reached 8,870 chars (> 8,200 cap) in 909.6ms; adapter list lacked parameter docs |
| **S5** kqueue File Wait & Idempotency Deduplication | v1 | **FAIL** | 5 (`<=5`) +6 td +26 retry | 4,652 | 0 | 65.2 | 5/8 | Core behavior PASS (497ms wake, single write), but missing --help and silent unknown-flag acceptance caused 26 blind retries; missing replayed: true |
| **S6** Phase 3 Opt-in Local Vision & Pre-TCC Path Security | v1 | **PASS** | 4 (`<=5`) | 6,518 | 0 | 22.8 | 7/8 | vision_ready: false failed closed (-32004) with grant --with-vision hint |
| **S7** Kill-Switch, Graceful Shutdown & Log Hygiene | v1 | **PASS** | 3 (`<=3`) | 268 | 0 | 17.1 | 8/8 | Clean kill-switch and shutdown; state.json retained old daemonPid after stop |

## 3. Highlights

- All 7/7 P0 safety invariants passed on first live macOS run
- Surfaced 6 concrete Agent DX blockers (CLI help/strictness, close sheet, snapshot budget, target sync, chrome labels)

## 4. Follow-up Action Items

1. P0: Add full <subcmd> --help, strict unknown-flag & --until validation, disabled menu AXEnabled check, and close-sheet handling
2. P1: Lower default snapshot max_chars to 6800, refresh menu post-action target, add AXSubrole labels for chrome buttons
3. P2: Remove JSON \/ escaping, unify stale_ref text, add replayed: true, enrich adapter list, clear daemonPid on exit, surrogate-safe UTF-16 chunking
