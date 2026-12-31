"""Change-driven scenario selection. Fails closed: unmapped product code runs full smoke."""

from __future__ import annotations

import subprocess
from pathlib import Path
from typing import Dict, List, Optional

from .catalog import load_scenarios, scenario_order
from .projection import Projector
from .store import REPO_ROOT

ANCHORS = ("S0", "S1", "S2")
PRODUCT_PREFIXES = ("Sources/", "schemas/")
PRODUCT_FILES = {"Package.swift", "scripts/build-macos.sh", "scripts/install.sh"}
FULL_SMOKE_FILES = {"Package.swift", "scripts/build-macos.sh"}
GENERATED = {"Sources/AgentDriverCore/Contract/BuildInfo.generated.swift"}


def changed_files(base: Optional[str]) -> List[str]:
    commands = [["git", "diff", "--name-only", "HEAD"], ["git", "ls-files", "--others", "--exclude-standard"]]
    if base:
        commands.append(["git", "diff", "--name-only", f"{base}...HEAD"])
    files = set()
    for command in commands:
        proc = subprocess.run(command, cwd=REPO_ROOT, capture_output=True, text=True, check=True)
        files.update(line.strip() for line in proc.stdout.splitlines() if line.strip())
    return sorted(files)


def select(eval_dir: Path, changed: List[str]) -> Dict[str, List[str]]:
    scenarios = {k: v for k, v in load_scenarios(eval_dir).items() if v["status"] == "active"}
    reasons: Dict[str, List[str]] = {}

    def add(sid: str, reason: str) -> None:
        if sid in scenarios and reason not in reasons.setdefault(sid, []):
            reasons[sid].append(reason)

    def add_smoke(reason: str) -> None:
        for sid, sc in scenarios.items():
            if sc["suite"] == "smoke":
                add(sid, reason)

    for sid in ANCHORS:
        add(sid, "anchor")
    for cap in Projector(eval_dir).build()["capabilities"]:
        if cap["status"] in ("mandatory", "regressed"):
            for sid in cap["scenarios"]:
                add(sid, f"mandatory:{cap['id']}")
    for path in changed:
        if path in GENERATED:
            continue
        matched = False
        for sid, sc in scenarios.items():
            if any(path == watch or (watch.endswith("/") and path.startswith(watch)) for watch in sc["watch_paths"]):
                add(sid, f"watch:{path}")
                matched = True
        is_product = path.startswith(PRODUCT_PREFIXES) or path in PRODUCT_FILES
        if path in FULL_SMOKE_FILES:
            add_smoke(f"full-smoke:{path}")
        elif is_product and not matched:
            add_smoke(f"unmapped:{path}")
    return {sid: reasons[sid] for sid in sorted(reasons, key=scenario_order)}
