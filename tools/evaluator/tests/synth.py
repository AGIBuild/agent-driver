"""Generate a synthetic eval directory to exercise the view at scale.

Summaries are produced by the real gate logic, so the data has the real shape.
Usage: python3 tools/evaluator/tests/synth.py OUTPUT_DIR [RUNS]
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import random
import shutil
import sys
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from evalkit import gates  # noqa: E402
from evalkit.catalog import load_scenarios, scenario_hash  # noqa: E402
from evalkit.store import DEFAULT_EVAL_DIR, write_json_once  # noqa: E402


def generate(target: Path, runs: int, catalog: Path = DEFAULT_EVAL_DIR / "scenarios") -> None:
    rng = random.Random(7)
    shutil.copytree(catalog, target / "scenarios")
    (target / "runs").mkdir()
    scenarios = [s for s in load_scenarios(target).values() if s["suite"] == "smoke"]
    start = dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc)
    baseline = None
    for number in range(runs):
        started = start + dt.timedelta(hours=7 * number)
        build = hashlib.sha256(str(number // 2).encode()).hexdigest()[:16]
        run_id = f"{started:%Y%m%d-%H%M%S}-{build[:8]}"
        frozen = [{**{k: s[k] for k in ("id", "version", "title", "tier", "step_budget", "stdout_budget_chars")},
                   "hash": scenario_hash(s),
                   "checks": [c for c in s["checks"] if c.get("when", {}).get("vision_ready", False) is False]}
                  for s in scenarios]
        meta = {"run_id": run_id, "suite": "smoke", "started_at": started.isoformat(), "build_sha256": build,
                "driver_version": "0.2.0", "git_commit": build[:7], "git_dirty": False,
                "host": {"os": "darwin", "arch": "arm64", "vision_ready": False},
                "required_smoke": [s["id"] for s in scenarios], "scenarios": frozen}
        events = [{"kind": "codegate", "passed": True, "command": "swift test"}]
        for sc in frozen:
            sid = sc["id"]
            # S3 is deliberately flaky; everything else fails rarely.
            broken = rng.random() < (0.12 if sid == "S3" else 0.01)
            events.append({"kind": "begin", "scenario": sid})
            victim = rng.randrange(len(sc["checks"]))
            for index, check in enumerate(sc["checks"]):
                passed = not (broken and index == victim)
                if check.get("manual"):
                    events.append({"kind": "check", "scenario": sid, "check": check["id"], "pass": passed})
                    continue
                events.append({"kind": "exec", "scenario": sid, "cmd": check["match"]["cmd"], "phase": "op",
                               "dur_ms": rng.uniform(10, 400), "stdout_chars": rng.randint(100, 900), "json": True,
                               "checks": {check["id"]: passed}, "invariants": {"INV-1": True, "INV-2": True}})
            events.append({"kind": "end", "scenario": sid, "invariants": {"INV-3": True, "INV-6": True}})
            events.append({"kind": "judge", "scenario": sid, "by": "synthetic",
                           "scores": dict.fromkeys(gates.JUDGE_DIMENSIONS, 2)})
        summary = gates.summarize_run(meta, events, baseline)
        directory = target / "runs" / run_id
        write_json_once(directory / "meta.json", meta)
        log = "".join(json.dumps(e, sort_keys=True) + "\n" for e in events).encode()
        (directory / "events.jsonl").write_bytes(log)
        summary["events_sha256"] = hashlib.sha256(log).hexdigest()
        write_json_once(directory / "summary.json", summary)
        if summary["verdict"] == "SHIP":
            baseline = summary


if __name__ == "__main__":
    generate(Path(sys.argv[1]), int(sys.argv[2]) if len(sys.argv) > 2 else 300)
