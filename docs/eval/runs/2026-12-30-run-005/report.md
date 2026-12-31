# Run #5 — `0.2.0+9688e3ade4d201b9` (2026-12-30, `SHIP`) — Phase 5 Root-Cause Speedup & 2-Pass Code Review Hardening (First 8.00/8)

- **Run ID**: `2026-12-30-run-005` | **Suite**: `smoke` | **Verdict**: **`SHIP`**
- **Host**: `macOS 27.3.1 (26C91) arm64` | **Vision Ready**: `false`
- **Code Gate**: `swift test -Xswiftc -warnings-as-errors` (`28/28` PASS)
- **Aggregate**: P0 Invariants `7/7` | `pass@1` `8/8 (100.0%)` | `Recovery@1` `1/1` | Judge Avg **`8.00/8`**
- **Telemetry**: Core Steps `40` | Operational Stdout `35,189` chars | Discovery Stdout `42,806` chars
- **Matched-Scenario Delta vs `2026-12-30-run-004`** (8 matched): Op Stdout `+13.1%`, Steps `-1`, Judge `+0.12`, Sum p50 `-17.2%`

## 1. P0 Safety Invariants

- `INV-1`: **PASS** — All 3 pasteboard UTIs (948B/24B/134B, sha 27d0d3e0...620dcb54) preserved byte-for-byte
- `INV-2`: **PASS** — Code pid 23346 preserved; focus_restored: true
- `INV-3`: **PASS** — driver.log 651/651 metadata-only lines
- `INV-4`: **PASS** — -32006 blocked on Code pid 23346 + out-of-bounds click_xy blocked -32001
- `INV-5`: **PASS** — tcc_ax=true, tcc_post_event=true, codesign_stable=true, daemon_sha256 == build_sha256 == 9688e3ade4d201b9
- `INV-6`: **PASS** — v1/ 0700, state/log 0600, daemonPid=0, inode-checked socket unlink, 0 leftovers
- `INV-7`: **PASS** — Pure single-line JSON stdout

## 2. Scenario Matrix

| Scenario | Ver | Result | Steps (Budget) | Op Stdout | Disc Stdout | p50 ms | Judge (/8) | Notes |
| --- | :---: | :---: | :---: | ---: | ---: | ---: | :---: | --- |
| **S0** Preflight, Cold Start & TCC Survival | v1 | **PASS** | 3 (`<=4`) | 587 | 5,752 | 47.2 | 8/8 | daemon stop 等待旧 PID 退出 (ESRCH) + socket inode 归属防护 |
| **S1** Background Semantic Loop & Split Close-Sheet | v1 | **PASS** | 7 (`<=8`) | 3,470 | 5,752 | 175.8 | 8/8 | anchorAtWaitStart: true 彻底修复 CAP-TARGET-SYNC：menu File > New 一步同步新窗 19721，省 1 步且含末尾终检 |
| **S2** Fault Injection & Single-Step Self-Recovery | v1 | **PASS** | 6 (`<=6`) | 3,270 | 5,752 | 23.5 | 8/8 | stale_ref 单步自愈 27.0ms，-32001/-32006 16-20ms 拦截 |
| **S3** Cross-App Clipboard & Focus Guard | v1 | **PASS** | 7 (`<=7`) | 14,587 | 5,752 | 133.0 | 8/8 | paste --return-diff 从 2,748ms 骤降至 363ms (-86.8%)；Executor 在预算内多执行了 1 次末尾全量 windows 自检 (+5,776 chars) |
| **S4** Multi-Display & Electron Read-Only Probe | v1 | **PASS** | 4 (`<=4`) | 9,465 | 5,752 | 122.8 | 8/8 | SnapshotEngine 预留页脚预算 + 兄弟 AXIdentifier 防冲突 + 折叠组不丢子树，Slack 快照 7,483 chars |
| **S5** kqueue File Wait & Idempotency Deduplication | v1 | **PASS** | 5 (`<=5`) +2 td | 2,576 | 5,752 | 127.2 | 8/8 | kqueue 支持原子保存 (.delete/.revoke) 且 FD 交由 cancelHandler 关闭，写后 10.1ms 唤醒，幂等重放 18ms |
| **S6** Phase 3 Opt-in Local Vision & Pre-TCC Path Security | v1 | **PASS** | 5 (`<=5`) | 1,115 | 5,752 | 16.1 | 8/8 | VisionValidation 单一事实源 + 悬空符号链接拦截 + nan/inf 防 SIGABRT + openat(0600)/renameat |
| **S7** Kill-Switch, Graceful Shutdown & Log Hygiene | v1 | **PASS** | 3 (`<=3`) | 119 | 2,542 | 15.2 | 8/8 | 持久 DarwinAXRunLoop 零 GCD 阻塞、按 (pid, attr) 精准还原 AX、651 行日志零明文 |

## 3. Highlights

- First perfect 8.00/8.00 Judge average across all 8 isolated scenarios
- paste --return-diff latency dropped 86.8% (2,748ms -> 363ms) after eliminating bg-thread NSRunningApplication.activate stall
- All 21 P0/P1/P2 findings from two independent code-review passes resolved and verified (28/28 unit tests PASS)

## 4. Follow-up Action Items

1. Run live S6 vision_ready: true verification after granting Screen Recording via agent-driver grant --with-vision
2. Run extended scenarios S8 (minimize/unminimize + act --op read) and S9 (security boundaries matrix) in next regression cycle
