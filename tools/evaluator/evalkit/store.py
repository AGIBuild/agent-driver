from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path
from typing import Any, Dict, List

REPO_ROOT = Path(__file__).resolve().parents[3]
DEFAULT_EVAL_DIR = REPO_ROOT / "docs" / "eval"
DEFAULT_SCRATCH_DIR = Path(tempfile.gettempdir()) / "agent-driver-eval-scratch"
MAX_FILE_BYTES = 5 * 1024 * 1024


def scratch_runs_dir() -> Path:
    """Ephemeral scratch run storage outside the git repository."""
    override = os.environ.get("AGENT_DRIVER_EVAL_SCRATCH_DIR")
    base = Path(override) if override else DEFAULT_SCRATCH_DIR
    return base / "runs"


class EvalError(Exception):
    pass


def read_text(path: Path) -> str:
    # Symlinks are refused so data cannot redirect reads outside the eval directory.
    if path.is_symlink():
        raise EvalError(f"refusing to read symlink: {path}")
    if path.stat().st_size > MAX_FILE_BYTES:
        raise EvalError(f"file exceeds {MAX_FILE_BYTES} bytes: {path}")
    return path.read_text(encoding="utf-8")


def read_json(path: Path) -> Dict[str, Any]:
    try:
        data = json.loads(read_text(path))
    except (OSError, ValueError) as exc:
        raise EvalError(f"cannot read {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise EvalError(f"{path}: expected a JSON object")
    return data


def read_events(path: Path) -> List[Dict[str, Any]]:
    """Read an append-only JSONL log. A torn final line (writer mid-append) is ignored."""
    if not path.exists():
        return []
    try:
        raw = read_text(path)
    except (OSError, ValueError) as exc:
        raise EvalError(f"cannot read {path}: {exc}") from exc
    complete = raw[: raw.rfind("\n") + 1]
    events = []
    for number, line in enumerate(complete.split("\n"), 1):
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except ValueError as exc:
            raise EvalError(f"{path}:{number}: malformed event: {exc}") from exc
        if not isinstance(event, dict):
            raise EvalError(f"{path}:{number}: event is not an object")
        events.append(event)
    return events


def append_event(path: Path, event: Dict[str, Any], mode: int = 0o644) -> None:
    line = (json.dumps(event, ensure_ascii=False, sort_keys=True) + "\n").encode("utf-8")
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, mode)
    try:
        os.write(fd, line)
    finally:
        os.close(fd)


def write_json_once(path: Path, data: Dict[str, Any]) -> None:
    """Atomically create a JSON file; never replaces an existing one."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, ensure_ascii=False, indent=2, sort_keys=True)
            handle.write("\n")
        os.chmod(tmp, 0o644)
        try:
            os.link(tmp, path)
        except FileExistsError as exc:
            raise EvalError(f"already exists and is immutable: {path}") from exc
    finally:
        os.unlink(tmp)
