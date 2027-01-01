#!/usr/bin/env python3
"""agent-driver evaluator CLI (Python 3 stdlib only). See docs/eval/README.md."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True

from evalkit import fixtures, recorder, views  # noqa: E402
from evalkit.catalog import load_scenarios  # noqa: E402
from evalkit.projection import Projector  # noqa: E402
from evalkit.select import changed_files, select  # noqa: E402
from evalkit.server import make_server  # noqa: E402
from evalkit.store import DEFAULT_EVAL_DIR, EvalError  # noqa: E402


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--eval-dir", type=Path, default=DEFAULT_EVAL_DIR)
    sub = parser.add_subparsers(dest="command", required=True)

    def command(name: str, help_text: str, run: bool = False, scenario: bool = False) -> argparse.ArgumentParser:
        p = sub.add_parser(name, help=help_text)
        if run:
            p.add_argument("--run", required=True)
        if scenario:
            p.add_argument("--scenario", required=True)
        return p

    p = command("select", "choose scenarios from changed files and active gates")
    p.add_argument("--base", help="git base ref; working-tree changes are always included")
    p.add_argument("--changed", nargs="*", help="explicit paths instead of git")

    p = command("init", "create a run and freeze its scenario definitions")
    p.add_argument("--suite", choices=["smoke", "extended", "opt_in", "all"], default="smoke")
    p.add_argument("--only", nargs="+", metavar="ID", help="targeted run; can never SHIP")
    p.add_argument("--scratch", action="store_true",
                   help="ephemeral local run stored outside the git repo (never pollutes docs/eval/runs/ or dashboard)")

    p = sub.add_parser("scratch", help="list or clean ephemeral local --scratch runs")
    p.add_argument("action", choices=["list", "clean"])

    command("prompt", "print the executor-safe prompt (no checks)", scenario=True)
    command("code-gate", "run swift test and record the result", run=True)
    command("begin", "snapshot the desktop before a scenario", run=True, scenario=True)

    p = command("exec", "run agent-driver and record the call", run=True, scenario=True)
    p.add_argument("--teardown", action="store_true", help="cleanup call: not counted, not graded")
    p.add_argument("argv", nargs=argparse.REMAINDER, help="-- <agent-driver arguments>")

    p = sub.add_parser("run", help="short exec using active session from begin (no --run/--scenario needed)")
    p.add_argument("--teardown", action="store_true", help="cleanup call: not counted, not graded")
    p.add_argument("argv", nargs=argparse.REMAINDER, help="-- <agent-driver arguments>")

    command("end", "check invariants after teardown", run=True, scenario=True)
    command("close", "verify+stop fixture, end scenario, run machine graders, and list pending manual/judge items", run=True, scenario=True)

    p = command("trace", "read local sanitized stdout trace for independent Judge audit", run=True)
    p.add_argument("--scenario", help="optional scenario filter (e.g. S12)")

    p = sub.add_parser("fixture", help="manage deterministic scenario test environments (start|stop|trigger-watch)")
    p.add_argument("action", choices=["start", "stop", "trigger-watch"])
    p.add_argument("--scenario", default="")
    p.add_argument("--delay-ms", type=int, default=500)

    p = command("check", "record a manual assertion with evidence", run=True)
    p.add_argument("--id", required=True, dest="check_id")
    outcome = p.add_mutually_exclusive_group(required=True)
    outcome.add_argument("--pass", action="store_true", dest="passed")
    outcome.add_argument("--fail", action="store_false", dest="passed")
    p.add_argument("--evidence", required=True)

    p = command("judge", "record a trajectory rubric score", run=True, scenario=True)
    p.add_argument("--by", required=True, help="judge identity; use an agent other than the author")
    p.add_argument("--scores", required=True, help="discoverability,perception,recovery,harmony (0..2 each)")

    p = command("friction", "note usability friction against a capability", run=True)
    p.add_argument("--cap", required=True)
    p.add_argument("--note", required=True)

    p = command("finalize", "compute the verdict and freeze summary.json", run=True)
    p.add_argument("--allow-incomplete", action="store_true",
                   help="allow freezing a run with missing end/manual checks/judges")
    command("status", "print headline, gates and data diagnostics")
    command("validate", "fail on any invalid catalog or run data")
    p = command("dashboard", "serve the live read-only view on 127.0.0.1")
    p.add_argument("--port", type=int, default=8765)
    return parser


def emit(data: object) -> None:
    print(json.dumps(data, ensure_ascii=False, indent=2))


def dispatch(args: argparse.Namespace) -> int:
    root: Path = args.eval_dir.resolve()
    name = args.command
    if name == "select":
        emit(select(root, args.changed if args.changed is not None else changed_files(args.base)))
    elif name == "init":
        meta = recorder.init_run(root, args.suite, args.only, scratch=args.scratch)
        out = {"run_id": meta["run_id"], "scenarios": [s["id"] for s in meta["scenarios"]]}
        if args.scratch:
            out["scratch"] = True
            out["path"] = str(recorder.run_dir(root, meta["run_id"]))
        emit(out)
    elif name == "scratch":
        if args.action == "list":
            emit({"runs": recorder.list_scratch_runs()})
        else:
            emit(recorder.clean_scratch_runs())
    elif name == "prompt":
        sc = load_scenarios(root).get(args.scenario)
        if not sc:
            raise EvalError(f"unknown scenario '{args.scenario}'")
        emit({k: sc.get(k) for k in ("id", "title", "goal_prompt", "zero_pollution_rules", "step_budget")})
    elif name == "code-gate":
        return 0 if recorder.record_code_gate(root, args.run) else 1
    elif name == "begin":
        recorder.begin(root, args.run, args.scenario)
    elif name == "exec":
        argv = args.argv[1:] if args.argv[:1] == ["--"] else args.argv
        return recorder.exec_command(root, args.run, args.scenario, argv, args.teardown)
    elif name == "run":
        run_id, sid = recorder.load_active_session(root)
        argv = args.argv[1:] if args.argv[:1] == ["--"] else args.argv
        return recorder.exec_command(root, run_id, sid, argv, args.teardown)
    elif name == "end":
        emit(recorder.end(root, args.run, args.scenario))
    elif name == "close":
        emit(recorder.close_scenario(root, args.run, args.scenario))
    elif name == "trace":
        emit({"run_id": args.run, "entries": recorder.read_trace(root, args.run, args.scenario)})
    elif name == "fixture":
        if args.action == "trigger-watch":
            emit(fixtures.trigger_watch(delay_ms=args.delay_ms))
        elif not args.scenario:
            raise EvalError("fixture start|stop requires --scenario <ID>")
        elif args.action == "start":
            emit(fixtures.start_fixture(args.scenario))
        else:
            emit(fixtures.stop_fixture(args.scenario))
    elif name == "check":
        recorder.record_check(root, args.run, args.check_id, args.passed, args.evidence)
    elif name == "judge":
        try:
            scores = [int(s) for s in args.scores.split(",")]
        except ValueError as exc:
            raise EvalError("--scores must be comma-separated integers") from exc
        recorder.record_judge(root, args.run, args.scenario, args.by, scores)
    elif name == "friction":
        recorder.record_friction(root, args.run, args.cap, args.note)
    elif name == "finalize":
        summary = recorder.finalize(root, args.run, require_complete=not args.allow_incomplete)
        emit({k: summary[k] for k in ("run_id", "verdict", "reasons", "invariants")})
        return 0 if summary["verdict"] == "SHIP" else 3
    elif name in ("status", "validate"):
        model = Projector(root).build()
        errors = model["diagnostics"]
        if name == "validate":
            emit({"ok": not errors, "runs": len(model["runs"]), "diagnostics": errors})
            return 1 if errors else 0
        current = views.snapshot(model)
        emit({
            "headline": current["headline"],
            "attention": [i["text"] for i in current["attention"]],
            "mandatory_gates": [
                {"id": c["id"], "status": c["status"], "failure_count": c["failure_count"],
                 "last_failures": [f["label"] for f in c["failures"]], "scenarios": c["scenarios"]}
                for c in current["capabilities"] if c["status"] in ("mandatory", "regressed")
            ],
            "diagnostics": errors,
        })
    elif name == "dashboard":
        server = make_server(root, args.port)
        print(f"Evaluator dashboard: http://127.0.0.1:{server.server_address[1]}/  (Ctrl+C to stop)", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            server.server_close()
    return 0


def main(argv: list | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return dispatch(args)
    except (EvalError, OSError, subprocess.CalledProcessError) as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
