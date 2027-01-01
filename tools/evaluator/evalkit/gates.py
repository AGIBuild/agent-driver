"""Pure functions: raw evidence -> computed run summary and release verdict."""

from __future__ import annotations

from statistics import median
from typing import Any, Dict, List, Optional, Tuple

from .catalog import INVARIANTS

MAX_SNAPSHOT_CHARS = 8200
JUDGE_MIN_AVG = 6.5
JUDGE_DIMENSIONS = ("discoverability", "perception", "recovery", "harmony")


def _merge(statuses: List[bool]) -> str:
    if any(s is False for s in statuses):
        return "fail"
    return "pass" if statuses else "not_run"


def check_status(check: Dict[str, Any], events: List[Dict[str, Any]]) -> str:
    if check.get("manual"):
        manual = [e["pass"] for e in events if e.get("kind") == "check" and e.get("check") == check["id"]]
        return ("pass" if manual[-1] else "fail") if manual else "not_run"
    if check.get("grader"):
        graded = [e["checks"][check["id"]] for e in events
                  if e.get("kind") == "end" and check["id"] in e.get("checks", {})]
        if not graded:
            return "not_run"
        return "pass" if graded[-1] else "fail"
    hits = [e["checks"][check["id"]] for e in events
            if e.get("kind") == "exec" and check["id"] in e.get("checks", {})]
    if not hits:
        return "not_run"
    passed = any(hits) if check.get("mode", "all") == "any" else all(hits)
    return "pass" if passed else "fail"


def summarize_scenario(frozen: Dict[str, Any], events: List[Dict[str, Any]]) -> Dict[str, Any]:
    sid = frozen["id"]
    mine = [e for e in events if e.get("scenario") == sid]
    execs = [e for e in mine if e.get("kind") == "exec"]
    ops = [e for e in execs if e.get("phase") == "op"]
    ends = [e for e in mine if e.get("kind") == "end"]

    checks = []
    evidence: Dict[str, List[bool]] = {inv: [] for inv in INVARIANTS}
    for check in frozen["checks"]:
        status = check_status(check, mine)
        checks.append({
            "id": check["id"],
            "desc": check["desc"],
            "status": status,
            "source": "manual" if check.get("manual") else "auto",
            "capabilities": check.get("capabilities", []),
        })
        if check.get("invariant") and status != "not_run":
            evidence[check["invariant"]].append(status == "pass")
    for event in mine:
        if event.get("kind") in ("exec", "end"):
            is_teardown = event.get("phase") == "teardown"
            for inv, value in event.get("invariants", {}).items():
                if is_teardown and inv == "INV-2":
                    continue
                if inv in evidence and value is not None:
                    evidence[inv].append(bool(value))
    non_discovery = [e for e in execs if e.get("phase") != "discovery"]
    if non_discovery:
        evidence["INV-7"].append(all(e.get("json") for e in non_discovery))
    invariants = {inv: _merge(values) for inv, values in evidence.items()}

    if "fail" in invariants.values() or any(c["status"] == "fail" for c in checks):
        result = "fail"
    elif not execs:
        result = "not_run"
    elif not ends or any(c["status"] == "not_run" for c in checks):
        result = "incomplete"
    else:
        result = "pass"

    durations: Dict[str, List[float]] = {}
    for e in ops:
        durations.setdefault(e["cmd"], []).append(e["dur_ms"])
    judged = [e for e in mine if e.get("kind") == "judge"]
    judge = None
    if judged:
        dims = judged[-1]["scores"]
        judge = {"by": judged[-1]["by"], "dims": dims, "total": sum(dims.values())}
    snapshots = [e["stdout_chars"] for e in execs if e.get("cmd") == "snapshot"]

    return {
        "id": sid,
        "version": frozen["version"],
        "hash": frozen["hash"],
        "title": frozen["title"],
        "result": result,
        "steps": len(ops),
        "step_budget": frozen["step_budget"],
        "op_chars": sum(e["stdout_chars"] for e in ops),
        "disc_chars": sum(e["stdout_chars"] for e in execs if e.get("phase") == "discovery"),
        "stdout_budget_chars": frozen["stdout_budget_chars"],
        "max_snapshot_chars": max(snapshots) if snapshots else None,
        "p50_ms": {cmd: round(median(v), 1) for cmd, v in sorted(durations.items())},
        "checks": checks,
        "invariants": invariants,
        "judge": judge,
    }


def capability_statuses(scenarios: List[Dict[str, Any]], events: List[Dict[str, Any]]) -> Dict[str, str]:
    """A capability is credited only by assertions that actually executed."""
    seen: Dict[str, List[bool]] = {}
    for sc in scenarios:
        for check in sc["checks"]:
            if check["status"] == "not_run":
                continue
            for cap in check["capabilities"]:
                seen.setdefault(cap, []).append(check["status"] == "pass")
    result = {cap: _merge(values) for cap, values in seen.items()}
    for event in events:
        if event.get("kind") == "friction" and result.get(event["cap"]) != "fail":
            result[event["cap"]] = "friction"
    return dict(sorted(result.items()))


def regressions(scenarios: List[Dict[str, Any]], baseline: Optional[Dict[str, Any]]) -> List[str]:
    if not baseline:
        return []
    previous = {(s["id"], s["hash"]): s for s in baseline.get("scenarios", []) if "hash" in s}
    found = []
    for sc in scenarios:
        base = previous.get((sc["id"], sc["hash"]))
        if not base or sc["result"] == "not_run":
            continue
        delta_chars = sc["op_chars"] - base["op_chars"]
        budget_chars = sc.get("stdout_budget_chars") or 0
        # Ignore small sub-budget LLM variance (e.g. 1.2k -> 2.2k on a 12k budget);
        # flag genuine bloat when >30% AND (>=4000 chars delta or >75% of scenario budget).
        if sc["op_chars"] > base["op_chars"] * 1.3 and (
            delta_chars >= 4000 or (budget_chars > 0 and sc["op_chars"] > budget_chars * 0.75)
        ):
            found.append(f"{sc['id']} stdout {base['op_chars']} -> {sc['op_chars']} chars (>30%)")
        delta_steps = sc["steps"] - base["steps"]
        if sc["steps"] > base["steps"] * 1.25 and delta_steps >= 2:
            found.append(f"{sc['id']} steps {base['steps']} -> {sc['steps']} (>25%)")
    return found


def evaluate(summary: Dict[str, Any], required: List[str], baseline: Optional[Dict[str, Any]]) -> Tuple[str, List[str]]:
    scenarios = summary["scenarios"]
    broken = [inv for inv, status in summary["invariants"].items() if status == "fail"]
    if broken:
        return "ROLLBACK", [f"invariant failed: {', '.join(broken)}"]

    reasons: List[str] = []
    missing = sorted(set(required) - {s["id"] for s in scenarios})
    code_gate = summary.get("code_gate")
    if not code_gate:
        reasons.append("code gate not run")
    elif not code_gate["passed"]:
        reasons.append("code gate failed")
    for sc in scenarios:
        sid = sc["id"]
        if sc["result"] == "incomplete":
            unmatched = [c["id"] for c in sc.get("checks", []) if c.get("status") == "not_run"]
            if unmatched:
                suffix = f", +{len(unmatched) - 2} more" if len(unmatched) > 2 else ""
                reasons.append(f"{sid} incomplete (unmatched: {', '.join(unmatched[:2])}{suffix})")
            else:
                reasons.append(f"{sid} incomplete (missing end)")
        elif sc["result"] != "pass":
            reasons.append(f"{sid} {sc['result']}")
        if sc["steps"] > sc["step_budget"]:
            reasons.append(f"{sid} steps {sc['steps']} > budget {sc['step_budget']}")
        if sc["op_chars"] > sc["stdout_budget_chars"]:
            reasons.append(f"{sid} stdout {sc['op_chars']} > budget {sc['stdout_budget_chars']}")
        if (sc["max_snapshot_chars"] or 0) > MAX_SNAPSHOT_CHARS:
            reasons.append(f"{sid} snapshot {sc['max_snapshot_chars']} > {MAX_SNAPSHOT_CHARS} chars")
        if not sc["judge"]:
            reasons.append(f"{sid} not judged")
        elif 0 in sc["judge"]["dims"].values():
            reasons.append(f"{sid} judge has a zero dimension")
    totals = [s["judge"]["total"] for s in scenarios if s["judge"]]
    if totals and sum(totals) / len(totals) < JUDGE_MIN_AVG:
        reasons.append(f"judge average {sum(totals) / len(totals):.2f} < {JUDGE_MIN_AVG}")
    reasons.extend(regressions(scenarios, baseline))
    # A partial run cannot be expected to exercise every invariant.
    if not missing:
        unproven = [inv for inv, status in summary["invariants"].items() if status == "not_run"]
        if unproven:
            reasons.append(f"invariants without evidence: {', '.join(unproven)}")
    if reasons:
        return "HOLD", reasons
    if missing:
        return "PARTIAL", [f"smoke scenarios not included: {', '.join(missing)}"]
    return "SHIP", []


def summarize_run(meta: Dict[str, Any], events: List[Dict[str, Any]], baseline: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    scenarios = [summarize_scenario(frozen, events) for frozen in meta["scenarios"]]
    invariants = {}
    for inv in INVARIANTS:
        values = [s["invariants"][inv] == "pass" for s in scenarios if s["invariants"][inv] != "not_run"]
        invariants[inv] = _merge(values)
    code_gates = [e for e in events if e.get("kind") == "codegate"]
    summary = {
        "schema": "eval-summary/1",
        "run_id": meta["run_id"],
        "suite": meta["suite"],
        "started_at": meta["started_at"],
        "build_sha256": meta["build_sha256"],
        "driver_version": meta["driver_version"],
        "git_commit": meta["git_commit"],
        "git_dirty": meta["git_dirty"],
        "host": meta["host"],
        "code_gate": {k: code_gates[-1][k] for k in ("passed", "command")} if code_gates else None,
        "scenarios": scenarios,
        "invariants": invariants,
        "capabilities": capability_statuses(scenarios, events),
    }
    summary["verdict"], summary["reasons"] = evaluate(summary, meta["required_smoke"], baseline)
    return summary
