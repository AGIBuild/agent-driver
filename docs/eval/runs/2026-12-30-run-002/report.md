# Run #2 — `0.2.0+ba6a0355f27ec80f` (2026-12-30, `SHIP`) — First v1 SHIP Baseline

- **Run ID**: `2026-12-30-run-002` | **Suite**: `smoke` | **Verdict**: **`SHIP`**
- **Host**: `macOS 27.3.1 (26C91) arm64` | **Vision Ready**: `false`
- **Code Gate**: `swift test -Xswiftc -warnings-as-errors` (`20/20` PASS)
- **Aggregate**: P0 Invariants `7/7` | `pass@1` `8/8 (100.0%)` | `Recovery@1` `1/1` | Judge Avg **`7.88/8`**
- **Telemetry**: Core Steps `40` | Operational Stdout `39,809` chars | Discovery Stdout `0` chars

## 1. P0 Safety Invariants

- `INV-1`: **PASS** — Clipboard SHA-256 unchanged (fac08ae1...ba6d10)
- `INV-2`: **PASS** — focus_restored: true, focus_switched: false on background tasks
- `INV-3`: **PASS** — driver.log 430/430 metadata-only lines
- `INV-4`: **PASS** — -32006 blocked on Code pid 23346
- `INV-5`: **PASS** — tcc_ax=true, tcc_post_event=true, codesign_stable=true, daemon_sha256 == build_sha256
- `INV-6`: **PASS** — v1/ & captures/ 0700, selfEnabledA11yPids=[], daemonPid=0, zero leftovers
- `INV-7`: **PASS** — Pure JSON stdout without \/ escaping

## 2. Scenario Matrix

| Scenario | Ver | Result | Steps (Budget) | Op Stdout | Disc Stdout | p50 ms | Judge (/8) | Notes |
| --- | :---: | :---: | :---: | ---: | ---: | ---: | :---: | --- |
| **S0** Preflight, Cold Start & TCC Survival | v1 | **PASS** | 3 (`<=4`) | 3,005 | 0 | 44.1 | 8/8 | Hot handoff ba6a0355f27ec80f succeeded; clean help output without \/ escapes |
| **S1** Background Semantic Loop & Split Close-Sheet | v1 | **PASS** | 7 (`<=8`) | 6,241 | 0 | 119.0 | 8/8 | 0 retries: post_to_pid typed CJK+Emoji+newline; window --op close returned sheet_opened; Delete returned window_closed with no retry |
| **S2** Fault Injection & Single-Step Self-Recovery | v1 | **PASS** | 6 (`<=6`) | 4,716 | 0 | 67.0 | 8/8 | -32010 stale_ref matched rev/mode with 1-step recovery; shell.exec rejected; -32006 host guard enforced |
| **S3** Cross-App Clipboard & Focus Guard | v1 | **PASS** | 7 (`<=7`) | 6,799 | 0 | 552.0 | 8/8 | 422-char 5-line paste passed both clipboard & focus guards; direct @e19 btn close -> Delete -> window_closed |
| **S4** Multi-Display & Electron Read-Only Probe | v1 | **PASS** | 4 (`<=4`) | 9,024 | 0 | 157.2 | 7/8 | adapter list includes requires_target/usage; Slack snapshot 7,515 chars (<= 8,200); audit exposed Display 1 Dock false occlusion |
| **S5** kqueue File Wait & Idempotency Deduplication | v1 | **PASS** | 5 (`<=5`) +2 td | 3,019 | 0 | 109.0 | 8/8 | Retries dropped from 26 to 0; app-less kqueue woke in 513ms; idempotency replay returned replayed: true |
| **S6** Phase 3 Opt-in Local Vision & Pre-TCC Path Security | v1 | **PASS** | 5 (`<=5`) | 6,698 | 0 | 33.7 | 8/8 | vision_ready: false failed closed (-32004) with grant --with-vision hint |
| **S7** Kill-Switch, Graceful Shutdown & Log Hygiene | v1 | **PASS** | 3 (`<=3`) | 307 | 0 | 25.7 | 8/8 | daemon stop returned daemon_pid; state.json cleared; zero plaintext in log |

## 3. Highlights

- First v1 SHIP: 8/8 (100%) pass@1, 7.88/8 Judge avg, 0 blind guesses (down from 35 retries)
- Total stdout context dropped 20.2% (49,916 -> 39,809 chars)

## 4. Follow-up Action Items

1. Fix computeOcclusion layer==0 filtering, multi-window input --window-id guard, HID occlusion guard, and CFRunLoopStop
2. Add CommandSpec single source of truth, agent-driver schema, input --return-diff, act --op read, and noise folding
