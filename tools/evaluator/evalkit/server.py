"""Loopback-only, read-only dashboard server.

Isolation: UI assets are read into memory once at startup, URLs map to a fixed
route table (never to the filesystem), and data is only reachable through the
projection. Editing data, docs or UI files cannot break a running instance.
"""

from __future__ import annotations

import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, Tuple
from urllib.parse import parse_qs, unquote

from . import views
from .projection import Projector

WEB_DIR = Path(__file__).resolve().parents[1] / "web"
ASSETS = {
    "/": ("index.html", "text/html; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/app.css": ("app.css", "text/css; charset=utf-8"),
}
SECURITY_HEADERS = {
    "Content-Security-Policy": (
        "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; "
        "form-action 'none'; frame-ancestors 'none'; require-trusted-types-for 'script'"
    ),
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Cross-Origin-Resource-Policy": "same-origin",
    "Cache-Control": "no-cache",
}
REFRESH_SECONDS = 1.0


class ViewCache:
    def __init__(self, projector: Projector) -> None:
        self.projector = projector
        self.lock = threading.Lock()
        self.checked = 0.0
        self.signature: Any = None
        self.body = b""
        self.etag = ""
        self.model: Dict[str, Any] = {"scenarios": [], "scenario_specs": {}, "runs": [], "capabilities": [],
                                      "baseline": None, "diagnostics": []}
        self.good = views.snapshot(self.model)

    def _publish(self, snapshot: Dict[str, Any], suffix: str = "") -> None:
        self.body = json.dumps(snapshot, ensure_ascii=False).encode("utf-8")
        self.etag = f'"{snapshot["revision"]}{suffix}"'

    def get(self) -> Tuple[bytes, str, Dict[str, Any]]:
        with self.lock:
            if self.body and time.monotonic() - self.checked < REFRESH_SECONDS:
                return self.body, self.etag, self.model
            self.checked = time.monotonic()
            try:
                signature = self.projector.signature()
                if signature != self.signature:
                    model = self.projector.build()
                    self.good = views.snapshot(model)
                    self.model = model
                    self._publish(self.good)
                    self.signature = signature
            except Exception as exc:  # keep serving the last good snapshot
                self.signature = None
                note = {"level": "error", "source": "projection",
                        "message": f"refresh failed, data is stale: {type(exc).__name__}: {exc}"}
                self._publish({**self.good, "stale": True,
                               "diagnostics": [note, *self.good["diagnostics"]]}, "-stale")
            return self.body, self.etag, self.model


def _runs_query(model: Dict[str, Any], query: str) -> Dict[str, Any]:
    params = {k: v[-1] for k, v in parse_qs(query).items()}
    return views.runs_page(model, params.get("verdict", ""), params.get("scenario", ""),
                           int(params.get("offset", 0)), int(params.get("limit", 25)))


def make_server(eval_dir: Path, port: int) -> ThreadingHTTPServer:
    assets = {route: ((WEB_DIR / name).read_bytes(), mime) for route, (name, mime) in ASSETS.items()}
    cache = ViewCache(Projector(eval_dir))
    cache.get()  # parse history now so the first page load is not the slow one

    class Handler(BaseHTTPRequestHandler):
        server_version = "agent-driver-eval"

        def log_message(self, *args: Any) -> None:
            pass

        def reply(self, status: int, body: bytes = b"", mime: str = "text/plain; charset=utf-8",
                  etag: str = "") -> None:
            self.send_response(status)
            for key, value in SECURITY_HEADERS.items():
                self.send_header(key, value)
            if etag:
                self.send_header("ETag", etag)
            if status != 304:
                self.send_header("Content-Type", mime)
                self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD" and status != 304:
                self.wfile.write(body)

        def reply_json(self, data: Any, etag: str = "") -> None:
            body = data if isinstance(data, bytes) else json.dumps(data, ensure_ascii=False).encode("utf-8")
            self.reply(200, body, "application/json; charset=utf-8", etag)

        def do_GET(self) -> None:
            bound = self.server.server_address[1]
            # Rejecting foreign Host headers blocks DNS-rebinding reads from web pages.
            if self.headers.get("Host") not in (f"127.0.0.1:{bound}", f"localhost:{bound}"):
                return self.reply(421, b"misdirected request")
            route, _, query = self.path.partition("?")
            if route in assets:
                body, mime = assets[route]
                return self.reply(200, body, mime)
            if route == "/healthz":
                return self.reply(200, b"ok")
            if route == "/api/snapshot":
                body, etag, _ = cache.get()
                if self.headers.get("If-None-Match") == etag:
                    return self.reply(304, etag=etag)
                return self.reply_json(body, etag)
            if route == "/api/runs":
                try:
                    return self.reply_json(_runs_query(cache.get()[2], query))
                except ValueError:
                    return self.reply(400, b"offset and limit must be integers")
            if route.startswith("/api/run/"):
                # The id is matched against the in-memory index, never turned into a path.
                detail = views.run_detail(cache.get()[2], unquote(route[len("/api/run/"):]), eval_dir)
                if detail:
                    return self.reply_json(detail)
            if route.startswith("/api/scenario/"):
                detail = views.scenario_detail(cache.get()[2], unquote(route[len("/api/scenario/"):]))
                if detail:
                    return self.reply_json(detail)
            return self.reply(404, b"not found")

        do_HEAD = do_GET

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    server.daemon_threads = True
    return server
