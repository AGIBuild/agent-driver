---
name: run-eval
description: Use when asked to run smoke regression, evaluate agent-driver, or validate scenarios (S0-S12) as the Orchestrator/Judge via tools/evaluator/evaluator.py. NEVER load this skill into the black-box Executor subagent.
---

# `run-eval` — `agent-driver` Evaluation Orchestrator & Judge Protocol

Use `E="python3 tools/evaluator/evaluator.py"` as the **single source of truth**. Never hardcode scenario lists, assertions, or `agent-driver` command recipes.

## Hard Anti-Cheat Boundaries

1. **Orchestrator / Judge only**: Do NOT leak `Sources/`, `Tests/`, `docs/eval/scenarios/*.json`, `tools/evaluator/`, or `agent-driver` command tips/workarounds into the Executor subagent prompt.
2. **Never trust Executor prose alone**: Audit `events.jsonl` and raw sanitized stdout via `$E trace --run <R> --scenario <S>` before recording `check` or `judge`.
3. **Never falsify or delete finalized runs**: If a gate fails (`HOLD` / `ROLLBACK`), finalize honestly and report the real root cause.

## 5-Step State Machine

### 1. Build, Select & Init
```bash
./scripts/build-macos.sh
$E select                              # inspect impacted scenarios (for release use --suite smoke)
$E init --suite smoke                  # official repo run; use --scratch --only S12 for ephemeral local debugging
$E code-gate --run "$RUN_ID"           # stop immediately if swift test fails
```
For single-scenario or exploratory checks that should NOT be committed to `docs/eval/runs/`, always pass `--scratch` to `init` (cleanup via `$E scratch clean`).

### 2. Order Scenarios Safely
- Always run **`S0` first** (rebuilds & restarts daemon).
- Run **`S7` last** (stops daemon).
- Run Web/extended scenarios (such as `S12`) while daemon is already running and **without** restarting daemon.

### 3. Execute Each Scenario with an Isolated Black-Box Subagent
For each scenario `<S>`:
1. Prepare deterministic environment (if needed) so even small/low-tier models spend zero context building test servers or fighting timing races:
   ```bash
   $E fixture start --scenario <S>     # prepares isolated Canvas (S11) / SPA (S12); pre-warms bg TextEdit (S1/S2/S3/S5/S8/S9)
   $E begin --run "$RUN_ID" --scenario <S>
   $E prompt --scenario <S>            # ONLY feed this JSON + fixture coords (e.g. URL/PID) to the Executor
   ```
2. Instruct the Executor subagent strictly:
   - Discover CLI solely via `agent-driver --help` / `agent-driver schema` / live JSON output.
   - Wrap every `agent-driver` call with `$E run -- <agent-driver args>` (and `$E run --teardown -- <args>` for cleanup).
   - For `S5` file-change trigger, call `$E fixture trigger-watch --delay-ms 500` immediately before `$E run -- wait ...`.
   - Never touch pre-existing user windows or call `osascript` / `pbcopy` / `pbpaste` to bypass `agent-driver`.
   - Never call `check`, `judge`, or `finalize`.
3. After the Executor finishes `<S>`, run one-step teardown, machine grading & scenario close:
   ```bash
   $E close --run "$RUN_ID" --scenario <S>   # verifies & stops fixture (canary / S12 /api/state), runs deterministic graders & INV-3/INV-6, lists any remaining manual checks
   ```

### 4. Independent Judge Audit (Grounded in Raw Trace)
For each scenario `<S>`:
1. Inspect raw sanitized stdout: `$E trace --run "$RUN_ID" --scenario <S>` and `docs/eval/runs/$RUN_ID/events.jsonl`.
2. Record only `manual: true` assertions with concrete trace evidence:
   ```bash
   $E check --run "$RUN_ID" --id <check_id> --pass|--fail --evidence "<exact trace evidence>"
   ```
3. Score 4 Rubric dimensions (`discoverability,perception,recovery,harmony`, each `0..2`):
   ```bash
   $E judge --run "$RUN_ID" --scenario <S> --by "<independent-judge-id>" --scores d,p,r,h
   ```

### 5. Finalize & Surface Status
```bash
$E finalize --run "$RUN_ID"
$E validate
$E status
```
If the dashboard (`http://127.0.0.1:8765/`) is running, it automatically picks up the finalized run on disk within 1–2s.
