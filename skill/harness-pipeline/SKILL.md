---
name: harness-pipeline
description: 跨 harness 流水线：DeepSeek Harness 负责派单、统筹和验收。前端和设计任务默认交给 Claude Code，其他执行任务交给 Codex，独立评审可指定 Claude 只读。适用于修改代码、批量执行和独立评审，过程在 DSH 看板实时呈现。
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
| 写代码 / 改代码 / 重构 / 修 bug | 自动路由，前端和设计交给 Claude，其余交给 Codex |
| 跑测试、跑构建、跑 lint | Codex |
| **跑基线、跑横评、批量测量、扫目录、统计代码量** | Codex（`-Perm full`） |
| 装依赖、配环境、排环境故障（模拟器、SDK、网络） | Codex（`-Perm full`） |
| 通读大文件、跨文件追踪调用链 | Codex（只读也行，`-Perm read-only`） |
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

默认的 `-Agent auto` 会检查标题、任务正文和 `-Target`。这条流水线把前端和设计任务交给 Claude Code，因为团队在这类工作上更看重 Claude 相对 GPT 的前端设计表现。命中以下任一词即选 Claude，其余执行任务默认交给 Codex。

判定词表包括前端、页面、界面、UI、UX、样式、CSS、布局、排版、配色、视觉、组件、交互、动效、动画、响应式、设计稿、Figma、Tailwind、HTML、Vue、React、SFC。英文忽略大小写。用 `-Agent codex` 或 `-Agent claude` 可直接指定 worker；独立评审用 `-Agent claude -Perm read-only`。给 delegate 加 `-DryRun` 会在 lab 写 TASK 并显示路由理由。

## 并行扇出

在 skill 目录执行以下 PowerShell。每项写清可改文件和验收标准。

```powershell
$tasks = @'
[
  {"title":"登录界面","task":"仅改 Login.vue，调整响应式布局。验收：窄屏按钮可见。","target":"src/Login.vue"},
  {"title":"请求超时","task":"仅改 client.py，给请求加超时。验收：超时测试通过。","target":"client.py"},
  {"title":"补使用说明","task":"仅改 README.md，补安装命令。验收：示例可运行。","agent":"codex"}
]
'@
.\scripts\fanout.ps1 -Tasks $tasks -LabPrefix release1 -MaxParallel 2 -DryRun
.\scripts\fanout.ps1 -Tasks $tasks -LabPrefix release1 -MaxParallel 2 -WaitSeconds 1800
```

`-Tasks` 也接受 UTF-8 JSON 文件路径和 `{"tasks":[...]}` 包装。每项必填 `title`、`task`，可选 `target`、`agent`、`perm`、`model`、`verify`、`lab`。同批任务使用独立 lab，同时运行的不同批次请指定不同前缀或 lab。资源紧张时从 1–2 个并发开始，配额充足时用默认值 4。

从 lab 根目录的 `runs\fanout-yyyyMMdd-HHmmss.md` 查看逐项结论和最终答复路径。超时退出码为 3，已启动的 worker 可在看板继续查看。扇出完成后，必须用 `merge-labs.ps1` 合并各 lab 的改动并复验，命令见下方「合并两份 lab」。

## 快速派单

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
| `-Perm read-only\|workspace\|full` | 只读 / 只能改工作目录 / 不沙箱不审批（装依赖、跑网络、改仓库外文件才用 full） |
| `-Lab <名字>` | 不给就按时间自动生成 `run-MMdd-HHmm`；**目录不存在会自动创建** |
| `-Cwd <绝对路径>` | 留空 = 在 lab 副本里跑；填了 = 直接改那个项目 |
| `-Verify "<命令行>"` | 父预置的验收脚本；会写进 TASK 的「边界」和「验收」，并注明禁止修改脚本本身 |
| `-Stage "candidate=C:\a;baseline=C:\b"` | 把候选/基线**复制进 lab**，只给路径时用目录名做别名 |
| `-Resume <run id>` | 同一会话续跑（不计入返工轮次，省掉重读文件）。注意 `codex exec resume` 不支持改目录/沙箱 |
| `-SecretVar "IMG_API_KEY"` | 工单里形如 `sk-…` 的明文会被换成 `<见环境变量 IMG_API_KEY>`，并把"凭证只走环境变量"写进边界；发现明文却没给这个参数会直接 `exit 4` 拒绝派单 |
| `-WaitSeconds 0` | 不等，直接回 run id；`300` = 最多等 5 分钟再回来读结论 |

### 等一个 run 结束（别用 Start-Sleep 轮询）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "scripts\wait-run.ps1" -Lab <lab> -Run <run id> -Timeout 1800
```

阻塞到 `runs\<run>.final.md` 或 `.aborted.md` 出现，打印该文件绝对路径并 `exit 0`；超时 `exit 3`；lab 不存在 `exit 2`。父级不必自己轮询，也不会因为空转而烧掉往返。

### `-Stage` 为什么必须有

Claude 的只读沙箱策略是"**只能读当前工作目录**"。在 prompt 里写 `C:\dsh-lab\...` 或 `D:\your-project\...` 这类绝对路径，两次读文件都会被拒，评审直接空跑（42 秒白花，还拿不到结论）。

正确做法：`-Stage` 把要审的东西复制进评审 lab，prompt 里**只写相对路径**：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.dsh\skills\harness-pipeline\scripts\delegate.ps1" `
  -Title "评审 2.4 并发改造" `
  -Lab lab-review `
  -Stage "candidate=C:\dsh-lab\lab-final;baseline=C:\dsh-lab\lab-baseline" `
  -Task "只读。依次读 candidate/TASK-01.md、candidate/RESULT.md、candidate/MANIFEST.md（相对路径，不要用绝对路径）。..." `
  -Agent claude -Perm read-only -WaitSeconds 240
```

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

图像、音频、视频和 UI 截图等不可文本判定的交付，第 4 级独立评审替换为 **GPT 视觉自检 + 人眼终审**。图像与截图逐张核对角色一致性、结构和禁忌项，视频按镜头核对，音轨由终审人试听。跳过纯文本 Claude 评审派单。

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

## 便宜档

不需要过程、只要结论时，直接用 `subagent_codex` / `subagent_claude_code`。本流水线贵在"看得见"和"可留证"，不贵在速度。
