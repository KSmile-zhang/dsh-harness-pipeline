# dsh-harness-pipeline

**以 DeepSeek Harness（DSH）为统筹大脑，把实现、前端 UI、异源评审与视觉验收分流到不同执行器，并在 DSH 右栏以「对话级隔离的双层看板」实时追踪全过程。**

一个模型从头干到尾时，既写代码又给自己打分，盲区是同一份的；日志铺满主对话，上下文也会很快被冲垮。这个仓库把多套 Harness 拼成一条可观测、可验真、可自迭代的工程流水线：

- **DSH 主会话（统筹层）**：负责需求澄清、拆单、预置验收脚本、合并裁决与把控上下文整洁，不亲自写大段代码或通读日志；
- **Codex CLI（执行主力）**：承接写代码、重构、排障、跑测试与批量测量（如 `gpt-6.2-astra`）；
- **DSH 原生子智能体 + MiniMax-M4（前端 / UI）**：走 DSH 原生 `subagent` 通道执行界面与交互任务，原生挂接当前对话；
- **Claude Code CLI（异源评审 & 视觉验收）**：换模型家族做只读代码评审、设计方案对比以及看图视觉验收（如 `claude-sonnet-5-5`）；
- **跨 Harness 看板 v2（右栏插件）**：按当前 `DSH_SESSION_ID` 严格隔离展示本对话派出的流水线任务与 DSH 原生子智能体，一级紧凑卡片扫全局，点进二级看完整思考、命令与输出。

---

## 系统架构

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/architecture-dark.svg">
  <img src="docs/assets/architecture-light.svg" alt="dsh-harness-pipeline 跨 Harness 编排与双层隔离看板架构图">
</picture>

> 交互式版本：[`docs/architecture.html`](docs/architecture.html)（下载后用浏览器打开，支持缩放、明暗切换、按组件查看 24 处已校验的仓库源码位置引用）。

---

## 看板 v2 效果预览

`plugins/harness-board/` 以 DSH 右侧栏标签页形式运行，**同一视图聚合外部 CLI 流水线与 DSH 原生子智能体**，并与当前对话严格绑定——切换会话自动切换任务视图，不串台、不堆积旧控件。

### 1. 一级视图：对话隔离的紧凑卡片（明暗双主题 + 宽栏双列）

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/assets/board-l1-light.png" alt="跨 Harness 看板 v2 一级视图（浅色窄栏）" width="380"><br>
      <sub><b>浅色主题（420px 右栏）</b>：运行中 / 已完成 / 异常状态清晰分层，执行端与状态一键筛选</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/assets/board-l1-dark.png" alt="跨 Harness 看板 v2 一级视图（深色窄栏）" width="380"><br>
      <sub><b>深色主题（420px 右栏）</b>：复用 DSH <code>--dsw-alias-*</code> 主题令牌，窄栏零横向溢出</sub>
    </td>
  </tr>
</table>

<p align="center">
  <img src="docs/assets/board-l1-wide-dark.png" alt="跨 Harness 看板 v2 宽栏双列网格（深色主题）" width="720"><br>
  <sub><b>宽栏自适应（≥ 640px 自动双列网格）</b>：并行扇出多条工单时同屏纵览 Codex / DSH / Claude Code 执行态势</sub>
</p>

### 2. 二级视图：点击卡片直达全过程明细

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/assets/board-l2-pipeline-light.png" alt="跨 Harness 看板 v2 二级详情（外部 CLI 流水线增量日志）" width="420"><br>
      <sub><b>外部 CLI 流水线全过程（浅色）</b>：通过 <code>offset</code> 增量拉取日志，区分思考、命令、输出与校验结论，运行中支持一键停止</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/assets/board-l2-subagent-dark.png" alt="跨 Harness 看板 v2 二级详情（DSH 原生子智能体全过程）" width="420"><br>
      <sub><b>DSH 原生子智能体全过程（深色）</b>：通过 <code>afterSeq</code> 增量读取子会话事件流，完整呈现提示、思考、工具调用与最终答复</sub>
    </td>
  </tr>
</table>

---

## 为什么不是“一个 Agent 干到底”

1. **异源消盲区**：实现由 Codex 完成，独立评审和截图验收由不同模型家族的 Claude Code 把关，避免“既写又判”的同源盲区。
2. **先验后收，拒绝假绿**：`-Verify` 验收脚本必须在派单前预置并先跑过红灯基线（`-SelfTest`），worker 无法事后自定义“完成”。
3. **主对话保持干净**：执行过程的数千行命令输出和思考过程落盘到 lab 并展示在右栏看板；主会话只消费结构化摘要与 `RESULT_JSON`。
4. **越界与合并有硬闸门**：`check-scope.ps1` 拦截越界改动，`merge-labs.ps1` 断言并行工单文件集不相交并重跑验收，杜绝“各自通过、合并炸锅”。
5. **经验沉淀到自修闭环**：每轮交付通过 `pipeline-feedback` 脱敏提交 GitHub Issue，`fix-issue.ps1 -Auto` 可定时认领 open issue 回派修复并过验收再推送。

---

## 角色与路由分工

| 角色 | 执行载体 | 默认承担任务 | 说明 |
|---|---|---|---|
| **统筹层（Lead）** | DSH 主会话 + `skill/harness-pipeline/` | 需求澄清、拆单、写验收、收单合并、终审裁决 | 保持主对话上下文干净 |
| **执行主力** | Codex CLI（`gpt-6.2-astra` 等） | 写/改代码、重构、排障、跑测试、批量测量 | 支持 `read-only` / `workspace` / `full` 三档沙箱 |
| **前端 / UI** | DSH 原生子智能体 + `MiniMax-M4` | 页面、组件、样式、动效、交互美化 | 走 DSH 原生 `subagent`；父级在看板同屏追踪 |
| **异源评审 / 视觉** | Claude Code CLI（`claude-sonnet-5-5` 等） | 代码评审、方案 A/B 对比、截图视觉验收 | 规避同源盲区；看图验收由父级收结构化缺陷单 |
| **可观测看板** | `plugins/harness-board/`（DSH 插件） | 右栏对话隔离看板（L1 卡片 → L2 全过程） | 零外部依赖，兼容明暗双主题与窄/宽栏 |

> `-Agent auto` 路由规则：标题与正文先做引号/代码块净化再匹配前端设计词表（命中则走 `minimax`），其余默认走 `codex`；显式指定 `-Agent codex|claude|minimax` 永远优先。

---

## 核心机制一览

- **工单落盘（`TASK-0N.md`）**：每次派单生成结构化工单、实时日志 `runs/<id>.log`、最终报告 `runs/<id>.final.md` 与目录差异清单 `MANIFEST.md`；返工直接递增 `TASK-02.md`，全过程可回溯。
- **对话级隔离与统一聚合**：`delegate.ps1` 透传 `$env:DSH_SESSION_ID` 作为 `parentSessionId`；看板后端 `GET /harness-board?sessionId=<sid>` 聚合该对话的流水线任务与 `ctx.subagents.listDescendants` 递归子智能体，同时兼容不带 `sessionId` 的全局查询。
- **收单三件套**：
  1. `ARTIFACT_ROOT` + `COPY_MODE (worktree|copy)` + `GIT_STATUS` 核对产物落点；
  2. `check-scope.ps1` 对照工单允许清单与实际变更，越界输出 `SCOPE_VIOLATION` 并 `exit 2`；
  3. `wait-run.ps1` 输出结构化 `RESULT_JSON`（`result` / `verify_ok` / `turn_failed` / `turns`），出现 `turn_failed=true` 时强制换新 lab 重派。
- **两个自动化检查点**：
  - **派单前自审**：`fanout.ps1 -PreReview` 先派只读 Claude 检查并行计划的文件交集、依赖与可断言性，`-PreReviewStrict` 遇阻断直接 `exit 4`；
  - **合并后对账**：`merge-labs.ps1 -DocReview` 在合并验收后自动比对文档与实现，生成带 `文件:行号` 的 `DOC-REVIEW.md`。
- **脱敏与定时自修**：`delegate.ps1 -SecretVar` 自动拦截并替换工单中的明文密钥；`fix-issue.ps1 -Auto` 自动拉取 open issue → 派 Codex → 跑回归验收 → 通过才提交推送并回帖（反馈清单按条推进 `PROGRESS 已完成=n 剩余=m`）。

---

## 目录结构

```text
skill/harness-pipeline/
  SKILL.md                          主会话操作手册（分流表、工单写法、验收阶梯、闭环规范）
  scripts/
    delegate.ps1                    单任务派单：写 TASK-0N.md → 透传 sessionId → POST 看板 → 起 worker
    fanout.ps1                      批量扇出：一份 tasks.json 并行派出多个独立 lab（支持 -PreReview）
    run-agent.mjs                   统一事件流 Runner：将 Codex / Claude JSON 流归一化为日志与 final.md
    wait-run.ps1                    阻塞等待 run 结束并输出 RESULT_JSON（避免父级 sleep 轮询）
    check-scope.ps1                 收单越界闸门：校验可改清单 vs 实际改动（越界 exit 2）
    merge-labs.ps1                  并行 lab 文件集不相交断言 + overlay + 合并后验收（支持 -DocReview）
    fix-issue.ps1                   GitHub open issue 自动认领、回派修复、回归验收与回帖
    gh-lib.ps1                      GitHub CLI 公共封装与凭据保护
  templates/
    verify-template.ps1             通用验收骨架（-SelfTest 红灯基线、期望 vs 实际、分层 Scope）
    TASK-template-refactor.md       重构/抽包工单模板（冻结基线 → 拆模块 → 逐条对账）
    TASK-template-corpus.md         语料/知识库工单模板（先勘察、许可、增量落盘、实值对账）
    android/build-android-ecs.sh    远程 Linux 构建机 Android 打包模板
  tests/                            20 套回归验收套件（board-v2 / delegate / fanout / wait-run /
                                    scope / selection / minimax / round2 / fix-issue 等）

plugins/harness-board/
  index.js                          DSH 宿主插件：dispatch 状态机、对话隔离 API、子智能体增量详情读取
  client.js                         右栏 UI（纯 React.createElement，零外部构建依赖，L1 卡片 + L2 全过程）
  package.json                      DSH 插件清单与多语言描述
  cordis.patch.yml                  labRoot 与插件挂载配置
  locale/                           中英文文案资源

docs/
  architecture.html                 Archify 生成的交互式系统架构图（含 24 处已校验源码引用）
  assets/                           README 使用的双主题架构 SVG 与看板 v2 效果图
  PIPELINE-FEEDBACK*.md             真实工程项目的多轮复盘与落地记录
```

---

## 快速开始

### 前置依赖

- Windows（PowerShell 5.1 或 PowerShell 7+）与 Node.js ≥ 20
- DeepSeek Harness（DSH）已安装并运行
- `codex` 与 `claude` CLI 已分别登录；若启用 MiniMax 前端通道或 Issue 自修，需配置对应凭证与 `gh` CLI

### 安装步骤

1. **安装技能**：将 `skill/harness-pipeline/` 复制或链接到 `%USERPROFILE%\.dsh\skills\harness-pipeline`。
2. **安装看板插件**：将 `plugins/harness-board/` 注册到 DSH 插件目录，通过 `plugin_manager` 启用，并按需修改 `cordis.patch.yml` 中的 `labRoot`（默认自动创建）。
3. **派发第一条工单**：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\delegate.ps1" `
  -Title "把 X 函数改成不抛异常" `
  -Task "目标 / 可改文件 / 禁止修改 / 验收标准（四项齐全）" `
  -Verify "powershell -NoProfile -ExecutionPolicy Bypass -File <预置验收脚本>" `
  -Agent codex -Perm workspace -Model auto -WaitSeconds 300
```

> lab 根目录可通过 `$env:DSH_LAB_ROOT` 覆盖；运行期间打开 DSH 右栏「跨 Harness 看板」即可看到当前对话的实时卡片与全过程日志。

4. **并行扇出多条工单**：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\fanout.ps1" `
  -Tasks .\tasks.json -MaxParallel 3 -PreReview -WaitSeconds 1800
```

```json
[
  { "title": "接口加超时", "task": "给 HTTP 请求加 10s 超时与单次重试。验收：单测覆盖超时分支。" },
  { "title": "详情页改版", "task": "按设计规范重构详情页布局与暗色主题。验收：窄/宽屏无溢出。" },
  { "title": "异源评审", "task": "只读审查本次改动边界与异常处理。", "agent": "claude", "perm": "full" }
]
```

5. **并行收单与合并验收**：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\merge-labs.ps1" `
  -From "a=<lab-a>;b=<lab-b>" `
  -Merged "<lab-merged>" `
  -Verify "<合并验收脚本>" `
  -DocReview
```

6. **运行全量回归验收**：

```powershell
Get-ChildItem .\skill\harness-pipeline\tests\*-verify.ps1 | Sort-Object Name | ForEach-Object {
  powershell -NoProfile -ExecutionPolicy Bypass -File $_.FullName
}
```

---

## 实测复盘与文档

- [`docs/PIPELINE-FEEDBACK.md`](docs/PIPELINE-FEEDBACK.md) —— 早期真实项目回收的 6 条核心反馈与落地机制。
- [`docs/PIPELINE-FEEDBACK-guwen.md`](docs/PIPELINE-FEEDBACK-guwen.md) —— 古文触类旁通（1290 篇语料 / 32 实体 / 309 关系）并行扇出、重构基线与自我对抗验收实录。
- [`docs/PIPELINE-FEEDBACK-2026-12-04.md`](docs/PIPELINE-FEEDBACK-2026-12-04.md) —— 19 个 run 的深度复盘：产物目录、只读评审权限、越界改动与 Android 远程构建。

## 已知边界

- **Windows 优先**：调度脚本基于 PowerShell；迁移到 Linux/macOS 需替换路径处理与进程树终止方式（`taskkill /T` → 进程组信号）。
- **单机多进程编排**：面向本机多 Harness 协作，不负责跨机器分布式调度。
- **视觉验收分工**：主模型若不具备图像输入能力，所有截图比对与视觉审查统一派给 Claude Code 执行，主会话只消费结构化缺陷清单。

## 许可

暂未附 LICENSE。
