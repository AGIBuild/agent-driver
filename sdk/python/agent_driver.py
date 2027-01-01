"""Zero-dependency Python 3 UDS JSON-RPC 2.0 client for agent-driver (Code-as-Action SDK).

Connects directly to ~/Library/Caches/agibuild/agent-driver/v1/driver.sock over a single
persistent Unix Domain Socket (~0.21 ms/RPC) so multi-step, cross-app, and conditional
workflows run locally in 1 LLM turn while preserving every AgentDriver.app safety guard.
"""

from __future__ import annotations

import json
import os
import socket
import struct
import subprocess
from pathlib import Path
from typing import Any, Dict, List, Optional

DEFAULT_SOCKET_PATH = Path.home() / "Library/Caches/agibuild/agent-driver/v1/driver.sock"
MAX_FRAME_BYTES = 8 * 1024 * 1024
READ_ONLY_METHODS = frozenset({
    "system.ping",
    "os.apps",
    "os.windows",
    "ui.snapshot",
    "ui.wait",
    "adapter.list",
    "vision.capture",
    "vision.ocr",
})


class DriverRpcError(RuntimeError):
    """Structured error raised when the daemon returns a JSON-RPC error or circuit breaker trips."""

    def __init__(
        self,
        code: int,
        error_class: str,
        message: str,
        hint: Optional[str] = None,
        data: Optional[Dict[str, Any]] = None,
    ) -> None:
        super().__init__(f"[{error_class} ({code})] {message}" + (f" | hint: {hint}" if hint else ""))
        self.code = code
        self.error_class = error_class
        self.message = message
        self.hint = hint
        self.data = data or {}


class AgentDriver:
    """Persistent single-socket JSON-RPC 2.0 client with a built-in max_calls circuit breaker."""

    def __init__(
        self,
        socket_path: Optional[Path | str] = None,
        timeout_sec: float = 30.0,
        max_calls: int = 100,
        auto_start: bool = True,
    ) -> None:
        self.socket_path = Path(socket_path) if socket_path else DEFAULT_SOCKET_PATH
        self.timeout_sec = timeout_sec
        self.max_calls = max_calls
        self.auto_start = auto_start
        self._sock: Optional[socket.socket] = None
        self._req_id = 0
        self.call_count = 0

    def __enter__(self) -> "AgentDriver":
        self._ensure_connected()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            finally:
                self._sock = None

    def _connect_once(self) -> socket.socket:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout_sec)
        sock.connect(str(self.socket_path))
        return sock

    def _ensure_connected(self) -> socket.socket:
        if self._sock is not None:
            return self._sock
        try:
            self._sock = self._connect_once()
            return self._sock
        except OSError:
            if not self.auto_start:
                raise DriverRpcError(-32005, "driver_unavailable", f"Daemon socket not reachable at {self.socket_path}")
            subprocess.run(
                [os.environ.get("AGENT_DRIVER_BIN", "agent-driver"), "doctor"],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            try:
                self._sock = self._connect_once()
                return self._sock
            except OSError as exc:
                raise DriverRpcError(
                    -32005,
                    "driver_unavailable",
                    f"Failed to connect to daemon at {self.socket_path}: {exc}",
                    hint="Run 'agent-driver doctor' or 'agent-driver grant'.",
                ) from exc

    @staticmethod
    def _recv_exact(sock: socket.socket, n: int) -> bytes:
        chunks: List[bytes] = []
        remaining = n
        while remaining > 0:
            chunk = sock.recv(remaining)
            if not chunk:
                raise EOFError("Daemon closed Unix socket connection.")
            chunks.append(chunk)
            remaining -= len(chunk)
        return b"".join(chunks)

    def call(self, method: str, params: Optional[Dict[str, Any]] = None, timeout_sec: Optional[float] = None) -> Dict[str, Any]:
        if self.max_calls > 0 and self.call_count >= self.max_calls:
            raise DriverRpcError(
                -32016,
                "circuit_breaker",
                f"AgentDriver client exceeded max_calls={self.max_calls} safety circuit breaker.",
                hint="Inspect loop termination conditions or raise max_calls explicitly.",
            )
        self.call_count += 1
        self._req_id += 1
        call_params = dict(params or {})
        is_read_only = (
            method in READ_ONLY_METHODS
            or (method == "ui.act" and str(call_params.get("op", "")).lower() == "read")
        )
        payload = json.dumps(
            {"jsonrpc": "2.0", "id": self._req_id, "method": method, "params": call_params},
            ensure_ascii=False,
            separators=(",", ":"),
        ).encode("utf-8")
        if len(payload) > MAX_FRAME_BYTES:
            raise DriverRpcError(-32001, "config", f"RPC payload exceeds {MAX_FRAME_BYTES} bytes.")
        frame = struct.pack("<I", len(payload)) + payload

        last_err: Optional[Exception] = None
        for attempt in range(2):
            sock = self._ensure_connected()
            sock.settimeout(timeout_sec if timeout_sec is not None else self.timeout_sec)
            sent = False
            try:
                sock.sendall(frame)
                sent = True
                header = self._recv_exact(sock, 4)
                body_len = struct.unpack("<I", header)[0]
                if body_len <= 0 or body_len > MAX_FRAME_BYTES:
                    raise DriverRpcError(-32005, "driver_unavailable", f"Invalid daemon frame length: {body_len}")
                raw = self._recv_exact(sock, body_len)
                resp = json.loads(raw.decode("utf-8"))
                break
            except (EOFError, BrokenPipeError, ConnectionResetError) as exc:
                self.close()
                last_err = exc
                # INV-IDEM2: Never blindly re-send a mutating RPC after bytes hit the wire; a daemon
                # crash/upgrade after side effects would otherwise double-execute the mutation.
                can_retry = (attempt == 0) and (not sent or is_read_only)
                if can_retry:
                    continue
                raise DriverRpcError(
                    -32005,
                    "driver_unavailable",
                    f"Daemon connection dropped {'after sending mutating request (refused unsafe auto-retry)' if sent and not is_read_only else ''}: {exc}".strip(),
                    hint="Inspect current UI state with snapshot() or supply an explicit idempotency_key before retrying.",
                ) from exc
        else:
            raise DriverRpcError(-32005, "driver_unavailable", f"Daemon call failed: {last_err}")

        if "error" in resp:
            err = resp["error"]
            data = err.get("data") or {}
            raise DriverRpcError(
                code=int(err.get("code", -32011)),
                error_class=str(data.get("error_class", "action_failed")),
                message=str(err.get("message", "Unknown daemon error")),
                hint=data.get("hint"),
                data=data,
            )
        return resp.get("result", {})

    # -- Ergonomic thin wrappers matching schemas/rpc-v1.json --

    def ping(self) -> Dict[str, Any]:
        return self.call("system.ping")

    def kill_switch(self) -> Dict[str, Any]:
        return self.call("system.kill_switch")

    def apps(self, running_only: bool = True) -> Dict[str, Any]:
        return self.call("os.apps", {"running_only": running_only})

    def windows(self, target: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        return self.call("os.windows", {"target": target} if target else {})

    def app(self, target: Dict[str, Any], op: str, force: bool = False, **extra: Any) -> Dict[str, Any]:
        return self.call("os.app", {"target": target, "op": op, "force": force, **extra})

    def window(self, target: Dict[str, Any], op: str, **extra: Any) -> Dict[str, Any]:
        return self.call("os.window_op", {"target": target, "op": op, **extra})

    def snapshot(self, target: Dict[str, Any], **opts: Any) -> Dict[str, Any]:
        return self.call("ui.snapshot", {"target": target, **opts})

    def act(self, target: Dict[str, Any], rev: int, ref: str, op: str = "press", **opts: Any) -> Dict[str, Any]:
        return self.call("ui.act", {"target": target, "rev": rev, "ref": ref, "op": op, **opts})

    def act_match(self, target: Dict[str, Any], match: Dict[str, Any], op: str = "press", timeout_ms: int = 1000, **opts: Any) -> Dict[str, Any]:
        step: Dict[str, Any] = {"cmd": "act", "match": match, "op": op, "timeout_ms": timeout_ms}
        if "value" in opts:
            step["value"] = opts.pop("value")
        return self.batch(target, [step], **opts)

    def input(self, target: Dict[str, Any], op: str, **opts: Any) -> Dict[str, Any]:
        return self.call("ui.input", {"target": target, "op": op, **opts})

    def menu(self, target: Dict[str, Any], path: List[str], **opts: Any) -> Dict[str, Any]:
        return self.call("ui.menu", {"target": target, "path": path, **opts})

    def batch(self, target: Dict[str, Any], steps: List[Dict[str, Any]], **opts: Any) -> Dict[str, Any]:
        return self.call("ui.batch", {"target": target, "steps": steps, **opts})

    def wait(self, until: str, target: Optional[Dict[str, Any]] = None, **opts: Any) -> Dict[str, Any]:
        params: Dict[str, Any] = {"until": until, **opts}
        if target is not None:
            params["target"] = target
        timeout_sec = max(self.timeout_sec, (opts.get("timeout_ms", 10000) / 1000.0) + 5.0)
        return self.call("ui.wait", params, timeout_sec=timeout_sec)

    def adapter(self, name: str, target: Optional[Dict[str, Any]] = None, args: Optional[Dict[str, Any]] = None, **extra: Any) -> Dict[str, Any]:
        params: Dict[str, Any] = {"name": name, "args": args or {}, **extra}
        if target is not None:
            params["target"] = target
        return self.call("adapter.exec", params)

    def vision_capture(self, target: Dict[str, Any], **opts: Any) -> Dict[str, Any]:
        return self.call("vision.capture", {"target": target, **opts})

    def vision_ocr(self, target: Dict[str, Any], include_blocks: bool = False, **opts: Any) -> Dict[str, Any]:
        return self.call("vision.ocr", {"target": target, "include_blocks": include_blocks, **opts})
