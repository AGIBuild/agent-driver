"""Unit tests for the zero-dependency Python UDS client SDK (sdk/python/agent_driver.py)."""

from __future__ import annotations

import json
import os
import socket
import struct
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))

from agent_driver import AgentDriver, DriverRpcError  # noqa: E402


class MockUdsDaemon:
    def __init__(self, sock_path: Path) -> None:
        self.sock_path = sock_path
        self.accept_count = 0
        self.methods: list[str] = []
        self._stop = threading.Event()
        self._server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._server.bind(str(sock_path))
        self._server.listen(4)
        self._server.settimeout(0.2)
        self._thread = threading.Thread(target=self._serve, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._thread.join(timeout=2.0)
        self._server.close()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._server.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            self.accept_count += 1
            with conn:
                conn.settimeout(1.0)
                while not self._stop.is_set():
                    try:
                        hdr = conn.recv(4)
                        if len(hdr) < 4:
                            break
                        n = struct.unpack("<I", hdr)[0]
                        body = b""
                        while len(body) < n:
                            chunk = conn.recv(n - len(body))
                            if not chunk:
                                break
                            body += chunk
                        req = json.loads(body.decode("utf-8"))
                    except (OSError, ValueError):
                        break
                    method = req.get("method", "")
                    self.methods.append(method)
                    if method == "drop.after.receive" or (method == "ui.input" and req.get("params", {}).get("drop_once")):
                        break
                    if method == "os.windows" and req.get("params", {}).get("drop_first") and self.methods.count("os.windows") == 1:
                        break
                    if method == "fail.stale":
                        resp = {
                            "jsonrpc": "2.0",
                            "id": req["id"],
                            "error": {
                                "code": -32010,
                                "message": "Ref @e1 is stale",
                                "data": {"error_class": "stale_ref", "hint": "Use rev 2", "rev": 2},
                            },
                        }
                    else:
                        resp = {"jsonrpc": "2.0", "id": req["id"], "result": {"ok": True, "echo": method, "params": req.get("params")}}
                    out = json.dumps(resp).encode("utf-8")
                    conn.sendall(struct.pack("<I", len(out)) + out)


class AgentDriverSdkTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="ad-sdk-")
        self.sock_path = Path(self._tmp.name) / "driver.sock"
        self.daemon = MockUdsDaemon(self.sock_path)
        self.daemon.start()

    def tearDown(self) -> None:
        self.daemon.stop()
        self._tmp.cleanup()

    def test_persistent_connection_reused_across_multiple_calls(self) -> None:
        with AgentDriver(socket_path=self.sock_path, auto_start=False) as drv:
            r1 = drv.ping()
            r2 = drv.snapshot({"pid": 42}, scope="web")
            r3 = drv.batch({"pid": 42}, [{"cmd": "sleep", "ms": 10}])
            self.assertTrue(r1["ok"])
            self.assertEqual(r2["params"]["scope"], "web")
            self.assertEqual(r3["echo"], "ui.batch")
            self.assertEqual(drv.call_count, 3)
        self.assertEqual(self.daemon.accept_count, 1, "SDK must reuse one persistent UDS connection")
        self.assertEqual(self.daemon.methods, ["system.ping", "ui.snapshot", "ui.batch"])

    def test_rpc_error_raises_structured_driver_error(self) -> None:
        with AgentDriver(socket_path=self.sock_path, auto_start=False) as drv:
            with self.assertRaises(DriverRpcError) as ctx:
                drv.call("fail.stale")
            self.assertEqual(ctx.exception.code, -32010)
            self.assertEqual(ctx.exception.error_class, "stale_ref")
            self.assertEqual(ctx.exception.data.get("rev"), 2)

    def test_max_calls_circuit_breaker_trips(self) -> None:
        with AgentDriver(socket_path=self.sock_path, auto_start=False, max_calls=2) as drv:
            drv.ping()
            drv.ping()
            with self.assertRaises(DriverRpcError) as ctx:
                drv.ping()
            self.assertEqual(ctx.exception.code, -32016)
            self.assertEqual(ctx.exception.error_class, "circuit_breaker")

    def test_mutating_rpc_dropped_after_send_never_double_executes(self) -> None:
        with AgentDriver(socket_path=self.sock_path, auto_start=False) as drv:
            with self.assertRaises(DriverRpcError) as ctx:
                drv.input({"pid": 42}, op="type", text="transfer", drop_once=True)
            self.assertEqual(ctx.exception.code, -32005)
        self.assertEqual(self.daemon.methods.count("ui.input"), 1, "INV-IDEM2: mutating RPC must not auto-retry after send")

    def test_readonly_rpc_dropped_after_send_reconnects_safely(self) -> None:
        with AgentDriver(socket_path=self.sock_path, auto_start=False) as drv:
            res = drv.call("os.windows", {"drop_first": True})
            self.assertTrue(res["ok"])
        self.assertEqual(self.daemon.methods.count("os.windows"), 2)


if __name__ == "__main__":
    unittest.main()
