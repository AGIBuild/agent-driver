"""Read-only projection: evidence on disk -> in-memory model.

This is the only code that knows the on-disk layout. `views` and `select`
consume the model, so data format changes stop here. A broken file degrades one
run (last good copy, or quarantine) and never the whole model.
"""

from __future__ import annotations

import hashlib
import re
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from . import gates
from .catalog import load_capabilities, load_scenarios, scenario_hash
from .store import EvalError, read_events, read_json

GRADUATION_STREAK = 3
TAIL_EVENTS = 40
RUN_FILES = ("meta.json", "events.jsonl", "summary.json", "result.json", "report.md")


def latest_baseline(eval_dir: Path) -> Optional[Dict[str, Any]]:
    """Newest finalized SHIP. Legacy runs never qualify."""
    best: Optional[Dict[str, Any]] = None
    for path in (eval_dir / "runs").glob("*/summary.json"):
        try:
            summary = read_json(path)
        except EvalError:
            continue
        usable = (isinstance(summary.get("run_id"), str) and isinstance(summary.get("started_at"), str)
                  and isinstance(summary.get("scenarios"), list))
        if usable and summary.get("verdict") == "SHIP" and (
                not best or summary["started_at"] > best["started_at"]):
            best = summary
    return best


def _cell(sc: Dict[str, Any]) -> Dict[str, Any]:
    judge = sc.get("judge")
    return {
        "result": sc["result"],
        "version": sc["version"],
        "hash": sc.get("hash"),
        "steps": sc["steps"],
        "step_budget": sc.get("step_budget"),
        "op_chars": sc["op_chars"],
        "p50_ms": sc.get("p50_ms", {}),
        "judge": judge["total"] if judge else None,
        "judge_by": judge["by"] if judge else None,
        "checks": [{k: c[k] for k in ("id", "desc", "status", "source")} for c in sc.get("checks", [])],
        "notes": sc.get("notes", ""),
    }


def _run_view(summary: Dict[str, Any], kind: str, label: str, has_report: bool = False) -> Dict[str, Any]:
    scenarios = summary["scenarios"]
    executed = [s for s in scenarios if s["result"] not in ("not_run", "skip") or s.get("steps", 0) > 0]
    judged = [s["judge"]["total"] for s in executed if s.get("judge")]
    return {
        "run_id": summary["run_id"],
        "label": label,
        "title": summary.get("title", ""),
        "kind": kind,
        "comparable": kind != "legacy",
        "has_report": has_report,
        "started_at": summary["started_at"],
        "driver_version": summary.get("driver_version", ""),
        "build": str(summary.get("build_sha256", ""))[:8],
        "build_sha256": str(summary.get("build_sha256", "")),
        "git_commit": summary.get("git_commit", ""),
        "suite": summary.get("suite"),
        "host": summary.get("host"),
        "code_gate": summary.get("code_gate"),
        "verdict": summary["verdict"],
        "reasons": summary["reasons"],
        "passed": sum(1 for s in executed if s["result"] == "pass"),
        "total": len(scenarios),
        "judge_avg": round(sum(judged) / len(judged), 2) if judged else None,
        "steps": sum(s["steps"] for s in executed),
        "op_chars": sum(s["op_chars"] for s in executed),
        "disc_chars": sum(s.get("disc_chars", 0) for s in executed),
        "invariants": summary["invariants"],
        "invariant_notes": summary.get("invariant_notes", {}),
        "highlights": summary.get("highlights", []),
        "action_items": summary.get("action_items", []),
        "cells": {s["id"]: _cell(s) for s in scenarios},
        "capabilities": summary.get("capabilities", {}),
    }


def _legacy_summary(result: Dict[str, Any]) -> Dict[str, Any]:
    """Adapter for the five hand-written v1 records; their claims are shown, never trusted."""
    scenarios = []
    for sc in result["scenarios"]:
        scenarios.append({
            "id": sc["id"], "version": sc["version"], "result": sc["result"].lower(),
            "steps": sc["steps_core"], "step_budget": sc.get("step_budget"),
            "op_chars": sc["operational_stdout_chars"],
            "disc_chars": sc.get("discovery_stdout_chars", 0),
            "p50_ms": {"all": sc["p50_ms"]} if sc.get("p50_ms") is not None else {},
            "notes": sc.get("notes", ""),
            "judge": {"total": sc["judge_score"], "by": "self-reported"},
        })
    capabilities = {e["cap_id"]: e["status"] for e in result.get("capability_events", [])
                    if e["status"] in ("fail", "friction")}
    cg = result.get("code_gate") or {}
    return {
        "run_id": result["run_id"],
        "title": result.get("title", ""),
        "started_at": result["date"],
        "driver_version": result.get("driver_version", ""),
        "build_sha256": result["build_sha256"],
        "git_commit": result.get("git_commit", ""),
        "suite": result["suite"],
        "host": result.get("host"),
        "code_gate": {
            "passed": cg.get("unit_tests_passed", 0) == cg.get("unit_tests_total", 0) and cg.get("unit_tests_total", 0) > 0,
            "command": f"swift test ({cg.get('unit_tests_passed', 0)}/{cg.get('unit_tests_total', 0)})",
        } if cg else None,
        "verdict": result["verdict"],
        "reasons": ["v1 ledger record: self-reported, not gate-verified, not comparable"],
        "scenarios": scenarios,
        "invariants": {k: "pass" if v["pass"] else "fail" for k, v in result["invariants"].items()},
        "invariant_notes": {k: v.get("note", "") for k, v in result["invariants"].items() if v.get("note")},
        "highlights": result.get("highlights", []),
        "action_items": result.get("action_items", []),
        "capabilities": capabilities,
    }


def load_run(path: Path, baseline: Optional[Dict[str, Any]]) -> Tuple[Dict[str, Any], List[Dict[str, str]]]:
    diagnostics: List[Dict[str, str]] = []
    has_report = (path / "report.md").is_file() and not (path / "report.md").is_symlink()
    if (path / "summary.json").is_file():
        summary = read_json(path / "summary.json")
        view = _run_view(summary, "native", path.name, has_report=has_report)
        log = path / "events.jsonl"
        if not log.is_file() or hashlib.sha256(log.read_bytes()).hexdigest() != summary.get("events_sha256"):
            diagnostics.append({"level": "error", "source": path.name,
                                "message": "events.jsonl changed after finalize"})
    elif (path / "meta.json").is_file():
        meta = read_json(path / "meta.json")
        events = read_events(path / "events.jsonl")
        view = _run_view(gates.summarize_run(meta, events, baseline), "live", path.name, has_report=has_report)
        view["tail"] = [
            {k: e.get(k) for k in ("ts", "scenario", "cmd", "phase", "exit", "code", "dur_ms", "checks")}
            for e in events if e.get("kind") == "exec"
        ][-TAIL_EVENTS:]
    else:
        result = read_json(path / "result.json")
        view = _run_view(_legacy_summary(result), "legacy", f"Run #{result['run_number']}", has_report=has_report)
    if view["run_id"] != path.name:
        raise EvalError(f"run_id '{view['run_id']}' does not match directory '{path.name}'")
    expected = {"started_at": str, "verdict": str, "reasons": list, "invariants": dict, "capabilities": dict}
    for key, kind in expected.items():
        if not isinstance(view[key], kind):
            raise EvalError(f"field '{key}' must be {kind.__name__}")
    return view, diagnostics


def capability_board(catalog: Dict[str, Any], scenarios: Dict[str, Any],
                     runs: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    board = []
    for cap in catalog["capabilities"]:
        cid = cap["id"]
        status, failures, builds = "clean", [], set()
        latest_status: Optional[str] = None
        latest_run: Optional[Dict[str, str]] = None
        for run in runs:
            observed = run["capabilities"].get(cid)
            if observed is None:
                continue
            if run["kind"] == "native":
                latest_status = observed
                latest_run = {"run_id": run["run_id"], "label": run["label"]}
            if observed in ("fail", "friction"):
                status = "regressed" if status in ("graduated", "regressed") else "mandatory"
                # A failure counts as soon as it is observed, so abandoning a run cannot hide it.
                failures.append({"run_id": run["run_id"], "label": run["label"], "live": run["kind"] == "live"})
                builds = set()
            elif (observed == "pass" and failures and run["kind"] == "native"
                  and run["verdict"] != "ROLLBACK"
                  and (run.get("code_gate") or {}).get("passed") is True):
                # Re-running one binary proves nothing new, so graduation counts distinct verified builds
                # without letting unrelated scenario step-budget HOLDs deadlock a passing capability.
                builds.add(run["build"])
                if len(builds) >= GRADUATION_STREAK:
                    status = "graduated"
        asserted = [c["id"] for sc in scenarios.values() for c in sc["checks"] if cid in c.get("capabilities", [])]
        covering = sorted({c.split(".")[0] for c in asserted}) or cap.get("covered_by", [])
        board.append({
            "id": cid,
            "title": cap.get("title", cid),
            "failure_pattern": cap.get("failure_pattern", ""),
            "status": status,
            "latest_status": latest_status,
            "latest_run": latest_run,
            "failures": failures,
            "streak": len(builds),
            "needed": GRADUATION_STREAK,
            "asserted_by": asserted,
            "scenarios": covering,
        })
    order = {"regressed": 0, "mandatory": 1, "graduated": 2, "clean": 3}
    return sorted(board, key=lambda c: (order[c["status"]], -len(c["failures"]), c["id"]))


class Projector:
    """Builds the full in-memory model; `views` cuts bounded payloads out of it."""

    def __init__(self, eval_dir: Path) -> None:
        self.eval_dir = eval_dir
        self._runs: Dict[str, Tuple[Any, Dict[str, Any], List[Dict[str, str]]]] = {}
        self._scenarios: Dict[str, Any] = {}
        self._capabilities: Dict[str, Any] = {"capabilities": []}

    def signature(self) -> Tuple:
        entries = []
        for pattern in ("scenarios/*.json", *(f"runs/*/{name}" for name in RUN_FILES)):
            for path in self.eval_dir.glob(pattern):
                try:
                    stat = path.lstat()
                except OSError:
                    continue
                entries.append((str(path), stat.st_mtime_ns, stat.st_size))
        return tuple(sorted(entries))

    def _load(self, path: Path, baseline: Optional[Dict[str, Any]],
              diagnostics: List[Dict[str, str]]) -> Optional[Dict[str, Any]]:
        files = [path / name for name in RUN_FILES]
        stamp = tuple((f.name, f.lstat().st_mtime_ns, f.lstat().st_size) for f in files if f.exists())
        key = (stamp, (baseline or {}).get("run_id"))
        cached = self._runs.get(path.name)
        if cached and cached[0] == key:
            view, notes = cached[1], cached[2]
        else:
            try:
                view, notes = load_run(path, baseline)
                self._runs[path.name] = (key, view, notes)
            except Exception as exc:
                message = str(exc) if isinstance(exc, EvalError) else f"{type(exc).__name__}: {exc}"
                if not cached:
                    diagnostics.append({"level": "error", "source": path.name,
                                        "message": f"quarantined: {message}"})
                    return None
                view, notes = {**cached[1], "stale": True}, cached[2]
                diagnostics.append({"level": "warning", "source": path.name,
                                    "message": f"showing last good copy: {message}"})
        diagnostics.extend(notes)
        return view

    def build(self) -> Dict[str, Any]:
        diagnostics: List[Dict[str, str]] = []
        try:
            scenarios, capabilities = load_scenarios(self.eval_dir), load_capabilities(self.eval_dir)
            self._scenarios, self._capabilities = scenarios, capabilities
        except Exception as exc:
            diagnostics.append({"level": "error", "source": "scenarios",
                                "message": f"catalog invalid, showing last good copy: {exc}"})

        runs_dir = self.eval_dir / "runs"
        paths = [p for p in (sorted(runs_dir.iterdir()) if runs_dir.is_dir() else [])
                 if p.is_dir() and not p.is_symlink() and not p.name.startswith(".")]
        # Only unfinished runs are judged against the baseline, so finished ones load (and cache) first.
        unfinished = [p for p in paths if (p / "meta.json").is_file() and not (p / "summary.json").is_file()]
        pending = set(unfinished)
        runs = [v for v in (self._load(p, None, diagnostics) for p in paths if p not in pending) if v]
        ships = [r for r in runs if r["kind"] == "native" and r["verdict"] == "SHIP"]
        baseline_id = max(ships, key=lambda r: r["started_at"])["run_id"] if ships else None
        baseline = None
        if baseline_id and unfinished:
            try:
                baseline = read_json(runs_dir / baseline_id / "summary.json")
            except EvalError as exc:
                diagnostics.append({"level": "warning", "source": baseline_id, "message": str(exc)})
        runs += [v for v in (self._load(p, baseline, diagnostics) for p in unfinished) if v]
        present = {p.name for p in paths}
        self._runs = {k: v for k, v in self._runs.items() if k in present}

        # Legacy records predate every native run.
        runs.sort(key=lambda r: (r["kind"] != "legacy", r["started_at"], r["run_id"]))
        next_num = 1
        numbered: List[Dict[str, Any]] = []
        for r in runs:
            explicit = None
            if r["label"].startswith("Run #"):
                try:
                    explicit = int(r["label"].split("#", 1)[1])
                except ValueError:
                    explicit = None
            if explicit is None:
                m = re.search(r"-run-(\d+)$", r["run_id"])
                if m:
                    explicit = int(m.group(1))
            num = explicit if explicit is not None else next_num
            next_num = max(next_num, num + 1)
            numbered.append({**r, "label": f"Run #{num}", "run_number": num})
        runs = numbered
        return {
            "scenarios": [
                {k: sc[k] for k in ("id", "title", "suite", "tier", "version", "status")}
                for sc in self._scenarios.values()
            ],
            "scenario_specs": {
                sid: {**sc, "hash": scenario_hash(sc)}
                for sid, sc in self._scenarios.items()
            },
            "runs": runs,
            "capabilities": capability_board(self._capabilities, self._scenarios, runs),
            "baseline": baseline_id,
            "diagnostics": diagnostics,
        }
