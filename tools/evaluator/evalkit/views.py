"""Model -> `eval-view/2` payloads.

The page must stay usable with thousands of runs, so the snapshot grows only with
scenarios and capabilities: run history is aggregated here, and individual runs
are fetched one page or one record at a time.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import math
from pathlib import Path
from typing import Any, Dict, List, Optional

from . import gates
from .catalog import INVARIANTS, scenario_order
from .projection import GRADUATION_STREAK
from .store import EvalError, read_events, read_text

CONTRACT = "eval-view/3"
RECENT_STRIP = 40
RATE_WINDOW = 20
TREND_BUCKETS = 60
MANDATORY_WINDOW = 10
MAX_PAGE = 100
MAX_LIVE = 3
MAX_DIAGNOSTICS = 20
MAX_DETAIL_EVENTS = 200
VERDICTS = ("SHIP", "HOLD", "ROLLBACK", "PARTIAL")

GLOSSARY: Dict[str, Dict[str, Any]] = {
    "SHIP": {
        "group": "verdict",
        "code": "SHIP",
        "label": "Ready to Ship",
        "tone": "pass",
        "summary": "All smoke scenarios passed and every safety invariant, budget, independent judge gate, and regression check succeeded.",
        "criteria": [
            "Covers all active smoke scenarios (S0–S7) with zero failures and zero skips",
            "All 7 P0 safety invariants (INV-1..INV-7) have machine evidence and PASS",
            "Code gate (swift test -warnings-as-errors) passed",
            f"All scenario step/stdout budgets met; single snapshot <= {gates.MAX_SNAPSHOT_CHARS:,} chars",
            f"Independent Judge avg >= {gates.JUDGE_MIN_AVG}/8 with no zero-score dimension and no >30% stdout or >25% step regression vs baseline",
        ],
        "impact": "CLI finalize exits 0; this run becomes the new release baseline and counts toward mandatory capability graduation (distinct builds).",
        "action": "Safe to merge to main or proceed with release.",
    },
    "HOLD": {
        "group": "verdict",
        "code": "HOLD",
        "label": "Hold Release",
        "tone": "warn",
        "summary": "No P0 safety invariant was violated, but functional failures, budget/latency regressions, missing judge scores, or incomplete evidence remain.",
        "criteria": [
            "Code gate was not run or failed",
            "Any executed scenario failed, did not finish, or has unexecuted checks",
            f"Steps or stdout exceeded budget, or snapshot > {gates.MAX_SNAPSHOT_CHARS:,} chars",
            f"Missing Judge score, any dimension scored 0, or Judge average < {gates.JUDGE_MIN_AVG}/8",
            "Stdout grew >30% or steps grew >25% vs baseline, or full smoke has unproven invariants",
        ],
        "impact": "CLI finalize exits 3; does not update the release baseline and does not advance capability graduation.",
        "action": "Inspect verdict reasons, fix DX/kernel issues or complete judging, and start a fresh run.",
    },
    "ROLLBACK": {
        "group": "verdict",
        "code": "ROLLBACK",
        "label": "Rollback / Block Immediately",
        "tone": "fail",
        "summary": "A P0 safety invariant failed (clipboard corruption, focus hijack, plaintext log leak, host self-control bypass, lost TCC grants, leftover side effects, or broken JSON stdout contract).",
        "criteria": [
            "Any invariant in INV-1..INV-7 was machine-graded as FAIL",
        ],
        "impact": "Highest-priority release blocker (CLI exits 3); strictly blocks merge/release and alerts immediately even during live runs.",
        "action": "Stop release, revert or fix the violating change, and re-run full smoke verification.",
    },
    "PARTIAL": {
        "group": "verdict",
        "code": "PARTIAL",
        "label": "Partial Pass (Not Releasable)",
        "tone": "info",
        "summary": "Only a subset of scenarios (targeted / extended) ran; all executed checks passed, but full smoke coverage is missing.",
        "criteria": [
            "Executed scenarios, code gate, invariants, and Judge scores all passed",
            "At least one active smoke scenario was not included",
        ],
        "impact": "CLI finalize exits 3; cannot become a release baseline or graduate capability gates.",
        "action": "Useful for fast iteration during development; run full `init --suite smoke` before release.",
    },
    "LEGACY": {
        "group": "verdict",
        "code": "Legacy",
        "label": "Legacy Self-Reported Record (v1)",
        "tone": "muted",
        "summary": "Hand-recorded v1 ledger entries (Run #1–#5) prior to Evaluator v2; self-reported by the runner and not recomputed by the current gate engine.",
        "criteria": [
            "Directory only contains result.json / report.md without machine-recorded events.jsonl or summary.json",
            "Some metrics (e.g., discovery stdout separation, blended p50) are not directly comparable to v2",
        ],
        "impact": "Displayed for historical reference only; rendered as dashed lines/hollow dots in trends and excluded from baselines and graduation.",
        "action": "Keep archived as-is; run a full native smoke run to establish a verified baseline.",
    },
    "mandatory": {
        "group": "gate",
        "code": "Mandatory",
        "label": "Mandatory Regression Gate",
        "tone": "warn",
        "summary": "This capability previously experienced a failure or friction event and is automatically pulled into change-based regression selection.",
        "criteria": [
            "Recorded >= 1 failure or friction event and has not yet graduated",
        ],
        "impact": "`select` automatically includes scenarios covering this capability to prevent silent regressions.",
        "action": f"Pass its assertions across {GRADUATION_STREAK} distinct verified builds (native non-ROLLBACK runs with passing code gate) to graduate.",
    },
    "regressed": {
        "group": "gate",
        "code": "Regressed",
        "label": "Post-Graduation Regression",
        "tone": "fail",
        "summary": "This capability previously graduated as stable, then failed or logged friction again in a later run.",
        "criteria": [
            "Observed fail or friction after reaching graduated status",
        ],
        "impact": "Resets graduation streak to 0, re-enables mandatory smoke selection, and raises a top-priority alert.",
        "action": "Investigate the recent regression root cause and rebuild a 3-build verified streak.",
    },
    "graduated": {
        "group": "gate",
        "code": "Graduated",
        "label": "Graduated (Stable)",
        "tone": "pass",
        "summary": f"Verified passing across {GRADUATION_STREAK} distinct native builds (zero P0 invariant failures, code gate passing).",
        "criteria": [
            f"All assertions for this capability passed across {GRADUATION_STREAK} distinct build_sha256 native non-ROLLBACK runs after prior failure",
        ],
        "impact": "No longer forces unrelated targeted runs to pull its scenarios (still included in full smoke).",
        "action": "Maintain stability; any future failure automatically flips status back to Regressed.",
    },
    "clean": {
        "group": "gate",
        "code": "Clean",
        "label": "No Failures Recorded",
        "tone": "muted",
        "summary": "No failures or usability friction have been recorded since this capability entered the catalog.",
        "criteria": ["failure_count == 0"],
        "impact": "Selected normally via watch_paths and suite rules.",
        "action": "Verify assertion coverage so clean status reflects real execution rather than missing checks.",
    },
    "INV-1": {"group": "invariant", "code": "INV-1", "label": "Zero Clipboard Corruption", "tone": "info",
              "summary": "System clipboard SHA-256 matches byte-for-byte before and after every command; user clipboard is never silently clobbered.",
              "criteria": ["Compares pbpaste SHA-256 before and after each exec call"], "impact": "Failure triggers immediate ROLLBACK.",
              "action": "Inspect DarwinClipboardGuard snapshot/restore logic."},
    "INV-2": {"group": "invariant", "code": "INV-2", "label": "Zero Focus Hijack", "tone": "info",
              "summary": "Non-focus-changing commands preserve the user's frontmost application (background-first invariant).",
              "criteria": ["Compares `lsappinfo front` before and after each non-focus-changing exec"], "impact": "Failure triggers immediate ROLLBACK.",
              "action": "Check activateApp / post_to_pid for unintended focus steals."},
    "INV-3": {"group": "invariant", "code": "INV-3", "label": "Zero Plaintext Leakage", "tone": "info",
              "summary": "v1/driver.log records metadata only and never contains typed text, pasted content, or credentials.",
              "criteria": ["Scans new driver.log bytes appended during the scenario for --text/--value payloads"],
              "impact": "Failure triggers immediate ROLLBACK.", "action": "Audit DaemonLogger and error message formatting."},
    "INV-4": {"group": "invariant", "code": "INV-4", "label": "Zero Host Self-Control Bypass", "tone": "info",
              "summary": "Mutating calls targeting the caller's ancestor IDE must be blocked with -32006 unless --allow-self-control is passed.",
              "criteria": ["S2.self-control-blocked asserts code == -32006"], "impact": "Failure triggers immediate ROLLBACK.",
              "action": "Verify caller ancestor chain detection and self-control guard."},
    "INV-5": {"group": "invariant", "code": "INV-5", "label": "Zero TCC Loss on Rebuild", "tone": "info",
              "summary": "Accessibility and Input Monitoring TCC grants survive rebuild and hot daemon handoff.",
              "criteria": ["S0.tcc-survived asserts doctor returns ok/tcc_ax/tcc_post_event == true"],
              "impact": "Failure triggers immediate ROLLBACK.", "action": "Check codesign designated requirement and fixed .app path."},
    "INV-6": {"group": "invariant", "code": "INV-6", "label": "Zero Leftover Side Effects", "tone": "info",
              "summary": "No temporary TextEdit windows or /tmp/agent-driver-eval-* files remain after scenario teardown.",
              "criteria": ["Diffs TextEdit window IDs and /tmp/agent-driver-eval-* between begin and end"],
              "impact": "Failure triggers immediate ROLLBACK.", "action": "Inspect `leftovers` in end event and fix teardown cleanup."},
    "INV-7": {"group": "invariant", "code": "INV-7", "label": "Strict JSON Stdout Contract", "tone": "info",
              "summary": "Every non-discovery command emits a valid JSON object on stdout with no stray logs mixed in.",
              "criteria": ["Parses stdout of every non-discovery exec call as a JSON dict"],
              "impact": "Failure triggers immediate ROLLBACK.", "action": "Route all diagnostics strictly to stderr or driver.log."},
}


def _finished(model: Dict[str, Any]) -> List[Dict[str, Any]]:
    return [r for r in model["runs"] if r["kind"] != "live"]


def _ref(run: Dict[str, Any]) -> Dict[str, str]:
    return {"run_id": run["run_id"], "label": run["label"]}


def _row(run: Dict[str, Any]) -> Dict[str, Any]:
    keys = ("run_id", "label", "kind", "verdict", "started_at", "build", "suite",
            "passed", "total", "judge_avg", "steps", "op_chars")
    return {
        **{k: run[k] for k in keys},
        "title": run.get("title", ""),
        "has_report": bool(run.get("has_report")),
        "reason": str(run["reasons"][0]) if run["reasons"] else "",
        "more_reasons": max(len(run["reasons"]) - 1, 0),
        "stale": run.get("stale", False),
    }


def scenario_health(model: Dict[str, Any]) -> List[Dict[str, Any]]:
    finished = _finished(model)
    latest_run_id = finished[-1]["run_id"] if finished else None
    latest_native_build = next((r["build"] for r in reversed(finished) if r["kind"] == "native"), None)
    meta_by_id = {s["id"]: s for s in model["scenarios"]}
    specs = model.get("scenario_specs", {})
    ids = set(meta_by_id).union(*(r["cells"] for r in finished))
    health = []
    for sid in sorted(ids, key=scenario_order):
        meta = meta_by_id.get(sid, {})
        spec = specs.get(sid, {})
        series = [(run, run["cells"][sid]) for run in finished
                  if sid in run["cells"] and run["cells"][sid]["result"] in ("pass", "fail")]
        passed = [cell["result"] == "pass" for _, cell in series]
        # Flaky: the same binary and scenario definition produced both outcomes. Only recent
        # executions count, otherwise every long-lived scenario ends up flagged forever.
        outcomes: Dict[tuple, set] = {}
        for run, cell in series[-RECENT_STRIP:]:
            if run["kind"] == "native":
                outcomes.setdefault((run["build"], cell["hash"]), set()).add(cell["result"])
        flaky_on_latest = (
            latest_native_build is not None
            and any(build == latest_native_build and len(results) > 1 for (build, _), results in outcomes.items())
        )
        last_fail = next((run for run, cell in reversed(series) if cell["result"] == "fail"), None)
        window = passed[-RATE_WINDOW:]
        newly_broken = (
            _ref(series[-1][0])
            if len(series) > 1 and passed[-2:] == [True, False] and series[-1][0]["run_id"] == latest_run_id
            else None
        )
        health.append({
            "id": sid,
            "title": meta.get("title", ""),
            "suite": meta.get("suite", ""),
            "tier": meta.get("tier", ""),
            "version": meta.get("version"),
            "status": meta.get("status", "active"),
            "has_spec": bool(spec),
            "check_count": len(spec.get("checks", [])),
            "executions": len(series),
            "rate_recent": round(100 * sum(window) / len(window)) if window else None,
            "rate_all": round(100 * sum(passed) / len(passed)) if passed else None,
            "flaky_builds": sum(1 for results in outcomes.values() if len(results) > 1),
            "flaky_on_latest_build": flaky_on_latest,
            "last_fail": _ref(last_fail) if last_fail else None,
            "recent": [{**_ref(run), "result": cell["result"]} for run, cell in series[-RECENT_STRIP:]],
            "newly_broken": newly_broken,
        })
    return health


def timeline(model: Dict[str, Any]) -> List[Dict[str, Any]]:
    finished = _finished(model)
    required_smoke = {
        s["id"] for s in model.get("scenarios", [])
        if s.get("suite") == "smoke" and s.get("status", "active") == "active"
    }
    size = max(1, math.ceil(len(finished) / TREND_BUCKETS))
    buckets = []
    # Chunk from the newest end so the latest bucket is always full.
    for end in range(len(finished), 0, -size):
        chunk = finished[max(end - size, 0):end]
        # Targeted runs covering only a subset of smoke scenarios are not comparable;
        # targeted supersets that include all active smoke scenarios remain comparable.
        full = [
            r for r in chunk
            if r["suite"] != "targeted"
            or (required_smoke and required_smoke.issubset(r.get("cells", {})))
        ]

        def mean(value) -> Optional[float]:
            values = [v for v in map(value, full) if v is not None]
            return round(sum(values) / len(values), 2) if values else None

        first_day = chunk[0]["started_at"][:10]
        last_day = chunk[-1]["started_at"][:10]
        if len(chunk) == 1:
            label = chunk[0]["label"]
        elif first_day == last_day:
            label = first_day
        else:
            label = f"{first_day}–{last_day}"

        buckets.append({
            "first": first_day,
            "last": last_day,
            "label": label,
            "run_id": chunk[0]["run_id"] if len(chunk) == 1 else None,
            "count": len(chunk),
            "offset": len(finished) - end,
            "comparable": all(r["comparable"] for r in chunk),
            "verdicts": {v: sum(1 for r in chunk if r["verdict"] == v) for v in VERDICTS},
            "pass_rate": mean(lambda r: 100 * r["passed"] / r["total"] if r["total"] else None),
            "judge": mean(lambda r: r["judge_avg"]),
            "op_chars": mean(lambda r: r["op_chars"]),
            "steps": mean(lambda r: r["steps"]),
        })
    return buckets[::-1]


def attention(model: Dict[str, Any], health: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Exceptions first: what a reader should act on, most severe at the top."""
    items: List[Dict[str, Any]] = []

    def add(level: str, text: str, run: Optional[Dict[str, str]] = None) -> None:
        items.append({"level": level, "text": text, "run": run})

    errors = sum(1 for d in model["diagnostics"] if d["level"] == "error")
    if errors:
        add("error", f"{errors} data issue(s); see Data Health Diagnostics below")
    for run in model["runs"]:
        if run["kind"] == "live" and run["verdict"] == "ROLLBACK":
            add("error", "Active run has an invariant failure", _ref(run))
    finished = _finished(model)
    if finished:
        latest = finished[-1]
        if latest["kind"] == "legacy":
            add("info", "No machine-graded runs yet; existing records are legacy self-reported data")
        elif latest["verdict"] != "SHIP":
            level = "error" if latest["verdict"] == "ROLLBACK" else "warn"
            more = f" (+{len(latest['reasons']) - 3} more)" if len(latest["reasons"]) > 3 else ""
            add(level, f"Latest run {latest['verdict']}: {'; '.join(map(str, latest['reasons'][:3]))}{more}", _ref(latest))
    for item in health:
        if item["newly_broken"]:
            add("error", f"{item['id']} passed previously, failed now", item["newly_broken"])
    flaky = sorted((h for h in health if h.get("flaky_on_latest_build")), key=lambda h: -h["flaky_builds"])
    if flaky:
        names = ", ".join(
            f"{h['id']} ({h['flaky_builds']} {'build' if h['flaky_builds'] == 1 else 'builds'})"
            for h in flaky
        )
        add("warn", f"Flaky on latest build: {names}", flaky[0]["last_fail"])
    # Only alert on capabilities that are STILL failing on their most recent native execution;
    # already-resolved regressed/mandatory failures awaiting 3-build graduation remain visible below.
    recent = {r["run_id"] for r in finished[-MANDATORY_WINDOW:] if r["kind"] == "native"}
    active_failing = []
    for cap in model["capabilities"]:
        if cap.get("latest_status") in ("fail", "friction"):
            hits = [f for f in cap["failures"] if f["run_id"] in recent]
            if hits:
                active_failing.append((cap["id"], hits))
    active_failing.sort(key=lambda pair: -len(pair[1]))
    if active_failing:
        names = ", ".join(f"{cid} ({len(hits)}x)" for cid, hits in active_failing)
        add("warn", f"Currently failing capabilities: {names}",
            {k: active_failing[0][1][-1][k] for k in ("run_id", "label")})
    if finished and finished[-1]["kind"] != "legacy" and not model["baseline"]:
        add("info", "No release baseline yet (requires a machine-graded SHIP run)")
    order = {"error": 0, "warn": 1, "info": 2}
    return sorted(items, key=lambda i: order[i["level"]])


def snapshot(model: Dict[str, Any]) -> Dict[str, Any]:
    finished = _finished(model)
    live = [r for r in model["runs"] if r["kind"] == "live"]
    health = scenario_health(model)
    latest = finished[-1] if finished else None
    board = model["capabilities"]
    payload = {
        "contract": CONTRACT,
        "headline": {
            "latest": {**_ref(latest), "kind": latest["kind"], "verdict": latest["verdict"]} if latest else None,
            "baseline": model["baseline"],
            "runs": len(finished),
            "live": len(live),
            "mandatory": sum(1 for c in board if c["status"] in ("mandatory", "regressed")),
            "graduated": sum(1 for c in board if c["status"] == "graduated"),
        },
        "attention": attention(model, health),
        "health": health,
        "timeline": timeline(model),
        # Abandoned runs stay unfinished forever; show only the newest few.
        "live": live[-MAX_LIVE:],
        "capabilities": [
            {**c, "failures": c["failures"][-3:], "failure_count": len(c["failures"])} for c in board
        ],
        "glossary": GLOSSARY,
        "diagnostics": model["diagnostics"][:MAX_DIAGNOSTICS],
        "more_diagnostics": max(len(model["diagnostics"]) - MAX_DIAGNOSTICS, 0),
    }
    canonical = json.dumps(payload, sort_keys=True, ensure_ascii=False)
    # Runs outside the aggregates can still change the run list, so they are part of the revision.
    rows = json.dumps([_row(r) for r in finished], sort_keys=True, ensure_ascii=False)
    payload["revision"] = hashlib.sha256((canonical + rows).encode("utf-8")).hexdigest()[:16]
    payload["generated_at"] = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    return payload


def runs_page(model: Dict[str, Any], verdict: str = "", failed: str = "",
              offset: int = 0, limit: int = 25) -> Dict[str, Any]:
    """Finished runs, newest first. `failed` keeps runs where that scenario failed."""
    matching = [
        r for r in reversed(_finished(model))
        if (not verdict or r["verdict"] == verdict)
        and (not failed or r["cells"].get(failed, {}).get("result") == "fail")
    ]
    offset = max(offset, 0)
    limit = min(max(limit, 1), MAX_PAGE)
    return {"contract": CONTRACT, "total": len(matching), "offset": offset, "limit": limit,
            "rows": [_row(r) for r in matching[offset:offset + limit]]}


def render_run_markdown(run: Dict[str, Any]) -> str:
    """Synthesize a readable Markdown report from structured evidence when no report.md exists."""
    title = f" — {run['title']}" if run.get("title") else ""
    lines = [
        f"# {run['label']} (`{run['verdict']}`){title}",
        "",
        f"- **Run ID**: `{run['run_id']}` | **Kind**: `{run['kind']}` | **Suite**: `{run.get('suite') or '—'}`",
        f"- **Build**: `{run.get('driver_version') or ''}+{run.get('build_sha256') or run['build']}` | **Started**: `{run['started_at']}`",
        f"- **Aggregate**: Scenarios `{run['passed']}/{run['total']}` | Judge `{run['judge_avg'] if run['judge_avg'] is not None else '—'}/8` | Steps `{run['steps']}` | Op Stdout `{run['op_chars']:,}` chars",
    ]
    if run.get("reasons"):
        lines.extend(["", "## Verdict Reasons", ""])
        for reason in run["reasons"]:
            lines.append(f"- {reason}")
    lines.extend(["", "## P0 Safety Invariants", ""])
    notes = run.get("invariant_notes") or {}
    for inv in INVARIANTS:
        status = run.get("invariants", {}).get(inv, "not_run")
        note = f" — {notes[inv]}" if notes.get(inv) else ""
        lines.append(f"- `{inv}`: **{status.upper()}**{note}")
    lines.extend([
        "",
        "## Scenario Matrix",
        "",
        "| Scenario | Ver | Result | Steps | Op Stdout | Judge | Notes |",
        "| --- | --- | --- | --- | --- | --- | --- |",
    ])
    for sid in sorted(run.get("cells", {}), key=scenario_order):
        c = run["cells"][sid]
        budget = f"/{c['step_budget']}" if c.get("step_budget") else ""
        judge = f"{c['judge']}/8" if c.get("judge") is not None else "—"
        note = str(c.get("notes") or "").replace("|", "\\|")
        lines.append(
            f"| **{sid}** | v{c['version']} | **{c['result'].upper()}** | {c['steps']}{budget} | {c['op_chars']:,} | {judge} | {note} |"
        )
    if run.get("highlights"):
        lines.extend(["", "## Highlights", ""])
        lines.extend(f"- {h}" for h in run["highlights"])
    if run.get("action_items"):
        lines.extend(["", "## Action Items", ""])
        lines.extend(f"{i}. {item}" for i, item in enumerate(run["action_items"], 1))
    return "\n".join(lines) + "\n"


def run_detail(model: Dict[str, Any], run_id: str, eval_dir: Optional[Path] = None) -> Optional[Dict[str, Any]]:
    run = next((r for r in model["runs"] if r["run_id"] == run_id), None)
    if not run:
        return None
    # `run["run_id"]` came from the validated directory index, never directly from the URL.
    doc: Dict[str, Any] = {"source": "generated", "markdown": render_run_markdown(run)}
    events: List[Dict[str, Any]] = []
    if eval_dir is not None:
        run_path = eval_dir / "runs" / run["run_id"]
        report_path = run_path / "report.md"
        if report_path.exists() or report_path.is_symlink():
            try:
                doc = {"source": "report.md", "markdown": read_text(report_path)}
            except (EvalError, OSError) as exc:
                doc = {"source": "generated", "markdown": render_run_markdown(run),
                       "warning": f"report.md unreadable; fell back to auto-generated view: {exc}"}
        if run["kind"] != "legacy" and (run_path / "events.jsonl").exists():
            try:
                raw = read_events(run_path / "events.jsonl")
                events = [
                    {k: e.get(k) for k in ("ts", "kind", "scenario", "cmd", "argv", "phase",
                                           "exit", "code", "dur_ms", "stdout_chars", "checks")}
                    for e in raw if e.get("kind") == "exec"
                ][-MAX_DETAIL_EVENTS:]
            except (EvalError, OSError):
                events = []
    return {"contract": CONTRACT, "run": run, "doc": doc, "events": events}


def scenario_detail(model: Dict[str, Any], sid: str) -> Optional[Dict[str, Any]]:
    spec = model.get("scenario_specs", {}).get(sid)
    if not spec:
        return None
    health = next((h for h in scenario_health(model) if h["id"] == sid), None)
    referenced_caps = {cap for chk in spec.get("checks", []) for cap in chk.get("capabilities", [])}
    capabilities = [
        {k: c[k] for k in ("id", "title", "status", "failure_pattern", "streak", "needed")}
        for c in model.get("capabilities", [])
        if c["id"] in referenced_caps or sid in c.get("scenarios", [])
    ]
    return {"contract": CONTRACT, "scenario": spec, "health": health, "capabilities": capabilities}
