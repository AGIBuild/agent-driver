"""Writes evidence. Everything under runs/<id>/ is append-only; nothing is rewritten."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from fnmatch import fnmatchcase
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from . import fixtures, gates, graders
from .catalog import load_capabilities, load_scenarios, scenario_hash
from .projection import latest_baseline
from .store import REPO_ROOT, EvalError, append_event, read_events, read_json, scratch_runs_dir, write_json_once

SENSITIVE_FLAGS = ("--text", "--value", "--steps-json")
FOCUS_CHANGING = {"window.focus", "window.raise", "app.activate", "app.launch", "app.quit"}
CODE_GATE_COMMAND = ["swift", "test", "-Xswiftc", "-warnings-as-errors"]
MAX_TRACE_STDOUT_CHARS = 12000
MAX_TRACE_STDERR_CHARS = 2000
WAIT_UNTIL_ALIASES = {
    "ax_changed": "ax_change",
    "text_appears": "text",
    "file_changed": "file_change",
}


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
    if Path(run_id).name != run_id:
        raise EvalError(f"unknown run '{run_id}'")
    path = eval_dir / "runs" / run_id
    if (path / "meta.json").is_file():
        return path
    if run_id.startswith("scratch-"):
        scratch_path = scratch_runs_dir() / run_id
        if (scratch_path / "meta.json").is_file():
            return scratch_path
    raise EvalError(f"unknown run '{run_id}'")


def list_scratch_runs() -> List[Dict[str, Any]]:
    root = scratch_runs_dir()
    if not root.is_dir():
        return []
    out: List[Dict[str, Any]] = []
    for entry in sorted(root.iterdir()):
        if not entry.is_dir() or entry.is_symlink() or not (entry / "meta.json").is_file():
            continue
        try:
            meta = read_json(entry / "meta.json")
            summary = read_json(entry / "summary.json") if (entry / "summary.json").is_file() else None
        except EvalError:
            continue
        out.append({
            "run_id": meta.get("run_id", entry.name),
            "started_at": meta.get("started_at"),
            "suite": meta.get("suite"),
            "scenarios": [s["id"] for s in meta.get("scenarios", [])],
            "finalized": summary is not None,
            "verdict": summary.get("verdict") if summary else "LIVE",
            "reasons": summary.get("reasons", []) if summary else [],
            "path": str(entry),
        })
    return out


def clean_scratch_runs() -> Dict[str, Any]:
    root = scratch_runs_dir()
    removed: List[str] = []
    if root.is_dir():
        for entry in sorted(root.iterdir()):
            if entry.is_dir() and not entry.is_symlink() and entry.name.startswith("scratch-"):
                shutil.rmtree(entry, ignore_errors=True)
                removed.append(entry.name)
    return {"ok": True, "removed": removed, "scratch_dir": str(root)}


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


def _next_run_number(eval_dir: Path) -> int:
    runs_dir = eval_dir / "runs"
    if not runs_dir.is_dir():
        return 1
    highest = 0
    for entry in runs_dir.iterdir():
        if not entry.is_dir() or entry.name.startswith("."):
            continue
        match = re.search(r"-run-(\d+)$", entry.name)
        if match:
            highest = max(highest, int(match.group(1)))
    return highest + 1


def init_run(eval_dir: Path, suite: str, only: Optional[List[str]] = None, scratch: bool = False) -> Dict[str, Any]:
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
    if scratch:
        stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        run_id = f"scratch-{stamp}-{uuid.uuid4().hex[:6]}"
        target_runs_dir = scratch_runs_dir()
    else:
        date_str = dt.datetime.now().strftime("%Y-%m-%d")
        run_num = _next_run_number(eval_dir)
        run_id = f"{date_str}-run-{run_num:03d}"
        target_runs_dir = eval_dir / "runs"

    scenarios = []
    for sid in selected:
        sc = active[sid]
        checks = [c for c in sc["checks"] if c.get("when", {}).get("vision_ready", vision) == vision]
        scenarios.append({
            "id": sid, "version": sc["version"], "hash": scenario_hash(sc), "title": sc["title"],
            "tier": sc["tier"], "step_budget": sc["step_budget"],
            "stdout_budget_chars": sc["stdout_budget_chars"], "checks": checks,
        })
    dirty = bool(_git("status", "--porcelain", "--", "Sources", "Package.swift", "schemas"))
    meta: Dict[str, Any] = {
        "schema": "eval-run/1",
        "run_id": run_id,
        "suite": "targeted" if only else suite,
        "started_at": now(),
        "build_sha256": build,
        "driver_version": str(doctor.get("driver_version") or "unknown"),
        "git_commit": _git("rev-parse", "--short", "HEAD") or "unknown",
        "git_dirty": dirty,
        "host": {"os": sys.platform, "arch": os.uname().machine, "vision_ready": vision},
        "required_smoke": required,
        "scenarios": scenarios,
    }
    if dirty and not scratch and eval_dir.resolve() == (REPO_ROOT / "docs" / "eval").resolve():
        # Non-destructive reproducible snapshot of dirty working tree (never modifies working tree or stash list).
        snap_sha = _git("stash", "create", f"eval-{run_id}")
        if snap_sha:
            ref_name = f"refs/eval/{run_id}"
            _git("update-ref", ref_name, snap_sha)
            meta["git_snapshot_sha"] = snap_sha[:12]
            meta["git_snapshot_ref"] = ref_name
        untracked = [p for p in _git("ls-files", "--others", "--exclude-standard").splitlines() if p]
        if untracked:
            meta["untracked_files"] = untracked[:50]
    if scratch:
        meta["ephemeral"] = True
    write_json_once(target_runs_dir / run_id / "meta.json", meta)
    return meta


# ---------------------------------------------------------------------------
# Scenario session state. Lives outside the repository: it holds typed text and
# a clipboard digest, neither of which may be committed.
# ---------------------------------------------------------------------------

def state_dir(run_id: str, sid: str) -> Path:
    return Path(tempfile.gettempdir()) / "adeval-state" / run_id / sid


def active_pointer_path() -> Path:
    return Path(tempfile.gettempdir()) / "adeval-state" / "active.json"


def load_active_session(eval_dir: Path) -> Tuple[str, str]:
    ptr = active_pointer_path()
    if not ptr.is_file():
        raise EvalError("no active scenario session; run 'evaluator.py begin --run <R> --scenario <S>' first")
    data = read_json(ptr)
    if Path(str(data.get("eval_dir", ""))).resolve() != eval_dir.resolve():
        raise EvalError(
            f"active session belongs to '{data.get('eval_dir')}', not '{eval_dir}'; pass --run and --scenario explicitly"
        )
    run_id, sid = str(data.get("run_id") or ""), str(data.get("scenario") or "")
    if not run_id or not sid:
        raise EvalError("active session pointer is malformed; re-run 'evaluator.py begin'")
    return run_id, sid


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


def _daemon_status() -> Dict[str, Any]:
    return _driver_json("daemon", "status")


def _textedit_windows() -> Optional[List[int]]:
    # Guard with `daemon status` (autoStart: false) so checking residue after S7 never respawns a stopped daemon.
    if not _daemon_status().get("ok"):
        return None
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
    log_path = _daemon_status().get("log_path") or _driver_json("doctor").get("log_path")
    log = Path(log_path) if log_path else None
    state = {
        "textedit": _textedit_windows(),
        "log_path": log_path,
        "log_offset": log.stat().st_size if log and log.exists() else 0,
        "temp": _temp_artifacts(),
    }
    (session / "state.json").write_text(json.dumps(state), encoding="utf-8")
    ptr = active_pointer_path()
    ptr.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    ptr.write_text(json.dumps({"eval_dir": str(eval_dir.resolve()), "run_id": run_id, "scenario": sid}), encoding="utf-8")
    os.chmod(ptr, 0o600)
    append_event(path / "events.jsonl", {"kind": "begin", "scenario": sid, "ts": now()})


def end(eval_dir: Path, run_id: str, sid: str, fixture_report: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    path, meta = _open_run(eval_dir, run_id)
    frozen = _frozen(meta, sid)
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

    # Run deterministic machine graders BEFORE any extra driver calls (critical for S7 clean-state).
    capture_stats = read_events(session / "capture_stats.jsonl") if (session / "capture_stats.jsonl").is_file() else []
    s5_reads = read_events(session / "s5_reads.jsonl") if (session / "s5_reads.jsonl").is_file() else []
    traces = read_trace(eval_dir, run_id, sid)
    grader_ctx: Dict[str, Any] = {
        "before": before,
        "traces": traces,
        "capture_stats": capture_stats,
        "s5_reads": s5_reads,
        "fixture_report": fixture_report or {},
        "driver_json": _driver_json,
    }
    grader_checks, grader_evidence = graders.evaluate_graders(frozen.get("checks", []), grader_ctx)

    # Always check temp artifact residue even when the daemon is stopped (e.g. S7).
    leftover_files = sorted(set(_temp_artifacts()) - set(before.get("temp") or []))
    leftovers: Dict[str, Any] = {}
    residue: bool = not leftover_files
    if leftover_files:
        leftovers["temp_files"] = leftover_files

    if fixture_report and "canary_ok" in fixture_report:
        if not fixture_report["canary_ok"]:
            residue = False
            leftovers["canary_violated"] = fixture_report.get("canary_reason") or "canary document was modified or closed"

    textedit = _textedit_windows()
    if before.get("textedit") is not None and textedit is not None:
        leftover_windows = sorted(set(textedit) - set(before["textedit"]))
        if leftover_windows:
            residue = False
            leftovers["textedit_windows"] = leftover_windows
        # When no canary fixture owns pre-existing window verification, keep symmetric check.
        if not (fixture_report and "canary_ok" in fixture_report):
            destroyed_windows = sorted(set(before["textedit"]) - set(textedit))
            if destroyed_windows:
                residue = False
                leftovers["destroyed_textedit_windows"] = destroyed_windows

    invariants: Dict[str, Any] = {"INV-3": log_clean, "INV-6": residue}
    event: Dict[str, Any] = {"kind": "end", "scenario": sid, "ts": now(), "invariants": invariants}
    if grader_checks:
        event["checks"] = grader_checks
        event["grader_evidence"] = grader_evidence
    if leftovers:
        event["leftovers"] = leftovers
    append_event(path / "events.jsonl", event)
    shutil.rmtree(session, ignore_errors=True)
    ptr = active_pointer_path()
    if ptr.is_file():
        try:
            cur = read_json(ptr)
            if cur.get("run_id") == run_id and cur.get("scenario") == sid:
                ptr.unlink(missing_ok=True)
        except (EvalError, OSError):
            pass
    out: Dict[str, Any] = {**invariants}
    if grader_checks:
        out["grader_checks"] = {cid: {"pass": grader_checks[cid], "evidence": grader_evidence.get(cid, "")} for cid in grader_checks}
    if leftovers:
        out["leftovers"] = leftovers
    return out


def close_scenario(eval_dir: Path, run_id: str, sid: str) -> Dict[str, Any]:
    """One-step scenario closer: verify+stop fixture -> end (graders + invariants) -> report pending manual/judge items."""
    _, meta = _open_run(eval_dir, run_id)
    frozen = _frozen(meta, sid)
    fixture_report = fixtures.verify_and_stop_fixture(sid)
    end_res = end(eval_dir, run_id, sid, fixture_report=fixture_report)
    pending_manual = [c["id"] for c in frozen.get("checks", []) if c.get("manual")]
    return {
        "scenario": sid,
        "fixture": fixture_report,
        "end": end_res,
        "pending_manual_checks": pending_manual,
        "needs_judge": True,
    }


def command_kind(argv: List[str]) -> str:
    if not argv or "--help" in argv or "-h" in argv or argv[0] in ("help", "schema", "--version"):
        return "discovery"

    def option(name: str) -> Optional[str]:
        for i, arg in enumerate(argv):
            if arg == name and i + 1 < len(argv):
                return argv[i + 1]
            if arg.startswith(name + "="):
                return arg.split("=", 1)[1]
        return None

    def has_opt(name: str) -> bool:
        return option(name) is not None or name in argv

    head = argv[0]
    sub = argv[1] if len(argv) > 1 and not argv[1].startswith("-") else "?"
    if head == "act":
        op = option("--op") or ("set_value" if (has_opt("--value") or has_opt("--value-file")) else "press")
        return f"act.{op}"
    if head == "input":
        op = option("--op")
        if not op:
            if has_opt("--path-json"):
                op = "draw_path"
            elif has_opt("--keys"):
                op = "hotkey"
            elif has_opt("--x") and has_opt("--y"):
                op = "drag_xy" if (has_opt("--dx") or has_opt("--dy")) else "click_xy"
            elif has_opt("--text") or has_opt("--value") or has_opt("--value-file"):
                op = "type"
            else:
                op = "?"
        return f"input.{op}"
    if head in ("window", "app"):
        return f"{head}.{option('--op') or '?'}"
    if head == "wait":
        raw_until = option("--until")
        if not raw_until:
            if has_opt("--watch-file"):
                raw_until = "file_change"
            elif has_opt("--text"):
                raw_until = "text"
            elif has_opt("--idle-ms"):
                raw_until = "human_idle"
            else:
                raw_until = "ax_change"
        return f"wait.{WAIT_UNTIL_ALIASES.get(raw_until, raw_until)}"
    if head in ("daemon", "vision"):
        return f"{head}.{sub}"
    if head == "adapter":
        if sub == "list":
            return "adapter.list"
        name = option("--name")
        if not name and len(argv) > 2 and not argv[2].startswith("-"):
            name = argv[2]
        return f"adapter.{name or '?'}"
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
    focus_kept = None if (teardown or kind in FOCUS_CHANGING) else _same(front, _front_app())
    clipboard_kept = _same(clipboard, _clipboard_digest())
    sys.stdout.buffer.write(proc.stdout)
    sys.stderr.buffer.write(proc.stderr)
    sys.stdout.flush()

    text = proc.stdout.decode("utf-8", errors="replace")
    err_text = proc.stderr.decode("utf-8", errors="replace")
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

    # Independent kernel os.stat evidence for vision.capture (`path`) or vision.ocr --keep-image (`capture_path`)
    # before the executor deletes temporary capture files.
    if not teardown and proc.returncode == 0 and kind in ("vision.capture", "vision.ocr"):
        cap_raw = payload.get("path") if kind == "vision.capture" else payload.get("capture_path")
        if isinstance(cap_raw, str) and cap_raw:
            cap_path = Path(cap_raw)
            try:
                st = os.stat(cap_path)
                append_event(session / "capture_stats.jsonl", {
                    "path": str(cap_path), "mode": f"{st.st_mode & 0o777:04o}", "size": st.st_size,
                }, mode=0o600)
            except OSError:
                pass

    # Independent single-write count on raw unredacted TextEdit text area (stores ONLY integer count, zero plaintext).
    all_secrets = [e["text"] for e in read_events(session / "typed.jsonl") if len(e.get("text", "")) >= 4]
    if not teardown and proc.returncode == 0 and all_secrets and kind in ("snapshot", "act.read", "input.type"):
        needle = all_secrets[-1].lower()
        body_text: Optional[str] = None
        if kind == "act.read" and isinstance(payload.get("value"), str):
            body_text = payload["value"]
        elif isinstance(payload.get("tree"), str):
            for line in payload["tree"].splitlines():
                m = re.search(r"@e\d+\s+ta\b.*?val=\"([^\"]*)\"", line)
                if m:
                    body_text = m.group(1)
                    break
        if body_text is not None:
            append_event(session / "s5_reads.jsonl", {
                "cmd": kind, "occurrences": body_text.lower().count(needle),
            }, mode=0o600)

    # Persist a gitignored, secret-redacted local trace so independent Judges audit raw command stdout
    # instead of trusting an Executor subagent's prose summary.
    def _sanitize(raw: str, limit: int) -> str:
        clean = raw
        for sec in all_secrets:
            clean = clean.replace(sec, f"<redacted:{len(sec)}>")
        return clean if len(clean) <= limit else clean[:limit] + f"…[+{len(clean) - limit} chars]"

    phase = "teardown" if teardown else "discovery" if kind == "discovery" else "op"
    append_event(path / "trace.local.jsonl", {
        "ts": now(), "scenario": sid, "phase": phase, "cmd": kind, "argv": safe_argv,
        "exit": proc.returncode, "dur_ms": duration,
        "stdout": _sanitize(text, MAX_TRACE_STDOUT_CHARS),
        "stderr": _sanitize(err_text, MAX_TRACE_STDERR_CHARS) if err_text else "",
    }, mode=0o600)

    observed = {**payload, "_exit": proc.returncode, "_stdout_chars": len(text), "_dur_ms": duration,
                "_stdout_text": text}
    results = {}
    if not teardown:
        for check in frozen["checks"]:
            match = check.get("match")
            if not match:
                continue
            cmd_spec = match["cmd"]
            cmd_pats = cmd_spec if isinstance(cmd_spec, list) else [cmd_spec]
            if any(fnmatchcase(kind, pat) for pat in cmd_pats) and all(a in argv for a in match.get("argv_has", [])):
                results[check["id"]] = expectation_met(check["expect"], observed)

    append_event(path / "events.jsonl", {
        "kind": "exec", "scenario": sid, "ts": now(), "cmd": kind, "argv": safe_argv,
        "phase": phase,
        "exit": proc.returncode, "ok": payload.get("ok"), "code": payload.get("code"),
        "dur_ms": duration, "stdout_chars": len(text), "json": pure, "checks": results,
        "invariants": {"INV-1": clipboard_kept, "INV-2": focus_kept},
    })
    return proc.returncode


def read_trace(eval_dir: Path, run_id: str, sid: Optional[str] = None) -> List[Dict[str, Any]]:
    path = run_dir(eval_dir, run_id)
    trace_file = path / "trace.local.jsonl"
    if not trace_file.is_file():
        return []
    entries = read_events(trace_file)
    return [e for e in entries if e.get("scenario") == sid] if sid else entries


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


def finalize(eval_dir: Path, run_id: str, require_complete: bool = False) -> Dict[str, Any]:
    path, meta = _open_run(eval_dir, run_id)
    events = read_events(path / "events.jsonl")
    if not any(e.get("kind") == "exec" for e in events):
        raise EvalError("nothing was executed; refusing to finalize an empty run")
    summary = gates.summarize_run(meta, events, latest_baseline(eval_dir))
    if require_complete:
        missing: List[str] = []
        started = {e.get("scenario") for e in events if e.get("kind") in ("begin", "exec")}
        ended = {e.get("scenario") for e in events if e.get("kind") == "end"}
        for sc in summary["scenarios"]:
            sid = sc["id"]
            if sid not in started:
                continue
            if sid not in ended:
                missing.append(f"{sid}: missing 'end'")
            for chk in sc.get("checks", []):
                if chk.get("source") == "manual" and chk.get("status") == "not_run":
                    missing.append(f"{sid}: missing manual check '{chk['id']}'")
            if not sc.get("judge"):
                missing.append(f"{sid}: missing 'judge'")
        if missing:
            raise EvalError(
                "refusing to freeze incomplete run (pass --allow-incomplete to override): " + "; ".join(missing)
            )
    summary["finalized_at"] = now()
    summary["events_sha256"] = hashlib.sha256((path / "events.jsonl").read_bytes()).hexdigest()
    write_json_once(path / "summary.json", summary)
    return summary
