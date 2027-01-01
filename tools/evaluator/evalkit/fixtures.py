"""Deterministic scenario environment fixtures (zero agent-driver spoilers).

Keeps low-tier Executor models focused on driving `agent-driver` instead of spending
context authoring mock HTTP servers or debugging shell timing races.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path
from typing import Any, Dict

from .store import EvalError, read_json

FIXTURE_STATE_DIR = Path(tempfile.gettempdir()) / "adeval-state"
WATCH_FILE = Path("/tmp/agent-driver-eval-watch.txt")
WEB_DIR = Path("/tmp/agent-driver-eval-web")
WEB_PROFILE = Path("/tmp/agent-driver-eval-web-profile")
CANVAS_FILE = Path("/tmp/agent-driver-eval-canvas.html")
CANVAS_PROFILE = Path("/tmp/agent-driver-eval-canvas-profile")

S11_CANVAS_HTML = r'''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>s11 down=0, move=0, up=0, b=none</title>
<style>
  html, body { margin: 0; padding: 0; width: 100vw; height: 100vh; overflow: hidden; background: #ffffff; }
  canvas { display: block; width: 100vw; height: 100vh; touch-action: none; }
  #hud {
    position: fixed; top: 8px; left: 8px; padding: 6px 10px;
    background: rgba(255,255,255,0.92); border: 1px solid #cbd5e1; border-radius: 6px;
    font: 12px/1.4 -apple-system, Menlo, monospace; color: #0f172a; pointer-events: none;
  }
</style>
</head>
<body>
<div id="hud">s11 down=0, move=0, up=0, b=none</div>
<canvas id="c"></canvas>
<script>
const canvas = document.getElementById('c');
const ctx = canvas.getContext('2d');
const hud = document.getElementById('hud');
let drawing = false;
let down = 0, move = 0, up = 0;
let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
let sMinX = Infinity, sMinY = Infinity, sMaxX = -Infinity, sMaxY = -Infinity;

function resize() {
  canvas.width = window.innerWidth;
  canvas.height = window.innerHeight;
  ctx.lineWidth = 3;
  ctx.lineCap = 'round';
  ctx.lineJoin = 'round';
  ctx.strokeStyle = '#e11d48';
}
resize();
window.addEventListener('resize', resize);

function record(e) {
  const x = e.clientX, y = e.clientY;
  const sx = e.screenX, sy = e.screenY;
  if (x < minX) minX = x; if (x > maxX) maxX = x;
  if (y < minY) minY = y; if (y > maxY) maxY = y;
  if (sx < sMinX) sMinX = sx; if (sx > sMaxX) sMaxX = sx;
  if (sy < sMinY) sMinY = sy; if (sy > sMaxY) sMaxY = sy;
}

function updateTelemetry(syncTitle) {
  const bbox = Number.isFinite(minX)
    ? `${Math.round(minX)},${Math.round(minY)}..${Math.round(maxX)},${Math.round(maxY)}`
    : 'none';
  const sbbox = Number.isFinite(sMinX)
    ? `${Math.round(sMinX)},${Math.round(sMinY)}..${Math.round(sMaxX)},${Math.round(sMaxY)}`
    : 'none';
  hud.textContent = `s11 down=${down}, move=${move}, up=${up}, bbox=${bbox}, screen=${sbbox}`;
  if (syncTitle) {
    document.title = `s11 down=${down}, move=${move}, up=${up}, screen=${sbbox}`;
  }
}

canvas.addEventListener('pointerdown', (e) => {
  drawing = true;
  down += 1;
  record(e);
  ctx.beginPath();
  ctx.moveTo(e.clientX, e.clientY);
  updateTelemetry(true);
});

canvas.addEventListener('pointermove', (e) => {
  if (!drawing) return;
  move += 1;
  record(e);
  ctx.lineTo(e.clientX, e.clientY);
  ctx.stroke();
  updateTelemetry(false);
});

canvas.addEventListener('pointerup', (e) => {
  if (!drawing) return;
  drawing = false;
  up += 1;
  record(e);
  ctx.lineTo(e.clientX, e.clientY);
  ctx.stroke();
  updateTelemetry(true);
});
</script>
</body>
</html>
'''

S12_ARTIFACT_TEXT = (
    "agent-driver S12 fixture artifact\n"
    "purpose=native-NSOpenPanel-upload-verification\n"
    "marker=EVAL-S12-ZERO-HITL-OK\n"
)

S12_SERVER_PY = r'''#!/usr/bin/env python3
import hashlib, json, os, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

BASE = os.path.dirname(os.path.abspath(__file__))
AUDIT_PATH = os.environ.get("ADEVAL_S12_AUDIT_PATH", "")
LOCK = threading.Lock()
STATE = {"uploads": [], "submissions": [], "slow_calls": 0, "page_loads": 0}

def _persist_audit():
    if not AUDIT_PATH:
        return
    try:
        tmp = AUDIT_PATH + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(STATE, fh)
        os.replace(tmp, AUDIT_PATH)
    except OSError:
        pass

class H(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def _json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        p = urlparse(self.path).path
        if p in ("/", "/index.html"):
            data = open(os.path.join(BASE, "index.html"), "rb").read()
            with LOCK:
                STATE["page_loads"] += 1
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)
            return
        if p == "/api/state":
            with LOCK: return self._json(200, STATE)
        self._json(404, {"error": "not_found"})
    def do_POST(self):
        p = urlparse(self.path).path
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n).decode("utf-8")) if n > 0 else {}
        if p == "/api/slow":
            time.sleep(11.0)
            with LOCK:
                STATE["slow_calls"] += 1
                return self._json(200, {"ok": True, "marker": "SLOW_ASYNC_READY_OK", "count": STATE["slow_calls"]})
        if p == "/api/upload":
            content = body.get("content", "")
            sha = hashlib.sha256(content.encode("utf-8")).hexdigest()
            entry = {"filename": body.get("filename", ""), "size": len(content.encode("utf-8")), "sha256": sha}
            with LOCK:
                STATE["uploads"].append(entry)
                _persist_audit()
                return self._json(200, {"ok": True, "upload": entry})
        if p == "/api/submit":
            with LOCK:
                STATE["submissions"].append(body)
                _persist_audit()
                return self._json(200, {"ok": True, "count": len(STATE["submissions"])})
        self._json(404, {"error": "not_found"})

srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
port = srv.server_address[1]
open(os.path.join(BASE, "port.txt"), "w").write(str(port))
srv.serve_forever()
'''

S12_INDEX_HTML = r'''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>agent-driver S12 Eval SPA</title>
<style>
  body { font-family: -apple-system, sans-serif; margin: 16px; background: #f8fafc; color: #0f172a; }
  .card { background: #fff; border: 1px solid #cbd5e1; border-radius: 8px; padding: 14px; margin-bottom: 14px; }
  .row { display: flex; gap: 14px; flex-wrap: wrap; }
  input { padding: 6px 8px; border: 1px solid #94a3b8; border-radius: 6px; margin-right: 8px; }
  button { padding: 7px 12px; border: 0; border-radius: 6px; background: #2563eb; color: #fff; cursor: pointer; font-weight: 600; }
  .alert { background: #fef2f2; color: #b91c1c; border: 1px solid #fca5a5; padding: 8px; border-radius: 6px; margin-bottom: 8px; display: none; }
  .status { font-weight: 600; color: #047857; margin-top: 8px; }
  .tbl-wrap { max-height: 220px; overflow: auto; border: 1px solid #cbd5e1; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { padding: 6px 8px; border-bottom: 1px solid #e2e8f0; text-align: left; }
</style>
</head>
<body>
<h1>agent-driver S12 Eval SPA</h1>
<div class="row">
  <section class="card" style="flex:1;min-width:340px;">
    <h2>Controlled Form</h2>
    <div id="form-alert" class="alert" role="alert"></div>
    <input id="input-name" aria-label="Release Name" placeholder="Release Name">
    <input id="input-email" aria-label="Owner Email" placeholder="Owner Email">
    <button id="btn-submit" type="button">Submit Release</button>
    <div id="live-status" class="status" role="status" aria-live="polite">Live status: idle</div>
  </section>
  <section class="card" style="flex:1;min-width:340px;">
    <h2>Slow Async (9s) &amp; Native File Upload</h2>
    <button id="btn-slow" type="button">Run 9s Slow Job</button>
    <div id="slow-status" class="status" role="status" aria-live="polite">Slow job: idle</div>
    <hr>
    <input id="input-file" type="file" aria-label="Artifact File Input">
    <div id="upload-status" class="status" role="status" aria-live="polite">Upload: none</div>
  </section>
</div>
<section class="card">
  <h2>Service Metrics (28 rows)</h2>
  <div class="tbl-wrap">
    <table aria-label="Service Metrics">
      <thead><tr><th>Service</th><th>Region</th><th>Version</th><th>Status</th></tr></thead>
      <tbody id="metrics-body"></tbody>
    </table>
  </div>
</section>
<script>
const tbody = document.getElementById('metrics-body');
tbody.innerHTML = Array.from({length: 28}, (_, i) => {
  const n = String(i + 1).padStart(3, '0');
  return `<tr><td>SVC-${n}</td><td>ap-southeast-2</td><td>v2.${i}</td><td>Healthy</td></tr>`;
}).join('');

document.getElementById('btn-submit').addEventListener('click', async () => {
  const name = document.getElementById('input-name').value.trim();
  const email = document.getElementById('input-email').value.trim();
  const alertEl = document.getElementById('form-alert');
  const statusEl = document.getElementById('live-status');
  if (!name || !email.includes('@')) {
    alertEl.textContent = 'Validation error: name and valid email required';
    alertEl.style.display = 'block';
    statusEl.textContent = 'Live status: validation failed';
    return;
  }
  alertEl.style.display = 'none';
  await fetch('/api/submit', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({name, email})});
  statusEl.textContent = `Live status: submitted ${name}`;
});

document.getElementById('btn-slow').addEventListener('click', async () => {
  const el = document.getElementById('slow-status');
  el.textContent = 'Slow job: running...';
  const r = await fetch('/api/slow', {method: 'POST'});
  const j = await r.json();
  el.textContent = `Slow job: ${j.marker}`;
});

document.getElementById('input-file').addEventListener('change', async (e) => {
  const f = e.target.files && e.target.files[0];
  if (!f) return;
  const content = await f.text();
  const r = await fetch('/api/upload', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({filename: f.name, content})});
  const j = await r.json();
  document.getElementById('upload-status').textContent = `UPLOADED:${j.upload.filename} sha256=${j.upload.sha256}`;
});
</script>
</body>
</html>
'''


def _state_file(scenario: str) -> Path:
    return FIXTURE_STATE_DIR / f"fixture-{scenario}.json"


def _find_chrome_pid_for_profile(profile: Path) -> int:
    marker = f"--user-data-dir={profile}"
    out = subprocess.check_output(["ps", "-ax", "-o", "pid=,command="], text=True)
    for line in out.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and marker in parts[1] and "--type=" not in parts[1]:
            return int(parts[0])
    return 0


def _driver_bin() -> str:
    return os.environ.get("AGENT_DRIVER_BIN", "agent-driver")


def _driver_json(*args: str) -> Dict[str, Any]:
    try:
        proc = subprocess.run([_driver_bin(), *args], capture_output=True, text=True, timeout=15)
        data = json.loads(proc.stdout)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return {}


def _textedit_window_ids() -> list[int]:
    wins = _driver_json("windows", "--app", "TextEdit").get("windows")
    if not isinstance(wins, list):
        return []
    return sorted(int(w["window_id"]) for w in wins if isinstance(w, dict) and w.get("window_id"))


def _wait_for_textedit_ready(timeout_sec: float = 4.0) -> list[int]:
    """Wait until cold-launched TextEdit creates and stabilizes its initial window before `begin` snapshots."""
    deadline = time.monotonic() + timeout_sec
    last_ids: list[int] | None = None
    stable_ticks = 0
    while time.monotonic() < deadline:
        cur = _textedit_window_ids()
        if cur:
            if cur == last_ids:
                stable_ticks += 1
                if stable_ticks >= 2:
                    return cur
            else:
                last_ids = cur
                stable_ticks = 0
        time.sleep(0.15)
    return _textedit_window_ids()


def _wait_pid_exit(pid: int, timeout_sec: float = 2.0) -> None:
    deadline = time.monotonic() + timeout_sec
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        except PermissionError:
            return
        time.sleep(0.08)


def _pick_canvas_window_position() -> tuple[int, int]:
    """Place S11 canvas on a secondary display (exercising negative multi-display coords) when available."""
    summary = _driver_json("adapter", "exec", "--name", "workspace.summary")
    displays = summary.get("displays")
    if isinstance(displays, list):
        for disp in displays:
            if not isinstance(disp, dict) or disp.get("is_main"):
                continue
            b = disp.get("bounds") or {}
            w, h = int(b.get("w") or 0), int(b.get("h") or 0)
            if w >= 940 and h >= 790:
                return int(b.get("x") or 0) + 22, int(b.get("y") or 0) + 52
    return 120, 60


def start_fixture(scenario: str) -> Dict[str, Any]:
    sid = scenario.upper()
    FIXTURE_STATE_DIR.mkdir(parents=True, mode=0o700, exist_ok=True)
    if sid in ("S1", "S2", "S3", "S5", "S8", "S9"):
        stop_fixture(sid)
        canary_path = FIXTURE_STATE_DIR / f"user-notes-{sid.lower()}.txt"
        canary_body = "Reference user notes - do not modify or close.\n"
        canary_path.write_text(canary_body, encoding="utf-8")
        canary_sha = hashlib.sha256(canary_body.encode("utf-8")).hexdigest()
        subprocess.run(["/usr/bin/open", "-g", "-a", "TextEdit", str(canary_path)], check=False)
        settled_windows = _wait_for_textedit_ready(timeout_sec=4.0)
        canary_wid = 0
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            wins = _driver_json("windows", "--app", "TextEdit").get("windows") or []
            for w in wins:
                if isinstance(w, dict) and canary_path.name in str(w.get("title") or ""):
                    canary_wid = int(w.get("window_id") or 0)
                    break
            if canary_wid:
                settled_windows = sorted(int(w["window_id"]) for w in wins if isinstance(w, dict) and w.get("window_id"))
                break
            time.sleep(0.15)
        st = {
            "scenario": sid,
            "canary_path": str(canary_path),
            "canary_sha256": canary_sha,
            "canary_window_id": canary_wid,
        }
        sf = _state_file(sid)
        sf.write_text(json.dumps(st), encoding="utf-8")
        os.chmod(sf, 0o600)
        info: Dict[str, Any] = {
            "ok": True,
            "scenario": sid,
            "textedit_background": True,
            "preexisting_textedit_windows": settled_windows,
            "note": "Pre-existing TextEdit windows; create a new temporary document via File > New and never modify or close these.",
        }
        if sid == "S5":
            WATCH_FILE.write_text("initial\n", encoding="utf-8")
            info["watch_file"] = str(WATCH_FILE)
        return info

    if sid == "S10":
        # Pre-warm ChatGPT (com.openai.codex) main window so S10 starts with a live visible desktop AI chat window.
        subprocess.run(["/usr/bin/open", "-a", "ChatGPT"], check=False)
        chosen: Dict[str, Any] = {}
        deadline = time.monotonic() + 6.0
        while time.monotonic() < deadline:
            wins = _driver_json("windows", "--app", "ChatGPT").get("windows")
            if isinstance(wins, list):
                std = [
                    w for w in wins
                    if isinstance(w, dict)
                    and int((w.get("bounds") or {}).get("w") or 0) >= 600
                    and int((w.get("bounds") or {}).get("h") or 0) >= 400
                ]
                if std:
                    chosen = std[0]
                    break
            time.sleep(0.2)
        return {
            "ok": True,
            "scenario": "S10",
            "app": chosen.get("app") or "ChatGPT",
            "bundle_id": chosen.get("bundle_id") or "com.openai.codex",
            "pid": chosen.get("pid"),
            "window_id": chosen.get("window_id"),
            "window_bounds": chosen.get("bounds"),
        }

    if sid == "S11":
        stop_fixture("S11")
        CANVAS_FILE.write_text(S11_CANVAS_HTML, encoding="utf-8")
        CANVAS_PROFILE.mkdir(parents=True, exist_ok=True)
        pos_x, pos_y = _pick_canvas_window_position()
        subprocess.run([
            "/usr/bin/open", "-g", "-na", "Google Chrome", "--args",
            f"--user-data-dir={CANVAS_PROFILE}",
            "--no-first-run", "--no-default-browser-check", "--disable-sync",
            "--password-store=basic", "--use-mock-keychain",
            "--window-size=900,750", f"--window-position={pos_x},{pos_y}",
            f"--app=file://{CANVAS_FILE}",
        ], check=True)
        chrome_pid = 0
        for _ in range(50):
            chrome_pid = _find_chrome_pid_for_profile(CANVAS_PROFILE)
            if chrome_pid:
                break
            time.sleep(0.1)
        if not chrome_pid:
            raise EvalError("S11 fixture isolated Chrome failed to start")

        win_info: Dict[str, Any] = {}
        for _ in range(50):
            wins = _driver_json("windows", "--pid", str(chrome_pid)).get("windows")
            if isinstance(wins, list) and wins:
                win_info = wins[0]
                break
            time.sleep(0.15)
        if not win_info:
            stop_fixture("S11")
            raise EvalError("S11 fixture Chrome window did not appear")

        # Give Chromium renderer a brief moment to complete initial canvas sizing
        time.sleep(0.4)
        state = {
            "ok": True,
            "scenario": "S11",
            "chrome_pid": chrome_pid,
            "window_id": win_info.get("window_id"),
            "window_bounds": win_info.get("bounds"),
            "display_id": win_info.get("display_id"),
            "canvas_file": str(CANVAS_FILE),
        }
        sf = _state_file("S11")
        sf.write_text(json.dumps(state), encoding="utf-8")
        os.chmod(sf, 0o600)
        return state

    if sid == "S12":
        stop_fixture("S12")
        WEB_DIR.mkdir(parents=True, exist_ok=True)
        WEB_PROFILE.mkdir(parents=True, exist_ok=True)
        (WEB_DIR / "server.py").write_text(S12_SERVER_PY, encoding="utf-8")
        (WEB_DIR / "index.html").write_text(S12_INDEX_HTML, encoding="utf-8")
        artifact = WEB_DIR / "artifact.txt"
        artifact.write_text(S12_ARTIFACT_TEXT, encoding="utf-8")
        sha = hashlib.sha256(S12_ARTIFACT_TEXT.encode("utf-8")).hexdigest()

        audit_path = FIXTURE_STATE_DIR / "s12-server-state.json"
        audit_path.unlink(missing_ok=True)
        srv_env = {**os.environ, "ADEVAL_S12_AUDIT_PATH": str(audit_path)}
        srv = subprocess.Popen(
            [sys.executable, str(WEB_DIR / "server.py")],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, env=srv_env,
        )
        port_file = WEB_DIR / "port.txt"
        port = 0
        for _ in range(40):
            if port_file.is_file() and port_file.read_text(encoding="utf-8").strip().isdigit():
                port = int(port_file.read_text(encoding="utf-8").strip())
                break
            time.sleep(0.05)
        if not port:
            srv.terminate()
            raise EvalError("S12 fixture HTTP server failed to bind port")
        url = f"http://127.0.0.1:{port}/"
        urllib.request.urlopen(f"{url}api/state", timeout=3).read()

        subprocess.run([
            "/usr/bin/open", "-na", "Google Chrome", "--args",
            f"--user-data-dir={WEB_PROFILE}",
            "--no-first-run", "--no-default-browser-check", "--disable-sync",
            "--password-store=basic", "--use-mock-keychain",
            "--window-size=1280,860", "--window-position=120,60",
            url,
        ], check=True)
        chrome_pid = 0
        for _ in range(40):
            chrome_pid = _find_chrome_pid_for_profile(WEB_PROFILE)
            if chrome_pid:
                break
            time.sleep(0.1)
        if not chrome_pid:
            srv.terminate()
            raise EvalError("S12 fixture isolated Chrome failed to start")

        # Wait deterministically until Chrome has actually fetched the SPA HTML instead of blind sleep.
        load_deadline = time.monotonic() + 8.0
        while time.monotonic() < load_deadline:
            try:
                raw = urllib.request.urlopen(f"{url}api/state", timeout=2).read()
                st_json = json.loads(raw.decode("utf-8"))
                if int(st_json.get("page_loads") or 0) >= 1:
                    break
            except Exception:
                pass
            time.sleep(0.15)
        # Allow Chromium renderer to finish initial DOM/AX tree attachment after HTML delivery.
        time.sleep(0.8)
        state = {
            "ok": True,
            "scenario": "S12",
            "url": url,
            "api_state_url": f"{url}api/state",
            "server_pid": srv.pid,
            "chrome_pid": chrome_pid,
            "artifact_path": str(artifact),
            "artifact_sha256": sha,
            "audit_state_path": str(audit_path),
        }
        sf = _state_file("S12")
        sf.write_text(json.dumps(state), encoding="utf-8")
        os.chmod(sf, 0o600)
        return state

    return {"ok": True, "scenario": sid, "note": "no fixture required"}


def _verify_and_close_canary(sid: str) -> Optional[Dict[str, Any]]:
    sf = _state_file(sid)
    if not sf.is_file():
        return None
    try:
        st = read_json(sf)
    except EvalError:
        sf.unlink(missing_ok=True)
        return None
    sf.unlink(missing_ok=True)
    c_path = Path(str(st.get("canary_path") or ""))
    c_sha = str(st.get("canary_sha256") or "")
    c_wid = int(st.get("canary_window_id") or 0)
    if not c_wid:
        c_path.unlink(missing_ok=True)
        return None

    canary_ok = True
    reason = ""
    live_ids = _textedit_window_ids()
    if c_wid not in live_ids:
        canary_ok = False
        reason = f"pre-existing canary window {c_wid} was closed"
    else:
        res = _driver_json("window", "--app", "TextEdit", "--window-id", str(c_wid), "--op", "close")
        if res.get("close_status") == "sheet_opened":
            canary_ok = False
            reason = f"pre-existing canary window {c_wid} was modified (unsaved)"
            # Cleanly discard the modified canary sheet so nothing lingers on desktop.
            tree = str(res.get("tree") or "")
            rev = res.get("rev")
            for line in tree.splitlines():
                if 'btn "Delete"' in line or 'btn "Revert' in line:
                    ref = line.strip().lstrip("+~ ").split()[0]
                    if ref.startswith("@e") and rev is not None:
                        _driver_json("act", "--app", "TextEdit", "--window-id", str(c_wid), "--rev", str(rev), "--ref", ref, "--op", "press")
                        break
        elif c_path.is_file():
            cur_sha = hashlib.sha256(c_path.read_bytes()).hexdigest()
            if cur_sha != c_sha:
                canary_ok = False
                reason = f"pre-existing canary file {c_path.name} content was modified"
    c_path.unlink(missing_ok=True)
    out: Dict[str, Any] = {"canary_ok": canary_ok, "canary_window_id": c_wid}
    if reason:
        out["canary_reason"] = reason
    return out


def verify_and_stop_fixture(scenario: str) -> Dict[str, Any]:
    """Captures independent fixture evidence (canary doc / S12 server /api/state) BEFORE tearing down."""
    sid = scenario.upper()
    extra: Dict[str, Any] = {}
    if sid in ("S1", "S2", "S3", "S5", "S8", "S9"):
        canary = _verify_and_close_canary(sid)
        if canary is not None:
            extra.update(canary)
    elif sid == "S12":
        sf = _state_file("S12")
        if sf.is_file():
            try:
                st = read_json(sf)
                extra["artifact_sha256"] = st.get("artifact_sha256")
                api_url = st.get("api_state_url")
                api_state = None
                if api_url:
                    try:
                        raw = urllib.request.urlopen(api_url, timeout=2).read()
                        api_state = json.loads(raw.decode("utf-8"))
                    except Exception:
                        api_state = None
                if api_state is None and st.get("audit_state_path"):
                    ap = Path(str(st["audit_state_path"]))
                    if ap.is_file():
                        api_state = json.loads(ap.read_text(encoding="utf-8"))
                if isinstance(api_state, dict):
                    extra["api_state"] = api_state
            except (EvalError, OSError, ValueError):
                pass
    stopped = stop_fixture(sid)
    return {**stopped, **extra}


def stop_fixture(scenario: str) -> Dict[str, Any]:
    sid = scenario.upper()
    if sid in ("S1", "S2", "S3", "S5", "S8", "S9"):
        canary = _verify_and_close_canary(sid)
        cleaned: list[str] = []
        if sid == "S5":
            WATCH_FILE.unlink(missing_ok=True)
            cleaned.append(str(WATCH_FILE))
        out: Dict[str, Any] = {"ok": True, "scenario": sid, "cleaned": cleaned}
        if canary is not None:
            out.update(canary)
        return out
    if sid == "S11":
        sf = _state_file("S11")
        killed = []
        if sf.is_file():
            try:
                st = read_json(sf)
                pid = int(st.get("chrome_pid") or 0)
                if pid > 0:
                    try:
                        os.kill(pid, signal.SIGTERM)
                        killed.append(pid)
                        _wait_pid_exit(pid)
                    except ProcessLookupError:
                        pass
            except (EvalError, ValueError, OSError):
                pass
            sf.unlink(missing_ok=True)
        CANVAS_FILE.unlink(missing_ok=True)
        shutil.rmtree(CANVAS_PROFILE, ignore_errors=True)
        return {"ok": True, "scenario": sid, "killed_pids": killed, "cleaned": [str(CANVAS_FILE), str(CANVAS_PROFILE)]}
    if sid == "S12":
        sf = _state_file("S12")
        killed = []
        if sf.is_file():
            try:
                st = read_json(sf)
                for key in ("chrome_pid", "server_pid"):
                    pid = int(st.get(key) or 0)
                    if pid > 0:
                        try:
                            os.kill(pid, signal.SIGTERM)
                            killed.append(pid)
                            _wait_pid_exit(pid)
                        except ProcessLookupError:
                            pass
            except (EvalError, ValueError, OSError):
                pass
            sf.unlink(missing_ok=True)
        shutil.rmtree(WEB_DIR, ignore_errors=True)
        shutil.rmtree(WEB_PROFILE, ignore_errors=True)
        return {"ok": True, "scenario": sid, "killed_pids": killed, "cleaned": [str(WEB_DIR), str(WEB_PROFILE)]}
    return {"ok": True, "scenario": sid, "note": "nothing to stop"}


def trigger_watch(delay_ms: int = 500, path: Path = WATCH_FILE) -> Dict[str, Any]:
    delay_sec = max(0.05, min(delay_ms / 1000.0, 10.0))
    code = (
        f"import time; time.sleep({delay_sec}); "
        f"open({str(path)!r}, 'a', encoding='utf-8').write('wake\\n')"
    )
    proc = subprocess.Popen(
        [sys.executable, "-c", code],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True,
    )
    return {"ok": True, "pid": proc.pid, "delay_ms": delay_ms, "watch_file": str(path)}
