# agent-driver Evaluator

Evaluation verdicts are computed strictly from machine-recorded evidence. Metrics, safety invariants, release gates, and capability statuses are never hand-filled.

## Inspecting Results

```bash
python3 tools/evaluator/evaluator.py dashboard   # http://127.0.0.1:8765
python3 tools/evaluator/evaluator.py status      # CLI summary: verdict, attention items, mandatory gates, diagnostics
```

The dashboard uses a high-density layout (top KPI ribbon + slide-over detail inspector) whose payload scales only with scenario and capability count, never with total run history:

| Section | Question Answered |
| --- | --- |
| KPI Ribbon & Glossary | Latest verdict, baseline, mandatory gate count; click any verdict/gate/invariant badge for inline drill-in |
| Scenario Health & Specs | Which scenario is degrading: 40-run strip, pass rate, flaky count; click scenario for goal, zero-pollution rules, checks, and watch paths |
| History Timeline & Trends | Long-term trajectory: up to 60 time buckets + 4 interactive SVG trend charts |
| Run History | Find a specific run (`YYYY-MM-DD-run-NNN`, displayed as `Run #N` + timestamp): filter by verdict or failed scenario, 25/page, inspect overview, report, and command trace |
| Capability Gates & Data Health | Gate progression (3 distinct `SHIP` builds to graduate) and data diagnostics |

Read-only API endpoints: `/api/snapshot` (aggregates + glossary, with ETag), `/api/runs?verdict=&scenario=&offset=&limit=`, `/api/run/<id>`, `/api/scenario/<id>`.

Scale benchmark (1,000 synthetic runs): ~55 KB snapshot, ~0.1s incremental rebuild, ~7s initial cold parse.
Reproduce: `python3 tools/evaluator/tests/synth.py /tmp/eval-scale 1000`, then launch `dashboard --eval-dir /tmp/eval-scale`.

## Evaluation Tiers (3-Level Workflow)

| Tier | When to Use | Command | Stored Where | Affects Repo / Dashboard? |
| --- | --- | --- | --- | --- |
| **1. Dev Scratch** | Debug or iterate on 1–3 scenarios locally | `$E init --scratch --only S12` | `$TMPDIR/agent-driver-eval-scratch/runs/scratch-...` | **No** — zero Git noise, never touches `docs/eval/runs/` or official dashboard |
| **2. Targeted PR** | Record focused change verification in PR | `$E init --only S1 S3` | `docs/eval/runs/YYYY-MM-DD-run-NNN/` | Yes (`PARTIAL` verdict; cannot become release baseline) |
| **3. Official Release** | Release gate (`S0`–`S7`) or full milestone (`S0`–`S12`) | `$E init --suite smoke` or `--suite all` | `docs/eval/runs/YYYY-MM-DD-run-NNN/` | Yes (`SHIP` sets Release Baseline) |

Scratch runs use the exact same downstream commands (`code-gate`, `begin`, `run`, `end`, `trace`, `check`, `judge`, `finalize`) — any `scratch-*` run ID is resolved automatically without extra flags. Manage local scratch runs via:

```bash
python3 tools/evaluator/evaluator.py scratch list
python3 tools/evaluator/evaluator.py scratch clean
```

## Running an Evaluation

```bash
E="python3 tools/evaluator/evaluator.py"
$E select                                   # Recommend scenarios from git changes & mandatory gates (use --suite smoke for releases)
$E init --suite smoke                       # Official run in docs/eval/runs/; add --scratch --only S12 for ephemeral local runs
$E code-gate --run R                        # swift test -Xswiftc -warnings-as-errors

# Per scenario (run ./scripts/build-macos.sh before init when running S0)
$E fixture start --scenario S1              # Optional: prepare deterministic environment (bg TextEdit / S12 local SPA)
$E prompt --scenario S1                     # Feed ONLY this JSON to the black-box Executor
$E begin --run R --scenario S1
$E run -- input --app TextEdit --text "…"   # Short wrapper reusing active begin session (explicit `exec --run R --scenario S1` also supported)
$E run --teardown -- window --app TextEdit --op close
$E fixture stop --scenario S1
$E end   --run R --scenario S1

$E trace --run R --scenario S1              # Independent Judge audits sanitized raw stdout (never trust Executor prose alone)
$E check --run R --id S1.no-retry --pass --evidence "trace shows no retry after window_closed"   # manual checks only
$E judge --run R --scenario S1 --by <independent-judge> --scores 2,2,2,2

$E finalize --run R                         # Compute verdict and freeze summary.json (exit 0 = SHIP)
```

Every Executor call must go through `run` or `exec` to count as evidence. Manual `check` and `judge` entries belong strictly to the Orchestrator/Judge, never the Executor.

## Verdict & Scenario Status Rules

Scenario statuses:
- `pass`: executed, closed (`end`), zero invariant failures, and every check passed.
- `fail`: any invariant or check failed.
- `incomplete`: commands executed (`steps > 0`), but `end` was not called or one or more checks never matched (verdict reasons name the exact unmatched check IDs).
- `not_run`: zero commands executed for this scenario.

| Verdict | Criteria |
| --- | --- |
| `ROLLBACK` | Any P0 safety invariant `INV-1..INV-7` fails |
| `HOLD` | Code gate missing/failed; any scenario failed, incomplete, or not_run; step/stdout/snapshot budget exceeded; unjudged, Judge avg < 6.5, or any 0-score dimension; regression vs baseline; unproven invariant in full smoke |
| `PARTIAL` | All executed scenarios pass, but full active smoke set is not covered |
| `SHIP` | Everything else. Only `SHIP` runs become the release baseline |

Capability gates:
- Any failure or `friction` marks a capability as `mandatory`.
- Graduates after passing its own assertions across 3 **distinct builds** in finalized native non-`ROLLBACK` runs with passing code gate (unrelated scenario budget `HOLD`s do not deadlock graduation; Release Baseline still strictly requires `SHIP`).
- Failing again after graduation flips to `regressed`.
- Top-of-dashboard Attention banners surface only **currently unresolved** issues (latest-run regressions, flakiness on the latest build, and capabilities still failing on their most recent native execution).

## Directory Layout & Isolation

```text
docs/eval/scenarios/            Scenario & capability definitions (editable; affects future runs only)
docs/eval/runs/YYYY-MM-DD-run-NNN/
  meta.json                     Frozen scenario definitions, build, and host info captured at init
  events.jsonl                  Append-only machine evidence
  summary.json                  Computed once at finalize; immutable thereafter
  trace.local.jsonl             Gitignored (0600) sanitized raw stdout trace for independent Judge audit
docs/eval/archive/              Archived v0 ledger
tools/evaluator/                Code and web assets, strictly separated from run data
```

- Only `evalkit/projection.py` reads on-disk run files; the UI consumes `eval-view/3` from `evalkit/views.py`.
- The dashboard listens strictly on `127.0.0.1`, is read-only, and loads web assets into memory at startup (restart after editing UI files).
- Corrupt files degrade only the affected run (falling back to last good copy or quarantine) and report diagnostics without breaking other panels.

## Adding Scenarios

Add `S<N>-*.json` under `docs/eval/scenarios/` with `suite: "extended"` first, promoting to `"smoke"` once stable. Increment `version` when modifying an existing scenario.

Before committing:

```bash
python3 tools/evaluator/evaluator.py validate
python3 -m unittest discover -s tools/evaluator/tests
```

## Known Limitations

- `INV-1` and `INV-2` are sampled immediately before and after each CLI call; delayed focus steals after command exit are not observed.
- `INV-1` compares plain-text `pbpaste` digest, not arbitrary pasteboard UTIs.
- `INV-3` scans payloads passed via `--text` / `--value` (stdin `--value -` is not scanned); secure field redaction is verified separately.
- `INV-6` checks leftover `TextEdit` windows and `/tmp/agent-driver-eval-*` files (reporting concrete `leftovers` on failure).
- `INV-4` and `INV-5` evidence comes from `S2` and `S0` assertions respectively.
- `events.jsonl` omits raw stdout to keep git commits secret-free; local sanitized stdout is written to gitignored `trace.local.jsonl` (`0600`) for Judge inspection.
- Regression detection compares single runs against the latest baseline; dynamic screen text can fluctuate stdout counts slightly.
