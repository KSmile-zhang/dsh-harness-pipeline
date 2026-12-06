# dsh-harness-pipeline

**用 DeepSeek Harness（DSH）当统筹层，把编码交给 Codex 的 GPT 执行，把评审交给 Claude Code 的另一个模型家族。**

一个模型做完整条链路时，它既写代码又给自己判分，盲区是同一份的。这个仓库把三个 harness 拼成一条流水线：**DSH 负责理解需求、拆单、写验收、最终裁决；Codex 负责读代码、写代码、跑命令；Claude Code 只读评审**。每个角色的产出都落盘成文件，任何一步都能被父级独立复核。

```
        用户
         │  需求 / 改需求
         ▼
   ┌──────────────┐   写 TASK-0N.md + verify.ps1
   │ DSH (父)     │──────────────────────────────┐
   │ 派单 / 裁决  │◄─────────────────────────────┤
   └──────┬───────┘   RESULT.md / final.md       │
          │ delegate.ps1                          │
          ▼                                       │
   ┌──────────────┐   ┌──────────────┐   ┌───────┴──────┐
   │ Codex (GPT)  │   │ 跨 harness   │   │ Claude Code  │
   │ 执行 / 自检  │──►│ 看板 (实时流)│◄──│ 只读评审     │
   └──────────────┘   └──────────────┘   └──────────────┘
```

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/architecture.dark.svg">
  <img src="docs/architecture.svg" alt="跨 harness 流水线架构图：用户 → DSH 父会话 → delegate.ps1 → run-agent.mjs → Codex / Claude / MiniMax → lab → verify → 收单 → merge → feedback → GitHub issue → fix-issue 自动回派">
</picture>

> 可交互版本：[docs/architecture.html](docs/architecture.html)（GitHub 上显示为源码，下载后用浏览器打开；支持缩放、明暗切换、点击标签跳到源码行）。图中源码引用已按仓库 HEAD 校验。

## 为什么不是"一个 agent 干完"

- **盲区不同源**：评审用的 Claude 和写代码用的 Codex 不是同一个模型家族，同一处逻辑错误同时骗过两方的概率显著下降。
- **验收先于执行**：`-Verify` 的脚本必须在派单前就存在，worker 无法事后自定义"完成"。实测中这一条抓到过"把试渲染图直接当成品交付"的情况。
- **父级不读代码**：主对话只拿摘要和文件路径，上下文不会被 3000 行日志污染；需要细节时再按 run id 取。

## 组成

| 角色 | 载体 | 职责 |
|---|---|---|
| 父（统筹） | DSH 主会话 + `skill/harness-pipeline/` | 拆单、写验收、派单、合并、最终裁决 |
| 执行 | Codex CLI（`gpt-6.2-astra` 等） | 读写文件、跑命令、跑测试、自检 |
| 设计 | Claude Code CLI（`claude-sonnet-5-5`） | 前端/UI/交互实现，可写；只读时做评审、挑错、A/B 对比 |
| 看板 | `plugins/harness-board/` | DSH 右栏实时显示每次运行的过程、模型、权限、轮次 |

## 目录结构

```
skill/harness-pipeline/
  SKILL.md                 给父模型读的操作手册（分流表、工单写法、验收阶梯）
  scripts/delegate.ps1     派单：写 TASK-0N.md → POST 看板 → 起 worker
  scripts/run-agent.mjs    把 codex/claude 的 JSON 流渲染成统一日志 + final.md
  scripts/wait-run.ps1     阻塞等待一个 run 结束；退出前打印 RESULT_JSON（result / verify_ok / turn_failed / turns）
  scripts/merge-labs.ps1   并行 lab 的文件集断言 + overlay + 合并后验收
  scripts/check-scope.ps1  收单校验：可改清单 vs 实际改动，越界打印 SCOPE_VIOLATION 并 exit 2
  scripts/fanout.ps1       一份任务清单 → 并行派出多个 worker（Codex/Claude 混合）
  templates/verify-template.ps1   通用验收骨架：-SelfTest 最小可失败性、CheckEqual/CheckContains 打印「期望 vs 实际」、Invoke-Py 保留 stderr、-Scope 分层
  templates/TASK-template-corpus.md  资料库/语料类工单模板（先勘察、许可、镜像、增量落盘、实际值对账）
  templates/TASK-template-refactor.md 重构/抽包工单模板（冻结基线 → 拆模块 → 逐条比对关键字段）
  templates/android/build-android-ecs.sh  在 Linux 构建机打 Android 包（镜像切换、CRLF、软链、内存限制）
  tests/                   十六套回归：fanout / selection / template / skill / round2 / doc-review / prereview /
                           docs-followup / delegate / wait-run / scope / android-templates / feedback-1204 /
                           refactor-template / corpus-template / feedback-14（共 328 项断言）
  templates/               工单模板、评审 prompt、Android 验收与模拟器脚本
plugins/harness-board/     跨 harness 看板（DSH 插件）
docs/                      三份真实项目复盘（八场景插画 / 古文触类旁通 / 19 run 的 duo 复盘）
```

## 快速开始

前置：Node.js ≥ 20、PowerShell 7 或 5.1、DSH 已安装、`codex` 与 `claude` CLI 已登录。

1. **装技能**：把 `skill/harness-pipeline/` 放到 `%USERPROFILE%\.dsh\skills\` 下。
2. **装看板插件**：`plugins/harness-board/` 放到 DSH 的插件目录，用 `plugin_manager` 装成 bundle；把 `cordis.patch.yml` 里的 `labRoot` 改成你自己的 lab 目录（插件会自动创建）。
3. **派第一单**：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\delegate.ps1" `
  -Title "把 X 函数改成不抛异常" `
  -Task "目标 / 可改文件 / 边界 / 验收标准（四样都要有）" `
  -Verify "powershell -NoProfile -ExecutionPolicy Bypass -File <预置验收脚本>" `
  -Agent codex -Perm workspace -Model auto -WaitSeconds 300
```

lab 目录默认是 `C:\deepseek\.dsh\lab`，可用 `$env:DSH_LAB_ROOT` 覆盖。

4. **一次派一队**（每项独立 lab，并行跑完再汇总）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\fanout.ps1" `
  -Tasks .\tasks.json -MaxParallel 3 -WaitSeconds 1800
```

```json
[
  { "title": "接口加超时", "task": "给 requests 调用加 10s 超时和一次重试。验收：单测覆盖超时分支。" },
  { "title": "详情页样式", "task": "详情页的版式、字号、间距按设计稿重做，响应式两档。验收：截图对比。" },
  { "title": "补 README", "task": "给 scripts 目录补一份 README。验收：文件存在且含用法。", "agent": "claude" }
]
```

`agent` 不写时按任务内容自动路由（见下）。

## 四个核心机制

- **TASK 就是工单**：`TASK-0N.md` 落盘，看板按 lab/轮次聚合，返工也是新工单（`TASK-02.md`），历史不会丢。
- **权限三档**：`read-only` / `workspace` / `full`，分别映射到两家 CLI 的原生沙箱参数；`full` 只在装依赖、访问网络、改仓库外文件时用。
- **按任务路由**：`-Agent auto` 时，前端/设计类任务（页面、界面、样式、布局、组件、动效、响应式、Figma、Tailwind、Vue/React…）路由到 **Claude**，其余交给 **Codex**；显式 `-Agent codex|claude` 永远优先。路由只读**净化后**的标题与正文——引号、「」、《》、反引号、代码块里的领域词（比如数据字段叫「图像与器物」）不参与匹配，不会被误判成图像任务。
- **并行 + 合并**：两份 lab 各改不同文件时才能并行，`merge-labs.ps1` 会先断言文件集不相交，再 overlay 到第三份 lab 并重跑验收——"各自通过"不等于"合起来通过"。并行单的工单必须写**"禁止改"清单**（只写"只改 Z"会被另一个 worker 顺手改掉共同文件）；`MANIFEST` 是 cwd 全量差异，**不能归因到单个 run**；合并后还要做一次**"文档 vs 实现"对账**——`merge-labs` 只能查文件集，查不了语义。
- **验收先于执行**：父级先写 `verify.ps1` 并跑一次**红灯基线**（`-SelfTest` 在空实现上必须红），否则无法区分"脚本太严"和"实现太差"；假绿是比 worker 误报更危险的失败。断言还要能**对抗自己**：`CheckEqual` / `CheckContains` 失败时打印「期望 vs 实际」，判据（如"同名即脏数据"）必须先看样本再写。
- **重构先冻结基线**：`TASK-template-refactor.md` 要求把旧输出冻结到 `baseline/`，拆完模块逐条比对 `id|confidence|score`，旧回归脚本列为禁改并每轮重跑——"改完了像不像原来"要有证据。

还有两个"自动化检查点"：

- **派单前自审**：`fanout.ps1 -PreReview` 先派一个只读 Claude 评审去审计划——目标文件是否两两相交、验收是否可断言、依赖是否合法、是否该拆单；报告里出现「阻断」时 `-PreReviewStrict` 直接 `exit 4`，不合格的计划不浪费 worker 时间。
- **合并后对账**：`merge-labs.ps1 -DocReview` 在合并完成后自动派只读 Claude 做"文档 vs 实现"对账，产出 `DOC-REVIEW.md`（每条带文件:行号）；`-DocStrict` 时文档缺失直接 `exit 4`。它查的是语义，文件集断言查不了这一层。

还有一套**收单三件套**：

- **产物在哪**：`delegate.ps1` 打印 `ARTIFACT_ROOT` + `COPY_MODE worktree|copy` + `GIT_STATUS` 前 5 行；`<lab>` 与 `<lab>\proj` 各看一次，别在错目录里判"worker 没干活"。
- **越界没有**：`check-scope.ps1 -Lab <lab> -Task TASK-01.md` 比对可改清单与 `git status` / `MANIFEST`，越界打印 `SCOPE_VIOLATION <path>` 并 `exit 2`（`-WarnOnly` 只看不拦）。
- **崩过没有**：`wait-run.ps1` 退出前打印 `RESULT_JSON`，`turn_failed=true` 时**不要在同 lab 重派**，新建 lab（`-Lab <lab>-2`）。

## 实测数据（真实任务）

| 任务 | 结果 |
|---|---|
| 视频流水线提速（3 张并行工单 + 1 轮评审） | 流畅稿 2.17× 提速；真正成本在验收基础设施，不在写代码 |

Worker 的进程收尾固定约 10s（与沙箱档位无关），所以父侧用"日志出现完成标记即判完成"，比等进程退出快 10 秒以上。

古文触类旁通（建库 + 检索）的实测：1290 篇语料 / 32 实体 / 309 关系，代码单 9m13s、语料单 22m22s 各一轮过；父级投入约 22 分钟换来一个可用 skill。详见 `docs/PIPELINE-FEEDBACK-guwen.md`。

## 已知限制

- **Windows 优先**：脚本是 PowerShell，路径按 Windows 写；Linux/macOS 需要改路径与进程终止方式（`taskkill /T` → 进程组）。
- **需要两个 CLI**：`codex` 与 `claude` 必须各自登录，凭证不进工单（`delegate.ps1 -SecretVar` 会把明文 key 换成环境变量占位）。
- **视觉类任务**：父模型不能读图（`read_image` 会报 "does not declare image input"），看图判断一律派 Claude（`-Perm full` + 工单写"只读，不许改"），父只读结构化结论。
- **不负责编排云端**：只在单机上派进程，不做分布式调度。

## 文档

- [`docs/PIPELINE-FEEDBACK.md`](docs/PIPELINE-FEEDBACK.md) —— 从真实项目里回收的 6 条反馈与落地情况（项目细节已泛化）。
- [`docs/PIPELINE-FEEDBACK-guwen.md`](docs/PIPELINE-FEEDBACK-guwen.md) —— 古文项目：并行扇出、前端路由、§13 第二轮并行派单、§14 从 skill 到知识库（重构基线、数据勘察、验收自我对抗）。
- [`docs/PIPELINE-FEEDBACK-2026-12-04.md`](docs/PIPELINE-FEEDBACK-2026-12-04.md) —— 19 个 run 的复盘：产物根目录、只读评审权限、flaky e2e、越界改文件、`node_modules` 联接、`pkill` 自杀、Android 构建细节。

## 许可

未定（暂未附 LICENSE）。
