# Run #4 — `0.2.0+a87529a09e016819` (2026-12-30, `SHIP`) — Phase 4 Latency Optimization, Compact Schema & Pre-TCC Security

- **Run ID**: `2026-12-30-run-004` | **Suite**: `smoke` | **Verdict**: **`SHIP`**
- **Host**: `macOS 27.3.1 (26C91) arm64` | **Vision Ready**: `false`
- **Code Gate**: `swift test -Xswiftc -warnings-as-errors` (`27/27` PASS)
- **Aggregate**: P0 Invariants `7/7` | `pass@1` `8/8 (100.0%)` | `Recovery@1` `1/1` | Judge Avg **`7.88/8`**
- **Telemetry**: Core Steps `41` | Operational Stdout `31,108` chars | Discovery Stdout `44,597` chars
- **Matched-Scenario Delta vs `2026-12-30-run-003`** (8 matched): Op Stdout `-10.9%`, Steps `+3`, Judge `+0.00`, Sum p50 `-52.4%`

## 1. P0 Safety Invariants

- `INV-1`: **PASS** — Clipboard SHA-256 unchanged (fac08ae1...ba6d10)
- `INV-2`: **PASS** — Code pid 23346 preserved; focus_restored: true
- `INV-3`: **PASS** — driver.log 585/585 metadata-only lines
- `INV-4`: **PASS** — -32006 blocked on Code pid 23346
- `INV-5`: **PASS** — doctor auto hot-upgrade daemon_sha256 == build_sha256 == a87529a09e016819
- `INV-6`: **PASS** — v1/ 0700, state.json 0600 zeroed, driver.sock removed, 0 leftovers
- `INV-7`: **PASS** — Pure single-line JSON stdout

## 2. Scenario Matrix

| Scenario | Ver | Result | Steps (Budget) | Op Stdout | Disc Stdout | p50 ms | Judge (/8) | Notes |
| --- | :---: | :---: | :---: | ---: | ---: | ---: | :---: | --- |
| **S0** Preflight, Cold Start & TCC Survival | v1 | **PASS** | 3 (`<=4`) | 587 | 5,752 | 48.0 | 8/8 | doctor autoStart hot handoff; deterministic daemon stop UDS drain in 13.7ms |
| **S1** Background Semantic Loop & Split Close-Sheet | v1 | **PASS** | 8 (`<=8`) | 4,938 | 5,752 | 135.0 | 7/8 | post_to_pid hit changed_count: 3 in 174ms; menu File > New returned stale window 19590 due to early settle during AXPress |
| **S2** Fault Injection & Single-Step Self-Recovery | v1 | **PASS** | 6 (`<=6`) | 3,266 | 5,752 | 24.9 | 8/8 | act --op read self-recovered in 20.4ms; -32001/-32006 rejected in 16-20ms |
| **S3** Cross-App Clipboard & Focus Guard | v1 | **PASS** | 7 (`<=7`) | 9,012 | 7,543 | 299.9 | 8/8 | Unfiltered windows enriched 19/19 AX titles in 36.7ms; 543-char multi-line paste passed both guards (2,748ms focus-switch latency flagged) |
| **S4** Multi-Display & Electron Read-Only Probe | v1 | **PASS** | 4 (`<=4`) | 9,499 | 5,752 | 117.1 | 8/8 | Compact schema advertised workspace.summary and ide.probe removing extra adapter list step; Slack snapshot 7,517 chars |
| **S5** kqueue File Wait & Idempotency Deduplication | v1 | **PASS** | 5 (`<=5`) +3 td | 2,572 | 5,752 | 141.4 | 8/8 | Judge 7->8: zero-flake post_to_pid 141.4ms, kqueue woke 14.0ms after write, idempotent replay 13.8ms |
| **S6** Phase 3 Opt-in Local Vision & Pre-TCC Path Security | v1 | **PASS** | 5 (`<=5`) | 1,115 | 5,752 | 16.8 | 8/8 | Failed closed -32004, and --out /tmp/../etc/escape.png rejected pre-TCC with -32001 in 16.7ms |
| **S7** Kill-Switch, Graceful Shutdown & Log Hygiene | v1 | **PASS** | 3 (`<=3`) | 119 | 2,542 | 15.0 | 8/8 | daemon stop drained synchronously in 15.4ms, state.json zeroed immediately, 585 log lines zero plaintext |

## 3. Highlights

- Full agent-driver schema shrunk 72.2% (20,669 -> 5,752 chars) and chosen as step-1 discovery by 6/8 isolated Executors
- Core operational stdout dropped 10.9% vs Run #3 (34,928 -> 31,108 chars); S1/S4/S5 p50 dropped 46%-72%
- Unscoped windows command returned 19/19 real AX titles in ~37ms without Screen Recording TCC

## 4. Follow-up Action Items

1. Anchor DarwinSettleSession quiet debounce at waitStart for menu to eliminate CAP-TARGET-SYNC race
2. Diagnose and eliminate 2.3-2.7s paste focus-switch latency
3. Perform adversarial industry-best-practice code review across the entire diff
