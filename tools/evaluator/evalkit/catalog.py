from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path
from typing import Any, Dict

from .graders import KNOWN_GRADERS
from .store import EvalError, read_json

INVARIANTS = [f"INV-{i}" for i in range(1, 8)]
SCENARIO_ID = re.compile(r"^S\d+[a-z]?$")
OPERATORS = {"$exists", "$lt", "$lte", "$gte", "$contains", "$in", "$eq_field"}


def scenario_hash(scenario: Dict[str, Any]) -> str:
    canonical = json.dumps(scenario, ensure_ascii=False, sort_keys=True)
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()[:12]


def scenario_order(sid: str):
    return (int(re.sub(r"\D", "", sid) or 0), sid)


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise EvalError(message)


def validate_scenario(sc: Dict[str, Any], capability_ids: set, source: str) -> None:
    for key in ("id", "version", "title", "status", "suite", "tier", "step_budget",
                "stdout_budget_chars", "watch_paths", "goal_prompt", "checks"):
        _require(key in sc, f"{source}: missing '{key}'")
    _require(bool(SCENARIO_ID.match(str(sc["id"]))), f"{source}: invalid id")
    _require(sc["suite"] in {"smoke", "extended", "opt_in"}, f"{source}: invalid suite")
    _require(sc["status"] in {"active", "deprecated"}, f"{source}: invalid status")
    for key in ("version", "step_budget", "stdout_budget_chars"):
        _require(isinstance(sc[key], int) and sc[key] > 0, f"{source}: '{key}' must be a positive int")
    _require(isinstance(sc["checks"], list) and sc["checks"], f"{source}: 'checks' must be non-empty")

    seen = set()
    for check in sc["checks"]:
        cid = str(check.get("id", ""))
        _require(cid.startswith(sc["id"] + "."), f"{source}: check id '{cid}' must start with '{sc['id']}.'")
        _require(cid not in seen, f"{source}: duplicate check '{cid}'")
        seen.add(cid)
        _require(bool(check.get("desc")), f"{source}: check '{cid}' needs 'desc'")
        unknown = set(check.get("capabilities", [])) - capability_ids
        _require(not unknown, f"{source}: check '{cid}' references unknown capabilities {sorted(unknown)}")
        _require(check.get("invariant") in {None, *INVARIANTS}, f"{source}: check '{cid}' bad invariant")
        if check.get("manual"):
            continue
        if check.get("grader"):
            gname = str(check["grader"])
            _require(gname in KNOWN_GRADERS, f"{source}: check '{cid}' unknown grader '{gname}'")
            continue
        cmd_pat = check.get("match", {}).get("cmd")
        valid_cmd = (isinstance(cmd_pat, str) and bool(cmd_pat)) or (
            isinstance(cmd_pat, list) and bool(cmd_pat) and all(isinstance(p, str) and bool(p) for p in cmd_pat)
        )
        _require(valid_cmd, f"{source}: check '{cid}' needs match.cmd (string or non-empty string list) or manual")
        _require(check.get("mode", "all") in {"all", "any"}, f"{source}: check '{cid}' bad mode")
        expect = check.get("expect")
        _require(isinstance(expect, dict) and bool(expect), f"{source}: check '{cid}' needs 'expect'")
        for value in expect.values():
            if isinstance(value, dict):
                unknown_ops = set(value) - OPERATORS
                _require(not unknown_ops, f"{source}: check '{cid}' unknown operators {sorted(unknown_ops)}")


def load_capabilities(eval_dir: Path) -> Dict[str, Any]:
    data = read_json(eval_dir / "scenarios" / "capabilities-catalog.json")
    items = data.get("capabilities")
    _require(isinstance(items, list) and all(isinstance(c, dict) and c.get("id") for c in items),
             "capabilities catalog: 'capabilities' must be a list of objects with 'id'")
    return data


def load_scenarios(eval_dir: Path) -> Dict[str, Dict[str, Any]]:
    capability_ids = {c["id"] for c in load_capabilities(eval_dir)["capabilities"]}
    scenarios: Dict[str, Dict[str, Any]] = {}
    for path in sorted((eval_dir / "scenarios").glob("S*.json")):
        sc = read_json(path)
        validate_scenario(sc, capability_ids, path.name)
        _require(sc["id"] not in scenarios, f"duplicate scenario id {sc['id']}")
        scenarios[sc["id"]] = sc
    _require(bool(scenarios), f"no scenarios under {eval_dir / 'scenarios'}")
    return {sid: scenarios[sid] for sid in sorted(scenarios, key=scenario_order)}
