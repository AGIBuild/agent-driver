"""End-to-end tests with a fake agent-driver (no desktop access needed)."""

from __future__ import annotations

import http.client
import io
import json
import os
import shutil
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from evalkit import recorder  # noqa: E402
from evalkit.projection import Projector  # noqa: E402
from evalkit.select import select  # noqa: E402
from evalkit.server import make_server  # noqa: E402
from evalkit.store import DEFAULT_EVAL_DIR, EvalError  # noqa: E402

FAKE_DRIVER = """#!{python}
import json, os, sys
args = sys.argv[1:]
if args[:1] == ["doctor"]:
    print(json.dumps({{"ok": True, "build_sha256": os.environ["FAKE_BUILD"], "driver_version": "9",
                       "vision_ready": False, "log_path": os.environ["FAKE_LOG"]}}))
elif args[:1] == ["windows"]:
    print(json.dumps({{"ok": True, "windows": [{{"app": "Term", "pid": 1, "state": "foreground_top"}}]}}))
elif "--allow-nothing" in args:
    print(json.dumps({{"ok": False, "code": -32006}})); sys.exit(1)
else:
    if os.environ.get("FAKE_LEAK") and "--text" in args:
        open(os.environ["FAKE_LOG"], "a").write(args[args.index("--text") + 1])
    print(json.dumps({{"ok": True, "method_used": "post_to_pid"}}))
"""


def scenario(sid: str, checks: list) -> dict:
    return {"id": sid, "version": 1, "title": sid, "status": "active", "suite": "smoke", "tier": "P0",
            "step_budget": 3, "stdout_budget_chars": 1000, "watch_paths": [f"Sources/{sid}/"],
            "goal_prompt": "goal", "checks": checks}


class EvaluatorTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="adeval-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.root = self.tmp / "eval"
        (self.root / "scenarios").mkdir(parents=True)
        (self.root / "runs").mkdir()
        self.write("scenarios/capabilities-catalog.json",
                   {"capabilities": [{"id": "CAP-TYPE", "title": "type"}]})
        self.write("scenarios/S0-a.json", scenario("S0", [
            {"id": "S0.tcc", "desc": "d", "invariant": "INV-5", "match": {"cmd": "doctor"}, "expect": {"ok": True}},
        ]))
        self.write("scenarios/S1-b.json", scenario("S1", [
            {"id": "S1.type", "desc": "d", "match": {"cmd": "input.type"},
             "expect": {"method_used": "post_to_pid"}, "capabilities": ["CAP-TYPE"]},
            {"id": "S1.guard", "desc": "d", "invariant": "INV-4", "mode": "any",
             "match": {"cmd": "input.*"}, "expect": {"code": -32006}},
        ]))
        driver = self.tmp / "agent-driver"
        driver.write_text(FAKE_DRIVER.format(python=sys.executable), encoding="utf-8")
        driver.chmod(0o755)
        self.log = self.tmp / "driver.log"
        self.log.write_text("", encoding="utf-8")
        env = mock.patch.dict(os.environ, {"AGENT_DRIVER_BIN": str(driver), "FAKE_LOG": str(self.log),
                                           "FAKE_BUILD": "a" * 16})
        env.start()
        self.addCleanup(env.stop)
        for target, value in (("_clipboard_digest", "same"), ("_front_app", "ASN:1")):
            patcher = mock.patch.object(recorder, target, return_value=value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.stamp = 0

    def write(self, relative: str, data: dict) -> Path:
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def exec(self, run_id: str, sid: str, *argv: str) -> None:
        with mock.patch.object(sys, "stdout", io.TextIOWrapper(io.BytesIO())):
            recorder.exec_command(self.root, run_id, sid, list(argv))

    def run_suite(self, build: str = "a" * 16, only=None, judge: bool = True, guard: str = "--allow-nothing",
                  fail_type: bool = False, finalize: bool = True):
        os.environ["FAKE_BUILD"] = build
        # Run ids have second resolution; give each test run a distinct timestamp.
        self.stamp += 1
        with mock.patch.object(recorder.dt, "datetime", wraps=recorder.dt.datetime) as clock:
            clock.now.side_effect = lambda tz=None: recorder.dt.datetime.fromtimestamp(
                1_800_000_000 + self.stamp * 60, tz)
            meta = recorder.init_run(self.root, "smoke", only)
        run_id = meta["run_id"]
        recorder.record_code_gate(self.root, run_id, [sys.executable, "-c", "pass"])
        for sc in meta["scenarios"]:
            sid = sc["id"]
            recorder.begin(self.root, run_id, sid)
            if sid == "S0":
                self.exec(run_id, sid, "doctor")
            else:
                self.exec(run_id, sid, "input", "--op", "hotkey" if fail_type else "type", "--text", "s3cr3t-body")
                self.exec(run_id, sid, "input", "--op", "hotkey", guard)
            recorder.end(self.root, run_id, sid)
            if judge:
                recorder.record_judge(self.root, run_id, sid, "judge-agent", [2, 2, 2, 2])
        return (run_id, recorder.finalize(self.root, run_id)) if finalize else (run_id, None)

    def test_full_smoke_ships_and_is_immutable(self) -> None:
        run_id, summary = self.run_suite()
        self.assertEqual((summary["verdict"], summary["reasons"]), ("SHIP", []))
        log = (self.root / "runs" / run_id / "events.jsonl").read_text(encoding="utf-8")
        self.assertNotIn("s3cr3t", log)
        self.assertEqual(Projector(self.root).build()["baseline"], run_id)
        with self.assertRaises(EvalError):
            recorder.finalize(self.root, run_id)
        with self.assertRaises(EvalError):
            recorder.record_judge(self.root, run_id, "S0", "x", [2, 2, 2, 2])

    def test_gates_reject_what_the_old_ledger_accepted(self) -> None:
        self.assertEqual(self.run_suite(judge=False)[1]["verdict"], "HOLD")
        self.assertEqual(self.run_suite(only=["S0"])[1]["verdict"], "PARTIAL")
        unguarded = self.run_suite(guard="--harmless")[1]
        self.assertEqual(unguarded["verdict"], "ROLLBACK")
        os.environ["FAKE_LEAK"] = "1"
        leaked = self.run_suite()[1]
        self.assertEqual((leaked["verdict"], leaked["invariants"]["INV-3"]), ("ROLLBACK", "fail"))
        del os.environ["FAKE_LEAK"]
        skipped = self.run_suite(fail_type=True)[1]
        self.assertEqual(skipped["verdict"], "HOLD")
        self.assertIn("S1 not_run", skipped["reasons"])
        self.assertIsNone(Projector(self.root).build()["baseline"])
        with self.assertRaises(EvalError):
            recorder.init_run(self.root, "smoke", ["S77"])
        empty = recorder.init_run(self.root, "smoke")["run_id"]
        with self.assertRaises(EvalError):
            recorder.finalize(self.root, empty)

    def test_focus_is_compared_per_call_not_across_the_scenario(self) -> None:
        run_id = recorder.init_run(self.root, "smoke", ["S0"])["run_id"]
        recorder.begin(self.root, run_id, "S0")
        with mock.patch.object(recorder, "_front_app", side_effect=["A", "A", "B", "B"]):
            self.exec(run_id, "S0", "doctor")
            self.exec(run_id, "S0", "doctor")  # the user switched apps in between
        live = Projector(self.root).build()["runs"][-1]
        self.assertEqual(live["invariants"]["INV-2"], "pass")
        with mock.patch.object(recorder, "_front_app", side_effect=["A", "B"]):
            self.exec(run_id, "S0", "doctor")
        self.assertEqual(Projector(self.root).build()["runs"][-1]["invariants"]["INV-2"], "fail")

    def test_machine_checks_cannot_be_overridden(self) -> None:
        run_id, _ = self.run_suite(finalize=False)
        with self.assertRaisesRegex(EvalError, "cannot be reopened"):
            self.exec(run_id, "S0", "doctor")
        with self.assertRaises(EvalError):
            recorder.record_check(self.root, run_id, "S1.type", True, "trust me")

    def test_graduation_needs_distinct_builds_and_history_survives_catalog_edits(self) -> None:
        run_id, _ = self.run_suite(finalize=False)
        recorder.record_friction(self.root, run_id, "CAP-TYPE", "slow")
        recorder.finalize(self.root, run_id)

        def status() -> str:
            return Projector(self.root).build()["capabilities"][0]["status"]

        for _ in range(3):
            self.run_suite(build="b" * 16)
        self.assertEqual(status(), "mandatory")
        self.run_suite(build="c" * 16)
        self.run_suite(build="d" * 16)
        self.assertEqual(status(), "graduated")

        path = self.root / "scenarios" / "S1-b.json"
        data = json.loads(path.read_text(encoding="utf-8"))
        data["checks"][0]["capabilities"] = []
        path.write_text(json.dumps(data), encoding="utf-8")
        self.assertEqual(status(), "graduated")

    def test_bad_data_degrades_one_run_not_the_view(self) -> None:
        first, _ = self.run_suite()
        second, _ = self.run_suite(finalize=False)
        projector = Projector(self.root)
        self.assertEqual(len(projector.build()["runs"]), 2)

        with (self.root / "runs" / second / "events.jsonl").open("a", encoding="utf-8") as handle:
            handle.write('{"kind": "ex')
        self.assertEqual(projector.build()["diagnostics"], [])

        (self.root / "runs" / first / "summary.json").write_text("{broken", encoding="utf-8")
        (self.root / "scenarios" / "S0-a.json").write_text("[]", encoding="utf-8")
        self.write("runs/junk/result.json", {"nope": 1})
        snapshot = projector.build()
        self.assertEqual(len(snapshot["runs"]), 2)
        self.assertEqual(len(snapshot["scenarios"]), 2)
        sources = {d["source"] for d in snapshot["diagnostics"]}
        self.assertEqual(sources, {first, "junk", "scenarios"})

    def test_edited_evidence_is_reported(self) -> None:
        run_id, _ = self.run_suite()
        with (self.root / "runs" / run_id / "events.jsonl").open("a", encoding="utf-8") as handle:
            handle.write("{}\n")
        messages = [d["message"] for d in Projector(self.root).build()["diagnostics"]]
        self.assertEqual(messages, ["events.jsonl changed after finalize"])

    def test_select_fails_closed_on_unmapped_product_code(self) -> None:
        self.write("scenarios/S3-c.json", {**scenario("S3", [{"id": "S3.m", "desc": "d", "manual": True}])})
        self.assertNotIn("S3", select(self.root, ["docs/readme.md"]))
        self.assertIn("unmapped:Sources/New.swift", select(self.root, ["Sources/New.swift"])["S3"])

    def test_server_is_read_only_and_loopback_scoped(self) -> None:
        self.run_suite()
        server = make_server(self.root, 0)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        port = server.server_address[1]

        def request(method: str, path: str, **headers: str):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            conn.request(method, path, headers=headers)
            response = conn.getresponse()
            body = response.read()
            conn.close()
            return response, body

        response, body = request("GET", "/api/snapshot")
        self.assertEqual(json.loads(body)["contract"], "eval-view/3")
        run_id = json.loads(request("GET", "/api/runs?limit=1")[1])["rows"][0]["run_id"]
        detail = json.loads(request("GET", f"/api/run/{run_id}")[1])
        self.assertEqual(detail["run"]["run_id"], run_id)
        self.assertEqual(detail["doc"]["source"], "generated")
        self.assertIn(run_id, detail["doc"]["markdown"])
        self.assertGreater(len(detail["events"]), 0)
        # Writing a report.md is picked up safely; a symlinked report.md falls back without failing.
        report = self.root / "runs" / run_id / "report.md"
        report.write_text("# Custom Report\n\nhello\n", encoding="utf-8")
        self.assertEqual(json.loads(request("GET", f"/api/run/{run_id}")[1])["doc"],
                         {"source": "report.md", "markdown": "# Custom Report\n\nhello\n"})
        report.unlink()
        report.symlink_to("/etc/hosts")
        fallback = json.loads(request("GET", f"/api/run/{run_id}")[1])["doc"]
        self.assertEqual(fallback["source"], "generated")
        self.assertIn("warning", fallback)
        # Scenario detail endpoint returns full spec & refuses traversal.
        sc_resp, sc_body = request("GET", "/api/scenario/S1")
        self.assertEqual(sc_resp.status, 200)
        self.assertEqual(json.loads(sc_body)["scenario"]["id"], "S1")
        self.assertEqual(request("GET", "/api/scenario/..%2FS1")[0].status, 404)
        self.assertEqual(request("GET", "/api/run/..%2F..%2Fscenarios")[0].status, 404)
        self.assertEqual(request("GET", "/api/runs?offset=x")[0].status, 400)
        self.assertIn("default-src 'none'", response.headers["Content-Security-Policy"])
        self.assertEqual(request("GET", "/api/snapshot", **{"If-None-Match": response.headers["ETag"]})[0].status, 304)
        self.assertEqual(request("GET", "/../evaluator.py")[0].status, 404)
        self.assertEqual(request("GET", "/", Host="evil.example")[0].status, 421)
        self.assertEqual(request("POST", "/api/snapshot")[0].status, 501)

    def test_repository_catalog_and_history_are_valid(self) -> None:
        snapshot = Projector(DEFAULT_EVAL_DIR).build()
        self.assertEqual(snapshot["diagnostics"], [])
        self.assertEqual([c["id"] for c in snapshot["capabilities"] if not c["asserted_by"]], [])

    def test_command_kind_infers_defaults_and_teardown_skips_inv2(self) -> None:
        self.assertEqual(recorder.command_kind(["act", "--rev", "1", "--ref", "@e1"]), "act.press")
        self.assertEqual(recorder.command_kind(["act", "--rev", "1", "--ref", "@e1", "--value", "hi"]), "act.set_value")
        self.assertEqual(recorder.command_kind(["input", "--text", "hi"]), "input.type")
        self.assertEqual(recorder.command_kind(["input", "--keys", "cmd+s"]), "input.hotkey")
        self.assertEqual(recorder.command_kind(["input", "--path-json", "[[0,0],[1,1]]"]), "input.draw_path")
        self.assertEqual(recorder.command_kind(["input", "--x", "1", "--y", "2", "--dx", "5"]), "input.drag_xy")
        self.assertEqual(recorder.command_kind(["input", "--x", "1", "--y", "2"]), "input.click_xy")
        self.assertEqual(recorder.command_kind(["wait", "--watch-file", "/tmp/a"]), "wait.file_change")
        self.assertEqual(recorder.command_kind(["wait", "--text", "Done"]), "wait.text")
        self.assertEqual(recorder.command_kind(["wait", "--idle-ms", "3000"]), "wait.human_idle")
        self.assertEqual(recorder.command_kind(["wait", "--until", "text_appears", "--text", "X"]), "wait.text")
        self.assertEqual(recorder.command_kind(["adapter", "exec", "web.probe"]), "adapter.web.probe")

        # Teardown & app.quit focus shift must not trigger false INV-2 ROLLBACK; trace.local.jsonl redacts secrets
        run_id = recorder.init_run(self.root, "smoke", ["S1"])["run_id"]
        recorder.begin(self.root, run_id, "S1")
        self.assertEqual(recorder.load_active_session(self.root), (run_id, "S1"))
        with mock.patch.object(recorder, "_front_app", side_effect=["A", "A", "A", "B"]):
            with mock.patch.object(sys, "stdout", io.TextIOWrapper(io.BytesIO())):
                recorder.exec_command(self.root, run_id, "S1", ["input", "--text", "top-secret-xyz"])
                recorder.exec_command(self.root, run_id, "S1", ["app", "--app", "TextEdit", "--op", "quit"], teardown=True)
        traces = recorder.read_trace(self.root, run_id, "S1")
        self.assertEqual(len(traces), 2)
        self.assertNotIn("top-secret-xyz", json.dumps(traces))
        self.assertIn("post_to_pid", traces[0]["stdout"])

        # INV-6 reports concrete leftover files on end
        leaked_file = Path("/tmp/agent-driver-eval-unittest-leak.tmp")
        leaked_file.write_text("x", encoding="utf-8")
        self.addCleanup(leaked_file.unlink, True)
        end_res = recorder.end(self.root, run_id, "S1")
        self.assertFalse(end_res["INV-6"])
        self.assertIn(str(leaked_file), end_res["leftovers"]["temp_files"])
        live = Projector(self.root).build()["runs"][-1]
        self.assertEqual(live["invariants"]["INV-2"], "pass")
        self.assertRegex(run_id, r"^\d{4}-\d{2}-\d{2}-run-\d{3}$")
        self.assertTrue(live["label"].startswith("Run #"))


if __name__ == "__main__":
    unittest.main()
