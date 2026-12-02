# 流水线使用反馈（真实项目 · 2026-11-29）

本文记录这一次用 `harness-pipeline` skill 做 2.4 提速改造的全过程：派了什么、拿到什么、哪里坏了、下次该怎么改 skill。数据都来自看板记录与落盘文件，不是回忆。

## 一、这次要解决的问题

用户报告三个现象：

1. 26 分钟的长视频，生成流畅稿要两分多钟，而且进度“每三十几段才动一下”；
2. 转写本身也慢；
3. 下载已经快了，不用再改。

诊断结论（父做，未派单）：流畅稿按 3200 字串行切块，3 块 × 48–54 秒；转写是 20 秒定长分段的同步 ASR；校对每批 4 段、单线程。三者都能并行化。

## 二、派单与结果

| 工单 | run | agent / model | 权限 | 用时 | 结果 |
|---|---|---|---|---:|---|
| 流畅稿 3 块并行 | `codex-20261129072534-218k` | codex / gpt-6.2-astra | full | 567s | 完成，串行 116.76s → 50.55s |
| 校对批 8 + 2 路 + ASR 线程 | `codex-20261129072552-zjck` | codex / gpt-6.2-astra | full | 290s | 完成，24 批 → 12 批 |
| 修复评审阻断 | `codex-20261129074519-u9c5` | codex / gpt-6.2-astra | full | 389s | 完成，5 项全部落地 |
| 评审（第一次） | `claude-20261129073726-b28d` | claude / opus-5-5 | read-only | 42s | **空跑失败**，路径不可读 |
| 评审（第二次） | `claude-20261129074030-2xkk` | claude / sonnet-5-5 | read-only | 178s | 有条件通过，1 阻断 + 4 可跟进 |
| 模拟器修复 | `codex-20261129073353-9psq` | codex / gpt-6.2-astra | full | — | 写成 RESULT.md，run 被中断但产物有效 |

Codex 单次消耗（流畅稿那张单）：`in=1,435,446 / out=11,945 / cached=1,224,576`。Claude 评审约 $0.33。

## 三、有效的部分

1. **两个 lab 并行、文件不重叠**：流畅稿改 `Reading.java`/`ModelRequests.java`，转写改 `Job.java`/`Proof.java`/`Speech.java`，diff 文件集完全不相交，合并时零冲突。这是“并行分 lab + 工单里写死可改文件”的直接收益。
2. **`verify.ps1` 的 javac 兜底**：worker 在沙箱里跑不了 Gradle（缓存目录写不进去），父预置了一个只用 JDK17 + android.jar + AAR classes.jar + kotlin-stdlib + android-json.jar 的编译脚本，worker 每轮都能自查。三次派单里没有一次因为“编不过”返工。
3. **真实接口探针兜住了假通过**：worker 自己跑 `parallel_probe.py` 实测两份真实视频，报告里同时给串行/3 路/字数差。没有这层，只看单元测试会漏掉“terra 更快但把提问和回答合段”这种质量回归。
4. **评审分级真的能收敛**：1 条阻断（ASR 默认 6 线程无真机数据）+ 4 条可跟进，父按“阻断必修、可跟进挑低风险”派了修复单，一轮就关掉了。第 4 条（超时类失败不再重试）是评审发现的真问题：8 图请求体翻倍后，超时重试会把单批拖到最坏 480 秒。
5. **返工单必须带行号**：修复单直接把 `Speech.java:14,35-36`、`Reading.java:111`、`Proof.java:56` 写进 TASK，codex 一次改对，没有二次返工。

## 四、踩到的坑（按影响排序）

### 1. `-Lab` 目录必须先存在，否则静默失败

第一次派模拟器修复单时 lab 目录不存在，`delegate.ps1` 返回空错误、没有 run id。必须先 `New-Item -ItemType Directory`。**建议**：`delegate.ps1` 自己建目录，并明确报错。

### 2. 只读评审读不到 cwd 之外的路径

Claude 只读沙箱的策略是“只能读当前工作目录”。我在 prompt 里写了 `C:\dsh-lab\lab-final` 和 `<项目根>` 的绝对路径，两次读文件全被拒，评审直接空跑（42 秒白花，还拿不到结论）。**修法（已验证）**：父把 `candidate/`、`baseline/` 复制进评审 lab，prompt 里只写相对路径。**建议**：skill 里加 `-Stage <路径列表>` 参数，delegate 自动做这个复制。

### 3. 看板会截断最终答复

Claude 的完整结论（逐条验收 + 阻断改法）只能从 `~/.claude/projects/<cwd>/<session>.jsonl` 里取，看板 `summary` 只有前几百字。**建议**：skill 收尾时自动把完整 final 落在 `runs/<run>.final.md`（2.3 时提过一次，这次 Claude 那条仍然只有截断版）。

### 4. 并行 worker 会把“跨 lab 合并”的活留给父

两个 lab 各自 verify 通过，但合起来是否通过没人验。这次父手工 overlay 文件再跑一次 `verify.ps1` 才发现问题。**建议**：skill 增加一个 `merge` 步骤模板：列两份 lab 的改动文件 → 断言不相交 → 落到第三个 lab → 跑 verify。

### 5. 模拟器是长尾，且和流水线无关

真正的耗时黑洞不是模型，是 AVD：旧实例 `0xc0000005` 崩溃链，新 AVD 又踩到三个独立问题（默认用户目录 feature-flags 锁、临时镜像缺 `encryptionkey.img`、`netsimd` 拒绝访问）。codex 用了约 25 分钟定位。**建议**：skill 里附一份“已知可用 AVD + 启动脚本”模板（这次产出的 `speed-emulator/start-emulator.ps1` 已经可复用），并在验收阶梯里明确“端到端失败先怀疑设备，再怀疑代码”。

顺带一条经验：模拟器里 `ping` 不通不代表 TCP 不通，`nc <ip> 443` 才是判据。这次差点误判成“网络不通”。

### 6. 父的验收不能只看 worker 自述

flow 里 codex 说“verify 全过”，实际上第一次跑时它自己就发现 `progress.done(worker,0)` 多发了一条状态导致进度测试失败，自己修好了。父仍然在合并后重跑了三次完整验证。这部分成本必要，别省。

## 五、我作为 lead 的判断失误

1. **一开始自己跑基线**：ASR 基线、模型横评、视频元信息都是我自己用 Python 跑的。用户明确说了“不要一直自己做各种事”。这类批量测量应该直接派给 codex（perm full），父只读结论。
2. **评审派得太晚**：代码在 lab 里改完、父手工合并完才派评审。更省的做法是“两个 lab 各自出 RESULT 后立刻并行派两份评审”，评审和合并同时进行。
3. **模拟器开工太早**：E2E 设备不可用不等于不能推进，应该先让代码改造跑到“静态 + 探针”两级，再回头修设备。

## 六、建议的 skill 改动（按性价比排序）

1. `delegate.ps1`：`-Lab` 自动创建；失败时给非空错误。
2. `delegate.ps1`：新增 `-Stage`，自动把候选/基线复制进只读评审的 cwd。
3. 收尾统一落 `runs/<run>.final.md`（完整最终答复，不截断）。
4. 新增 `merge` 模板：改动文件集校验 → overlay → 第三 lab verify。
5. Android 模板补一份“可用 AVD + start-emulator.ps1”，避免每次重踩。
6. 工单模板里加一行“父预置的验证脚本路径”，避免 worker 去碰 Gradle。

## 七、改动回流（2026-11-29 实施，按上面六条逐条落地）

| 反馈条目 | 落地方式 | 自检结果 |
|---|---|---|
| 1. `-Lab` 要先存在否则静默失败 | Host 的 `dispatch` 改成自动 `mkdirSync(labRoot/lab, {recursive:true})`；`delegate.ps1` 也自己建目录。**空错误的真因一并修掉**：PowerShell 5.1 在非 2xx 时 `$_.ErrorDetails.Message` 是空的，现改为自己读响应流，错误变成 `派单失败：Host 拒绝（{"error":"缺少 text（任务正文不能为空）"}）` | 用不存在的 lab 派单成功，目录自动创建 |
| 2. 只读评审读不到 cwd 之外的路径 | 新增 `-Stage "candidate=C:\a;baseline=C:\b"`，派单前复制进 lab，prompt 只写相对路径 | Claude 在 `pipeline-selftest` 里用 `candidate/README.md` 读到文件，13s 返回正确答案（旧做法 42s 空跑） |
| 3. 看板会截断最终答复 | `runs/<run>.final.md` + `runs/<agent>-final.md` 双份落盘；`delegate.ps1 -WaitSeconds` 优先打印 final.md 全文 | 自检里直接打印出完整答复，不再是从日志摘的截断版 |
| 4. 并行 worker 把跨 lab 合并留给父 | 新增 `scripts\merge-labs.ps1`：读各 lab 的 `MANIFEST.md` → 断言文件集不相交（相交 `exit 2` 并列出冲突）→ overlay 到第三个 lab → 跑 `-Verify`，非 0 报 `MERGE_FAIL` | 用真实 `lab-a` + `lab-b` 实测：判定不相交，合入 8 个文件，`verify.ps1` 输出 `ALL CHECKS PASSED` / `MERGE_OK` |
| 5. 模拟器是长尾 | 新增 `templates\android\start-emulator.ps1` + `emulator-README.md`：固化 AVD_HOME / SDK_ROOT / EMULATOR_HOME / USER_HOME / TEMP / LOCALAPPDATA 重定向、完整 system-image（含 `encryptionkey.img`）、`-feature -WiFiPacketStream,-BluetoothEmulation`、固定 `-port 5576`；写入"端到端失败先怀疑设备""`ping` 不通不代表 TCP 不通，用 `nc <ip> 443`""模拟器耗时不等于产品结论" | 脚本对缺失路径会明确报错，不再静默 |
| 6. 工单模板加"父预置的验证脚本路径" | `dispatch` 新增 `verify` 字段（`delegate.ps1 -Verify`），自动写进 TASK 的「边界」和「验收」，并注明"禁止修改它本身"；只读档位把"贴进 RESULT.md"改成"贴进最终答复" | 生成出的 TASK-03.md 里可见该行 |

另外补的：

- `merge-labs.ps1` 把 `runs/`、`MANIFEST*`、`RESULT*.md`、`TASK*.md` 视为流水线自产文件，排除在冲突判定与合并之外（否则两个 lab 各写各的 RESULT.md 会误判成冲突）。
- 模型名支持短写：传 `sonnet-5-5` 自动补成 `claude-sonnet-5-5`（自检时踩过一次"模型不存在"的空跑）。
- `SKILL.md` 与 `~/.dsh/AGENTS.md` 按"核心工作全部由 GPT 做、DS 只派单统筹验收"重写，并新增一张"必须派出去 vs 留给自己"的分流表与四条真实失误反例。
- 新增 `templates\TASK-template.md`（含行号、禁止项、四段验收）与 `templates\REVIEW-prompt.md`（含"只读沙箱只能读 cwd"的硬约束）。

一句话：**反馈里的六条全部落地，其中 1、2、4 都做了实测复验**，不是"改了就算"。
