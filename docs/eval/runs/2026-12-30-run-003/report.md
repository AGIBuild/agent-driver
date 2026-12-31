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
| **S0** Preflight, Cold Start & TCC Survival | v1 | **PASS** | 3 (`<=4`) | 3,129 | 0 | 31.3 | 8/8 | daemon stop 幂等返回 exit 0 (already_stopped: true)，热升级平滑 |
| **S1** Background Semantic Loop & Split Close-Sheet | v1 | **PASS** | 6 (`<=8`) | 3,509 | 0 | 443.5 | 8/8 | 省 1 步 + 省 44% Token：windows --app 带 AX 标题、rulermarker 折叠、input --return-diff、sheet_opened 增量 Diff、findAxWindow 竞态修复 |
| **S2** Fault Injection & Single-Step Self-Recovery | v1 | **PASS** | 6 (`<=6`) | 5,308 | 0 | 32.0 | 8/8 | 单次快照降 37.5% (1,235 chars)；实机验证 act --op read 28ms 返回完整属性 |
| **S3** Cross-App Clipboard & Focus Guard | v1 | **PASS** | 7 (`<=7`) | 3,758 | 20,669 | 426.9 | 8/8 | input --op paste --return-diff 一步完成；全量 schema 达 20.7 KB 需抽离共享参数压缩 |
| **S4** Multi-Display & Electron Read-Only Probe | v1 | **PASS** | 3 (`<=4`) | 9,499 | 0 | 216.6 | 8/8 | 省 1 步：workspace.summary 直出 apps、Dock 误报遮挡清零、ide.probe 附 sample_budget: 200、Slack 快照 7,517 chars |
| **S5** kqueue File Wait & Idempotency Deduplication | v1 | **PASS** | 5 (`<=5`) +2 td | 2,950 | 0 | 496.4 | 7/8 | kqueue 456ms 唤醒、幂等重放 16ms；--return-diff 捕获一次后台 post_to_pid changed:0 并单步切 paste 自愈 |
| **S6** Phase 3 Opt-in Local Vision & Pre-TCC Path Security | v1 | **PASS** | 5 (`<=5`) | 6,467 | 0 | 17.0 | 8/8 | vision_ready: false 在 15-17ms 内 fail-closed -32004 |
| **S7** Kill-Switch, Graceful Shutdown & Log Hygiene | v1 | **PASS** | 3 (`<=3`) | 308 | 0 | 14.4 | 8/8 | state.json 清零、零残留进程、零 system.ping 日志噪音 |

## 3. Highlights

- All 12 architectural optimizations + findAxWindow fade-race fix landed (26/26 unit tests PASS)
- Core operational stdout dropped 12.3% vs Run #2 (-30.0% vs Run #1) and core steps dropped to 38

## 4. Follow-up Action Items

1. Compact full agent-driver schema from 20.7 KB to < 7 KB and add error_codes
2. Fix post_to_pid .hidSystemState modifier contamination + add changed_count & no_change_detected hint
3. Pre-arm AXObserver post-action settle to cut S1/S5 p50 latency; validate vision --out path before TCC
