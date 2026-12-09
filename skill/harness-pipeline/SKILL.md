---
name: harness-pipeline
description: 跨 harness 流水线：DeepSeek Harness 负责派单、统筹和验收。前端和设计任务默认交给 DSH 原生子智能体的 MiniMax 路由（provider: minimax，Anthropic 兼容端点），其他执行任务交给 Codex，独立评审可指定 Claude 只读。适用于修改代码、批量执行和独立评审；executor 路线过程在 DSH 看板实时呈现。
whenToUse: 任何"要动文件 / 要跑命令 / 要读超过 100 行 / 要批量测量"的任务。只有在纯问答、需求澄清、看一两行代码、做最终裁决时，才由本 agent 自己做。
---

# 跨 harness 流水线（DS 派单统筹 → GPT 执行 → Claude 审查）

三个 harness 之间**唯一可靠的共享状态是文件系统**，所以协作全靠落盘契约：
`TASK.md`（父写）→ `RESULT.md`（Codex 写）→ 评审输出（Claude 写）→ 验收（父决定）。

## 第一原则：核心工作派给 worker

本 agent（DeepSeek）是**沟通与决策层**，不是执行层。判断口诀：

> **要动文件、要跑命令、要读超过 100 行、要批量测量 → 派出去；
> 只是在想、在问、在判断、在做最终裁决 → 自己做。**

### 必须派出去（不要自己动手）

| 场景 | 派给谁 |
|---|---|
| 写代码 / 改代码 / 重构 / 修 bug | 前端和设计 → DSH 原生子智能体 + MiniMax；其余 → Codex |
| 跑测试、跑构建、跑 lint | Codex |
| **跑基线、跑横评、批量测量、扫目录、统计代码量** | Codex（`-Perm full`） |
| 装依赖、配环境、排环境故障（模拟器、SDK、网络） | Codex（`-Perm full`） |
| 通读大文件、跨文件追踪调用链 | Codex（只读也行，`-Perm read-only`） |
| 资料库 / 语料 / 建索引 | Codex（`-Perm full`） |
| 独立评审、挑错、方案 A/B | Claude Code（只读） |

### 只有这些留给自己

- 和用户确认需求、取舍、范围变更
- 拆任务、写工单、定验收标准
- 读 `MANIFEST.md` / `<agent>-final.md` 做**最终裁决**（worker 会误报，评审方也会误报）
- 一两行的判断、只读一个片段就能回答的问题
- 跑 `merge-labs.ps1` 这种**父级协调脚本**（它本身就是调度，不是实现）

### 反例（真实发生过的失误，别重犯）

- ❌ 自己用 Python 跑 ASR 基线、模型横评、视频元信息 → 应该直接派 Codex `-Perm full`，父只读结论
- ❌ 代码在 lab 改完、父手工合并完才派评审 → 应该两个 lab 各自出 RESULT 后**立刻并行派评审**
- ❌ 设备不可用就先扑上去修设备 → 应该先让代码改造跑到"静态 + 探针"两级，再回头修设备
- ❌ 父手工 overlay 文件再 verify → 用 `merge-labs.ps1`，它自动做不相交断言

## 三个入口，先分清（不要每次重新纠结）

| 入口 | 什么时候用 | 看得见吗 | 权限 |
|---|---|---|---|
| **`delegate.ps1`** | 默认入口：派一张工单给 worker，要过程/要留痕 | ✅ 看板实时 | 可选 read-only/workspace/full |
| `merge-labs.ps1` | 两份 lab 都跑完、要合并并复验 | ✅ 输出 | 父级协调，不需要 worker |
| `run-agent.mjs` | 底层执行器，被上面两者调用；需要完全自定义参数时才直接调 | ✅ 日志 | 同上 |
| `subagent_codex` / `subagent_claude_code` | 只要一段结论、不要过程、不要留痕 | ❌ 只有最终文本 | 由 profile 固定，不可按次改 |

**规则：动文件/跑命令 → `delegate.ps1`；只问一句话结论 → `subagent_*`。**
看板是 `delegate.ps1` 的图形等价物，两者共用同一后端，**不要绕开它们直接 `codex exec` 或 `claude -p`**（会失去可见性与权限记录）。

## 角色与红线

| 角色 | 谁 | 模型 | 权限 | 红线 |
|---|---|---|---|---|
| 派单/统筹/验收 | 本 agent（DeepSeek） | 会话模型 | 全权限 | **最终裁决权只在这里**；自己不写实现代码 |
| 执行 | Codex 或 Claude Code | auto 或指定 | workspace（默认） | 只能改工单列出的文件，不许碰原件 |
| 审查 | Claude Code | auto 或指定 | read-only | 不许改文件；结论必须三态 |

- **绝不在原件上跑**：默认在 lab 副本里跑；要改真项目就显式给 `-Cwd`，并且先确认它不是你正在用的分支
- **每张工单必须自带验收标准**，否则回来的东西无法判对错
- 两个 worker 并行时**必须分不同 lab**，并且工单里写死各自可改的文件集，保证不相交

## 什么时候用哪个 agent

默认的 `-Agent auto` 会检查标题、任务正文和 `-Target`。命中以下任一前端或设计词即选 MiniMax，其余执行任务默认交给 Codex。

判定词表包括前端、页面、界面、UI、UX、样式、CSS、布局、排版、配色、视觉、组件、交互、动效、动画、响应式、设计稿、Figma、Tailwind、HTML、Vue、React、SFC。英文忽略大小写。用 `-Agent minimax`、`-Agent codex` 或 `-Agent claude` 可直接指定 worker；独立评审用 `-Agent claude -Perm read-only`。给 delegate 加 `-DryRun` 会在 lab 写 TASK 并显示路由理由。

## 并行扇出（完整版）

多张单互不相干时，用 `scripts\fanout.ps1` 一次派出，墙钟时间约等于最慢一项，而不是各项之和。但并行是有前提的，先过一遍判据再动手。

### 能并行的四个条件（缺一不可）

1. **文件集不相交**：每张单在 `target` / 边界里写死各自可改的文件，两两没有交集。
2. **无数据 / 接口依赖**：A 不需要读 B 的产出，也不需要调用 B 才会写出来的函数、CLI 或数据文件。
3. **各自能自测**：每张单在自己的 lab 里就能跑出绿的验收，不必等别的单落地。
4. **验收命令互不阻塞**：不抢同一个端口、数据库、模拟器、锁文件或全局缓存目录。

每张并行工单必须写 **“禁止改”清单**。父级在派单前列出其他单的目标文件和容易顺手更新的共同文件（例如 README.md）。只写“只改 Z”会让另一个 worker 顺手改掉 Z 之外的共同文件。

### 不能并行的典型（改成串行，或拆成两批）

- **语料单依赖代码单的 CLI**：先写的单要给后写的单提供接口。先派代码单，验收绿、接口冻结后，再派语料单去调用它。
- **两个单改同一个文件**：哪怕改的是不同函数，合并也会冲突，`merge-labs.ps1` 会 `exit 2`。应合成一张单，或按文件拆开。
- **共享同一个数据库 / 端口 / 模拟器**：两边同时跑会互相踩状态，结果不可复现。要么各配独立实例，要么串行。
- 一张单的验收要读另一张单刚写出的文件。

### `-MaxParallel` 怎么定

- 默认 **4**。资源紧张或第一次跑，从 1–2 起步。
- 受两件事约束：**供应商限流**（出现 429 就调小）和**机器内存**（每个 worker 是独立进程，加上构建/浏览器会吃内存）。
- **超过 6 通常没有收益**：限流和磁盘争用会抵消并发，反而更慢更易失败。
- 先 `-DryRun` 看计划（输出 `PLAN_TOTAL`），确认拆分无误再真跑。

### 单项失败策略

- 默认：**某一项失败不影响其余项继续跑**，汇总表 `runs\fanout-yyyyMMdd-HHmmss.md` 里该项标红，其余照常出结论。
- 当前 `fanout.ps1` **没有 `-StopOnError` 参数**，所以"要不要整体判失败"由**自行判断，父级看汇总表**：只要有一项红，就不进入合并，先回工单修那一项。
- 失败项修好后只重派那一项（换新 lab 或 `-Resume`），不要整批重跑。

派单前可先运行预评审闸门：

```powershell
.\scripts\fanout.ps1 -Tasks .\tasks.json -LabPrefix rel1 -PreReview
.\scripts\fanout.ps1 -Tasks .\tasks.json -LabPrefix rel1 -PreReview -PreReviewStrict
```

`-PreReview` 会在派单前先派只读评审审计划，检查文件集、接口依赖、验收和边界。`-PreReviewStrict` 遇到阻断时以 exit 4 结束，并且不派单。通常在一次有至少 3 张单、跨模块，或会动接口时值得开启；单张局部小改动可省略。

预评审输入是 `tasks.json` 中的标题、任务、目标文件、权限和验收字段。
评审只读计划，不读取 worker 的实现结果，也不修改任务文件。
阻断项应带出对应任务和证据，父级修订计划后再重新运行预评审。
普通 `-PreReview` 会保留评审意见并继续派单，适合先收集风险再决定是否调整。

预审默认用 `claude-sonnet-5-5`（不跟 auto 走到 haiku）——挑错要的是细致，不是便宜；要换模型设环境变量 `DSH_PREREVIEW_MODEL`。
严格 `-PreReviewStrict` 适合自动化流水线，阻断时不会创建新的 worker run。
没有阻断时两种模式都继续执行原有的并行调度和汇总流程。
预评审通过不代表实现通过，合并后仍要重跑验收并完成文档对账。
预评审的只读身份应使用现有评审 agent 和 read-only 权限。
计划中没有明确目标文件时，评审应报告为阻断而不是猜测范围。
跨模块任务应同时核对调用方、被调用方和共享数据结构。
会动接口的任务应把兼容性、错误码和示例 payload 写入计划。
三张及以上工单应优先检查是否存在隐含的共享文件。
预评审输出应保留 run 记录，便于父级引用具体阻断证据。
严格模式仅阻止新派单，不会修改已有 run 或清理现有 lab。

### 并行之后必做：合并 + 重跑验收

"各自绿"不等于"合起来绿"：各 lab 的验收只看自己的文件，合并后的接口、导入、共享配置才会暴露冲突。

1. 用 `merge-labs.ps1` 合并（自动断言文件集不相交，见下方「合并两份 lab」）。
2. 在合并后的目录**重跑完整验收**，不要信 worker 的"全过"自述。
3. **MANIFEST 不归因**。它记录 cwd 全量 start/end 差异，共用 cwd 的其他 run 也能贡献改动。
4. 并行单收尾必须做 **“文档 vs 实现”对账**，逐项核对下方清单后再进入评审。

合并完成后可直接让 `merge-labs.ps1` 做文档 vs 实现对账：

```powershell
.\scripts\merge-labs.ps1 -From "reading=C:\dsh-lab\lab-a;asr=C:\dsh-lab\lab-b" `
  -Merged "C:\dsh-lab\lab-merged" -DocReview
.\scripts\merge-labs.ps1 -From "reading=C:\dsh-lab\lab-a;asr=C:\dsh-lab\lab-b" `
  -Merged "C:\dsh-lab\lab-merged" -DocReview -DocStrict
```

对账结果写入合并目录的 `DOC-REVIEW.md`，按四类列出问题：符号缺失、脚本缺失、数字对不上、已核对。`-DocReview` 适合先看完整清单，`-DocStrict` 适合 CI 式门禁，有未通过项就让命令失败。它只是把对账脚本化，最终裁决仍要人。

**`-DocScope`**：对账时额外参照的目录，默认是技能根目录。合并 lab 里只有改动文件，没有它就会把 `scripts/foo.ps1` 这类"文档提到、但本轮没改"的符号全报成缺失。检查范围会跳过 `tests/` 与所有 `.md`（文档自己不能当作"符号存在"的证据），并忽略 `runs/` 这类目录引用、`yyyyMMdd` 这类时间占位符、以及「不可用：xxx」这类负例行。

对账前先确认 `-Merged` 是本次合并后的目录，避免把旧产物误当成当前实现。
“符号缺失”覆盖文档引用但实现没有的命令、参数、字段和文件名。
“脚本缺失”覆盖验收命令、探针脚本或文档示例所指向的脚本不存在。
“数字对不上”覆盖行数、端点数量、默认值、版本号和汇总统计不一致。
“已核对”记录脚本找到且人工抽查过的项目，便于后续复盘。
`DOC-REVIEW.md` 应随合并产物一起阅读，不能替代 `RESULT.md` 的实现说明。
严格模式失败时先修复文档或实现，再重跑对账和完整验收。
对账命令可以和既有 `-Verify` 连续执行，先确认合并结构，再确认行为。
父级应把 `DOC-REVIEW.md` 的未决项带入最终评审提示词。
若文档故意描述尚未实现的下一步，须在对账中标为可跟进并写明范围。
若数字来自运行时采样，须保留采样命令和日期，避免只凭手工抄录。
同一符号在多个文档出现时，按入口、参数、输出三层分别核对。
脚本路径相对 `-Merged` 目录记录，换机器后仍应能定位对应文件。
严格门禁的失败摘要要贴进父级 `RESULT.md`，方便定位是文档还是实现问题。
对账结果中的文件名应与 MANIFEST 使用同一大小写。
符号核对应覆盖命令行短参数和长参数两种写法。
脚本缺失项应记录预期路径，便于补齐验收资产。
数字核对发现差异时，同时检查单位和取整规则。
已核对项仍需保留人工复核者和复核时间。
预评审和文档对账都应在父级日志中留存退出码。
合并目录清理前应先保存 DOC-REVIEW.md。
严格模式的退出码应在 CI 日志中单独显示。
文档示例通过对账后仍需按完整验收阶梯执行。
对账和预评审的报告都可作为交付评审输入。

### 完整示例：一份 tasks.json + 一条命令

`tasks.json`（UTF-8）。三张单文件集不相交，各自带验收：

```json
{"tasks":[
  {"title":"登录界面","task":"禁止改 client.py、README.md。窄屏下按钮可见。父级验收：node tests/login-check.mjs 输出 OK。","target":"src/Login.vue","agent":"claude"},
  {"title":"请求超时","task":"禁止改 src/Login.vue、README.md。给请求加 10s 超时。验收：python -m pytest tests/test_client.py 全绿。","target":"client.py","agent":"codex"},
  {"title":"补使用说明","task":"禁止改 src/Login.vue、client.py。补安装命令。验收：命令可原样复制运行。","target":"README.md","agent":"codex"}
]}
```

一条命令（先 `-DryRun`，再真跑）：

```powershell
.\scripts\fanout.ps1 -Tasks .\tasks.json -LabPrefix rel1 -MaxParallel 3 -DryRun
.\scripts\fanout.ps1 -Tasks .\tasks.json -LabPrefix rel1 -MaxParallel 3 -WaitSeconds 1800
```

每项必填 `title`、`task`，可选 `target`、`agent`、`perm`、`model`、`verify`、`lab`；`-Tasks` 也可直接传 JSON 字符串。同时运行的不同批次请用不同 `-LabPrefix`。

**看板里怎么同时看两条**：每项在 DSH 看板里是一张独立的 run 卡片，并行时多张卡片同时处于运行态，可并排看各自的事件流（💬🖥️✏️）。逐项结论与最终答复路径看 lab 根目录 `runs\fanout-*.md`。超时退出码为 3，已启动的 worker 仍可在看板继续看。

### 成本口径

- 每次 Codex 收尾固定约 **10 秒**（看板以 ✅ 判定完成，不等进程退出）。
- 并发 3 时，墙钟 ≈ **最慢一项**，不是三项相加；但 token 与费用是三项相加，并发不省钱，只省时间。
- 合并与复验是额外的串行成本，别从预算里省掉。

## 合并后对账（merge 查不了语义）

`merge-labs.ps1` 的冲突检查只能断言文件集是否相交。父级必须按合并后的实现完成人工语义对账。

- 对照命令入口、输出字段和实际行数，逐项检查文档里的描述。
- 重读两份 RESULT，核对另一单是否已改动其中引用的事实。
- 在合并目录运行文档示例，核对输出能否复现。
- 对照接口的生产方和消费方，核对两边使用的字段名。

## 前端 / 设计类任务：优先 DSH 原生子智能体（MiniMax）

前端和设计任务默认不再启动外部 `claude` CLI，而是让**父级自己在 DSH 里开一个原生子智能体**，用 MiniMax 官方 Anthropic 兼容端点跑。看板里没有这条通道（`harness-board` 的 dispatch 只认 `codex`/`claude`），所以原生路线的工单文件和过程记录由父级自己落在 lab 目录里。

### 一次原生派单的固定动作

1. **先用工单脚本落盘**（复用已验收的模板与路由词表，但不派单）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\delegate.ps1" `
  -Title "登录页样式改造" `
  -Task "目标 / 边界 / 验收标准" `
  -Target "src/Login.vue;src/styles/login.css" `
  -Agent auto -DryRun
```

输出里会有 `DRYRUN agent=minimax model=MiniMax-M4 lab=<lab> task=<TASK-*.md>` 和 `route: 前端/设计类交给 MiniMax`。`-DryRun` 只写 TASK 文件并退出，不会拉起 claude CLI。
2. **用工具派单**，显式指定 provider 与模型，`cwd` 指向同一个 lab：

```
subagent(
  description: "登录页样式改造",
  name: "ui-login",                 // 小写字母数字连字符，便于后续 send_message 追问
  provider: "minimax",
  model: "MiniMax-M4",              // 唯一允许的 MiniMax 模型，别无选择
  prompt: "<TASK-*.md 全文>",
  cwd: "C:\\deepseek\\.dsh\\lab\\<lab>"
)
```

3. 子智能体返回后，父级按「收单三件套」验收：产物位置、`check-scope.ps1` 越界检查（原生路线没有 MANIFEST，用 `git status --porcelain` 或目录 diff 代替）、验收脚本自行执行。
4. 需要返工就 `send_message` 给同一个子智能体（它保留上下文），不要重新派一个新单。

### 为什么是原生子智能体

- 子智能体与父级共享 DSH 的会话、工具和权限，不需要 `-Stage` 复制候选、也不受 Claude 只读沙箱限制；能直接跑 `npm install` / `vite build`。
- 过程在 DSH 侧可见（`list_agents`、`send_message`），不再依赖看板轮询。

### 前置配置（本机已落地）

- provider 定义在 `%USERPROFILE%\.dsh\profiles\desktop\cordis.patch.yml` 的 `llm-pi-ai.config.providers.minimax`：`api: anthropic-messages`、`baseURL: https://api.minimax.cn/anthropic`、`apiKeyEnv: MINIMAX_API_KEY`，**只注册 `MiniMax-M4`**（contextWindow 1000000）。其他 MiniMax 模型实测效果不行，故意不注册。
- 密钥存在 `%USERPROFILE%\.dsh\.credentials.yaml` 的 `refs.MINIMAX_API_KEY`。
- `subagent-model-selection-settings.config.allowedModels` 只放行 `provider: minimax / model: MiniMax-M4` 一条路由，否则显式选 provider 会被拒。
- **路由授权在会话创建时快照**：改完配置必须开新会话才生效；老会话里调用会报 `child LLM route "minimax/..." is not allowed for this Session`。
- 自检：新会话里先 `list_subagent_models(provider: "minimax")` 应只看到 MiniMax-M4；再用 `subagent` 发一句“只回复 OK”验证连通。

### 硬约束：MiniMax 只用 M4

前端 / 设计任务一律 `provider: "minimax"` + `model: "MiniMax-M4"`，不要试 M3.1-Flash、M3、M2.7——实测效果不行。脚本层同样写死：`delegate.ps1` 与 `run-agent.mjs` 把 `auto`/`flash`/`m3`/`m4` 一律映射到 `MiniMax-M4`，传其他 MiniMax 模型名会直接 `exit 2`（`MINIMAX_MODEL_NOT_ALLOWED`）；`%USERPROFILE%\.dsh\secrets\minimax.json` 的 `model` 与 `smallModel` 也都是 `MiniMax-M4`。

### 回退：外部 claude CLI（看板可追踪）

原生路线不合适（例如需要看板看板轮播、需要 `-Verify` 预置脚本、或 DSH 侧 provider 不可用）时，仍可用 `delegate.ps1 -Agent minimax` 走本机 `claude` CLI + MiniMax 端点，过程进看板。下面的详述章节保持有效。

## 前端 / 设计类任务派给 MiniMax（完整版）

### 路由词表（全表）

`-Agent auto` 检查标题、任务正文和 `-Target`。正文和目标中的代码块、行内代码以及「」、“”、《》内的文字跳过匹配。以下词命中时路由到 MiniMax（英文忽略大小写）：

页面、界面、UI、UX、样式、CSS、布局、排版、配色、视觉、组件、交互、动效、动画、响应式、设计稿、Figma、Tailwind、HTML、Vue、React、SFC。

前端实现可显式指定 `-Agent minimax`，后端可指定 `-Agent codex`；`-DryRun` 会在 lab 写 TASK 并显示路由理由。

### 本机配置

- 本机 `claude` CLI 通过 Anthropic 兼容端点调用 MiniMax，配置文件为 `%USERPROFILE%\.dsh\secrets\minimax.json`，包含 `baseUrl`、`apiKey`、`model`、`smallModel`。
- 缺配置或密钥时运行器输出 `MINIMAX_CONFIG_MISSING` 和路径，以退出码 2 结束。

### 不适用（仍归 Codex）

- 后端接口、数据库迁移、并发正确性、性能剖析、批量文件处理。
- 标题里碰巧带"页面"二字但实质是后端（如"页面接口加分页"）：用 `-Agent codex` 显式指定。

### 模型名必须原样可解析

- **只有 `MiniMax-M4` 能在前端任务里用**（其他 MiniMax 模型实测效果不行）。
- `auto`、`flash`、`m3`、`m3.1`、`m3-1`、`m4` 一律解析为 `MiniMax-M4`；传 `MiniMax-M3.1-Flash`、`MiniMax-M3`、`MiniMax-M2.7` 等会以 `MINIMAX_MODEL_NOT_ALLOWED`（`delegate.ps1` 为 `exit 2`）拒绝。
- 拿不准就用 `-Model auto`，不要手写缩写。
- 端点对未部署的模型返回 `unrecognized_model`（例如把 `MiniMax-M4` 写成不存在的小版本号）；看到这个错误先核对模型名，不要当成功收单。

### 权限

- 默认 `-Perm workspace`：只改 lab 内文件，足够写 Vue / HTML / CSS。
- 要**跑构建、装依赖**（`npm install`、`vite build`）时，首次派单就给 `-Perm full`，并在工单里写明需要执行的命令。

### 验收怎么写：把"好看"翻译成可断言的清单

不要写"界面美观"。写成能逐条 yes/no 的断言：

- **断点**：CSS 含 `@media` 档位，如 `(max-width: 480px)`、`(min-width: 768px)`、`(min-width: 1200px)`；窄屏无横向滚动、按钮可见。
- **交互态**：可点元素有 `:hover`、`:focus-visible`、`:disabled` 样式，且三者视觉上互不相同。
- **无障碍**：有 `prefers-reduced-motion` 分支关闭动效；文字对比度 ≥ 4.5:1；仅用键盘（Tab / Enter / Esc）可走完主路径；图片有 `alt`，表单控件有 label。
- **截图对比**：指定视口宽度截图，派 Claude 与基线逐张对比，差异超阈值要给出说明。父级只读结构化结论，按「验收阶梯」安排人眼终审。
- 给 Claude 的工单**不挂 `-Verify`**。只读评审跑不了验收脚本，报告会带“未验收”。父级执行脚本并记录输出。需要 Claude 自测时用 `-Perm workspace`，在正文写明只读检查命令。

### 与 Codex 的分工

- **MiniMax**：设计 + 前端实现（组件、样式、交互）。
- **Codex**：接口、数据、测试、构建脚本。
- 两边**改的文件必须不相交**才能并行（见「并行扇出（完整版）」）；前端依赖接口时，先冻结接口契约（字段名、状态码、示例 JSON）写进两张单，再并行。

### 只读评审

要让 Claude 只读评审前端候选，用 `-Stage` 把候选复制进评审 lab，prompt 里只给相对路径（沙箱只能读当前工作目录）：

```powershell
.\scripts\delegate.ps1 -Title "评审登录页" -Lab lab-review `
  -Stage "candidate=C:\dsh-lab\lab-ui" `
  -Task $reviewTask `
  -Agent claude -Perm read-only -ReadOnlyReview -WaitSeconds 240
```

父级按 [评审模板](templates/REVIEW-prompt.md) 填好 `$reviewTask`：截图先用 `-Stage` 复制进 lab，工单只给相对路径。确需突破沙箱时仅用 `-Perm full -ReadOnlyReview`；权限不等于写许可。若本机 delegate 不支持该开关，保留只读 Stage 路径，仍读不到就报未验收。

显式附件在工单独立行写 `DSH_VISION_IMAGE: <lab相对路径>`，每图一行，可多张，路径须与清单一致。run-agent 将确切路径文本与对应 image block 绑定；只有实际看到绑定到该路径的附件像素并核对调用方的独特锚点，才能输出 `VISION_OK`，无需声称文件 Read 成功。附件未到达、无法解码、路径绑定不清或锚点不符时，该图直接失败，不回退到 Read。

未声明显式附件的图必须逐图实际调用视觉 Read；工具不存在、空返回、错图、缺图或无法辨认锚点均失败。来源不明附件不算像素证据，禁止用 DOM、源码或文件名推断像素。无图片指令时沿用旧文本模式，不改变逐图 Read 门禁。

每图记录首行只能是 `VISION_OK <path>` 或 `VISION_UNAVAILABLE <path> <原因>`：前者须描述调用方预置的独特锚点；失败必须用后者，停止该图全部视觉结论。父级核对锚点，任一必验图失败则整单视觉未验收。只读 reviewer 只返回结论，不写 REVIEW.md 或 RESULT.md。

续评优先在原 lab 用 `delegate.ps1 -Resume <session-id>`；不能续跑时，父级把上轮结构化结论、缺陷编号和新截图清单交给新 run。原生一次性 subagent 不得承诺可追问。两种续评都须对新图重新执行上述逐图门禁，沿用缺陷编号。

## 评审放在哪个检查点

评审越早越便宜，但每个检查点抓的东西不同。按任务风险选，不必三个都上。

### A：契约冻结后、实现开工前（最便宜）

- 审的对象：TASK、接口契约、验收清单、文件集划分。
- 抓什么：验收写不出来、两张单文件集相交、接口字段含糊、遗漏的边界。
- 改一句工单的代价最低，大改动或并行扇出前**强烈建议**做。
- 检查点 A 已可自动触发：`fanout.ps1 -PreReview` 会在正式派单前提交只读评审，不再靠人记得。

### B：实现落地后（抓"懂了没落实"）

- 审的对象：worker 的 RESULT、MANIFEST、改动文件。
- 抓什么：worker 嘴上说懂了但代码没落实、验收只做了一半、改了清单外的文件、新引入的二级效应。
- 在验收阶梯的静态 / 探针 / E2E 都绿之后再派（见「验收阶梯」）。

### C：交付前（按用户视角）

- 审的对象：合并后的整体成品。
- 抓什么：**能跑但不好用**——文案不通、流程绕、错误提示看不懂、默认值反直觉。
- 提示词里明确让评审"站在第一次使用的用户角度"走主路径。

### 只读评审的能力边界

- **Bash 被沙箱拒绝**：评审不能跑命令、不能自己复现。
- **列不出目录**：看不到有哪些文件，只能按 id 猜文件名；所以 prompt 里必须**逐个列出要读的相对路径**。
- 只能读 cwd 内文件：需要 `-Stage` 把候选复制进来。

### 评审建议必须复核

评审方也会误报（猜错文件名、没跑过代码就下结论）。父级对每条"阻断"自己复核：

1. 去代码或输出里找到证据；找不到的，当作未证实，不计阻断。
2. 复核成立才写进返工单；阻断与可跟进分开计数（见「收敛规则」）。

## 资料库 / 语料类任务

资料库、语料、建索引这类任务派给 Codex（`-Perm full`），工单从 `templates\TASK-template-corpus.md` 起草。关键约束：

### 库外名篇探针

- 在工单里列出若干**不在库内的名篇**（如 3–5 个已知标题/作者），检索它们的结果必须为"未命中"或明确标注"库外"。
- 目的：证明检索不是把整个世界硬塞进库，也防止索引对任意查询都返回"像样"的结果。
- 同时给出若干库内名篇做正向对照：必须命中。

### 行数对账

- 源文件行数 = 入库行数 + 被丢弃行数；三个数都要落盘并在 RESULT.md 里列出。
- 不相等就是有数据丢失或重复，验收不通过。丢弃必须有原因分类（空行、格式错误、重复）。

### 本地原料优先、禁止重复下载

- 先在本地目录找原料（已有语料、缓存、上次 run 的产物），能用就用。
- **禁止重复下载**同一份数据：下载前先检查文件是否已存在且校验通过；需要联网的步骤在工单里单独写明。

### `-Scope data` 自己跑到全绿

- 验收脚本支持 `-Scope data`（只验数据层）时，让 worker 在自己的 lab 里反复跑 `-Scope data`，**自己跑到全绿再交**。
- 父级只看最终输出摘要，并在合并后重跑一遍完整验收。
- 语料单依赖代码单的 CLI 时，不能与代码单并行（见「并行扇出（完整版）」）。

## 快速派单

重构或抽包工单使用 `templates\TASK-template-refactor.md`。若当前 lab 尚未配发该模板，按下文「换方案 / 重构 / 数据类任务」填写基线路径、比对字段、禁改脚本和重跑命令。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\delegate.ps1" `
  -Title "一句话标题" `
  -Task "要做什么 / 边界 / 验收标准（三样都要有）" `
  -Target "主要改动文件" `
  -Verify "powershell -NoProfile -ExecutionPolicy Bypass -File C:\...\verify.ps1" `
  -Agent codex -Perm workspace -Model auto -WaitSeconds 300
```

参数速查：

| 参数 | 作用 |
|---|---|
| `-Perm read-only\|workspace\|full` | 只读 / 只能改工作目录 / 不沙箱不审批。MiniMax 和显式 Claude 前端构建首次派单就给 `-Perm full`。只读评审需要 `full` 时，工单写明「只读，不许改」 |
| `-Lab <名字>` | 不给就按时间自动生成 `run-MMdd-HHmm`；**目录不存在会自动创建** |
| `-Cwd <绝对路径>` | 留空 = 在 lab 副本里跑；填了 = 直接改那个项目 |
| `-Verify "<命令行>"` | 父预置的验收脚本；会写进 TASK 的「边界」和「验收」，并注明禁止修改脚本本身 |
| `-Stage "candidate=C:\a;baseline=C:\b"` | 把候选/基线**复制进 lab**，只给路径时用目录名做别名 |
| `-Resume <run id>` | 同一会话续跑（不计入返工轮次，省掉重读文件）。注意 `codex exec resume` 不支持改目录/沙箱 |
| `-SecretVar "IMG_API_KEY"` | 工单里形如 API 密钥前缀的明文会被换成 `<见环境变量 IMG_API_KEY>`，并把"凭证只走环境变量"写进边界；发现明文却没给这个参数会直接 `exit 4` 拒绝派单 |
| `-WaitSeconds 0` | 不等，直接回 run id；`300` = 最多等 5 分钟再回来读结论 |

### 等一个 run 结束（别用 Start-Sleep 轮询）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "scripts\wait-run.ps1" -Lab <lab> -Run <run id> -Timeout 1800
```

阻塞到 `runs\<run>.final.md` 或 `.aborted.md` 出现，打印该文件绝对路径并 `exit 0`；超时 `exit 3`；lab 不存在 `exit 2`。父级不必自己轮询，也不会因为空转而烧掉往返。

配套摘要版 `wait-run.ps1` 退出前打印一行 `RESULT_JSON {"final":"<路径>","result":true,"verify_ok":true,"turn_failed":false,"turns":3}`。字段含义如下。

- `result` 表示对应的 `.result.md` 存在且非空。用 `-Path` 时取该目录下最新的 `.result.md`。
- `verify_ok` 表示日志或 `RESULT.md` 出现 `ALL CHECKS PASSED`、`VERIFY OK` 或 `VERIFY_PASS`。
- `turn_failed` 表示日志出现 `turn.failed`。
- `turns` 统计日志中带 `· system` 或 `💬` 的轮次，未识别到时为 0。

### 收单时检查改动范围

| `scripts\check-scope.ps1` 参数 | 用法 |
|---|---|
| `-Lab <目录>` | 必填。传本轮的 `ARTIFACT_ROOT`。有 Git 元数据时读取 `git status --porcelain`，否则读取该目录下 `MANIFEST.md` 的「新增」「修改」两节 |
| `-Task <工单路径>` | 从工单的「可改文件」读取允许清单，与 `-Allowed` 二选一 |
| `-Allowed "a.ps1;b.ps1"` | 直接指定允许改动的相对路径，以分号分隔 |
| `-WarnOnly` | 有越界时仍打印路径，退出码为 0 |
| `-Json` | 另打印一行 `SCOPE_JSON`，含 `ok`、`allowed`、`changed`、`extra` |

```powershell
.\scripts\check-scope.ps1 -Lab $artifactRoot -Task $taskPath -Json
.\scripts\check-scope.ps1 -Lab $artifactRoot -Allowed 'a.ps1;b.ps1'
```

改动在允许范围内时输出 `SCOPE_OK`。越界时逐项输出 `SCOPE_VIOLATION <path>` 并 `exit 2`，缺少可解析的允许清单时 `exit 3`。收单时再将实际改动与工单的禁改清单核对一遍。

### `-Stage` 为什么必须有

Claude 的只读沙箱策略是"**只能读当前工作目录**"。在 prompt 里写 `C:\dsh-lab\...` 或 `D:\your-project\...` 这类绝对路径，两次读文件都会被拒，评审直接空跑（42 秒白花，还拿不到结论）。

正确做法：`-Stage` 把要审的东西复制进评审 lab，prompt 里**只写相对路径**：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\delegate.ps1" `
  -Title "评审 2.4 并发改造" `
  -Lab lab-review `
  -Stage "candidate=C:\dsh-lab\lab-final;baseline=C:\dsh-lab\lab-baseline" `
  -Task "只读。依次读 candidate/TASK-01.md、candidate/RESULT.md、candidate/MANIFEST.md（相对路径，不要用绝对路径）。..." `
  -Agent claude -Perm read-only -ReadOnlyReview -WaitSeconds 240
```

## 实战规约（2026-12-04 · 一个 19 run 的项目）

- **Codex 崩溃**。同一 lab 曾出现 `turn.failed` 或 `thread not found`，重派会撞上坏掉的会话。
  直接用新 `-Lab` 派单，旧 lab 留作排查。

- **只读评审**。只读沙箱可能同时拒绝 Bash/Read，实战中 23 秒就失败。
  用 `-Stage` 把候选放进评审 lab 并列出相对路径；确需突破沙箱且脚本支持时用 `-Perm full -ReadOnlyReview`，工单仍写「只读，不许改」。

- **产物位置**。派单产物可能落在 `<lab>` 根，也可能落在 `<lab>\proj`。
  收单先看 delegate 打印的 `ARTIFACT_ROOT` 与 `GIT_STATUS`，再到实际根目录核对改动和验收产物。

- **逐帧移动的 DOM**。3D 跟随的 DOM 每帧更新坐标，`hover()` 和一次性 `boundingBox` 得到的位置会过期。
  禁用这两种交互方式。每次尝试重新定位并按下后校验状态，状态未达预期时限次重试。

- **工单越界**。只列可改文件容易漏掉公共文件或其他工单的目标。
  每张工单必须逐项列出禁改清单。收单用 `check-scope.ps1` 比对实际改动与可改文件，再对照禁改清单。

- **依赖目录**。worker 可能用 `node_modules` junction 绕过 `npm ci`。
  收单用 `Get-Item -LiteralPath (Join-Path $artifactRoot 'node_modules')` 检查 `LinkType` 和 `Target`，核实是否用了外部依赖目录。

- **进程清理**。`pkill -f` 会匹配到包含搜索词的自身命令行。
  用字符类写法（如以 `[w]orker` 匹配 `worker`），或核对目标进程后按 PID 关闭。

- **视觉评审**。按现有路由，截图验收必须派 Claude。每图按「只读评审」过显式附件或视觉 Read 门禁；不能读图或锚点核对失败时，该图视觉未验收。父级只读结构化结论并核对锚点。
  每项可见缺陷同时记录截图相对路径、视口宽高（CSS 像素）和缺陷矩形 `(x, y, width, height)`（原始截图像素，以截图左上角为原点）。无法可靠定位时写明原因。

- **构建下载**。构建机首次拉 Gradle/AGP 时，默认源可能造成长时间等待。
  先测速，慢就换镜像，Gradle 用腾讯镜像，AGP 用阿里镜像。

## 换方案 / 重构 / 数据类任务（2026-12-04 第二阶段）

- **用户改主意时先问清七项**。在工单中记录形态（skill / app / 服务）、规模（数据量与并发）、是否用 LLM、数据库选型、许可、性能目标、部署方式。沿用用户已给的答案，补问缺项，七个答案齐全再派单。
- **选型按候选顺序评估**。先看用户点名的候选，再看其余候选。把每个候选能用在哪一段、还有哪些缺口写进决策记录。都无法满足整体需求时，明确告诉用户「没有现成的」。
- **重构或抽包前冻结基线**。把代表性输入和旧实现对应的输出冻结为 `baseline/` 快照。每轮用相同输入运行新实现，按稳定标识逐条比对关键字段。把旧回归脚本的路径列入禁改清单，每轮重跑并保留输出。
- **数据导入先勘察**。按来源统计真实条数，再写验收阈值。为海外数据集预留镜像，把许可与来源写进记录字段。对自由文本字段定期用 `length()` 检查长度分布，抽查空值和异常长短的样本。
- **长任务按批增量落盘**。每批写完可独立读取的结果后再更新进度。发生 abort 时，已完成批次的半成品可用，续跑从最后完成的批次之后开始。
- **验收先对抗自己**。先看样本再写判据。例如，先抽查同名记录的标识与来源，再决定「同名即脏数据」是否成立。每个断言打印「期望 vs 实际」，字段有差异时同时打印样本标识。
- **交付前查默认配置**。按交付方式加载默认配置，核对 mock 和测试服务开关（如 `VITE_USE_MOCK=0`），用一次请求确认最终地址指向真实服务。
- **MiniMax 和显式 Claude 前端构建权限**。两者共用本机 Claude CLI，`-Perm workspace` 跑不了 `npm install` 或 `node`。工单需要安装依赖、执行 Node 脚本或构建时，一开始就给 `-Perm full`。

## 知识库 / 服务类任务（2026-12-05 实测）

1. 派活前核实源码根目录。在工单里分列「运行目录」和「改动目录」，从改动目录确认能读到目标源码，再让 worker 开工。
2. 阈值/取样类任务要先验证目标分支可达。用该版本的真实样本跑一遍，确认触发目标分支后再派单。
3. 性能验收须记录样本数与重复次数，单次观测不能算 P95。把多次观测的耗时交给 `verify-template.ps1` 的 `CheckPercentile` 校验 P95。
4. 缓存类验收从空库起跑。记录上游调用次数，分别断言首请求让计数增加一次、相同的重复请求让计数保持不变。
5. 鉴权冒烟每次使用独立会话库，旧缓存会掩盖鉴权错误。为本次测试新建会话库，用无效凭据发起请求并断言服务拒绝访问。
6. 并发改造前先找出依赖串行顺序的旧断言。将这些断言所在的测试列入工单的「可改文件」，让 worker 能在授权范围内调整顺序要求。
7. Windows 沙箱预检要真跑构建，才能暴露 `spawn EPERM`。在沙箱里执行 `npm run build`，并为 pytest 临时目录设置子目录和文件可继承的 ACL，避免 `WinError 5`。
8. 截图验收先验证浏览器驱动可解析。父级用固定样例校准截图数量门槛，worker 不得自行降低门槛，验收时分别记录「图是否生成」和「脚本退出码」，最后按 PID 清理服务，禁用 `taskkill /IM`。

## 运行中转向（中途改需求）

worker 跑到一半时改 TASK 文件没用，它不会重读。需要暂停并调整方向时：

1. 在看板上点当前 run 卡片的「终止」按钮。
2. 用 `scripts\wait-run.ps1 -Lab <lab 名> -Run <run id>` 等待，确认返回的是 `runs\<run>.aborted.md`。
3. 取该 run 日志中的会话 id，用 `delegate.ps1 -Resume <会话 id>` 在同一 lab 派新工单，把增量意见逐条写成新的验收项。

## 合并两份 lab（并行之后必做的一步）

并行 worker 各自 verify 通过，**合起来是否通过没人验**——这就是父级必须补的一步。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\merge-labs.ps1" `
  -From "reading=C:\dsh-lab\lab-a;asr=C:\dsh-lab\lab-b" `
  -Merged "C:\dsh-lab\lab-merged" `
  -Verify "C:\dsh-lab\lab-a\verify.ps1"
```

它做三件事：

1. 读两份 lab 的 `MANIFEST.md`，取「新增 + 修改」文件集，**断言不相交**；相交则 `exit 2` 并列出冲突文件（必须人工决定保留哪份）
2. 不相交则把文件 overlay 到 `-Merged` 指的第三份 lab（不覆盖原件）
3. 跑 `-Verify`，退出码非 0 报 `MERGE_FAIL`

`runs/`、`MANIFEST*`、`RESULT*.md`、`TASK*.md` 属于流水线自己的叙事文件，自动排除，不算冲突。
加 `-DryRun` 只检查不落盘。

## 流水线产出（每轮都会自动落盘）

| 文件 | 谁写 | 用途 |
|---|---|---|
| `<lab>/runs/<run>.log` | runner | 逐事件过程（💬🖥️✏️） |
| `<lab>/runs/<run>.final.md` | runner | **该轮完整最终答复**（日志里的是截断版） |
| `<lab>/runs/<agent>-final.md` | runner | 同一 agent 最新一份，父不用记 run id 就能读 |
| `<lab>/MANIFEST.md` | Host | **这轮改了哪些文件 + 基线是哪一版**（git HEAD 或时间戳） |
| `<lab>/MANIFEST-<run>.md` | Host | 同上，按轮次留存 |

父 agent 验收时先读 `MANIFEST.md` 看改了哪些文件，再读 `<agent>-final.md` 看自述，**不要**把整份日志塞进上下文。

## 工单怎么写才清楚（提示词部分）

worker 是 GPT，能力不弱，**蠢答案通常来自含糊的工单**。一张能一次做对的工单必须包含这五样：

1. **目标**：要达成什么效果，用"用户能观察到什么"描述，不要用"优化一下""改进"这种词
2. **范围**：唯一可改的文件，写**完整相对路径**；返工单还要写**行号**（`Speech.java:14,35-36`）
3. **禁改**：原件、生产文件、别的 lab、`verify.ps1` 本身
4. **验收**：一条可直接执行的命令 + 期望输出。优先用父预置的脚本（`-Verify` 会自动写入），不要让 worker 去碰 Gradle
5. **交付格式**：`RESULT.md` 四段（改了什么 → 为什么 → 自测输出 → 阻断/可跟进），只读档位改成"直接在答复里给结论"

写法要点：

- **说结论不说过程**："把 3200 字串行切块改成 3 块并行，wall time 目标 <60s"，而不是"看看能不能快一点"
- **给判据不给愿望**："`maxWorker=3` 时 3 块都返回 200 且无 429"，而不是"确保并发安全"
- **禁止项要写死**："不许改 `下载模块` 的逻辑"比"注意不要影响下载"有效 10 倍
- **一次一张单**：一张单里塞两个不相关的目标，必然只做完一个
- **需要它反驳就明说**："如果你认为某条阻断不成立，写明反证"

## 验收阶梯（顺序不能反）

单测和只读审查**看不见**真接口抖动、模拟器掉线、偶发空结果。所以按这个顺序：

1. **静态**：`py_compile` / 构建 / javac / lint
2. **接口探针**：对真实接口打一发（一次即可，不做压测），确认返回结构、非空、状态码
3. **端到端**：模拟器/真机/浏览器跑一遍主路径，哪怕只跑一条
4. **独立审查**：Claude 只读评审（此时它审的是"已验证过的改动"，不是"纸面改动"）

图像、UI 截图和视频画面的第 4 级评审先过逐图视觉门禁，成功后才核对角色一致性、结构和禁忌项，再由人眼终审。父级只读结构化结论。音轨由终审人试听。

第 2、3 步失败时**不要进入第 4 步**——先回工单给 Codex 修，再重跑阶梯。
把 2、3 步的命令写进 TASK 的验收项，让 worker 自己跑；父只看它的输出摘要。

**父的验收不能只看 worker 自述**：worker 说"verify 全过"时，父仍要在合并后重跑一次。这部分成本必要，别省。

## 收敛规则：阻断与可跟进分开计数

评审结论必须分成两类，**只对「阻断」计轮次**：

- **阻断**：不修就不算完成（编译不过、主路径挂、数据可能损坏、接口 500）
- **可跟进**：体验/风格/边界提醒、这次交付不需要

规则：

1. 阻断返工 **最多 2 轮**；第 3 轮仍不过 → 停下来找用户拍板，不要继续烧
2. 可跟进项**不占轮次**，记进 RESULT.md 的 TODO 就结束
3. 每轮返工单里都要澄清"你认为哪条阻断不成立"——允许 worker 用反证反驳，但必须写明
4. `-Resume` 续跑属于同一轮内的补问，不计轮次

## 模板 A：TASK.md（`delegate.ps1` 会自动生成骨架）

```markdown
# TASK-0N：<一句话目标>

## 目标
（要做什么，用可观察的结果描述，逐条）

## 边界
- 工作目录：<lab 或 -Cwd 指向的项目>
- 唯一可改文件：<file>（或"只改与目标直接相关的文件"）
- 严禁修改 <原件/生产文件>；不引入新依赖；不改变现有对外行为
- 验收脚本（父已预置，禁止修改它本身）：<路径>
- 不 git commit；不做与目标无关的重构

## 验收（按阶梯写，worker 自己跑）
1. 静态：<py_compile / javac / 构建命令>
2. 探针：<对哪个真实接口打一发，期望什么>
3. E2E：<模拟器/浏览器怎么跑，看到什么算过>
4. 改动范围：只碰上面列的文件

## 交付
RESULT.md：改了什么 → 为什么 → 每步验收的实际输出 → 阻断/可跟进分列 → 遗留风险
```

## 模板 B：评审 prompt（给 Claude）

```
只读，不要修改任何文件。
在当前工作目录内用相对路径读 candidate/TASK-01.md、candidate/RESULT.md、candidate/MANIFEST.md
（不要用绝对路径，沙箱只在 cwd 内可读）。
只看 MANIFEST 列出的改动文件，逐条核对验收标准；
找作者和上级都漏掉的缺陷（边界、错误路径、新引入的二级效应）。
你必须把问题分成两类：
- 阻断：不修就不能交付（编译/主路径/数据/接口）
- 可跟进：可以之后再做
输出：## 结论（通过/有条件通过/打回）；## 阻断（≤4 条，带行号与一句改法）；
## 可跟进（≤4 条）；## 验收核对（逐条 yes/no）。总长 ≤400 字。
```

## Android 项目的特殊处理

`workspace-write` 沙箱**写不了 `~/.gradle`**，`gradlew` 在 worker 里必然失败。做法：

1. 父 agent 先把 `<skill>\templates\android\verify.ps1` 复制到 lab，按项目填好 `-Toolchain`、`-Classpath`，用 `-Verify` 传给工单
2. TASK 里只要求 worker 跑这个脚本，**不要求它跑 Gradle**
3. 真要出 APK/装模拟器，由 Codex 在 `-Perm full` 下单独跑一次，结果作为 E2E 证据

模拟器不要每次重踩：`templates\android\start-emulator.ps1` + `emulator-README.md` 记录了跑通的配置（AVD 目录、完整 system-image、`-feature -WiFiPacketStream,-BluetoothEmulation`、固定端口）。

**E2E 判定点要写进工单**（否则 worker 只做到"能起"）：开始转写、看摘要分项、生成流畅稿、导出 TXT。

**模拟器数字不能当产品结论**：同一份 PCM，2 核 Linux 105s，2 核模拟器 782s。E2E 只证明功能与顺序，耗时靠真机或服务器探针。

## 事件流怎么读

`run-agent.mjs` 把两家的 JSON 事件渲染成同一种语言：

| 标记 | 含义 |
|---|---|
| 🧵 | 会话建立（含完整 session id，可用于 `-Resume` / 终端续接） |
| 💬 | 模型输出的正文 |
| 🧠 | 思考片段 |
| 🖥️ | 执行的命令 / 调用的工具 |
| ✏️ | 改动的文件 |
| ↳ / ❌ | 工具结果 / 失败结果 |
| ⚠️ | 警告（重复的自动去重） |
| ✅ | 完成（Codex 带 token，Claude 带 turns 与美元成本） |
| ■ | 退出码与总用时；**看板以 ✅ 判定完成，不再等进程退出（Codex 收尾固定要 ~10s）** |

## Claude 网关接入（2026-12-05）

Claude Code 把 `ANTHROPIC_BASE_URL` 当作 API 根，自己再拼 `/v1/messages`，所以填网关地址**不能带 `/v1`**：

- 正确：`https://www.modelservice.top` → 实际请求 `https://www.modelservice.top/v1/messages`
- 错误：`https://www.modelservice.top/v1` → 实际请求 `.../v1/v1/messages`，网关 404，而 Claude Code 报的是「选中的模型可能不存在或没有权限」，**极易误判成模型名写错**

`~/.claude/settings.json` 的 `env` 块里放：
- `ANTHROPIC_BASE_URL`（不带 `/v1`）
- `ANTHROPIC_AUTH_TOKEN` 与 `ANTHROPIC_API_KEY` 填同一个 key（不同版本取不同的变量，两个都填最稳）
- `ANTHROPIC_DEFAULT_SONNET_MODEL` / `ANTHROPIC_DEFAULT_OPUS_MODEL` / `ANTHROPIC_DEFAULT_HAIKU_MODEL` / `ANTHROPIC_DEFAULT_FABLE_MODEL` 的值必须与网关 `/v1/models` 返回的 id 完全一致（是 `claude-opus-5-5`，不是 `claude-opus-5.5`）

`run-agent.mjs` 起 claude 子进程时会把 settings.json 的 `env` 合进子进程环境：宿主进程可能残留过期的 `ANTHROPIC_BASE_URL`，不覆盖就会串到别的网关。

换 key 后先做两件冒烟，再派单：
1. 直连：`POST <base>/v1/messages`（`x-api-key` + `anthropic-version: 2023-06-01`）→ 200
2. CLI：`claude -p --model sonnet --permission-mode dontAsk --output-format json` → `is_error=false`

## 收尾：用完记得写反馈

一轮流水线收尾（合并 → 验收 → 推送）之后，**调用 `pipeline-feedback` 技能**，把这次的经验写成结构化反馈并提交成 GitHub issue：

1. 先按该技能要求的六项证据收集：run id、lab 路径、失败原文、涉及 `文件:行号`、验证命令、是否会阻断。
2. 只写**这次新出现**且**能落到文件**的教训；已经修好的、一次性的环境偶发不写。
3.

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\pipeline-feedback\scripts\file-feedback.ps1" `
     -File <反馈.md> -Project <项目名> -Runs <run 数>
   ```

4. 同标题的 open issue 会变成「追加评论」，不会刷重复 issue；命中任何 key 会被脚本直接拒绝（exit 4）。

反方向也成立：仓库里**任何 open issue 都是待修工单**（不要求标签；已打 `needs-human` 或已关闭的会跳过），用 `scripts\fix-issue.ps1 -Auto` 自动挑编号最小的一个，或 `-Issue <n>` 指定；脚本会派 Codex 修、跑 `tests\*-verify.ps1` 验收、提交推送、回帖关单。反馈类 issue（`feedback` 标签或含「建议/改进/痛点」小节）按清单分轮推进：一轮只落地一条，worker 在结果末行写 `PROGRESS 已完成=<n> 剩余=<m>`，`m>0` 时脚本只评论进度、issue 保持 open（输出 `PARTIAL #n`），`m=0` 才关单。定时任务每天 12/14/16/18/20/22 点各跑一次 `-Auto`。

## 便宜档

不需要过程、只要结论时，直接用 `subagent_codex` / `subagent_claude_code`。本流水线贵在"看得见"和"可留证"，不贵在速度。
