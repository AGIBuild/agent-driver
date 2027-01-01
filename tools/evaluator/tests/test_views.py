"""The view payload must not grow with the number of runs."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from evalkit import gates, views  # noqa: E402


def run(number: int, result: str = "pass", build: str = "", verdict: str = "") -> dict:
    return {
        "run_id": f"r{number:05d}", "label": f"r{number:05d}", "kind": "native", "comparable": True,
        "started_at": f"2027-01-01T{number:08d}", "build": build or f"b{number}", "suite": "smoke",
        "verdict": verdict or ("SHIP" if result == "pass" else "HOLD"),
        "reasons": [] if result == "pass" else ["S1 fail"], "passed": int(result == "pass"), "total": 1,
        "judge_avg": 8, "steps": 3, "op_chars": 100, "invariants": {}, "capabilities": {},
        "cells": {"S1": {"result": result, "hash": "h"}},
    }


def model(runs: list) -> dict:
    return {"scenarios": [{"id": "S1", "title": "one"}], "runs": runs, "capabilities": [],
            "baseline": None, "diagnostics": []}


class ViewTests(unittest.TestCase):
    def test_snapshot_size_is_independent_of_history_length(self) -> None:
        def size(count: int) -> int:
            return len(json.dumps(views.snapshot(model([run(i) for i in range(count)]))))

        small, large = size(600), size(6000)
        self.assertLess(large, small * 1.1)
        snapshot = views.snapshot(model([run(i) for i in range(2000)]))
        self.assertEqual(len(snapshot["health"][0]["recent"]), views.RECENT_STRIP)
        self.assertLessEqual(len(snapshot["timeline"]), views.TREND_BUCKETS)
        self.assertEqual(sum(b["count"] for b in snapshot["timeline"]), 2000)

    def test_runs_are_paged_newest_first_and_filtered(self) -> None:
        data = model([run(i, "fail" if i % 10 == 0 else "pass") for i in range(100)])
        page = views.runs_page(data, limit=1000)
        self.assertEqual((page["total"], len(page["rows"]), page["rows"][0]["run_id"]), (100, 100, "r00099"))
        failed = views.runs_page(data, failed="S1", offset=1, limit=2)
        self.assertEqual((failed["total"], [r["run_id"] for r in failed["rows"]]), (10, ["r00080", "r00070"]))
        self.assertEqual(views.runs_page(data, verdict="ROLLBACK")["total"], 0)
        self.assertIsNone(views.run_detail(data, "missing"))

    def test_bucket_offset_points_at_the_newest_run_of_the_bucket(self) -> None:
        data = model([run(i) for i in range(500)])
        bucket = views.snapshot(data)["timeline"][0]
        newest = views.runs_page(data, offset=bucket["offset"], limit=1)["rows"][0]
        self.assertEqual(newest["run_id"], f"r{bucket['count'] - 1:05d}")
        self.assertIsNone(bucket["run_id"])
        single = views.snapshot(model([run(1), run(2)]))["timeline"]
        self.assertEqual([b["run_id"] for b in single], ["r00001", "r00002"])
        self.assertEqual([b["label"] for b in single], ["r00001", "r00002"])

    def test_attention_reports_new_breakage_and_flakiness(self) -> None:
        stable = views.snapshot(model([run(1), run(2)]))
        self.assertEqual([i["level"] for i in stable["attention"]], ["info"])
        broken = views.snapshot(model([run(1, build="same"), run(2, "fail", build="same")]))
        texts = " | ".join(i["text"] for i in broken["attention"])
        self.assertIn("S1 passed previously, failed now", texts)
        self.assertIn("Flaky", texts)
        self.assertIn("S1 (1 build)", texts)
        self.assertEqual(broken["health"][0]["flaky_builds"], 1)

    def test_attention_suppresses_stale_flaky_breakage_and_resolved_capabilities(self) -> None:
        # Old build b1 had S1 flake (fail -> pass), old run 2 had S2 fail, then newer build b2 passes S1 cleanly.
        r1 = {**run(1, "fail", build="b1"), "cells": {"S1": {"result": "fail", "hash": "h1"}, "S2": {"result": "pass", "hash": "h2"}}}
        r2 = {**run(2, "pass", build="b1"), "cells": {"S1": {"result": "pass", "hash": "h1"}, "S2": {"result": "fail", "hash": "h2"}}}
        r3 = {**run(3, "pass", build="b2"), "cells": {"S1": {"result": "pass", "hash": "h1"}, "S2": {"result": "not_run", "hash": "h2"}}}
        m = {
            "scenarios": [{"id": "S1", "title": "one"}, {"id": "S2", "title": "two"}],
            "runs": [r1, r2, r3],
            "capabilities": [
                {"id": "CAP-FIXED", "status": "mandatory", "latest_status": "pass",
                 "failures": [{"run_id": "r00001", "label": "r00001"}]},
                {"id": "CAP-REGRESSED-NOW-PASS", "status": "regressed", "latest_status": "pass",
                 "failures": [{"run_id": "r00001", "label": "r00001"}]},
                {"id": "CAP-STILL-BROKEN", "status": "mandatory", "latest_status": "fail",
                 "failures": [{"run_id": "r00002", "label": "r00002"}]},
            ],
            "baseline": "r00003", "diagnostics": [],
        }
        snap = views.snapshot(m)
        texts = " | ".join(i["text"] for i in snap["attention"])
        self.assertNotIn("S2 passed previously, failed now", texts, "Non-latest failure must not alert as 'failed now'")
        self.assertNotIn("Flaky", texts, "Superseded build flakiness must not haunt latest build attention bar")
        self.assertNotIn("CAP-FIXED", texts, "Capability passing on latest run must not fire stale attention alert")
        self.assertNotIn("CAP-REGRESSED-NOW-PASS", texts, "Regressed cap already passing on latest run must not alert as 'Currently failing'")
        self.assertIn("CAP-STILL-BROKEN", texts, "Unresolved failing capability must still surface in attention")
        s1_health = next(h for h in snap["health"] if h["id"] == "S1")
        self.assertEqual(s1_health["flaky_builds"], 1, "Historical flake count remains visible in Scenario Health table")
        self.assertFalse(s1_health["flaky_on_latest_build"])

    def test_glossary_covers_all_verdicts_gates_and_invariants(self) -> None:
        gloss = views.snapshot(model([]))["glossary"]
        for key in ("SHIP", "HOLD", "ROLLBACK", "PARTIAL", "LEGACY",
                    "mandatory", "regressed", "graduated", "clean", *(f"INV-{i}" for i in range(1, 8))):
            self.assertIn(key, gloss)
            self.assertTrue(gloss[key]["summary"])

    def test_timeline_keeps_targeted_runs_that_cover_all_active_smoke(self) -> None:
        full_targeted = {**run(1), "suite": "targeted", "cells": {"S1": {"result": "pass", "hash": "h"}, "S12": {"result": "pass", "hash": "h2"}}}
        partial_targeted = {**run(2), "suite": "targeted", "cells": {"S12": {"result": "pass", "hash": "h2"}}}
        m = {
            "scenarios": [{"id": "S1", "title": "one", "suite": "smoke", "status": "active"}],
            "runs": [full_targeted, partial_targeted],
            "capabilities": [], "baseline": None, "diagnostics": [],
        }
        tl = views.timeline(m)
        self.assertEqual(tl[0]["pass_rate"], 100.0)
        self.assertIsNone(tl[1]["pass_rate"])

    def test_regressions_ignores_small_sub_budget_variance_but_flags_real_bloat(self) -> None:
        base = {"scenarios": [
            {"id": "S1", "hash": "h1", "result": "pass", "op_chars": 4955, "steps": 6, "stdout_budget_chars": 12000},
            {"id": "S5", "hash": "h5", "result": "pass", "op_chars": 1234, "steps": 4, "stdout_budget_chars": 12000},
            {"id": "S0", "hash": "h0", "result": "pass", "op_chars": 585, "steps": 2, "stdout_budget_chars": 12000},
        ]}
        # Small sub-budget variance (e.g. 1234->2253 on 12k budget, 2->3 steps) must not falsely trigger HOLD
        benign = [
            {"id": "S1", "hash": "h1", "result": "pass", "op_chars": 7944, "steps": 6, "stdout_budget_chars": 12000},
            {"id": "S5", "hash": "h5", "result": "pass", "op_chars": 2253, "steps": 4, "stdout_budget_chars": 12000},
            {"id": "S0", "hash": "h0", "result": "pass", "op_chars": 780, "steps": 3, "stdout_budget_chars": 12000},
        ]
        self.assertEqual(gates.regressions(benign, base), [])
        # Genuine bloat (>30% AND >=4000 delta or >75% budget) and >=2 step jump still fail loudly
        bloat = [
            {"id": "S1", "hash": "h1", "result": "pass", "op_chars": 9500, "steps": 8, "stdout_budget_chars": 12000},
            {"id": "S5", "hash": "h5", "result": "pass", "op_chars": 5500, "steps": 4, "stdout_budget_chars": 12000},
        ]
        regs = gates.regressions(bloat, base)
        self.assertEqual(len(regs), 3)
        self.assertTrue(any("S1 stdout" in r for r in regs))
        self.assertTrue(any("S1 steps" in r for r in regs))
        self.assertTrue(any("S5 stdout" in r for r in regs))


if __name__ == "__main__":
    unittest.main()
