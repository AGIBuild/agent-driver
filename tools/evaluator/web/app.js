"use strict";

// All data is rendered through textContent; nothing is ever parsed as HTML (Trusted Types safe).
// Every main-page panel is bounded by scenarios/capabilities/page size, never by the number of runs.
const CONTRACT = "eval-view/3";
const POLL_MS = 2000;
const PAGE = 25;
const SVG = "http://www.w3.org/2000/svg";
const MARK = { pass: "✓", fail: "✕", not_run: "…", skip: "…" };
const VERDICT_GLYPH = { SHIP: "✓", HOLD: "⏸", ROLLBACK: "✕", PARTIAL: "◐", LEGACY: "◇" };
const GATE_META = {
  regressed: { text: "回归", glyph: "↺" },
  mandatory: { text: "强制", glyph: "!" },
  graduated: { text: "已毕业", glyph: "✓" },
  clean: { text: "无失败", glyph: "○" },
};
const VERDICTS = ["SHIP", "PARTIAL", "HOLD", "ROLLBACK"];

let glossary = {};
let activeAnchor = null;

function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (value === null || value === undefined || value === false) continue;
    if (key.startsWith("on") && typeof value === "function") node.addEventListener(key.slice(2), value);
    else if (key === "class") node.className = value;
    else node.setAttribute(key, value === true ? "" : String(value));
  }
  for (const child of children) {
    if (child !== null && child !== undefined && child !== false) {
      node.append(child instanceof Node ? child : String(child));
    }
  }
  return node;
}

function svgEl(tag, attrs = {}, title) {
  const node = document.createElementNS(SVG, tag);
  for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, String(value));
  if (title) {
    const tip = document.createElementNS(SVG, "title");
    tip.textContent = title;
    node.append(tip);
  }
  return node;
}

const list = (value) => (Array.isArray(value) ? value : []);
const short = (label) => String(label ?? "").replace(/^\d{4}(\d\d)(\d\d)-(\d\d)(\d\d).*/, "$1-$2 $3:$4");
const clock = (ts) => (ts ? new Date(ts).toLocaleTimeString("zh-CN", { hour12: false }) : "");
const num = (value) => (typeof value === "number" ? value.toLocaleString() : "—");
const percent = (value) => (typeof value === "number" ? `${value}%` : "—");

function table(caption, headers, rows, alignRight = []) {
  const rightSet = new Set(alignRight);
  return el("table", {},
    el("caption", { class: "sr-only" }, caption),
    el("thead", {}, el("tr", {}, ...headers.map((h, i) =>
      el("th", { scope: "col", class: rightSet.has(i) ? "num" : null }, h)))),
    el("tbody", {}, ...rows.map((cells) => el("tr", {}, ...cells.map((c, i) => {
      const cls = rightSet.has(i) ? "num" : null;
      return i === 0 ? el("th", { scope: "row", class: cls }, c) : el("td", { class: cls }, c);
    })))));
}

// ---------------------------------------------------------------------------
// Interactive badges & Glossary Popover drill-in
// ---------------------------------------------------------------------------

function verdictBadge(verdict, kind = "native") {
  if (kind === "live") {
    const rollback = verdict === "ROLLBACK";
    const key = rollback ? "ROLLBACK" : "HOLD";
    return el("button", {
      type: "button",
      class: `badge ${rollback ? "v-rollback" : "v-hold"}`,
      title: "点击查看判定术语解释",
      onclick: (e) => openTerm(key, e.currentTarget),
    }, rollback ? "✕ 进行中·不变量失败" : "… 进行中");
  }
  const isLegacy = kind === "legacy";
  const key = isLegacy ? "LEGACY" : String(verdict ?? "");
  const glyph = VERDICT_GLYPH[key] ?? "•";
  const cls = isLegacy ? "s-clean" : `v-${String(verdict).toLowerCase()}`;
  const label = isLegacy ? `${glyph} ${verdict} 自报` : `${glyph} ${verdict}`;
  return el("button", {
    type: "button",
    class: `badge ${cls}`,
    title: "点击查看判定术语解释",
    onclick: (e) => openTerm(key, e.currentTarget),
  }, label);
}

function gateBadge(status) {
  const meta = GATE_META[status] ?? { text: status, glyph: "•" };
  return el("button", {
    type: "button",
    class: `badge s-${status}`,
    title: "点击查看能力门禁状态说明",
    onclick: (e) => openTerm(status, e.currentTarget),
  }, `${meta.glyph} ${meta.text}`);
}

function clearAnchor() {
  if (activeAnchor) {
    activeAnchor.classList.remove("term-anchor");
    activeAnchor = null;
  }
}

function openTerm(key, trigger) {
  const entry = glossary[key];
  if (!entry) {
    showGlossary(key);
    return;
  }
  const inspector = document.getElementById("inspector");
  const insideModal = inspector.open && trigger && inspector.contains(trigger);
  const pop = document.getElementById(insideModal ? "inspector-term" : "term-popover");
  if (!Object.hasOwn(HTMLElement.prototype, "popover")) {
    showGlossary(key);
    return;
  }

  clearAnchor();
  if (trigger) {
    trigger.classList.add("term-anchor");
    activeAnchor = trigger;
  }

  const titleId = insideModal ? "inspector-term-title" : "term-pop-title";
  const tone = `t-${entry.tone ?? "muted"}`;
  pop.replaceChildren(
    el("div", { class: "term-pop-head" },
      el("h2", { id: titleId },
        el("span", { class: `badge ${tone}` }, entry.code),
        entry.label),
      el("button", { type: "button", class: "btn-icon", "aria-label": "关闭术语提示", onclick: () => pop.hidePopover() }, "✕")),
    el("p", {}, entry.summary),
    list(entry.criteria).length ? el("dl", {},
      el("dt", {}, "判定 / 触发条件"),
      el("dd", {}, el("ul", {}, ...entry.criteria.map((c) => el("li", {}, c)))),
      entry.impact ? el("dt", {}, "影响") : null,
      entry.impact ? el("dd", {}, entry.impact) : null,
      entry.action ? el("dt", {}, "建议动作") : null,
      entry.action ? el("dd", {}, entry.action) : null) : null,
    el("div", { class: "term-pop-foot" },
      el("button", {
        type: "button",
        class: "link",
        onclick: () => {
          pop.hidePopover();
          showGlossary(key);
        },
      }, "查看全部判定与门禁术语 →")),
  );
  pop.showPopover();
}

// ---------------------------------------------------------------------------
// Accessible Tabs (selection follows focus + hidden="until-found" + beforematch)
// ---------------------------------------------------------------------------

function buildTabs(prefix, specs, initialId) {
  let active = specs.findIndex((s) => s.id === initialId);
  if (active < 0) active = 0;

  const tabButtons = [];
  const tabPanels = [];

  function select(index, focusTab = false) {
    active = index;
    tabButtons.forEach((btn, i) => {
      const selected = i === index;
      btn.setAttribute("aria-selected", String(selected));
      btn.tabIndex = selected ? 0 : -1;
      if (selected) {
        btn.scrollIntoView({ block: "nearest", inline: "nearest" });
        if (focusTab) btn.focus();
      }
    });
    tabPanels.forEach((panel, i) => {
      const selected = i === index;
      if (selected) {
        panel.removeAttribute("hidden");
        panel.tabIndex = 0;
      } else {
        panel.setAttribute("hidden", "until-found");
        panel.removeAttribute("tabindex");
      }
    });
  }

  specs.forEach((spec, i) => {
    const tabId = `${prefix}-tab-${spec.id}`;
    const selected = i === active;
    const btn = el("button", {
      type: "button",
      role: "tab",
      id: tabId,
      "aria-selected": String(selected),
      tabindex: selected ? "0" : "-1",
      onclick: () => select(i, false),
      onkeydown: (e) => {
        if (e.key === "ArrowRight") { e.preventDefault(); select((i + 1) % specs.length, true); }
        else if (e.key === "ArrowLeft") { e.preventDefault(); select((i - 1 + specs.length) % specs.length, true); }
        else if (e.key === "Home") { e.preventDefault(); select(0, true); }
        else if (e.key === "End") { e.preventDefault(); select(specs.length - 1, true); }
      },
    }, spec.label);
    const panel = el("div", {
      role: "tabpanel",
      "aria-labelledby": tabId,
      tabindex: selected ? "0" : null,
      hidden: selected ? null : "until-found",
    }, el("div", { class: "tab-body" }, ...list(spec.content)));
    panel.addEventListener("beforematch", () => select(i, false));
    tabButtons.push(btn);
    tabPanels.push(panel);
  });

  return el("div", { class: "tabs" },
    el("div", { class: "tablist", role: "tablist", "aria-label": "详情视图切换" }, ...tabButtons),
    el("div", { class: "tabpanels" }, ...tabPanels));
}

// ---------------------------------------------------------------------------
// Pure-DOM Markdown Renderer (zero innerHTML, strict Trusted Types compliant)
// ---------------------------------------------------------------------------

function renderInline(text) {
  const frag = document.createDocumentFragment();
  const pattern = /(`[^`]+`|\*\*[^*]+\*\*|\*[^*]+\*)/g;
  let last = 0;
  for (const match of text.matchAll(pattern)) {
    if (match.index > last) frag.append(text.slice(last, match.index));
    const token = match[0];
    if (token.startsWith("`")) frag.append(el("code", {}, token.slice(1, -1)));
    else if (token.startsWith("**")) frag.append(el("strong", {}, renderInline(token.slice(2, -2))));
    else frag.append(el("em", {}, token.slice(1, -1)));
    last = match.index + token.length;
  }
  if (last < text.length) frag.append(text.slice(last));
  return frag;
}

function splitPipeRow(line) {
  const trimmed = line.trim().replace(/^\|/, "").replace(/\|$/, "");
  const cells = [];
  let cur = "";
  for (let i = 0; i < trimmed.length; i++) {
    if (trimmed[i] === "\\" && trimmed[i + 1] === "|") { cur += "|"; i++; }
    else if (trimmed[i] === "|") { cells.push(cur.trim()); cur = ""; }
    else cur += trimmed[i];
  }
  cells.push(cur.trim());
  return cells;
}

function renderMarkdown(source) {
  const host = el("article", { class: "md-doc" });
  const lines = String(source ?? "").replace(/\r\n/g, "\n").split("\n");
  let i = 0;

  while (i < lines.length) {
    const line = lines[i];
    const trimmed = line.trim();
    if (!trimmed) { i++; continue; }

    if (trimmed.startsWith("```")) {
      const buf = [];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith("```")) { buf.push(lines[i]); i++; }
      i++;
      host.append(el("pre", {}, el("code", {}, buf.join("\n"))));
      continue;
    }

    if (/^(-{3,}|\*{3,})$/.test(trimmed)) {
      host.append(el("hr"));
      i++;
      continue;
    }

    const heading = /^(#{1,4})\s+(.+)$/.exec(trimmed);
    if (heading) {
      host.append(el(`h${heading[1].length}`, {}, renderInline(heading[2])));
      i++;
      continue;
    }

    if (trimmed.startsWith("> ")) {
      const buf = [];
      while (i < lines.length && lines[i].trim().startsWith("> ")) {
        buf.push(lines[i].trim().slice(2));
        i++;
      }
      host.append(el("blockquote", {}, renderInline(buf.join(" "))));
      continue;
    }

    if (trimmed.includes("|") && i + 1 < lines.length && /^\|?[\s:|-]+\|[\s:|-]*$/.test(lines[i + 1].trim())) {
      const headers = splitPipeRow(lines[i]).map((c) => renderInline(c));
      i += 2;
      const bodyRows = [];
      while (i < lines.length && lines[i].trim().includes("|")) {
        bodyRows.push(splitPipeRow(lines[i]).map((c) => renderInline(c)));
        i++;
      }
      host.append(el("div", { class: "scroll" }, table("报告表格", headers, bodyRows)));
      continue;
    }

    if (/^[-*]\s+/.test(trimmed)) {
      const items = [];
      while (i < lines.length && /^[-*]\s+/.test(lines[i].trim())) {
        items.push(el("li", {}, renderInline(lines[i].trim().replace(/^[-*]\s+/, ""))));
        i++;
      }
      host.append(el("ul", {}, ...items));
      continue;
    }

    if (/^\d+\.\s+/.test(trimmed)) {
      const items = [];
      while (i < lines.length && /^\d+\.\s+/.test(lines[i].trim())) {
        items.push(el("li", {}, renderInline(lines[i].trim().replace(/^\d+\.\s+/, ""))));
        i++;
      }
      host.append(el("ol", {}, ...items));
      continue;
    }

    const para = [];
    while (i < lines.length && lines[i].trim() && !/^(#{1,4}\s|[-*]\s|\d+\.\s|>\s|```|---)/.test(lines[i].trim())) {
      para.push(lines[i].trim());
      i++;
    }
    host.append(el("p", {}, renderInline(para.join(" "))));
  }
  return host;
}

// ---------------------------------------------------------------------------
// Slide-Over Inspector Dialog (Run Detail + Doc Preview, Scenario Detail, Glossary)
// ---------------------------------------------------------------------------

function openInspector(title, metaNodes, ...bodyNodes) {
  const dialog = document.getElementById("inspector");
  document.getElementById("inspector-title").textContent = title;
  document.getElementById("inspector-meta").replaceChildren(...list(metaNodes).filter(Boolean));
  document.getElementById("inspector-body").replaceChildren(...bodyNodes.filter(Boolean));
  if (!dialog.open) dialog.showModal();
  document.getElementById("inspector-body").scrollTop = 0;
}

async function getJson(url) {
  const response = await fetch(url, { cache: "no-store", signal: AbortSignal.timeout(5000) });
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  return response.json();
}

function buildRunOverview(data, focusScenario) {
  const { run } = data;
  const parts = [];

  if (focusScenario && run.cells?.[focusScenario]) {
    const cell = run.cells[focusScenario];
    const latency = Object.entries(cell.p50_ms ?? {});
    parts.push(
      el("div", { class: "doc-bar" },
        el("button", { type: "button", class: "btn-mini", onclick: () => renderRunInspector(data, "overview", null) }, "← 返回整轮概览"),
        el("button", { type: "button", class: "btn-mini", onclick: () => showScenario(focusScenario) }, `查看 ${focusScenario} 场景规格 →`)),
      el("div", { class: "meta-grid" },
        metaCell("场景", `${focusScenario} v${cell.version}`),
        metaCell("结果", el("span", { class: `r-${cell.result}` }, `${MARK[cell.result] ?? "?"} ${cell.result.toUpperCase()}`)),
        metaCell("操作步数", `${cell.steps} / ${cell.step_budget ?? "—"}`),
        metaCell("操作输出", `${num(cell.op_chars)} 字符`),
        metaCell("Judge", cell.judge === null ? "未评审" : `${cell.judge}/8 (${cell.judge_by})`)),
      el("div", { class: "scroll" }, list(cell.checks).length
        ? table("场景断言结果", ["断言", "结果", "来源", "说明"], cell.checks.map((c) => [
          el("code", {}, c.id),
          el("span", { class: `r-${c.status}` }, `${MARK[c.status] ?? "?"} ${c.status}`),
          c.source === "auto" ? "机器" : "人工",
          c.desc,
        ]))
        : el("p", { class: "muted" }, "旧版自报记录没有断言级机器证据；详细说明请切换至“详细文档”页签。")),
      latency.length ? el("div", {},
        el("h3", {}, "p50 延迟（按命令）"),
        el("ul", { class: "chips" }, ...latency.map(([cmd, ms]) =>
          el("li", { class: "pill" }, `${cmd}: ${ms} ms`)))) : null,
      cell.notes ? el("div", { class: "callout" }, cell.notes) : null,
    );
    return parts.filter(Boolean);
  }

  const hostStr = run.host ? `${run.host.os ?? ""} ${run.host.arch ?? ""}`.trim() : "—";
  const cgStr = run.code_gate ? `${run.code_gate.passed ? "✓ PASS" : "✕ FAIL"} · ${run.code_gate.command}` : "未记录";
  parts.push(
    el("div", { class: "meta-grid" },
      metaCell("场景通过", `${run.passed} / ${run.total}`),
      metaCell("Judge 均分", run.judge_avg === null ? "—" : `${run.judge_avg} / 8`),
      metaCell("核心步数", num(run.steps)),
      metaCell("操作 / 探索输出", `${num(run.op_chars)} / ${num(run.disc_chars ?? 0)}`),
      metaCell("代码门禁", cgStr),
      metaCell("运行主机", hostStr)),
  );

  parts.push(
    el("div", {},
      el("h3", {}, "判定理由"),
      el("ul", {}, ...(list(run.reasons).length ? list(run.reasons) : ["全部门禁通过"]).map((r) => el("li", {}, r)))),
  );

  const invNotes = run.invariant_notes ?? {};
  parts.push(
    el("div", {},
      el("h3", {}, "P0 安全不变量（点击查看术语与检查机制）"),
      el("ul", { class: "chips" }, ...Object.entries(run.invariants ?? {}).map(([inv, st]) =>
        el("li", {}, el("button", {
          type: "button",
          class: `chip-btn r-${st}`,
          title: invNotes[inv] || "点击查看该不变量说明",
          onclick: (e) => openTerm(inv, e.currentTarget),
        }, `${inv} ${MARK[st] ?? "?"}`))))),
  );

  const cellEntries = Object.entries(run.cells ?? {}).sort(([a], [b]) => a.localeCompare(b, undefined, { numeric: true }));
  parts.push(
    el("div", { class: "scroll" }, table("本轮场景结果", ["场景", "结果", "步数", "输出", "Judge", "操作"], cellEntries.map(([sid, c]) => [
      el("button", { type: "button", class: "link mono", onclick: () => renderRunInspector(data, "overview", sid) }, `${sid} v${c.version}`),
      el("span", { class: `r-${c.result}` }, `${MARK[c.result] ?? "?"} ${c.result}`),
      `${c.steps}/${c.step_budget ?? "—"}`,
      num(c.op_chars),
      c.judge === null ? "—" : `${c.judge}/8`,
      el("button", { type: "button", class: "btn-mini", onclick: () => showScenario(sid) }, "规格"),
    ]), [2, 3, 4])),
  );

  if (list(run.highlights).length) {
    parts.push(el("div", {}, el("h3", {}, "亮点"), el("ul", {}, ...run.highlights.map((h) => el("li", {}, h)))));
  }
  if (list(run.action_items).length) {
    parts.push(el("div", {}, el("h3", {}, "后续行动项"), el("ol", {}, ...run.action_items.map((a) => el("li", {}, a)))));
  }
  return parts;
}

function buildRunDocTab(data) {
  const doc = data.doc ?? { source: "generated", markdown: "" };
  let rawMode = false;
  const contentBox = el("div", {}, renderMarkdown(doc.markdown));
  const toggleBtn = el("button", {
    type: "button",
    class: "btn-mini",
    onclick: () => {
      rawMode = !rawMode;
      toggleBtn.textContent = rawMode ? "切换为渲染预览" : "查看 Markdown 源码";
      contentBox.replaceChildren(rawMode ? el("pre", { class: "raw-code" }, doc.markdown) : renderMarkdown(doc.markdown));
    },
  }, "查看 Markdown 源码");

  return [
    el("div", { class: "doc-bar" },
      el("span", { class: "pill" }, doc.source === "report.md" ? "来源：runs/<id>/report.md（归档文档）" : "来源：由结构化证据自动生成"),
      toggleBtn),
    doc.warning ? el("p", { class: "diag" }, doc.warning) : null,
    contentBox,
  ].filter(Boolean);
}

function buildRunTraceTab(data) {
  const { run, events } = data;
  if (list(events).length) {
    return [
      el("p", { class: "muted" }, `共展示最近 ${events.length} 条记录到的 CLI 调用（敏感输入参数已脱敏）。`),
      el("div", { class: "scroll" }, table("CLI 命令轨迹", ["时间", "场景", "命令", "阶段", "退出", "耗时 ms", "输出"], events.map((e) => [
        el("span", { class: "mono" }, clock(e.ts)),
        el("code", {}, e.scenario),
        el("code", { title: list(e.argv).join(" ") }, e.cmd),
        e.phase,
        e.exit,
        e.dur_ms,
        num(e.stdout_chars),
      ]), [4, 5, 6])),
    ];
  }
  return [
    el("p", { class: "muted" }, run.kind === "legacy"
      ? "旧版 v1 记录无机器采集的 events.jsonl 轨迹，以下为结构化记录元数据："
      : "暂无录制的命令轨迹。"),
    el("pre", { class: "raw-code" }, JSON.stringify(run, null, 2)),
  ];
}

function renderRunInspector(data, initialTab = "overview", focusScenario = null) {
  const { run } = data;
  const title = `${short(run.label)}${run.title ? ` — ${run.title}` : ""}`;
  const meta = [
    verdictBadge(run.verdict, run.kind),
    el("code", {}, run.run_id),
    el("span", {}, `构建 ${run.build}`),
    run.suite ? el("span", { class: "pill" }, run.suite) : null,
  ];
  const tabs = buildTabs("run", [
    { id: "overview", label: focusScenario ? `概览 · ${focusScenario}` : "概览与断言", content: buildRunOverview(data, focusScenario) },
    { id: "doc", label: data.doc?.source === "report.md" ? "详细文档 (report.md)" : "详细文档（生成）", content: buildRunDocTab(data) },
    { id: "trace", label: list(data.events).length ? `命令轨迹 (${data.events.length})` : "结构化数据", content: buildRunTraceTab(data) },
  ], initialTab);
  openInspector(title, meta, tabs);
}

async function showRun(runId, opts = {}) {
  try {
    const data = await getJson(`/api/run/${encodeURIComponent(runId)}`);
    renderRunInspector(data, opts.tab ?? "overview", opts.scenario ?? null);
  } catch (error) {
    openInspector("无法加载轮次", [], el("p", { class: "diag error" }, `${runId}: ${error.message}`));
  }
}

async function showScenario(sid) {
  try {
    const { scenario: sc, health, capabilities } = await getJson(`/api/scenario/${encodeURIComponent(sid)}`);
    const meta = [
      el("span", { class: "pill" }, `v${sc.version}`),
      el("span", { class: "pill" }, sc.suite),
      el("span", { class: "pill" }, sc.tier),
      el("code", {}, `#${sc.hash}`),
      health ? el("span", {}, `近 20 次通过率 ${percent(health.rate_recent)}`) : null,
    ];

    const specTab = [
      el("div", { class: "meta-grid" },
        metaCell("步数预算", `<= ${sc.step_budget} 步`),
        metaCell("输出预算", `<= ${num(sc.stdout_budget_chars)} 字符`),
        metaCell("断言总数", `${list(sc.checks).length} 条`),
        metaCell("累计执行", health ? `${health.executions} 次` : "—")),
      el("div", {},
        el("h3", {}, "Executor 目标提示（Goal Prompt）"),
        el("div", { class: "callout" }, sc.goal_prompt)),
      list(sc.zero_pollution_rules).length ? el("div", {},
        el("h3", {}, "零污染约束（Zero-Pollution Rules）"),
        el("ul", {}, ...sc.zero_pollution_rules.map((r) => el("li", {}, r)))) : null,
      el("div", {},
        el("h3", {}, "可执行断言清单（Checks）"),
        el("div", { class: "scroll" }, table("场景断言定义", ["断言 ID", "说明", "方式", "规则 / 期望", "绑定"], list(sc.checks).map((c) => {
          const rule = c.manual ? "人工核验（需附证据）"
            : `${c.match?.cmd ?? "*"}${c.mode ? ` (${c.mode})` : ""} → ${JSON.stringify(c.expect)}`;
          const tags = [];
          if (c.invariant) {
            tags.push(el("button", {
              type: "button", class: "chip-btn t-info", onclick: (e) => openTerm(c.invariant, e.currentTarget),
            }, c.invariant));
          }
          for (const cap of list(c.capabilities)) tags.push(el("span", { class: "pill" }, cap));
          return [
            el("code", { class: "nowrap" }, c.id),
            c.desc,
            el("span", { class: "pill" }, c.manual ? "人工" : "机器"),
            el("code", {}, rule),
            el("div", { class: "chips" }, ...tags),
          ];
        })))),
    ].filter(Boolean);

    const watchTab = [
      el("div", {},
        el("h3", {}, "变更监控路径（watch_paths）"),
        el("ul", { class: "chips" }, ...list(sc.watch_paths).map((p) => el("li", { class: "pill" }, p)))),
      list(capabilities).length ? el("div", {},
        el("h3", {}, "关联能力门禁（点击状态查看说明）"),
        el("div", { class: "scroll" }, table("关联能力", ["能力", "当前状态", "毕业进度", "典型失败模式"], capabilities.map((c) => [
          el("span", {}, el("span", { class: "cap-title" }, c.title), el("code", { class: "cap-code" }, c.id)),
          gateBadge(c.status),
          `${c.streak}/${c.needed}`,
          c.failure_pattern || "—",
        ])))) : null,
      list(sc.changelog).length ? el("div", {},
        el("h3", {}, "版本变更记录（Changelog）"),
        el("ul", {}, ...sc.changelog.map((item) =>
          el("li", {}, el("strong", {}, `v${item.version}`), ` (${item.date}) — ${item.note}`)))) : null,
    ].filter(Boolean);

    const rawTab = [el("pre", { class: "raw-code" }, JSON.stringify(sc, null, 2))];

    openInspector(`${sc.id} · ${sc.title}`, meta, buildTabs("sc", [
      { id: "spec", label: "目标与断言", content: specTab },
      { id: "watch", label: "监控路径与门禁", content: watchTab },
      { id: "raw", label: "原始 JSON", content: rawTab },
    ], "spec"));
  } catch (error) {
    openInspector("无法加载场景", [], el("p", { class: "diag error" }, `${sid}: ${error.message}`));
  }
}

function showGlossary(focusKey = null) {
  const entries = Object.values(glossary);
  const byGroup = (group) => entries.filter((e) => e.group === group).map((e) =>
    el("div", { class: "glossary-card" },
      el("div", { class: "glossary-card-head" },
        el("span", { class: `badge t-${e.tone ?? "muted"}` }, e.code),
        el("strong", {}, e.label)),
      el("p", {}, e.summary),
      list(e.criteria).length ? el("ul", {}, ...e.criteria.map((c) => el("li", {}, c))) : null,
      e.impact ? el("p", { class: "muted" }, `影响：${e.impact}`) : null,
      e.action ? el("p", {}, `建议：${e.action}`) : null));

  const focusGroup = glossary[focusKey]?.group;
  const initial = focusGroup === "gate" ? "gate" : focusGroup === "invariant" ? "invariant" : "verdict";
  openInspector("判定类型、门禁与不变量术语", [el("span", {}, "与后端门禁引擎（gates.py）保持单一事实源")],
    buildTabs("gloss", [
      { id: "verdict", label: "发布判定 (Verdict)", content: [el("div", { class: "glossary-grid" }, ...byGroup("verdict"))] },
      { id: "gate", label: "能力门禁状态", content: [el("div", { class: "glossary-grid" }, ...byGroup("gate"))] },
      { id: "invariant", label: "P0 安全不变量 (INV-1..7)", content: [el("div", { class: "glossary-grid" }, ...byGroup("invariant"))] },
    ], initial));
}

function metaCell(label, value) {
  return el("div", { class: "meta-cell" }, el("span", {}, label), el("strong", {}, value));
}

const runLink = (ref, key, scenario) => el("button", {
  type: "button", class: "link mono", "data-key": key,
  onclick: () => showRun(ref.run_id, { scenario }),
}, short(ref.label));

// ---------------------------------------------------------------------------
// Main Workspace Charts & Panels
// ---------------------------------------------------------------------------

function bucketLabel(b) {
  if (b.label) return b.label;
  return b.first === b.last ? b.first : `${b.first}–${b.last}`;
}

function bucketShort(b) {
  const raw = bucketLabel(b);
  const runMatch = /^Run\s*(#\d+)$/i.exec(raw);
  if (runMatch) return runMatch[1];
  const dateMatch = /^\d{4}-(\d\d-\d\d)$/.exec(raw);
  if (dateMatch) return dateMatch[1];
  return short(raw).slice(0, 10);
}

function jumpToBucket(b) {
  if (b.run_id) {
    showRun(b.run_id);
    return;
  }
  document.getElementById("filters").reset();
  query.offset = b.offset;
  loadRuns();
  document.getElementById("runs-title").scrollIntoView({ block: "start", behavior: "smooth" });
}

// Pass and fail differ in height as well as colour (WCAG 1.4.1).
function strip(item) {
  const slots = 40;
  const pitch = 3.5;
  const W = slots * pitch;
  const H = 18;
  const recent = list(item.recent);
  const failed = recent.filter((r) => r.result === "fail").length;
  const offset = slots - recent.length;
  const svg = svgEl("svg", {
    class: "strip", width: W, height: H, viewBox: `0 0 ${W} ${H}`, role: "img",
    "aria-label": `${item.id} 近 ${recent.length} 次执行，失败 ${failed} 次`,
  });
  for (let s = 0; s < offset; s++) {
    svg.append(svgEl("rect", { x: s * pitch, y: 15, width: 2.4, height: 2, rx: 0.7, class: "slot" }));
  }
  recent.forEach((r, i) => {
    const fail = r.result === "fail";
    const bar = svgEl("rect", {
      x: (offset + i) * pitch, y: fail ? 1 : 8, width: 2.5, height: fail ? 16 : 9, rx: 0.9,
      class: `bar ${fail ? "fail" : "pass"}`,
    }, `${short(r.label)} · ${r.result.toUpperCase()}`);
    bar.addEventListener("click", () => showRun(r.run_id, { scenario: item.id }));
    svg.append(bar);
  });
  return svg;
}

function timelineLegend(buckets) {
  const totals = { SHIP: 0, PARTIAL: 0, HOLD: 0, ROLLBACK: 0 };
  for (const b of buckets) {
    for (const v of VERDICTS) totals[v] += b.verdicts?.[v] ?? 0;
  }
  const items = VERDICTS.filter((v) => totals[v] > 0 || v === "SHIP" || v === "HOLD").map((v) =>
    el("button", {
      type: "button",
      class: `legend-item v-${v.toLowerCase()}`,
      title: `按 ${v} 筛选轮次记录`,
      onclick: () => {
        const select = document.getElementById("filters").elements.verdict;
        select.value = select.value === v ? "" : v;
        query.offset = 0;
        loadRuns();
        document.getElementById("runs-title").scrollIntoView({ block: "start", behavior: "smooth" });
      },
    },
      el("span", { class: "legend-dot", "aria-hidden": "true" }),
      `${v} `,
      el("span", { class: "mono" }, String(totals[v]))));
  return [
    ...items,
    el("span", { class: "legend-key" },
      el("span", { class: "legend-swatch-solid", "aria-hidden": "true" }), "机器判定",
      el("span", { class: "legend-swatch-dashed", "aria-hidden": "true" }), "旧版自报"),
  ];
}

function timelineChart(buckets) {
  const W = 960, BAR_TOP = 2, BAR_H = 12, BASE_Y = BAR_TOP + BAR_H + 1, H = 29;
  const totalRuns = buckets.reduce((n, b) => n + b.count, 0);
  const step = W / Math.max(buckets.length, 1);
  const compact = buckets.length <= 24;
  const barW = compact ? Math.min(20, Math.max(8, step * 0.28)) : Math.max(step - 2, 2);
  const tallest = Math.max(1, ...buckets.map((b) => b.count));

  const defaultReadout = `${buckets[0].first} → ${buckets.at(-1).last} · 点击柱条查看对应轮次`;
  const readout = el("span", { class: "timeline-readout" }, defaultReadout);

  const svg = svgEl("svg", {
    viewBox: `0 0 ${W} ${H}`, class: "timeline", role: "img",
    "aria-label": `${totalRuns} 轮的判定分布，从旧到新`,
  });
  svg.append(svgEl("line", { x1: 0, y1: BASE_Y, x2: W, y2: BASE_Y, class: "tl-track" }));

  const labelStep = buckets.length <= 10 ? 1 : buckets.length <= 24 ? 2 : 0;
  buckets.forEach((b, i) => {
    const slotX = i * step;
    const barX = compact ? slotX + (step - barW) / 2 : slotX + 1;
    let y = BAR_TOP + BAR_H;
    const detail = VERDICTS.filter((v) => b.verdicts?.[v]).map((v) => `${v} ${b.verdicts[v]}`).join(" · ");
    const tag = b.comparable ? "机器判定" : "旧版自报";
    const summary = `${bucketLabel(b)} · ${b.count > 1 ? `${b.count} 轮 · ` : ""}${detail}（${tag}）`;

    const group = svgEl("g", {
      class: `tl-bucket${b.comparable ? "" : " legacy"}`,
      tabindex: "0",
      role: "button",
      "aria-label": summary,
    }, summary);

    group.append(svgEl("rect", { x: slotX, y: 0, width: step, height: H, class: "tl-hit" }));
    for (const verdict of VERDICTS) {
      const count = b.verdicts?.[verdict] ?? 0;
      if (!count) continue;
      const height = Math.max(3, (count / tallest) * BAR_H);
      y -= height;
      group.append(svgEl("rect", {
        x: barX, y, width: barW, height, rx: compact ? 3 : 1.5,
        class: `tl-bar v-${verdict.toLowerCase()}`,
      }));
    }

    const showLabel = compact
      ? (i % labelStep === 0 || i === buckets.length - 1)
      : (i === 0 || i === Math.floor(buckets.length / 2) || i === buckets.length - 1);
    if (showLabel) {
      const label = svgEl("text", { x: barX + barW / 2, y: H - 2, class: "tl-label" });
      label.textContent = bucketShort(b);
      group.append(label);
    }

    const show = () => { readout.textContent = summary; };
    const reset = () => { readout.textContent = defaultReadout; };
    group.addEventListener("pointerenter", show);
    group.addEventListener("focus", show);
    group.addEventListener("pointerleave", reset);
    group.addEventListener("blur", reset);
    group.addEventListener("click", () => jumpToBucket(b));
    group.addEventListener("keydown", (e) => {
      if (e.key === "Enter" || e.key === " ") { e.preventDefault(); jumpToBucket(b); }
    });
    svg.append(group);
  });

  return el("div", {},
    el("div", { class: "timeline-head" },
      el("span", {}, `判定时间轴 · 共 ${num(totalRuns)} 轮${buckets.length < totalRuns ? `（聚合为 ${buckets.length} 桶）` : ""}`),
      readout),
    svg);
}

const CHART_SPECS = [
  {
    key: "pass_rate", title: "通过率", series: "pass", higherIsBetter: true,
    domain: [0, 100], ticks: [100, 50, 0],
    fmt: (v) => `${Math.round(v)}%`,
    fmtAxis: (v) => `${Math.round(v)}%`,
    fmtDelta: (d) => `${d > 0 ? "+" : ""}${Math.round(d)}%`,
  },
  {
    key: "judge", title: "Judge", series: "accent", higherIsBetter: true,
    domain: [0, 8], ticks: [8, 4, 0], threshold: { value: 6.5, label: "6.5" },
    fmt: (v) => `${(Math.round(v * 10) / 10).toFixed(1)}/8`,
    fmtAxis: (v) => (Number.isInteger(v) ? String(v) : v.toFixed(1)),
    fmtDelta: (d) => `${d > 0 ? "+" : ""}${(Math.round(d * 10) / 10).toFixed(1)}`,
  },
  {
    key: "op_chars", title: "输出字符", series: "violet", higherIsBetter: false,
    fmt: (v) => (v >= 10000 ? `${(v / 1000).toFixed(1)}k` : num(Math.round(v))),
    fmtAxis: (v) => (v >= 1000 ? `${(v / 1000).toFixed(v >= 10000 ? 0 : 1)}k` : String(Math.round(v))),
    fmtDelta: (d) => {
      const abs = Math.abs(d);
      const s = abs >= 1000 ? `${(abs / 1000).toFixed(1)}k` : String(Math.round(abs));
      return `${d > 0 ? "+" : "-"}${s}`;
    },
  },
  {
    key: "steps", title: "操作步数", series: "teal", higherIsBetter: false,
    fmt: (v) => `${Math.round(v * 10) / 10} 步`,
    fmtAxis: (v) => String(Math.round(v)),
    fmtDelta: (d) => `${d > 0 ? "+" : ""}${Math.round(d * 10) / 10}`,
  },
];

function computeDomain(cfg, numbers) {
  if (cfg.domain) return { low: cfg.domain[0], high: cfg.domain[1], ticks: cfg.ticks };
  if (!numbers.length) return { low: 0, high: 1, ticks: [1, 0] };
  const rawMin = Math.min(...numbers);
  const rawMax = Math.max(...numbers);
  if (rawMax === rawMin) {
    const pad = rawMax === 0 ? 1 : Math.max(1, rawMax * 0.2);
    const low = Math.max(0, Math.floor(rawMin - pad));
    const high = Math.ceil(rawMax + pad);
    return { low, high, ticks: [high, (high + low) / 2, low] };
  }
  const span = rawMax - rawMin;
  const low = Math.max(0, Math.floor(rawMin - span * 0.14));
  const high = Math.ceil(rawMax + span * 0.14);
  return { low, high, ticks: [high, (high + low) / 2, low] };
}

function deltaMeta(cfg, current, prev) {
  if (typeof current !== "number" || typeof prev !== "number") return { text: "", cls: "flat" };
  const diff = current - prev;
  if (Math.abs(diff) < 0.05) return { text: "持平", cls: "flat" };
  const improved = cfg.higherIsBetter ? diff > 0 : diff < 0;
  return { text: `${diff > 0 ? "▲" : "▼"} ${cfg.fmtDelta(diff)}`, cls: improved ? "good" : "bad" };
}

function lineChart(cfg, buckets) {
  const W = 280, H = 82, L = 34, R = 8, T = 7, B = 17;
  const PW = W - L - R;
  const PH = H - T - B;

  const points = buckets.map((b, i) => ({
    i, b, v: typeof b[cfg.key] === "number" ? b[cfg.key] : null,
  }));
  const valid = points.filter((p) => p.v !== null);
  const numbers = valid.map((p) => p.v);
  const { low, high, ticks } = computeDomain(cfg, numbers);

  const x = (i) => (buckets.length < 2 ? L + PW / 2 : L + (i * PW) / (buckets.length - 1));
  const y = (v) => (high === low ? T + PH / 2 : T + PH - ((v - low) / (high - low)) * PH);

  const latest = valid.at(-1) ?? null;
  const prevLatest = valid.length >= 2 ? valid.at(-2) : null;
  const defaultVal = latest ? cfg.fmt(latest.v) : "—";
  const defaultRange = numbers.length ? `${cfg.fmtAxis(Math.min(...numbers))}–${cfg.fmtAxis(Math.max(...numbers))}` : "无数据";
  const defaultDelta = latest && prevLatest ? deltaMeta(cfg, latest.v, prevLatest.v) : { text: "", cls: "flat" };

  const valNode = el("strong", { class: "chart-val mono" }, defaultVal);
  const deltaNode = el("span", { class: `chart-delta ${defaultDelta.cls}` }, defaultDelta.text);
  const subNode = el("span", { class: "chart-sub mono" }, defaultRange);

  const svg = svgEl("svg", {
    viewBox: `0 0 ${W} ${H}`,
    class: `line-chart series-${cfg.series}`,
    role: "img",
    "aria-label": `${cfg.title}折线图，最近值 ${defaultVal}`,
  });

  // Soft vertical area gradient (uses currentColor -> inherits --series cleanly in light/dark)
  const gradId = `grad-${cfg.key}`;
  const defs = svgEl("defs");
  const grad = svgEl("linearGradient", { id: gradId, x1: "0", y1: "0", x2: "0", y2: "1" });
  grad.append(
    svgEl("stop", { offset: "0%", "stop-color": "currentColor", "stop-opacity": "0.24" }),
    svgEl("stop", { offset: "100%", "stop-color": "currentColor", "stop-opacity": "0" }),
  );
  defs.append(grad);
  svg.append(defs);

  // Horizontal gridlines & Y-axis tick labels
  ticks.forEach((tv, idx) => {
    const ty = y(tv);
    svg.append(svgEl("line", {
      x1: L, y1: ty, x2: W - R, y2: ty,
      class: idx === ticks.length - 1 ? "axis-base" : "grid-line",
    }));
    const lbl = svgEl("text", { x: L - 6, y: ty + 3, class: "axis-text axis-text-y" });
    lbl.textContent = cfg.fmtAxis(tv);
    svg.append(lbl);
  });

  // Optional SHIP threshold reference line (e.g., Judge >= 6.5)
  if (cfg.threshold && cfg.threshold.value >= low && cfg.threshold.value <= high) {
    const ty = y(cfg.threshold.value);
    svg.append(svgEl("line", { x1: L, y1: ty, x2: W - R, y2: ty, class: "threshold-line" },
      `SHIP 门禁阈值 >= ${cfg.threshold.label}`));
    const tl = svgEl("text", { x: W - R, y: ty - 3, class: "threshold-label" });
    tl.textContent = `≥${cfg.threshold.label}`;
    svg.append(tl);
  }

  // Split valid points into contiguous native (solid + gradient) and legacy (dashed) segments
  const segments = [];
  for (const pt of valid) {
    const prevSeg = segments.at(-1);
    if (prevSeg && prevSeg.comparable === pt.b.comparable) {
      prevSeg.pts.push(pt);
    } else {
      if (prevSeg) {
        const splitX = (x(prevSeg.pts.at(-1).i) + x(pt.i)) / 2;
        svg.append(svgEl("line", { x1: splitX, y1: T, x2: splitX, y2: T + PH, class: "split-line" },
          "口径分界：旧版自报 → 机器判定"));
      }
      segments.push({ comparable: pt.b.comparable, pts: [pt] });
    }
  }

  const baseY = T + PH;
  for (const seg of segments) {
    if (seg.pts.length < 2) continue;
    const coords = seg.pts.map((p) => `${x(p.i).toFixed(1)},${y(p.v).toFixed(1)}`);
    const lineD = `M ${coords.join(" L ")}`;
    const firstX = x(seg.pts[0].i).toFixed(1);
    const lastX = x(seg.pts.at(-1).i).toFixed(1);
    const areaD = `${lineD} L ${lastX},${baseY} L ${firstX},${baseY} Z`;
    svg.append(svgEl("path", {
      d: areaD,
      class: seg.comparable ? "area-native" : "area-legacy",
      ...(seg.comparable ? { fill: `url(#${gradId})` } : {}),
    }));
    svg.append(svgEl("path", { d: lineD, class: seg.comparable ? "path-native" : "path-legacy" }));
  }

  // Data markers (all points when <= 24 buckets, endpoints only when denser)
  const showAllDots = buckets.length <= 24;
  valid.forEach((pt, idx) => {
    if (!showAllDots && idx !== 0 && idx !== valid.length - 1) return;
    svg.append(svgEl("circle", {
      cx: x(pt.i), cy: y(pt.v), r: showAllDots ? 2.6 : 2.2,
      class: pt.b.comparable ? "dot-native" : "dot-legacy",
    }));
  });

  // X-axis labels
  if (buckets.length) {
    const indices = buckets.length <= 6
      ? buckets.map((_, i) => i)
      : [0, Math.floor((buckets.length - 1) / 2), buckets.length - 1];
    indices.forEach((idx, pos) => {
      const align = buckets.length > 6 ? (pos === 0 ? " start" : pos === indices.length - 1 ? " end" : "") : "";
      const xl = svgEl("text", { x: x(idx), y: H - 3, class: `axis-text axis-text-x${align}` });
      xl.textContent = bucketShort(buckets[idx]);
      svg.append(xl);
    });
  }

  // Interactive hover/focus crosshair + active dot
  const crosshair = svgEl("line", { x1: L, y1: T, x2: L, y2: baseY, class: "crosshair" });
  const activeDot = svgEl("circle", { cx: L, cy: baseY, r: 3.8, class: "dot-active" });
  svg.append(crosshair, activeDot);

  const resetReadout = () => {
    crosshair.classList.remove("active");
    activeDot.classList.remove("active");
    valNode.textContent = defaultVal;
    deltaNode.textContent = defaultDelta.text;
    deltaNode.className = `chart-delta ${defaultDelta.cls}`;
    subNode.textContent = defaultRange;
  };

  if (buckets.length) {
    const colW = buckets.length < 2 ? PW : PW / (buckets.length - 1);
    points.forEach((pt, i) => {
      const cx = x(i);
      const hitX = Math.max(L, cx - colW / 2);
      const hitW = Math.min(W - R, cx + colW / 2) - hitX;
      const prevPt = valid.findLast((p) => p.i < i) ?? null;
      const label = bucketLabel(pt.b);
      const tip = pt.v === null
        ? `${label}: 无数据`
        : `${label}: ${cfg.fmt(pt.v)}${pt.b.comparable ? "" : "（旧版自报）"}`;
      const hit = svgEl("rect", {
        x: hitX, y: T, width: Math.max(hitW, 8), height: PH,
        class: "hit-col", tabindex: "0", role: "button", "aria-label": `${cfg.title} ${tip}`,
      }, tip);

      const activate = () => {
        crosshair.setAttribute("x1", cx);
        crosshair.setAttribute("x2", cx);
        crosshair.classList.add("active");
        if (pt.v !== null) {
          activeDot.setAttribute("cx", cx);
          activeDot.setAttribute("cy", y(pt.v));
          activeDot.classList.toggle("legacy", !pt.b.comparable);
          activeDot.classList.add("active");
          valNode.textContent = cfg.fmt(pt.v);
          const dm = prevPt ? deltaMeta(cfg, pt.v, prevPt.v) : { text: "", cls: "flat" };
          deltaNode.textContent = dm.text;
          deltaNode.className = `chart-delta ${dm.cls}`;
        } else {
          activeDot.classList.remove("active");
          valNode.textContent = "—";
          deltaNode.textContent = "";
          deltaNode.className = "chart-delta flat";
        }
        subNode.textContent = `${bucketShort(pt.b)}${pt.b.count > 1 ? ` · ${pt.b.count}轮` : ""}${pt.b.comparable ? "" : " · 自报"}`;
      };

      hit.addEventListener("pointerenter", activate);
      hit.addEventListener("focus", activate);
      hit.addEventListener("pointerleave", resetReadout);
      hit.addEventListener("blur", resetReadout);
      hit.addEventListener("click", () => jumpToBucket(pt.b));
      hit.addEventListener("keydown", (e) => {
        if (e.key === "Enter" || e.key === " ") { e.preventDefault(); jumpToBucket(pt.b); }
      });
      svg.append(hit);
    });
  }

  return el("figure", { class: "chart-card" },
    el("figcaption", { class: "chart-head" },
      el("span", { class: "chart-head-left" },
        el("span", { class: "chart-title" }, cfg.title),
        valNode),
      el("span", { class: "chart-head-right" }, deltaNode, subNode)),
    svg);
}

const panels = {
  headline: [(s) => [s.headline, s.diagnostics, s.more_diagnostics], ([h, diags, more]) => {
    const kpi = (label, ...value) => el("div", { class: "kpi-cell" },
      el("span", { class: "kpi-label" }, label),
      el("div", { class: "kpi-val" }, ...value));
    const diagCount = list(diags).length + (more || 0);
    return [
      kpi("最新判定",
        h.latest ? verdictBadge(h.latest.verdict, h.latest.kind) : el("span", { class: "muted" }, "—"),
        h.latest ? runLink(h.latest, "head:latest") : null),
      kpi("发布基线",
        h.baseline
          ? el("button", { type: "button", class: "link mono", onclick: () => showRun(h.baseline) }, short(h.baseline))
          : el("span", { class: "muted" }, "尚无基线")),
      kpi("累计轮次",
        el("span", { class: "mono" }, num(h.runs)),
        h.live ? el("span", { class: "kpi-sub" }, `+${h.live} 进行中`) : null),
      kpi("强制门禁",
        el("span", { class: h.mandatory ? "r-fail mono" : "mono" }, num(h.mandatory)),
        el("span", { class: "kpi-sub" }, "项待毕业")),
      kpi("已毕业能力",
        el("span", { class: "r-pass mono" }, num(h.graduated)),
        el("span", { class: "kpi-sub" }, "3 构建稳定")),
      kpi("数据健康",
        diagCount === 0
          ? el("span", { class: "r-pass" }, "✓ 全部可读")
          : el("a", { href: "#diag-panel", class: "diag-pill" }, `${diagCount} 个告警`)),
    ];
  }],

  attention: [(s) => s.attention, (items) => {
    document.getElementById("attention-wrap").hidden = !items.length;
    return items.map((item, i) => el("li", { class: item.level },
      item.text, item.run ? runLink(item.run, `attention:${i}`) : null));
  }],

  live: [(s) => s.live, (runs) => {
    const liveRuns = list(runs);
    document.getElementById("live").hidden = !liveRuns.length;
    return liveRuns.flatMap((run) => [
      el("div", { class: "live-head" },
        el("h2", {}, `进行中 · ${short(run.label)}`),
        el("div", { class: "chips" },
          verdictBadge(run.verdict, "live"),
          el("button", { type: "button", class: "btn-mini", onclick: () => showRun(run.run_id) }, "查看详情")),
      ),
      el("ul", { class: "chips" }, ...Object.entries(run.cells ?? {}).map(([sid, c]) =>
        el("li", {}, el("button", {
          type: "button", class: `chip-btn r-${c.result}`, "data-key": `live:${run.run_id}:${sid}`,
          onclick: () => showRun(run.run_id, { scenario: sid }),
        }, `${sid} ${MARK[c.result] ?? "?"} ${c.steps}/${c.step_budget}`)))),
      el("div", { class: "scroll" }, table("最近的命令", ["时间", "场景", "命令", "退出码", "耗时 ms"],
        list(run.tail).slice(-8).reverse().map((e) => [clock(e.ts), e.scenario, el("code", {}, e.cmd), e.exit, e.dur_ms]), [3, 4])),
    ]);
  }],

  "timeline-legend": [(s) => s.timeline, (buckets) => timelineLegend(list(buckets))],

  timeline: [(s) => s.timeline, (buckets) => (buckets.length
    ? [timelineChart(buckets)]
    : [el("p", { class: "muted" }, "还没有定稿的轮次。")])],

  trends: [(s) => s.timeline, (buckets) => CHART_SPECS.map((cfg) => lineChart(cfg, list(buckets)))],

  health: [(s) => s.health, (items) => [table("各场景的健康与规格", ["场景", "套件", "近 40 次执行", "通过率", "波动", "最近失败"],
    items.map((item) => [
      el("button", {
        type: "button", class: "sc-link", "data-key": `sc:${item.id}`,
        title: "点击查看场景目标、断言与监控路径",
        onclick: () => showScenario(item.id),
      },
        el("span", { class: "sc-id" }, item.id),
        el("span", { class: "sc-title" }, item.title)),
      el("span", { class: "suite-cell" },
        item.suite ? el("span", { class: "pill" }, item.suite === "extended" ? "ext" : item.suite) : null,
        item.tier ? el("span", { class: `pill${item.tier === "P0" ? " pill-p0" : ""}` }, item.tier) : null),
      strip(item),
      el("span", { class: "rate-cell mono" },
        el("span", { class: `rate-main${typeof item.rate_recent === "number" && item.rate_recent < 100 ? " r-fail" : ""}` }, percent(item.rate_recent)),
        typeof item.rate_all === "number" ? el("span", { class: "rate-all" }, `全 ${item.rate_all}%`) : null),
      item.flaky_builds ? el("span", { class: "r-fail mono" }, String(item.flaky_builds)) : el("span", { class: "muted" }, "—"),
      item.last_fail ? runLink(item.last_fail, `health:${item.id}`, item.id) : el("span", { class: "muted" }, "—"),
    ]), [3, 4])]],

  capabilities: [(s) => s.capabilities, (caps) => [table("能力门禁状态", ["能力", "状态", "毕业进度 / 失败", "关联场景"],
    caps.map((c) => {
      const segs = Array.from({ length: c.needed || 3 }, (_, idx) =>
        el("span", { class: `seg${idx < c.streak ? " filled" : ""}` }));
      const latestFail = list(c.failures).at(-1);
      return [
        el("span", { title: c.failure_pattern },
          el("span", { class: "cap-title" }, c.title),
          el("code", { class: "cap-code" }, c.id)),
        gateBadge(c.status),
        el("div", { class: "cap-prog" },
          el("div", { class: "cap-prog-top" },
            el("span", { class: "seg-bar", "aria-hidden": "true" }, ...segs),
            el("span", { class: "mono" }, c.failure_count ? `${c.streak}/${c.needed}` : "—")),
          c.failure_count
            ? el("div", { class: "cap-fail-meta" },
              el("span", {}, `失败 ${c.failure_count} 次`),
              latestFail ? runLink(latestFail, `cap:${c.id}:last`) : null)
            : el("div", { class: "cap-fail-meta" }, "无失败")),
        el("div", { class: "chips" },
          ...list(c.scenarios).map((sid) =>
            el("button", { type: "button", class: "btn-mini mono", onclick: () => showScenario(sid) }, sid)),
          !list(c.asserted_by).length ? el("span", { class: "pill r-fail", title: "缺少机器断言覆盖" }, "0 断言") : null),
      ];
    }))]],

  diagnostics: [(s) => [s.diagnostics, s.more_diagnostics], ([items, more]) => {
    const pill = document.getElementById("diag-pill");
    const panel = document.getElementById("diag-panel");
    const count = items.length + (more || 0);
    pill.hidden = count === 0;
    panel.hidden = count === 0;
    if (count) pill.textContent = `${count} 个数据告警`;
    return [
      ...items.map((d) => el("p", { class: `diag ${d.level}` }, `${d.source}: ${d.message}`)),
      more ? el("p", { class: "muted" }, `另有 ${more} 条，运行 evaluator.py validate 查看全部。`) : null,
    ].filter(Boolean);
  }],
};

const rendered = new Map();

function render(snapshot) {
  if (snapshot.glossary) glossary = snapshot.glossary;
  const focused = document.activeElement?.dataset?.key;
  for (const [id, [slice, build]] of Object.entries(panels)) {
    const host = document.getElementById(id);
    // One malformed panel must not blank the others.
    try {
      const data = slice(snapshot);
      const signature = JSON.stringify(data);
      if (rendered.get(id) === signature) continue;
      host.replaceChildren(...build(data));
      rendered.set(id, signature);
    } catch (error) {
      rendered.delete(id);
      host.replaceChildren(el("p", { class: "diag error" }, `面板渲染失败: ${error.message}`));
    }
  }
  if (focused) document.querySelector(`[data-key="${CSS.escape(focused)}"]`)?.focus({ preventScroll: true });
  fillScenarioFilter(snapshot);
}

function fillScenarioFilter(snapshot) {
  const select = document.getElementById("filters").elements.scenario;
  const ids = list(snapshot.health).map((h) => h.id);
  if (select.options.length === ids.length + 1) return;
  const chosen = select.value;
  select.replaceChildren(el("option", { value: "" }, "不限"), ...ids.map((id) => el("option", { value: id }, id)));
  select.value = chosen;
}

const query = { offset: 0 };
let runsRequest = 0;

async function loadRuns() {
  const form = document.getElementById("filters");
  const params = new URLSearchParams({
    verdict: form.elements.verdict.value, scenario: form.elements.scenario.value, offset: query.offset, limit: PAGE,
  });
  const request = ++runsRequest;
  const host = document.getElementById("runs");
  try {
    const page = await getJson(`/api/runs?${params}`);
    if (request !== runsRequest) return;
    const focused = document.activeElement?.dataset?.key;
    host.replaceChildren(table("轮次列表，新的在前", ["轮次", "判定", "文档", "通过", "Judge", "步数", "输出", "构建", "首要原因"],
      page.rows.map((r) => [
        runLink(r, `run:${r.run_id}`),
        verdictBadge(r.verdict, r.kind),
        el("button", {
          type: "button", class: "btn-mini", title: r.has_report ? "预览归档 report.md" : "预览自动生成报告",
          onclick: () => showRun(r.run_id, { tab: "doc" }),
        }, r.has_report ? "报告" : "预览"),
        `${r.passed}/${r.total}`,
        r.judge_avg ?? "—",
        r.steps,
        num(r.op_chars),
        el("code", {}, r.build),
        r.reason ? `${r.reason}${r.more_reasons ? ` (+${r.more_reasons})` : ""}` : "—",
      ]), [3, 4, 5, 6]));
    if (focused) host.querySelector(`[data-key="${CSS.escape(focused)}"]`)?.focus({ preventScroll: true });
    const shown = page.total ? `${page.offset + 1}–${page.offset + page.rows.length} / ${page.total}` : "0 / 0";
    document.getElementById("position").textContent = shown;
    document.getElementById("newer").disabled = page.offset === 0;
    document.getElementById("older").disabled = page.offset + page.rows.length >= page.total;
  } catch (error) {
    if (request === runsRequest) host.replaceChildren(el("p", { class: "diag error" }, `轮次列表加载失败: ${error.message}`));
  }
}

let etag = "";
let timer = 0;
let polling = false;

async function poll() {
  clearTimeout(timer);
  if (polling) return;
  polling = true;
  const status = document.getElementById("connection");
  try {
    const response = await fetch("/api/snapshot", {
      headers: etag ? { "If-None-Match": etag } : {},
      cache: "no-store",
      signal: AbortSignal.timeout(5000),
    });
    if (response.status === 304) {
      // Drain it, or the timeout signal later aborts the unread response.
      await response.arrayBuffer();
    } else {
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const snapshot = await response.json();
      if (snapshot.contract !== CONTRACT) {
        status.textContent = `契约 ${snapshot.contract} 不兼容，请刷新`;
        return;
      }
      render(snapshot);
      loadRuns();
      etag = response.headers.get("ETag") ?? "";
      status.dataset.state = snapshot.stale ? "stale" : "live";
    }
    status.textContent = status.dataset.state === "stale" ? "数据过期" : "实时";
  } catch (error) {
    etag = "";
    status.dataset.state = "offline";
    status.textContent = `已断开 (${error.message})`;
  } finally {
    polling = false;
    if (!document.hidden) timer = setTimeout(poll, POLL_MS);
  }
}

// Progressive enhancement fallback for browsers without <dialog closedby="any">
const inspectorDialog = document.getElementById("inspector");
inspectorDialog.addEventListener("close", () => { inspectorDialog.returnValue = ""; clearAnchor(); });
if (!("closedBy" in HTMLDialogElement.prototype)) {
  const outside = (e) => {
    const r = inspectorDialog.getBoundingClientRect();
    return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
  };
  let downOutside = false;
  inspectorDialog.addEventListener("pointerdown", (e) => { downOutside = outside(e); });
  inspectorDialog.addEventListener("pointerup", (e) => { if (downOutside && outside(e)) inspectorDialog.close(); });
}

for (const popId of ["term-popover", "inspector-term"]) {
  document.getElementById(popId).addEventListener("toggle", (e) => {
    if (e.newState === "closed") clearAnchor();
  });
}

document.getElementById("open-glossary").addEventListener("click", () => showGlossary());

const THEME_MODES = [
  { key: "", label: "主题：自动" },
  { key: "light", label: "主题：浅色" },
  { key: "dark", label: "主题：深色" },
];
let savedTheme = "";
try { savedTheme = localStorage.getItem("eval-theme") || ""; } catch {}
let themeIdx = Math.max(0, THEME_MODES.findIndex((m) => m.key === savedTheme));
function applyTheme() {
  const mode = THEME_MODES[themeIdx];
  if (mode.key) document.documentElement.dataset.theme = mode.key;
  else delete document.documentElement.dataset.theme;
  document.getElementById("theme-toggle").textContent = mode.label;
  try { localStorage.setItem("eval-theme", mode.key); } catch {}
}
document.getElementById("theme-toggle").addEventListener("click", () => {
  themeIdx = (themeIdx + 1) % THEME_MODES.length;
  applyTheme();
});
applyTheme();
document.addEventListener("visibilitychange", () => { if (!document.hidden) poll(); });
document.getElementById("filters").addEventListener("submit", (event) => event.preventDefault());
document.getElementById("filters").addEventListener("change", () => { query.offset = 0; loadRuns(); });
document.getElementById("newer").addEventListener("click", () => { query.offset = Math.max(query.offset - PAGE, 0); loadRuns(); });
document.getElementById("older").addEventListener("click", () => { query.offset += PAGE; loadRuns(); });
poll();

