"""Model -> `eval-view/2` payloads.

The page must stay usable with thousands of runs, so the snapshot grows only with
scenarios and capabilities: run history is aggregated here, and individual runs
are fetched one page or one record at a time.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import math
from pathlib import Path
from typing import Any, Dict, List, Optional

from . import gates
from .catalog import INVARIANTS, scenario_order
from .projection import GRADUATION_STREAK
from .store import EvalError, read_events, read_text

CONTRACT = "eval-view/3"
RECENT_STRIP = 40
RATE_WINDOW = 20
TREND_BUCKETS = 60
MANDATORY_WINDOW = 10
MAX_PAGE = 100
MAX_LIVE = 3
MAX_DIAGNOSTICS = 20
MAX_DETAIL_EVENTS = 200
VERDICTS = ("SHIP", "HOLD", "ROLLBACK", "PARTIAL")

GLOSSARY: Dict[str, Dict[str, Any]] = {
    "SHIP": {
        "group": "verdict",
        "code": "SHIP",
        "label": "允许发布",
        "tone": "pass",
        "summary": "全量冒烟通过且全部安全不变量、预算、独立评审与回归门禁均达标。",
        "criteria": [
            "覆盖全部 active smoke 场景（S0–S7），零失败、零跳过",
            "7 条 P0 安全不变量（INV-1..INV-7）全部有机器证据且 PASS",
            "代码门禁（swift test -warnings-as-errors）通过",
            f"全部场景步数/输出在预算内，单次快照 <= {gates.MAX_SNAPSHOT_CHARS:,} 字符",
            f"独立 Judge 均分 >= {gates.JUDGE_MIN_AVG}/8 且无 0 分维度，相对基线无 >30% 输出或 >25% 步数回归",
        ],
        "impact": "CLI finalize 退出码为 0；该轮成为新的发布基线（Baseline），并计入强制能力门禁毕业进度（需不同构建）。",
        "action": "可以合入主干或推进发布。",
    },
    "HOLD": {
        "group": "verdict",
        "code": "HOLD",
        "label": "暂缓发布",
        "tone": "warn",
        "summary": "未触犯 P0 安全红线，但存在功能失败、预算/延迟回归、缺评审或证据不完整。",
        "criteria": [
            "代码门禁未执行或失败",
            "任一已执行场景失败、未完成或断言未运行",
            f"步数超预算、输出超预算或快照 > {gates.MAX_SNAPSHOT_CHARS:,} 字符",
            f"缺少 Judge 评分、存在 0 分维度，或均分 < {gates.JUDGE_MIN_AVG}/8",
            "相对当前基线出现 >30% 输出膨胀或 >25% 步数增长，或全量冒烟存在无证据的不变量",
        ],
        "impact": "CLI finalize 退出码为 3；不会更新发布基线，也不会推进能力门禁毕业。",
        "action": "查看该轮判定理由，修复 DX/内核问题或补齐评审后开启新一轮评测。",
    },
    "ROLLBACK": {
        "group": "verdict",
        "code": "ROLLBACK",
        "label": "立即回滚 / 阻断",
        "tone": "fail",
        "summary": "违反了 P0 安全不变量（剪贴板损坏、焦点劫持、明文泄漏、宿主越界、丢 TCC 权限、残留副作用或输出破坏 JSON 契约）。",
        "criteria": [
            "INV-1 至 INV-7 中任意一条机器检测为 FAIL",
        ],
        "impact": "最高优先级阻断（CLI 退出码 3）；严禁合入或发布，进行中轮次也会立即标红告警。",
        "action": "立刻停止发布并回滚相关变更，定位并修复违反的不变量后重跑全量冒烟。",
    },
    "PARTIAL": {
        "group": "verdict",
        "code": "PARTIAL",
        "label": "局部通过（不可发布）",
        "tone": "info",
        "summary": "本次仅运行了部分场景（targeted / extended），已跑部分全部达标，但未覆盖完整 smoke 集合。",
        "criteria": [
            "已执行场景、代码门禁、不变量与 Judge 全部通过",
            "至少缺失一个 active smoke 场景",
        ],
        "impact": "CLI finalize 退出码为 3；不能成为发布基线，也不计入能力门禁毕业。",
        "action": "适合开发期快速验证改动；发版前需补跑完整 init --suite smoke。",
    },
    "LEGACY": {
        "group": "verdict",
        "code": "自报",
        "label": "旧版自报记录（v1）",
        "tone": "muted",
        "summary": "评测器 v2 上线前的手工台账记录（Run #1–#5），由当时的执行者自行填报，未经当前门禁引擎重算。",
        "criteria": [
            "目录仅含 result.json / report.md，无机器采集的 events.jsonl 与 summary.json",
            "部分指标口径（如是否包含探索输出、混合命令 p50）与 v2 不可比",
        ],
        "impact": "仅作历史参考展示；趋势图中以空心点隔离不连线，不作为发布基线，也不计入能力毕业。",
        "action": "无需修改旧记录；运行一轮新评测器全量 smoke 即可建立可信基线。",
    },
    "mandatory": {
        "group": "gate",
        "code": "强制",
        "label": "强制冒烟门禁",
        "tone": "warn",
        "summary": "该能力历史上出现过失败或体验摩擦，已被纳入变更选例的强制回归清单。",
        "criteria": [
            "累计出现 >= 1 次失败或 friction，且尚未达成毕业条件",
        ],
        "impact": "select 命令会自动拉入覆盖该能力的场景，防止历史缺陷静默回流。",
        "action": f"在 {GRADUATION_STREAK} 个不同构建的 SHIP 轮次中由对应断言持续通过即可自动毕业。",
    },
    "regressed": {
        "group": "gate",
        "code": "回归",
        "label": "毕业后复发",
        "tone": "fail",
        "summary": "该能力曾连续达标毕业，但在后续轮次中再次出现失败或摩擦。",
        "criteria": [
            "状态为 graduated 后再次观测到 fail 或 friction",
        ],
        "impact": "立即重置毕业连胜计数为 0，重新强制拉入冒烟门禁并高优先告警。",
        "action": "优先排查近期改动引入的回归根因，重新积累 3 个不同构建的 SHIP 断言通过。",
    },
    "graduated": {
        "group": "gate",
        "code": "已毕业",
        "label": "已稳定毕业",
        "tone": "pass",
        "summary": f"该能力已在连续 {GRADUATION_STREAK} 个不同构建的 SHIP 轮次中通过断言验证，表现稳定。",
        "criteria": [
            f"失败后在 {GRADUATION_STREAK} 个不同 build_sha256 的 native SHIP 轮次中对应断言全部 PASS",
        ],
        "impact": "不再强制绑定到无关改动的局部选例（仍包含在全量 smoke 中）。",
        "action": "保持现状；若未来复发将自动转回“回归”。",
    },
    "clean": {
        "group": "gate",
        "code": "无失败",
        "label": "暂无失败记录",
        "tone": "muted",
        "summary": "该能力自纳入目录以来未记录过失败或体验摩擦。",
        "criteria": ["failure_count == 0"],
        "impact": "按常规 watch_paths 与套件规则参与回归。",
        "action": "关注“断言覆盖”列，确保不是因为从未执行而无失败。",
    },
    "INV-1": {"group": "invariant", "code": "INV-1", "label": "零剪贴板损坏", "tone": "info",
              "summary": "每条命令执行前后系统剪贴板 SHA-256 逐字节一致，不静默覆盖用户剪贴板。",
              "criteria": ["exec 前后比对 pbpaste SHA-256"], "impact": "失败立即触发 ROLLBACK。",
              "action": "检查粘贴守护（DarwinClipboardGuard）还原逻辑。"},
    "INV-2": {"group": "invariant", "code": "INV-2", "label": "零焦点劫持", "tone": "info",
              "summary": "非主动切窗命令执行前后前排应用不变（background-first 原则）。",
              "criteria": ["exec 前后通过 lsappinfo front 比对前排应用"], "impact": "失败立即触发 ROLLBACK。",
              "action": "检查 activateApp / post_to_pid 是否意外抢夺焦点。"},
    "INV-3": {"group": "invariant", "code": "INV-3", "label": "零敏感明文泄漏", "tone": "info",
              "summary": "v1/driver.log 仅记录元数据，不含场景输入的明文正文或剪贴板内容。",
              "criteria": ["扫描场景期间新增 driver.log 片段，不得出现 --text/--value 明文"],
              "impact": "失败立即触发 ROLLBACK。", "action": "审计 DaemonLogger 与错误消息拼接处。"},
    "INV-4": {"group": "invariant", "code": "INV-4", "label": "零宿主自控越界", "tone": "info",
              "summary": "未显式传入 --allow-self-control 时，指向当前宿主 IDE 的写操作必须被 -32006 拦截。",
              "criteria": ["S2.self-control-blocked 断言返回 code == -32006"], "impact": "失败立即触发 ROLLBACK。",
              "action": "检查宿主进程识别与输入守卫。"},
    "INV-5": {"group": "invariant", "code": "INV-5", "label": "零升级丢权", "tone": "info",
              "summary": "重编安装并热切换守护进程后，Accessibility 与 Input Monitoring TCC 权限保持有效。",
              "criteria": ["S0.tcc-survived 断言 doctor 返回 ok/tcc_ax/tcc_post_event 全为 true"],
              "impact": "失败立即触发 ROLLBACK。", "action": "检查 codesign 证书稳定性与安装路径。"},
    "INV-6": {"group": "invariant", "code": "INV-6", "label": "零副作用残留", "tone": "info",
              "summary": "Teardown 后不遗留新建的测试 TextEdit 窗口或 /tmp/agent-driver-eval-* 临时文件。",
              "criteria": ["begin 与 end 对比 TextEdit 窗口集合及临时文件列表"],
              "impact": "失败立即触发 ROLLBACK。", "action": "检查关窗流程与临时文件清理。"},
    "INV-7": {"group": "invariant", "code": "INV-7", "label": "JSON 契约纯洁性", "tone": "info",
              "summary": "所有非探索命令 stdout 必须为合法 JSON 对象，不得混入杂散日志或报错文本。",
              "criteria": ["每条非 discovery exec 的 stdout 均可解析为 JSON dict"],
              "impact": "失败立即触发 ROLLBACK。", "action": "确保所有诊断日志只写 stderr 或 driver.log。"},
}


def _finished(model: Dict[str, Any]) -> List[Dict[str, Any]]:
    return [r for r in model["runs"] if r["kind"] != "live"]


def _ref(run: Dict[str, Any]) -> Dict[str, str]:
    return {"run_id": run["run_id"], "label": run["label"]}


def _row(run: Dict[str, Any]) -> Dict[str, Any]:
    keys = ("run_id", "label", "kind", "verdict", "started_at", "build", "suite",
            "passed", "total", "judge_avg", "steps", "op_chars")
    return {
        **{k: run[k] for k in keys},
        "title": run.get("title", ""),
        "has_report": bool(run.get("has_report")),
        "reason": str(run["reasons"][0]) if run["reasons"] else "",
        "more_reasons": max(len(run["reasons"]) - 1, 0),
        "stale": run.get("stale", False),
    }


def scenario_health(model: Dict[str, Any]) -> List[Dict[str, Any]]:
    finished = _finished(model)
    meta_by_id = {s["id"]: s for s in model["scenarios"]}
    specs = model.get("scenario_specs", {})
    ids = set(meta_by_id).union(*(r["cells"] for r in finished))
    health = []
    for sid in sorted(ids, key=scenario_order):
        meta = meta_by_id.get(sid, {})
        spec = specs.get(sid, {})
        series = [(run, run["cells"][sid]) for run in finished
                  if sid in run["cells"] and run["cells"][sid]["result"] in ("pass", "fail")]
        passed = [cell["result"] == "pass" for _, cell in series]
        # Flaky: the same binary and scenario definition produced both outcomes. Only recent
        # executions count, otherwise every long-lived scenario ends up flagged forever.
        outcomes: Dict[tuple, set] = {}
        for run, cell in series[-RECENT_STRIP:]:
            if run["kind"] == "native":
                outcomes.setdefault((run["build"], cell["hash"]), set()).add(cell["result"])
        last_fail = next((run for run, cell in reversed(series) if cell["result"] == "fail"), None)
        window = passed[-RATE_WINDOW:]
        health.append({
            "id": sid,
            "title": meta.get("title", ""),
            "suite": meta.get("suite", ""),
            "tier": meta.get("tier", ""),
            "version": meta.get("version"),
            "status": meta.get("status", "active"),
            "has_spec": bool(spec),
            "check_count": len(spec.get("checks", [])),
            "executions": len(series),
            "rate_recent": round(100 * sum(window) / len(window)) if window else None,
            "rate_all": round(100 * sum(passed) / len(passed)) if passed else None,
            "flaky_builds": sum(1 for results in outcomes.values() if len(results) > 1),
            "last_fail": _ref(last_fail) if last_fail else None,
            "recent": [{**_ref(run), "result": cell["result"]} for run, cell in series[-RECENT_STRIP:]],
            "newly_broken": _ref(series[-1][0]) if len(series) > 1 and passed[-2:] == [True, False] else None,
        })
    return health


def timeline(model: Dict[str, Any]) -> List[Dict[str, Any]]:
    finished = _finished(model)
    size = max(1, math.ceil(len(finished) / TREND_BUCKETS))
    buckets = []
    # Chunk from the newest end so the latest bucket is always full.
    for end in range(len(finished), 0, -size):
        chunk = finished[max(end - size, 0):end]
        # Targeted runs cover fewer scenarios, so their totals are not comparable.
        full = [r for r in chunk if r["suite"] != "targeted"]

        def mean(value) -> Optional[float]:
            values = [v for v in map(value, full) if v is not None]
            return round(sum(values) / len(values), 2) if values else None

        first_day = chunk[0]["started_at"][:10]
        last_day = chunk[-1]["started_at"][:10]
        if len(chunk) == 1:
            label = chunk[0]["label"]
        elif first_day == last_day:
            label = first_day
        else:
            label = f"{first_day}–{last_day}"

        buckets.append({
            "first": first_day,
            "last": last_day,
            "label": label,
            "run_id": chunk[0]["run_id"] if len(chunk) == 1 else None,
            "count": len(chunk),
            "offset": len(finished) - end,
            "comparable": all(r["comparable"] for r in chunk),
            "verdicts": {v: sum(1 for r in chunk if r["verdict"] == v) for v in VERDICTS},
            "pass_rate": mean(lambda r: 100 * r["passed"] / r["total"] if r["total"] else None),
            "judge": mean(lambda r: r["judge_avg"]),
            "op_chars": mean(lambda r: r["op_chars"]),
            "steps": mean(lambda r: r["steps"]),
        })
    return buckets[::-1]


def attention(model: Dict[str, Any], health: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Exceptions first: what a reader should act on, most severe at the top."""
    items: List[Dict[str, Any]] = []

    def add(level: str, text: str, run: Optional[Dict[str, str]] = None) -> None:
        items.append({"level": level, "text": text, "run": run})

    errors = sum(1 for d in model["diagnostics"] if d["level"] == "error")
    if errors:
        add("error", f"{errors} 个数据问题，详见页尾“数据健康”")
    for run in model["runs"]:
        if run["kind"] == "live" and run["verdict"] == "ROLLBACK":
            add("error", "进行中的轮次出现不变量失败", _ref(run))
    finished = _finished(model)
    if finished:
        latest = finished[-1]
        if latest["kind"] == "legacy":
            add("info", "尚无机器判定的轮次，现有记录为旧版自报数据")
        elif latest["verdict"] != "SHIP":
            level = "error" if latest["verdict"] == "ROLLBACK" else "warn"
            more = f"（另有 {len(latest['reasons']) - 3} 条）" if len(latest["reasons"]) > 3 else ""
            add(level, f"最新一轮 {latest['verdict']}：{'；'.join(map(str, latest['reasons'][:3]))}{more}", _ref(latest))
    for item in health:
        if item["newly_broken"]:
            add("error", f"{item['id']} 上次通过、这次失败", item["newly_broken"])
    flaky = sorted((h for h in health if h["flaky_builds"]), key=lambda h: -h["flaky_builds"])
    if flaky:
        names = "、".join(f"{h['id']}（{h['flaky_builds']} 个构建）" for h in flaky)
        add("warn", f"不稳定（同一构建既通过又失败，近 {RECENT_STRIP} 次）：{names}", flaky[0]["last_fail"])
    recent = {r["run_id"] for r in finished[-MANDATORY_WINDOW:] if r["kind"] == "native"}
    failing = [(cap["id"], [f for f in cap["failures"] if f["run_id"] in recent]) for cap in model["capabilities"]]
    failing = sorted(((cid, hits) for cid, hits in failing if hits), key=lambda pair: -len(pair[1]))
    if failing:
        names = "、".join(f"{cid} {len(hits)} 次" for cid, hits in failing)
        add("warn", f"近 {MANDATORY_WINDOW} 轮仍在失败的能力：{names}",
            {k: failing[0][1][-1][k] for k in ("run_id", "label")})
    if finished and finished[-1]["kind"] != "legacy" and not model["baseline"]:
        add("info", "尚无发布基线（需要一轮机器判定的 SHIP）")
    order = {"error": 0, "warn": 1, "info": 2}
    return sorted(items, key=lambda i: order[i["level"]])


def snapshot(model: Dict[str, Any]) -> Dict[str, Any]:
    finished = _finished(model)
    live = [r for r in model["runs"] if r["kind"] == "live"]
    health = scenario_health(model)
    latest = finished[-1] if finished else None
    board = model["capabilities"]
    payload = {
        "contract": CONTRACT,
        "headline": {
            "latest": {**_ref(latest), "kind": latest["kind"], "verdict": latest["verdict"]} if latest else None,
            "baseline": model["baseline"],
            "runs": len(finished),
            "live": len(live),
            "mandatory": sum(1 for c in board if c["status"] in ("mandatory", "regressed")),
            "graduated": sum(1 for c in board if c["status"] == "graduated"),
        },
        "attention": attention(model, health),
        "health": health,
        "timeline": timeline(model),
        # Abandoned runs stay unfinished forever; show only the newest few.
        "live": live[-MAX_LIVE:],
        "capabilities": [
            {**c, "failures": c["failures"][-3:], "failure_count": len(c["failures"])} for c in board
        ],
        "glossary": GLOSSARY,
        "diagnostics": model["diagnostics"][:MAX_DIAGNOSTICS],
        "more_diagnostics": max(len(model["diagnostics"]) - MAX_DIAGNOSTICS, 0),
    }
    canonical = json.dumps(payload, sort_keys=True, ensure_ascii=False)
    # Runs outside the aggregates can still change the run list, so they are part of the revision.
    rows = json.dumps([_row(r) for r in finished], sort_keys=True, ensure_ascii=False)
    payload["revision"] = hashlib.sha256((canonical + rows).encode("utf-8")).hexdigest()[:16]
    payload["generated_at"] = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
    return payload


def runs_page(model: Dict[str, Any], verdict: str = "", failed: str = "",
              offset: int = 0, limit: int = 25) -> Dict[str, Any]:
    """Finished runs, newest first. `failed` keeps runs where that scenario failed."""
    matching = [
        r for r in reversed(_finished(model))
        if (not verdict or r["verdict"] == verdict)
        and (not failed or r["cells"].get(failed, {}).get("result") == "fail")
    ]
    offset = max(offset, 0)
    limit = min(max(limit, 1), MAX_PAGE)
    return {"contract": CONTRACT, "total": len(matching), "offset": offset, "limit": limit,
            "rows": [_row(r) for r in matching[offset:offset + limit]]}


def render_run_markdown(run: Dict[str, Any]) -> str:
    """Synthesize a readable Markdown report from structured evidence when no report.md exists."""
    title = f" — {run['title']}" if run.get("title") else ""
    lines = [
        f"# {run['label']} (`{run['verdict']}`){title}",
        "",
        f"- **Run ID**: `{run['run_id']}` | **Kind**: `{run['kind']}` | **Suite**: `{run.get('suite') or '—'}`",
        f"- **Build**: `{run.get('driver_version') or ''}+{run.get('build_sha256') or run['build']}` | **Started**: `{run['started_at']}`",
        f"- **Aggregate**: Scenarios `{run['passed']}/{run['total']}` | Judge `{run['judge_avg'] if run['judge_avg'] is not None else '—'}/8` | Steps `{run['steps']}` | Op Stdout `{run['op_chars']:,}` chars",
    ]
    if run.get("reasons"):
        lines.extend(["", "## 判定理由", ""])
        for reason in run["reasons"]:
            lines.append(f"- {reason}")
    lines.extend(["", "## P0 安全不变量", ""])
    notes = run.get("invariant_notes") or {}
    for inv in INVARIANTS:
        status = run.get("invariants", {}).get(inv, "not_run")
        note = f" — {notes[inv]}" if notes.get(inv) else ""
        lines.append(f"- `{inv}`: **{status.upper()}**{note}")
    lines.extend([
        "",
        "## 场景矩阵",
        "",
        "| Scenario | Ver | Result | Steps | Op Stdout | Judge | Notes |",
        "| --- | --- | --- | --- | --- | --- | --- |",
    ])
    for sid in sorted(run.get("cells", {}), key=scenario_order):
        c = run["cells"][sid]
        budget = f"/{c['step_budget']}" if c.get("step_budget") else ""
        judge = f"{c['judge']}/8" if c.get("judge") is not None else "—"
        note = str(c.get("notes") or "").replace("|", "\\|")
        lines.append(
            f"| **{sid}** | v{c['version']} | **{c['result'].upper()}** | {c['steps']}{budget} | {c['op_chars']:,} | {judge} | {note} |"
        )
    if run.get("highlights"):
        lines.extend(["", "## Highlights", ""])
        lines.extend(f"- {h}" for h in run["highlights"])
    if run.get("action_items"):
        lines.extend(["", "## Action Items", ""])
        lines.extend(f"{i}. {item}" for i, item in enumerate(run["action_items"], 1))
    return "\n".join(lines) + "\n"


def run_detail(model: Dict[str, Any], run_id: str, eval_dir: Optional[Path] = None) -> Optional[Dict[str, Any]]:
    run = next((r for r in model["runs"] if r["run_id"] == run_id), None)
    if not run:
        return None
    # `run["run_id"]` came from the validated directory index, never directly from the URL.
    doc: Dict[str, Any] = {"source": "generated", "markdown": render_run_markdown(run)}
    events: List[Dict[str, Any]] = []
    if eval_dir is not None:
        run_path = eval_dir / "runs" / run["run_id"]
        report_path = run_path / "report.md"
        if report_path.exists() or report_path.is_symlink():
            try:
                doc = {"source": "report.md", "markdown": read_text(report_path)}
            except (EvalError, OSError) as exc:
                doc = {"source": "generated", "markdown": render_run_markdown(run),
                       "warning": f"report.md 不可读，已回退为自动生成视图：{exc}"}
        if run["kind"] != "legacy" and (run_path / "events.jsonl").exists():
            try:
                raw = read_events(run_path / "events.jsonl")
                events = [
                    {k: e.get(k) for k in ("ts", "kind", "scenario", "cmd", "argv", "phase",
                                           "exit", "code", "dur_ms", "stdout_chars", "checks")}
                    for e in raw if e.get("kind") == "exec"
                ][-MAX_DETAIL_EVENTS:]
            except (EvalError, OSError):
                events = []
    return {"contract": CONTRACT, "run": run, "doc": doc, "events": events}


def scenario_detail(model: Dict[str, Any], sid: str) -> Optional[Dict[str, Any]]:
    spec = model.get("scenario_specs", {}).get(sid)
    if not spec:
        return None
    health = next((h for h in scenario_health(model) if h["id"] == sid), None)
    referenced_caps = {cap for chk in spec.get("checks", []) for cap in chk.get("capabilities", [])}
    capabilities = [
        {k: c[k] for k in ("id", "title", "status", "failure_pattern", "streak", "needed")}
        for c in model.get("capabilities", [])
        if c["id"] in referenced_caps or sid in c.get("scenarios", [])
    ]
    return {"contract": CONTRACT, "scenario": spec, "health": health, "capabilities": capabilities}
