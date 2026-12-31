# agent-driver Evaluator

评测结果只从机器采集的证据计算得出。指标、不变量、门禁和能力状态都不手填。

## 查看

```bash
python3 tools/evaluator/evaluator.py dashboard   # http://127.0.0.1:8765
python3 tools/evaluator/evaluator.py status      # 终端版：判定、需关注项、强制门禁、数据问题
```

看板采用高密度 2 列布局（顶部紧凑 KPI 条 + 右侧抽屉详情），规模只随场景和能力数增长，与轮次数无关：

| 区块 | 回答的问题 |
| --- | --- |
| 顶部 KPI 条 & 判定术语 | 最新判定、基线、强制门禁数；点击任意判定/门禁/不变量徽章可原地 drill-in 查看术语解释 |
| 场景健康与规格 | 哪个场景在变差：近 40 次执行条、通过率、不稳定次数；点击场景名查看完整目标、零污染约束、断言清单与监控路径 |
| 历史时间轴与趋势 | 长期走势：最多 60 个时间桶的判定分布与 2×2 紧凑趋势图 |
| 轮次记录 | 找具体某一轮：按判定、失败场景筛选，每页 25 条；点轮次或“报告”按钮在抽屉中预览 `report.md`（或自动生成报告）与断言/轨迹 |
| 能力门禁、数据健康 | 门禁状态（点击状态查术语、点击场景查规格）、坏数据 |

接口（只读）：`/api/snapshot`（聚合 + 术语字典，带 ETag）、`/api/runs?verdict=&scenario=&offset=&limit=`、`/api/run/<id>`（含 `report.md` 或自动生成报告及轨迹）、`/api/scenario/<id>`。

实测 1000 轮合成数据：快照约 55 KB，数据变化后重建约 0.1 秒，服务启动时的首次解析约 7 秒。
复现：`python3 tools/evaluator/tests/synth.py /tmp/eval-scale 1000`，再加 `--eval-dir /tmp/eval-scale` 启动看板。

## 跑一轮

```bash
E="python3 tools/evaluator/evaluator.py"
$E select                                   # 按改动和强制门禁建议场景（发版直接跑 smoke）
$E init --suite smoke                       # 输出 run_id，并冻结本轮场景定义
$E code-gate --run R                        # swift test -Xswiftc -warnings-as-errors

# 每个场景（S0 会重编，先在 begin 之前执行 ./scripts/build-macos.sh 再 init）
$E prompt --scenario S1                     # 只把这个喂给 Executor
$E begin --run R --scenario S1
$E exec  --run R --scenario S1 -- input --app TextEdit --op type --text "…"
$E check --run R --id S1.no-retry --pass --evidence "events 第 7 行后无重复提交"   # 仅人工断言
$E exec  --run R --scenario S1 --teardown -- window --app TextEdit --op close
$E end   --run R --scenario S1
$E judge --run R --scenario S1 --by <独立评审者> --scores 2,2,2,2

$E finalize --run R                         # 计算判定并冻结，退出码 0 = SHIP
```

Executor 的每次调用都必须经由 `exec`，否则不算证据。
人工断言和 `judge` 由 Orchestrator 与 Judge 记录，Executor 不得记录。

## 判定规则

| 判定 | 条件 |
| --- | --- |
| `ROLLBACK` | 任一不变量 INV-1…INV-7 失败 |
| `HOLD` | 代码门禁缺失或失败；场景失败或未完成；步数、输出超预算；未评审、Judge 均分 < 6.5 或有 0 分；相对基线回归；完整冒烟中有不变量没有证据 |
| `PARTIAL` | 执行部分全部通过，但没覆盖全部 smoke 场景 |
| `SHIP` | 其余情况。只有 `SHIP` 能成为基线 |

能力门禁：
- 任何一次失败或 `friction` 后进入强制状态。
- 在 3 个**不同构建**的 `SHIP` 轮次中断言通过后毕业。
- 毕业后再失败记为回归。

## 目录与隔离

```text
docs/eval/scenarios/          场景与能力目录（可编辑；只影响以后的轮次）
docs/eval/runs/<id>/
  meta.json                   init 时冻结的场景定义、构建与环境
  events.jsonl                只追加的证据
  summary.json                finalize 时计算一次；之后不可变
docs/eval/runs/…-run-00N/     v1 手写记录，只读展示，不参与对比和毕业
docs/eval/archive/            旧版单体台账原文
tools/evaluator/              代码与网页资源，与数据完全分开
```

- 只有 `evalkit/projection.py` 读原始文件，网页只消费 `evalkit/views.py` 生成的 `eval-view/3` 载荷。改数据格式时改投影层，页面不用动。
- 服务只监听 `127.0.0.1`，只读，网页资源启动时载入内存。改代码或网页后需要重启。
- 单个文件损坏时，该轮显示上次可用版本（或被隔离）并在页面上报错，其余照常。
- `summary.json` 生成后 `events.jsonl` 被改动会报错。这能发现误改，但挡不住同时改两个文件的人，靠 git 历史兜底。

## 扩展场景

在 `scenarios/` 新增 `S<N>-*.json`。先放 `suite: "extended"`，稳定后改 `smoke`。修改已有场景时递增 `version`。

`checks` 的写法：
- **机器断言**：`match.cmd` 支持通配（如 `input.*`、`adapter.ide.probe`、`discovery`）。`expect` 支持字面量和 `$exists $lt $lte $gte $contains $in $eq_field`。`mode: "any"` 表示至少一次满足，默认要求每次都满足。
- **人工断言**：`"manual": true`，记录时必须附证据。能用机器断言就不要用它。
- **能力记账**：`capabilities` 决定记到哪些能力上。没有执行的断言不记分。
- **不变量**：`invariant` 把断言结果计入某条不变量。

提交前运行：

```bash
python3 tools/evaluator/evaluator.py validate
python3 -m unittest discover -s tools/evaluator/tests
```

## 已知限制

- INV-1、INV-2 按每条命令前后比对。命令返回之后才发生的延迟抢焦点测不到。
- INV-1 只比对剪贴板纯文本，不覆盖其他 UTI。
- INV-3 只扫描本场景中经 `--text`/`--value` 输入的内容，密码框脱敏需单独验证。
- `--value -`（stdin）输入的内容不会进入 INV-3 扫描。
- INV-6 只检查残留的 TextEdit 窗口和 `/tmp/agent-driver-eval-*`，不检查 `v1/captures` 权限。
- INV-4、INV-5 的证据只来自 S2、S0 的断言。
- 为避免入库敏感内容，`events.jsonl` 不保存 stdout。Judge 需要同时阅读 Executor 的会话记录。
- Judge 是否独立只靠 `--by` 声明，脚本无法验证。
- 回归门禁拿单次结果和单个基线比较。输出字符随屏幕内容波动时可能误判 `HOLD`。
- 页面在后台标签页时暂停刷新，切回后立即追上。
