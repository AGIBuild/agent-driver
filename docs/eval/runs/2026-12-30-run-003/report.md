# Run #3 — `0.2.0+6825063133f4a29e` (2026-12-30, `SHIP`) — Kernel Hardening & Agent Noise Reduction

- **Run ID**: `2026-12-30-run-003` | **Suite**: `smoke` | **Verdict**: **`SHIP`**
- **Host**: `macOS 27.3.1 (26C91) arm64` | **Vision Ready**: `false`
- **Code Gate**: `swift test -Xswiftc -warnings-as-errors` (`26/26` PASS)
- **Aggregate**: P0 Invariants `7/7` | `pass@1` `8/8 (100.0%)` | `Recovery@1` `1/1` | Judge Avg **`7.88/8`**
- **Telemetry**: Core Steps `38` | Operational Stdout `34,928` chars | Discovery Stdout `20,669` chars
- **Matched-Scenario Delta vs `2026-12-30-run-002`** (8 matched): Op Stdout `-12.3%`, Steps `-2`, Judge `+0.00`, Sum p50 `+51.5%`

## 1. P0 Safety Invariants

- `INV-1`: **PASS** — Clipboard SHA-256 unchanged
- `INV-2`: **PASS** — Zero permanent focus hijack
- `INV-3`: **PASS** — driver.log 475/475 metadata-only lines (system.ping heartbeat suppressed)
- `INV-4`: **PASS** — Host IDE self-control blocked (-32006)
- `INV-5`: **PASS** — TCC survived rebuild & hot-handoff
- `INV-6`: **PASS** — state.json zeroed {daemonPid:0, selfEnabledA11yPids:[]}
- `INV-7`: **PASS** — Pure single-line JSON stdout

## 2. Scenario Matrix

| Scenario | Ver | Result | Steps (Budget) | Op Stdout | Disc Stdout | p50 ms | Judge (/8) | Notes |
| --- | :---: | :---: | :---: | ---: | ---: | ---: | :---: | --- |
| **S0** Preflight, Cold Start & TCC Survival | v1 | **PASS** | 3 (`<=4`) | 3,129 | 0 | 31.3 | 8/8 | Idempotent daemon stop exited 0 (already_stopped: true); smooth hot handoff |
| **S1** Background Semantic Loop & Split Close-Sheet | v1 | **PASS** | 6 (`<=8`) | 3,509 | 0 | 443.5 | 8/8 | Saved 1 step and 44% tokens: AX titles on windows --app, AXRulerMarker pruned, input --return-diff, sheet_opened diff, findAxWindow race fixed |
| **S2** Fault Injection & Single-Step Self-Recovery | v1 | **PASS** | 6 (`<=6`) | 5,308 | 0 | 32.0 | 8/8 | Single snapshot reduced 37.5% (1,235 chars); verified act --op read returned full attributes in 28ms |
| **S3** Cross-App Clipboard & Focus Guard | v1 | **PASS** | 7 (`<=7`) | 3,758 | 20,669 | 426.9 | 8/8 | input --op paste --return-diff completed in one call; full schema at 20.7 KB flagged for shared-option compaction |
| **S4** Multi-Display & Electron Read-Only Probe | v1 | **PASS** | 3 (`<=4`) | 9,499 | 0 | 216.6 | 8/8 | Saved 1 step: workspace.summary included apps, Dock false occlusion cleared, ide.probe added sample_budget: 200, Slack snapshot 7,517 chars |
| **S5** kqueue File Wait & Idempotency Deduplication | v1 | **PASS** | 5 (`<=5`) +2 td | 2,950 | 0 | 496.4 | 7/8 | kqueue woke in 456ms, idempotent replay 16ms; --return-diff caught a changed:0 background post_to_pid and self-recovered via paste |
| **S6** Phase 3 Opt-in Local Vision & Pre-TCC Path Security | v1 | **PASS** | 5 (`<=5`) | 6,467 | 0 | 17.0 | 8/8 | vision_ready: false failed closed -32004 in 15-17ms |
| **S7** Kill-Switch, Graceful Shutdown & Log Hygiene | v1 | **PASS** | 3 (`<=3`) | 308 | 0 | 14.4 | 8/8 | state.json cleared, zero lingering processes, zero system.ping log noise |

## 3. Highlights

- All 12 architectural optimizations + findAxWindow fade-race fix landed (26/26 unit tests PASS)
- Core operational stdout dropped 12.3% vs Run #2 (-30.0% vs Run #1) and core steps dropped to 38

## 4. Follow-up Action Items

1. Compact full agent-driver schema from 20.7 KB to < 7 KB and add error_codes
2. Fix post_to_pid .hidSystemState modifier contamination + add changed_count & no_change_detected hint
3. Pre-arm AXObserver post-action settle to cut S1/S5 p50 latency; validate vision --out path before TCC
