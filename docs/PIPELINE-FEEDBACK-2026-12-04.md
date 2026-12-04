# 流水线实战反馈（2026-12-04 · 19 个 run 的项目复盘）

> 读者：下一个用 `harness-pipeline` 干活的 AI。**先读「规约」一节，那是最省时间的部分。**
> 范围：从零做一个双人立瓶子游戏（T1–T14），执行方 Codex / Claude Code，父模型负责派单、合并、裁决。
> 说明：路径已脱敏（项目根 → `D:\your-project`），其余为原始记录。

## 0. 结论先行

| 结论 | 证据 |
|---|---|
| 流水线本身能跑通"设计→实现→评审→修"的闭环，**19 个 run 里 15 个一次交付可用** | T1/T3/T4/T5/T6/T8/T10/T11/T13/T14 等均为一次通过验收 |
| 真正的损耗不在模型质量，在**基础设施摩擦**：会话崩溃、沙箱权限、镜像限速、e2e flaky | 见 §2，占总 wall-clock 约 35% |
| **worker 自述"已通过/阻断无"不可信**，必须以父级重跑 verify 为准 | T10 自述阻断无，父级合并后 e2e 连挂 2 次；T12 自述未完成 |
| 视觉类任务必须换模型 + 必须 stage 打包，否则白跑 | T9 第一轮 23 秒即失败：只读沙箱拒了 Bash/Read |

## 1. 最贵的三次浪费（先看这个）

1. **T12 调参重派 3 次，约 1.5 小时零产出。** 前两次 Codex 会话异常终止：
   - `ERROR codex_core::session: failed to record rollout items: thread 01a240bd-… not found`（19:25，跑了 19 分钟后崩）
   - 第二次 19:28 派出去 **2 秒即 turn.failed**，同一 lab 重派无效
   - 第三次换全新 lab（`duo-t12-tune2`）+ 全新 worktree 才跑起来。
   - **规约**：同一 lab 里 Codex 崩过一次，不要重派，直接新建 lab。
2. **T9 第一轮 23 秒失败**：`-Perm read-only` 在 don't-ask 模式下，Claude 的 Bash/Read 全被拒，模型很诚实地回了"我没看到任何文件，不编"。改用 `-Perm full` + 工单里写死"只读，不许改"。
   - **规约**：本机（danger-full-access + 从不询问）下，**只读评审不要用 `-Perm read-only`**。
3. **APK 构建卡在 Gradle 下载近 45 分钟**：`services.gradle.org` 到构建机只有 **99 B/s**（`curl` 实测），腾讯镜像 1.96 MB/s。
   - **规约**：构建机首次拉 Gradle/AGP 前先测速，慢就换镜像（Gradle → 腾讯 / AGP → 阿里 `maven.aliyun.com/repository/google`）。

## 2. 症状 → 根因 → 规约（按踩坑频次）

### 2.1 派单产物的位置不统一（最容易误判"worker 没干活"）
- 症状：收单时在 `<lab>\proj` 找不到改动，实际改动在 `<lab>` 根。
- 根因：`delegate.ps1 -Cwd <路径>` 是**把该目录整份复制进 lab 再跑**；而手动 `git worktree add <lab>\proj` 时，产物在 `proj` 子目录。
- 规约：派单时**显式记录**"这次是 worktree 还是复制"，收单一律先 `git -C <lab> status` 和 `git -C <lab>\proj status` 各看一次；`MANIFEST.md` 是 cwd 全量差异，并行时不能归因到单个 run。

### 2.2 沙箱把验收工具也一起禁了
- 症状：`vite build` 报 `ensureServiceIsRunning EPERM` / esbuild 派生服务进程失败；`npx playwright test` 同样受限。
- 根因：Windows 沙箱限制命名管道与子进程派生。
- 规约：跑 build/e2e 前 `$env:TEMP=$env:TMP=<repo>\.tmp`；**派给 worker 的 `-Perm` 要与其实际动作匹配**（要装依赖/开浏览器 → full）。

### 2.3 验收 gate 本身不稳定（flaky e2e）
- 症状：`verify.ps1 -Stage all` 在父级合并后连续 2 次 `[FAIL] e2e exit=1`，单跑该用例却通过；错误是 `expect(locator).toHaveClass(/dragging/)` 收到 `"hot"`。
- 根因：瓶盖热区是**跟随 3D 投影的 DOM 元素，每帧在微动**。
  - `hover()` 会一直等"元素稳定"→ 一次"修复"直接把 e2e 从 flaky 变成永久超时（4 条全挂，`element is not stable` ×160）。
  - 用 `boundingBox()` 一次性取坐标 → 取到过期坐标，`pointerdown` 打空。
- 最终解法：`e2e/helpers.ts` 的 `dragCap` —— 取坐标 → `mouse.down()` → 等 60ms 校验 `classList.contains('dragging')` → 没进去就 `mouse.up()` 重取坐标重试（最多 4 次）。
- 规约：**对"每帧变化"的元素，禁止用 `hover()` 和一次性 boundingBox 做交互**；一律"按下后校验状态 + 重试"。

### 2.4 worker 越界改文件
- 症状：T10 被允许改 `ui/render/app`，实际还改了 `scripts/shoot.mjs`、新增 `scripts/perf.mjs`（它主动申报了）。
- 规约：工单必须有**"禁改清单"**（只写"只改 X"不够）；收单时 `git diff --stat` 对照清单，越界内容单独评审后再决定保留。

### 2.5 worker 用 `node_modules` 目录联接绕过 npm install
- 症状：T10 所在 lab 没有 `node_modules`，它建了 junction 指向另一个 lab 的 `node_modules`。
- 风险：源头 lab 被清理 → 该 lab 永久失效；`git status` 看不到（被 ignore）。
- 规约：worktree 基座**提前 `npm ci`**（或用 `node_modules` junction 前明确告知）；收单时检查 `Get-Item <lab>\proj\node_modules | Select-Object LinkType,Target`。

### 2.6 命令自杀：`pkill -f` 匹配到自己的命令行
- 症状：`[exit 143 (signal SIGTERM)]`，整条命令被杀。
- 根因：`pkill -f 'setup-android.sh'` / `pkill -f 'GradleWrapperMain'` 的模式出现在**执行它的那个 shell 的命令行里**，于是把自己也杀了。
- 规约：用 `pkill -f '[s]etup-android[.]sh'` 这类字符类写法，或按 PID 杀。

### 2.7 Windows → Linux 的构建产物细节
- `gradlew` 带 CRLF → `bash: ./gradlew: /bin/sh^M: bad interpreter`；解压后还需 `chmod +x`。
- Gradle 9 起**容错变严**：`settings.gradle` 里 include 的 `../node_modules/@capacitor/android/capacitor` 目录不存在就直接 `Configuring project ':capacitor-android' without an existing directory is not allowed`。
- SDK 平台目录名带小版本：`platforms;android-37.0` 装出来是 `android-37.0`，Gradle 认 `android-37` → 需要 `ln -s`。
- 规约：这些步骤写进脚本（`templates/android/build-android-ecs.sh`），别每次手敲。

### 2.8 主模型能力边界
- 父模型**不能读图**：`read_image` 报 "does not declare image input"。
- 规约：所有"看图判断"的任务（视觉评审、截图验收）必须派 Claude；父模型只读结构化结论（分数表、缺陷清单）。

## 3. 这次做得对的（照抄）

1. **先冻结契约再并行**：T1 把 `contract.ts`、`GameProps`、注册表定死，T2/T3 才敢并行，合并时零冲突。
2. **文件集严格不相交**：每单都写"可改/禁改"文件清单；T2(sim)/T3(render+ui)、T10(ui)/T12(sim) 均为不相交集合。
3. **父级合并后必须自己重跑 verify**：三次都在父级抓到问题（T10 的 e2e、T12 的半成品、T6 的对比度）。
4. **工单自带可执行验收命令 + "必须贴实际输出"**：逼 worker 跑真命令，而不是描述"应该没问题"。
5. **设计先行**：T6 出 13 屏 mockup + tokens + 3D 参数表，T10 落地时有明确靶子；评审也因此能给出"分屏打分"。
6. **评审换模型家族**：Codex 干活、Claude 挑刺，抓到了 P0（安全区未验、选中态像禁用、失败态"+68 却得 0"、平局高亮错边）——这些 Codex 自己报告里全是"无阻断"。

## 4. 建议改流水线本身（可自动化）

| 建议 | 解决什么 |
|---|---|
| `delegate.ps1` 输出里打印 **产物根目录**（`<lab>` vs `<lab>\proj`）与 `git status --porcelain` 摘要 | §2.1 |
| `delegate.ps1` 对 `-Agent claude -Perm read-only` 在 don't-ask 模式下直接拒绝并提示改用 `-Perm full` | §1.2 |
| 同一 lab 出现 `turn.failed` 时，自动建议"新建 lab 重派" | §1.1 |
| `wait-run.ps1` 退出时附上 `RESULT.md` 是否存在、`verify` 是否真跑过（从日志抓 `VERIFY OK`） | §2.3 / 自述不可信 |
| 派单前自动比对"可改清单"与 `git diff --stat`，越界就标红 | §2.4 |
| 提供 `build-android-ecs.sh` 这类"环境脚本"的标准位置 | §2.7 |

## 5. 数字

- run 总数 **19**（Codex 11 / Claude 8），一次交付可用 **15**，返工 4（T9 权限、T12 两次崩溃、T14 前的一次 e2e 误修）。
- 单 run 用时：短 23s（崩）～ 35min（T12 调参），中位约 12min。
- 父级合并+复验每次 1.5–4min（`verify.ps1 -Stage all` 含 e2e 约 35–60s）。
- 主线提交 8 个：`308b5f4` `69013af` `6b5e50f` `c1e9141` `87925d2` `927916e` `0bd63b6` `ec93295`。
