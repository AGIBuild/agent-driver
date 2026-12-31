"""Writes evidence. Everything under runs/<id>/ is append-only; nothing is rewritten."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from fnmatch import fnmatchcase
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from . import gates
from .catalog import load_capabilities, load_scenarios, scenario_hash
from .projection import latest_baseline
from .store import REPO_ROOT, EvalError, append_event, read_events, read_json, write_json_once

SENSITIVE_FLAGS = ("--text", "--value")
FOCUS_CHANGING = {"window.focus", "window.raise", "app.activate", "app.launch"}
CODE_GATE_COMMAND = ["swift", "test", "-Xswiftc", "-warnings-as-errors"]


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


def driver_bin() -> str:
    return os.environ.get("AGENT_DRIVER_BIN", "agent-driver")


def _driver_json(*args: str) -> Dict[str, Any]:
    try:
        proc = subprocess.run([driver_bin(), *args], capture_output=True, text=True, timeout=30)
        data = json.loads(proc.stdout)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return {}


def _git(*args: str) -> str:
    proc = subprocess.run(["git", *args], cwd=REPO_ROOT, capture_output=True, text=True)
    return proc.stdout.strip() if proc.returncode == 0 else ""


def run_dir(eval_dir: Path, run_id: str) -> Path:
    path = eval_dir / "runs" / run_id
    if Path(run_id).name != run_id or not (path / "meta.json").is_file():
        raise EvalError(f"unknown run '{run_id}'")
    return path


def _open_run(eval_dir: Path, run_id: str) -> Tuple[Path, Dict[str, Any]]:
    path = run_dir(eval_dir, run_id)
    if (path / "summary.json").exists():
        raise EvalError(f"run '{run_id}' is finalized and immutable; start a new run")
    return path, read_json(path / "meta.json")


def _frozen(meta: Dict[str, Any], sid: str) -> Dict[str, Any]:
    for sc in meta["scenarios"]:
        if sc["id"] == sid:
            return sc
    raise EvalError(f"scenario '{sid}' is not part of run '{meta['run_id']}'")


def init_run(eval_dir: Path, suite: str, only: Optional[List[str]] = None) -> Dict[str, Any]:
    catalog = load_scenarios(eval_dir)
    active = {sid: sc for sid, sc in catalog.items() if sc["status"] == "active"}
    required = [sid for sid, sc in active.items() if sc["suite"] == "smoke"]
    if only:
        unknown = sorted(set(only) - set(active))
        if unknown:
            raise EvalError(f"unknown or inactive scenarios: {', '.join(unknown)}")
        selected = [sid for sid in active if sid in only]
    else:
        selected = [sid for sid, sc in active.items() if suite == "all" or sc["suite"] == suite]
    if not selected:
        raise EvalError(f"no active scenarios selected for suite '{suite}'")

    doctor = _driver_json("doctor")
    build = str(doctor.get("build_sha256") or "unknown")
    vision = bool(doctor.get("vision_ready", False))
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    run_id = f"{stamp}-{build[:8]}"

    scenarios = []
    for sid in selected:
        sc = active[sid]
        checks = [c for c in sc["checks"] if c.get("when", {}).get("vision_ready", vision) == vision]
        scenarios.append({
            "id": sid, "version": sc["version"], "hash": scenario_hash(sc), "title": sc["title"],
            "tier": sc["tier"], "step_budget": sc["step_budget"],
            "stdout_budget_chars": sc["stdout_budget_chars"], "checks": checks,
        })
    meta = {
        "schema": "eval-run/1",
        "run_id": run_id,
        "suite": "targeted" if only else suite,
        "started_at": now(),
        "build_sha256": build,
        "driver_version": str(doctor.get("driver_version") or "unknown"),
        "git_commit": _git("rev-parse", "--short", "HEAD") or "unknown",
        "git_dirty": bool(_git("status", "--porcelain", "--", "Sources", "Package.swift", "schemas")),
        "host": {"os": sys.platform, "arch": os.uname().machine, "vision_ready": vision},
        "required_smoke": required,
        "scenarios": scenarios,
    }
    write_json_once(eval_dir / "runs" / run_id / "meta.json", meta)
    return meta


# ---------------------------------------------------------------------------
# Scenario session state. Lives outside the repository: it holds typed text and
# a clipboard digest, neither of which may be committed.
# ---------------------------------------------------------------------------

def state_dir(run_id: str, sid: str) -> Path:
    return Path(tempfile.gettempdir()) / "adeval-state" / run_id / sid


def _clipboard_digest() -> Optional[str]:
    try:
        return hashlib.sha256(subprocess.check_output(["pbpaste"], timeout=10)).hexdigest()
    except (OSError, subprocess.SubprocessError):
        return None


def _front_app() -> Optional[str]:
    # lsappinfo does not go through the daemon, so it cannot disturb daemon-lifecycle scenarios.
    try:
        return subprocess.check_output(["lsappinfo", "front"], text=True, timeout=10).strip() or None
    except (OSError, subprocess.SubprocessError):
        return None


def _same(before: Any, after: Any) -> Optional[bool]:
    return None if before is None or after is None else before == after


def _textedit_windows() -> Optional[List[int]]:
    windows = _driver_json("windows").get("windows")
    if not isinstance(windows, list):
        return None
    return sorted(w.get("window_id") for w in windows if w.get("app") == "TextEdit")


def _temp_artifacts() -> List[str]:
    return sorted(str(p) for p in Path("/tmp").glob("agent-driver-eval-*"))


def begin(eval_dir: Path, run_id: str, sid: str) -> None:
    path, meta = _open_run(eval_dir, run_id)
    _frozen(meta, sid)
    if any(e.get("scenario") == sid for e in read_events(path / "events.jsonl")):
        raise EvalError(f"{sid} already has evidence in this run; retries need a new run")
    session = state_dir(run_id, sid)
    session.mkdir(parents=True, mode=0o700, exist_ok=True)
    log_path = _driver_json("doctor").get("log_path")
    log = Path(log_path) if log_path else None
    state = {
        "textedit": _textedit_windows(),
        "log_path": log_path,
        "log_offset": log.stat().st_size if log and log.exists() else 0,
        "temp": _temp_artifacts(),
    }
    (session / "state.json").write_text(json.dumps(state), encoding="utf-8")
    append_event(path / "events.jsonl", {"kind": "begin", "scenario": sid, "ts": now()})


def end(eval_dir: Path, run_id: str, sid: str) -> Dict[str, Optional[bool]]:
    path, _ = _open_run(eval_dir, run_id)
    session = state_dir(run_id, sid)
    if not (session / "state.json").is_file():
        raise EvalError(f"{sid} was not begun in this run")
    before = read_json(session / "state.json")

    typed = [e["text"] for e in read_events(session / "typed.jsonl") if len(e.get("text", "")) >= 4]
    log_clean: Optional[bool] = None
    log = Path(before["log_path"]) if before.get("log_path") else None
    if log and log.exists() and typed:
        with log.open("rb") as handle:
            # A shrunken log was rotated; scan all of it.
            handle.seek(before["log_offset"] if log.stat().st_size >= before["log_offset"] else 0)
            fresh = handle.read().decode("utf-8", errors="replace")
        log_clean = not any(text in fresh for text in typed)

    residue: Optional[bool] = None
    textedit = _textedit_windows()
    if before.get("textedit") is not None and textedit is not None:
        leftover_windows = set(textedit) - set(before["textedit"])
        leftover_files = set(_temp_artifacts()) - set(before["temp"])
        residue = not leftover_windows and not leftover_files

    invariants = {"INV-3": log_clean, "INV-6": residue}
    append_event(path / "events.jsonl", {
        "kind": "end", "scenario": sid, "ts": now(), "invariants": invariants,
    })
    shutil.rmtree(session, ignore_errors=True)
    return invariants


def command_kind(argv: List[str]) -> str:
    if not argv or "--help" in argv or "-h" in argv or argv[0] in ("help", "schema", "--version"):
        return "discovery"

    def option(name: str) -> str:
        for i, arg in enumerate(argv):
            if arg == name and i + 1 < len(argv):
                return argv[i + 1]
            if arg.startswith(name + "="):
                return arg.split("=", 1)[1]
        return "?"

    head = argv[0]
    sub = argv[1] if len(argv) > 1 and not argv[1].startswith("-") else "?"
    if head in ("input", "act", "window", "app"):
        return f"{head}.{option('--op')}"
    if head == "wait":
        return f"wait.{option('--until')}"
    if head in ("daemon", "vision"):
        return f"{head}.{sub}"
    if head == "adapter":
        return "adapter.list" if sub == "list" else f"adapter.{option('--name')}"
    return head


def redact(argv: List[str]) -> Tuple[List[str], List[str]]:
    safe: List[str] = []
    secrets: List[str] = []
    hide_next = False
    for arg in argv:
        flag, eq, value = arg.partition("=")
        if hide_next:
            secrets.append(arg)
            safe.append(f"<redacted:{len(arg)}>")
            hide_next = False
        elif eq and flag in SENSITIVE_FLAGS:
            secrets.append(value)
            safe.append(f"{flag}=<redacted:{len(value)}>")
        else:
            safe.append(arg)
            hide_next = arg in SENSITIVE_FLAGS
    return safe, secrets


def _lookup(data: Any, dotted: str) -> Tuple[bool, Any]:
    for part in dotted.split("."):
        if not isinstance(data, dict) or part not in data:
            return False, None
        data = data[part]
    return True, data


def expectation_met(expect: Dict[str, Any], payload: Dict[str, Any]) -> bool:
    for path, wanted in expect.items():
        found, actual = _lookup(payload, path)
        if not isinstance(wanted, dict):
            if not found or actual != wanted or type(actual) is bool and type(wanted) is not bool:
                return False
            continue
        for op, arg in wanted.items():
            if op == "$exists":
                ok = found == arg
            elif not found:
                ok = False
            elif op == "$eq_field":
                ok = _lookup(payload, arg) == (True, actual)
            elif op == "$contains":
                ok = isinstance(actual, (str, list)) and arg in actual
            elif op == "$in":
                ok = actual in arg
            else:
                numeric = isinstance(actual, (int, float)) and not isinstance(actual, bool)
                ok = numeric and {"$lt": actual < arg, "$lte": actual <= arg, "$gte": actual >= arg}[op]
            if not ok:
                return False
    return True


def exec_command(eval_dir: Path, run_id: str, sid: str, argv: List[str], teardown: bool = False) -> int:
    path, meta = _open_run(eval_dir, run_id)
    frozen = _frozen(meta, sid)
    session = state_dir(run_id, sid)
    # `end` removes the session, so evidence cannot be added after the invariants were checked.
    if not (session / "state.json").is_file():
        raise EvalError(f"{sid} is not open; run `begin` first (ended scenarios cannot be reopened)")

    kind = command_kind(argv)
    # Compared around each call, so the user's own actions between calls are not blamed on the tool.
    front, clipboard = _front_app(), _clipboard_digest()
    started = time.monotonic()
    proc = subprocess.run([driver_bin(), *argv], capture_output=True)
    duration = round((time.monotonic() - started) * 1000, 1)
    focus_kept = None if kind in FOCUS_CHANGING else _same(front, _front_app())
    clipboard_kept = _same(clipboard, _clipboard_digest())
    sys.stdout.buffer.write(proc.stdout)
    sys.stderr.buffer.write(proc.stderr)
    sys.stdout.flush()

    text = proc.stdout.decode("utf-8", errors="replace")
    try:
        payload = json.loads(text)
        pure = isinstance(payload, dict)
    except ValueError:
        payload, pure = {}, False
    if not isinstance(payload, dict):
        payload = {}

    safe_argv, secrets = redact(argv)
    for secret in secrets:
        append_event(session / "typed.jsonl", {"text": secret}, mode=0o600)

    observed = {**payload, "_exit": proc.returncode, "_stdout_chars": len(text), "_dur_ms": duration,
                "_stdout_text": text}
    results = {}
    if not teardown:
        for check in frozen["checks"]:
            match = check.get("match")
            if match and fnmatchcase(kind, match["cmd"]) and all(a in argv for a in match.get("argv_has", [])):
                results[check["id"]] = expectation_met(check["expect"], observed)

    append_event(path / "events.jsonl", {
        "kind": "exec", "scenario": sid, "ts": now(), "cmd": kind, "argv": safe_argv,
        "phase": "teardown" if teardown else "discovery" if kind == "discovery" else "op",
        "exit": proc.returncode, "ok": payload.get("ok"), "code": payload.get("code"),
        "dur_ms": duration, "stdout_chars": len(text), "json": pure, "checks": results,
        "invariants": {"INV-1": clipboard_kept, "INV-2": focus_kept},
    })
    return proc.returncode


def record_check(eval_dir: Path, run_id: str, check_id: str, passed: bool, evidence: str) -> None:
    path, meta = _open_run(eval_dir, run_id)
    sid = check_id.split(".", 1)[0]
    check = next((c for c in _frozen(meta, sid)["checks"] if c["id"] == check_id), None)
    if not check:
        raise EvalError(f"unknown check '{check_id}'")
    if not check.get("manual"):
        raise EvalError(f"'{check_id}' is machine-graded and cannot be overridden")
    if not evidence.strip():
        raise EvalError("manual checks require --evidence")
    append_event(path / "events.jsonl", {
        "kind": "check", "scenario": sid, "ts": now(), "check": check_id, "pass": passed, "evidence": evidence,
    })


def record_judge(eval_dir: Path, run_id: str, sid: str, by: str, scores: List[int]) -> None:
    path, meta = _open_run(eval_dir, run_id)
    _frozen(meta, sid)
    if len(scores) != len(gates.JUDGE_DIMENSIONS) or any(s not in (0, 1, 2) for s in scores):
        raise EvalError(f"--scores needs {len(gates.JUDGE_DIMENSIONS)} values in 0..2")
    append_event(path / "events.jsonl", {
        "kind": "judge", "scenario": sid, "ts": now(), "by": by,
        "scores": dict(zip(gates.JUDGE_DIMENSIONS, scores)),
    })


def record_friction(eval_dir: Path, run_id: str, cap: str, note: str) -> None:
    path, _ = _open_run(eval_dir, run_id)
    if cap not in {c["id"] for c in load_capabilities(eval_dir)["capabilities"]}:
        raise EvalError(f"unknown capability '{cap}'")
    append_event(path / "events.jsonl", {"kind": "friction", "ts": now(), "cap": cap, "note": note})


def record_code_gate(eval_dir: Path, run_id: str, command: Optional[List[str]] = None) -> bool:
    path, _ = _open_run(eval_dir, run_id)
    command = command or CODE_GATE_COMMAND
    proc = subprocess.run(command, cwd=REPO_ROOT)
    append_event(path / "events.jsonl", {
        "kind": "codegate", "ts": now(), "passed": proc.returncode == 0, "command": " ".join(command),
    })
    return proc.returncode == 0


def finalize(eval_dir: Path, run_id: str) -> Dict[str, Any]:
    path, meta = _open_run(eval_dir, run_id)
    events = read_events(path / "events.jsonl")
    if not any(e.get("kind") == "exec" for e in events):
        raise EvalError("nothing was executed; refusing to finalize an empty run")
    summary = gates.summarize_run(meta, events, latest_baseline(eval_dir))
    summary["finalized_at"] = now()
    summary["events_sha256"] = hashlib.sha256((path / "events.jsonl").read_bytes()).hexdigest()
    write_json_once(path / "summary.json", summary)
    return summary
