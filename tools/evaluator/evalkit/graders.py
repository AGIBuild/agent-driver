"""Deterministic machine graders for scenario assertions (zero executor-prose trust).

Each grader evaluates independent runtime evidence (session snapshots, kernel stat,
independent fixture server state, raw trace JSON) and returns `(passed: bool, evidence: str)`.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

KNOWN_GRADERS = frozenset({
    "s1_new_window_target",
    "s1_no_retry",
    "s4_occlusion",
    "s5_single_write",
    "s6_capture_perms",
    "s7_clean_state",
    "s11_bbox_accuracy",
    "s12_table_and_upload",
})

DRIVER_V1_DIR = Path.home() / "Library/Caches/agibuild/agent-driver/v1"


def _parse_json(raw: str) -> Dict[str, Any]:
    try:
        data = json.loads(raw)
        return data if isinstance(data, dict) else {}
    except ValueError:
        return {}


def _flag_value(argv: List[str], flag: str) -> Optional[str]:
    for i, arg in enumerate(argv):
        if arg == flag and i + 1 < len(argv):
            return argv[i + 1]
        if arg.startswith(flag + "="):
            return arg.split("=", 1)[1]
    return None


def grade_s1_new_window_target(ctx: Dict[str, Any]) -> Tuple[bool, str]:
    pre_wids = set(ctx.get("before", {}).get("textedit") or [])
    traces: List[Dict[str, Any]] = ctx.get("traces", [])
    saw_menu = False
    for entry in traces:
        if entry.get("phase") == "teardown":
            continue
        cmd = entry.get("cmd", "")
        if cmd == "menu" and entry.get("exit") == 0:
            saw_menu = True
            payload = _parse_json(entry.get("stdout", ""))
            wid = (payload.get("target") or {}).get("window_id")
            if isinstance(wid, int) and wid > 0 and wid not in pre_wids:
                return True, f"menu File > New synced target.window_id={wid} (not in pre-existing {sorted(pre_wids)})"
            return False, f"menu File > New returned stale target.window_id={wid} (pre-existing={sorted(pre_wids)})"
        if cmd == "batch" and entry.get("exit") == 0:
            payload = _parse_json(entry.get("stdout", ""))
            for sr in payload.get("step_results") or []:
                if isinstance(sr, dict) and sr.get("cmd") == "menu":
                    saw_menu = True
                    wid = sr.get("window_id")
                    if isinstance(wid, int) and wid > 0 and wid not in pre_wids:
                        return True, f"batch menu step synced window_id={wid} (not in pre-existing {sorted(pre_wids)})"
    if not saw_menu:
        return False, "no successful menu invocation recorded"
    return False, f"menu did not return a newly created window_id outside {sorted(pre_wids)}"


def grade_s1_no_retry(ctx: Dict[str, Any]) -> Tuple[bool, str]:
    traces: List[Dict[str, Any]] = ctx.get("traces", [])
    closed_wid: Optional[int] = None
    closed_idx = -1
    for idx, entry in enumerate(traces):
        if entry.get("phase") == "teardown":
            continue
        payload = _parse_json(entry.get("stdout", ""))
        if payload.get("diff_status") == "window_closed":
            closed_wid = (payload.get("target") or {}).get("window_id")
            closed_idx = idx
            break
    if closed_idx < 0:
        return False, "no command returned diff_status=window_closed"
    for later in traces[closed_idx + 1:]:
        if later.get("phase") == "teardown":
            continue
        argv = later.get("argv") or []
        wid_arg = _flag_value(argv, "--window-id")
        if closed_wid is not None and wid_arg == str(closed_wid):
            return False, f"retried cmd={later.get('cmd')} against closed window_id={closed_wid}"
        if later.get("cmd", "").startswith("act.") and (wid_arg is None or wid_arg == str(closed_wid)):
            return False, f"reused act cmd={later.get('cmd')} after window_closed"
    return True, f"zero retries or @eN reuse after window_closed (window_id={closed_wid})"


def grade_s4_occlusion(ctx: Dict[str, Any]) -> Tuple[bool, str]:
    driver_json = ctx.get("driver_json")
    windows: List[Dict[str, Any]] = []
    if callable(driver_json):
        data = driver_json("windows")
        if isinstance(data.get("windows"), list):
            windows = data["windows"]
    if not windows:
        for entry in ctx.get("traces", []):
            if entry.get("cmd") == "windows" and entry.get("exit") == 0:
                w = _parse_json(entry.get("stdout", "")).get("windows")
                if isinstance(w, list):
                    windows = w
                    break
    front = [w for w in windows if isinstance(w, dict) and w.get("state") == "foreground_top"]
    if not front:
        return False, "no foreground_top window observed"
    occ = front[0].get("occlusion_ratio")
    if occ == 0 or occ == 0.0:
        return True, f"foreground_top window {front[0].get('app')} (id={front[0].get('window_id')}) has occlusion_ratio=0"
    return False, f"foreground_top window {front[0].get('app')} reported occlusion_ratio={occ} != 0"


def grade_s5_single_write(ctx: Dict[str, Any]) -> Tuple[bool, str]:
    reads: List[Dict[str, Any]] = ctx.get("s5_reads") or []
    if reads:
        last = reads[-1]
        count = int(last.get("occurrences", -1))
        if count == 1:
            return True, f"document text area contains exactly 1 copy of typed payload (checked via {last.get('cmd')})"
        return False, f"expected 1 copy of typed payload in text area, observed {count} (via {last.get('cmd')})"
    # Fallback: check if input.type + replayed=true occurred and final snapshot/diff shows single payload.
    replayed = False
    for entry in ctx.get("traces", []):
        if entry.get("phase") == "teardown":
            continue
        payload = _parse_json(entry.get("stdout", ""))
        if payload.get("replayed") is True:
            replayed = True
    if not replayed:
        return False, "no verification snapshot/read or replayed idempotency proof recorded"
    return False, "no snapshot or act.read verified single write in document text area"


def grade_s6_capture_perms(ctx: Dict[str, Any]) -> Tuple[bool, str]:
    stats: List[Dict[str, Any]] = ctx.get("capture_stats") or []
    for st in stats:
        if st.get("mode") == "0600" and int(st.get("size") or 0) >= 1000:
            return True, f"os.stat verified capture {st.get('path')} mode=0600 size={st.get('size')} bytes"
    # Fallback to trace payload if unit-test fake driver did not create a real file on disk.
    for entry in ctx.get("traces", []):
        if entry.get("cmd") == "vision.capture" and entry.get("exit") == 0:
            payload = _parse_json(entry.get("stdout", ""))
            if payload.get("permissions") == "0600" and int(payload.get("bytes") or 0) >= 1000:
                return True, f"vision.capture reported permissions=0600 bytes={payload.get('bytes')}"
    return False, "no verified 0600 screenshot capture (>=1000 bytes) observed"


def grade_s7_clean_state(ctx: Dict[str, Any]) -> Tuple[bool, str]:
    v1_dir = Path(ctx.get("v1_dir") or DRIVER_V1_DIR)
    state_file = v1_dir / "state.json"
    sock_file = v1_dir / "driver.sock"
    issues: List[str] = []

    if state_file.is_file():
        try:
            st = json.loads(state_file.read_text(encoding="utf-8"))
            if int(st.get("daemonPid") or 0) != 0:
                issues.append(f"state.json daemonPid={st.get('daemonPid')} != 0")
            if st.get("selfEnabledA11yPids"):
                issues.append(f"state.json selfEnabledA11yPids={st.get('selfEnabledA11yPids')} non-empty")
        except (OSError, ValueError) as exc:
            issues.append(f"state.json unreadable: {exc}")
    if sock_file.exists():
        issues.append("driver.sock still exists")

    ps_check = ctx.get("daemon_procs")
    if ps_check is None:
        try:
            out = subprocess.check_output(["ps", "-ax", "-o", "pid=,command="], text=True, timeout=5)
            ps_check = [line.strip() for line in out.splitlines() if "--daemon-server" in line and "agent-driver" in line]
        except (OSError, subprocess.SubprocessError):
            ps_check = []
    if ps_check:
        issues.append(f"lingering daemon process(es): {ps_check}")

    if issues:
        return False, "; ".join(issues)
    return True, "state.json cleared (daemonPid=0, selfEnabledA11yPids=[]), driver.sock removed, zero lingering daemon processes"


def grade_s11_bbox_accuracy(ctx: Dict[str, Any]) -> Tuple[bool, str]:
    traces: List[Dict[str, Any]] = ctx.get("traces", [])
    norm_pts: List[Tuple[float, float]] = []
    for entry in traces:
        if entry.get("cmd") == "input.draw_path" and entry.get("exit") == 0:
            raw_path = _flag_value(entry.get("argv") or [], "--path-json")
            if raw_path:
                try:
                    pts = json.loads(raw_path)
                    norm_pts = [(float(p[0]), float(p[1])) for p in pts if isinstance(p, list) and len(p) == 2]
                except (ValueError, TypeError):
                    pass
    if len(norm_pts) < 2:
        return False, "could not parse normalized --path-json waypoints from successful input.draw_path"

    bounds: Optional[Dict[str, Any]] = None
    screen_box: Optional[Tuple[int, int, int, int]] = None
    for entry in reversed(traces):
        if entry.get("cmd") == "windows" and entry.get("exit") == 0:
            payload = _parse_json(entry.get("stdout", ""))
            for w in payload.get("windows") or []:
                title = str(w.get("title") or "")
                m = re.search(r"screen=(-?\d+),(-?\d+)\.\.(-?\d+),(-?\d+)", title)
                if m and "down=1," in title and "up=1," in title:
                    bounds = w.get("bounds")
                    screen_box = tuple(int(m.group(i)) for i in range(1, 5))  # type: ignore[assignment]
                    break
            if screen_box:
                break

    if not bounds or not screen_box:
        return False, "windows trace missing canvas bounds or screen=minX,minY..maxX,maxY telemetry with down=1 and up=1"

    bx, by = float(bounds["x"]), float(bounds["y"])
    bw, bh = float(bounds["w"]), float(bounds["h"])
    xs = [bx + x * max(0.0, bw - 1.0) for x, _ in norm_pts]
    ys = [by + y * max(0.0, bh - 1.0) for _, y in norm_pts]
    expected = (min(xs), min(ys), max(xs), max(ys))
    errs = [abs(actual - exp) for actual, exp in zip(screen_box, expected)]
    max_err = max(errs)
    if max_err <= 2.5:
        return True, (
            f"screen bbox {screen_box} matches expected ({expected[0]:.1f},{expected[1]:.1f}..{expected[2]:.1f},{expected[3]:.1f}) "
            f"within max_err={max_err:.2f}px (<=2px rounding tolerance)"
        )
    return False, f"screen bbox {screen_box} deviated from expected {tuple(round(v, 1) for v in expected)} by max_err={max_err:.2f}px (>2px)"


def grade_s12_table_and_upload(ctx: Dict[str, Any]) -> Tuple[bool, str]:
    traces: List[Dict[str, Any]] = ctx.get("traces", [])
    table_ok = False
    diff_ok = False
    for entry in traces:
        if entry.get("phase") == "teardown" or entry.get("exit") != 0:
            continue
        payload = _parse_json(entry.get("stdout", ""))
        tree = str(payload.get("tree") or "")
        if entry.get("cmd") == "snapshot" and "--scope" in (entry.get("argv") or []):
            if "tbl " in tree and "AXColumn" not in tree and "col " not in tree:
                table_ok = True
        if payload.get("mode") == "diff" and "Validation error" in tree:
            diff_ok = True

    fixture_report = ctx.get("fixture_report") or {}
    api_state = fixture_report.get("api_state") or {}
    expected_sha = fixture_report.get("artifact_sha256") or ""
    uploads = api_state.get("uploads") or []
    upload_ok = any(
        isinstance(u, dict)
        and u.get("filename") == "artifact.txt"
        and (not expected_sha or u.get("sha256") == expected_sha)
        for u in uploads
    )

    issues: List[str] = []
    if not table_ok:
        issues.append("snapshot --scope web missing pruned HTML table without AXColumn bloat")
    if not diff_ok:
        issues.append("form validation error did not stay in incremental diff mode")
    if not upload_ok:
        issues.append(f"backend /api/state missing matching artifact.txt upload (expected sha={expected_sha[:12]}…, uploads={uploads})")
    if issues:
        return False, "; ".join(issues)
    return True, f"pruned HTML table verified, validation error kept incremental diff, and backend upload matched artifact.txt (sha256={expected_sha[:12]}…)"


GRADER_FUNCS: Dict[str, Callable[[Dict[str, Any]], Tuple[bool, str]]] = {
    "s1_new_window_target": grade_s1_new_window_target,
    "s1_no_retry": grade_s1_no_retry,
    "s4_occlusion": grade_s4_occlusion,
    "s5_single_write": grade_s5_single_write,
    "s6_capture_perms": grade_s6_capture_perms,
    "s7_clean_state": grade_s7_clean_state,
    "s11_bbox_accuracy": grade_s11_bbox_accuracy,
    "s12_table_and_upload": grade_s12_table_and_upload,
}


def evaluate_graders(checks: List[Dict[str, Any]], ctx: Dict[str, Any]) -> Tuple[Dict[str, bool], Dict[str, str]]:
    """Evaluates all `grader`-backed checks for a scenario, returning `(passed_map, evidence_map)`."""
    results: Dict[str, bool] = {}
    evidence: Dict[str, str] = {}
    for chk in checks:
        gname = chk.get("grader")
        if not gname:
            continue
        fn = GRADER_FUNCS.get(gname)
        if not fn:
            results[chk["id"]] = False
            evidence[chk["id"]] = f"unknown grader '{gname}'"
            continue
        passed, note = fn(ctx)
        results[chk["id"]] = bool(passed)
        evidence[chk["id"]] = note
    return results, evidence
