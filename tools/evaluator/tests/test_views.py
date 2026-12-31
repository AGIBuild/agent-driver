"""The view payload must not grow with the number of runs."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from evalkit import views  # noqa: E402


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


if __name__ == "__main__":
    unittest.main()
