## TASK-01 并行扇出与前端路由

### 改了什么

`delegate.ps1` 默认按标题、正文和目标选 worker，显式指定优先。干跑在 lab 写 UTF-8 TASK 并输出决策。`fanout.ps1` 逐项校验，按并发上限派单，从 delegate 的输出读取 run id，读取完成或中止文件，在 lab 根目录的 runs 文件夹生成汇总。两个脚本均已核对 UTF-8 BOM。`SKILL.md` 包含三任务示例、并发设置和合并步骤。

### 为什么

单任务与批量任务共用路由判断。并发名额按运行中的 run 计数，只有完成或中止才释放；每项使用独立 lab 保存工单、日志和结论。

### 怎么自测

在发布目录运行指定命令，退出码 1。原始完整输出如下。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1
```

```text
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:75 char:42
+   Check 'TASK 涓枃娌″潖' ($raw -match '鐧诲綍椤?) ''
+                                          ~
Unexpected token ')' in expression or statement.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:77 char:1
+ }
+ ~
Unexpected token '}' in expression or statement.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:82 char:33
+   @{ title = '鎺ュ彛鍔犺秴鏃?; task = '缁?requests 璋冪敤鍔?10s 瓒呮椂鍜屼竴娆￠噸璇曘€傞獙鏀讹細 ...
+                                 ~~~~~~~~~~
Unexpected token '缁?requests' in expression or statement.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:82 char:33
+   @{ title = '鎺ュ彛鍔犺秴鏃?; task = '缁?requests 璋冪敤鍔?10s 瓒呮椂鍜屼竴娆￠噸璇曘€傞獙鏀讹細 ...
+                                 ~
The hash literal was incomplete.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:82 char:102
+ ... requests 璋冪敤鍔?10s 瓒呮椂鍜屼竴娆￠噸璇曘€傞獙鏀讹細鍗曟祴瑕嗙洊瓒呮椂鍒嗘敮銆?; agent = 'codex' },
+                                                                        ~
Missing closing ')' in subexpression.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:82 char:102
+ ... requests 璋冪敤鍔?10s 瓒呮椂鍜屼竴娆￠噸璇曘€傞獙鏀讹細鍗曟祴瑕嗙洊瓒呮椂鍒嗘敮銆?; agent = 'codex' },
+                                                                        ~
Unexpected token '}' in expression or statement.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:83 char:33
+ ... 寮?; task = '璇︽儏椤电殑鐗堝紡銆佸瓧鍙枫€侀棿璺濇寜璁捐绋块噸鍋氾紝鍝嶅簲寮忎袱妗ｃ€傞獙鏀讹細鎴浘瀵规瘮銆?; agen ...
+                 ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
Unexpected token '璇︽儏椤电殑鐗堝紡銆佸瓧鍙枫€侀棿璺濇寜璁捐绋块噸鍋氾紝鍝嶅簲寮忎袱妗ｃ€傞獙鏀讹細鎴浘瀵规瘮銆?' in expression or statement.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:83 char:33
+   @{ title = '璇︽儏椤垫牱寮?; task = '璇︽儏椤电殑鐗堝紡銆佸瓧鍙枫€侀棿璺濇寜璁捐绋块噸鍋氾紝鍝嶅簲寮忎袱妗ｃ ...
+                                 ~
The hash literal was incomplete.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:83 char:101
+ ... ︽儏椤电殑鐗堝紡銆佸瓧鍙枫€侀棿璺濇寜璁捐绋块噸鍋氾紝鍝嶅簲寮忎袱妗ｃ€傞獙鏀讹細鎴浘瀵规瘮銆?; agent = 'auto' },
+                                                                        ~
Unexpected token '}' in expression or statement.
At C:\deepseek\publish\dsh-harness-pipeline\.fanout-verify.ps1:84 char:89
+ ... k = '缁?scripts 鐩綍琛ヤ竴浠?README銆傞獙鏀讹細鏂囦欢瀛樺湪涓斿惈鐢ㄦ硶銆?; agent = 'claude' }
+                                                                 ~~~~~~~~~
Unexpected token 'claude' }
) | ConvertTo-Json -Depth 5
[System.IO.File]::WriteAllText($jsonPath, $tasks, (New-Object System.Text.UTF8Encoding($false)))
$fanOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $fanout -Tasks $jsonPath -LabPrefix 'v-fan' -DryRun 2>&
1
$fanOut | ForEach-Object { "    $_" }
$fanText = $fanOut -join "`n"
Check '鎵囧嚭璁″垝鏁?=' in expression or statement.
Not all parse errors were reported.  Correct the reported errors and try again.
    + CategoryInfo          : ParserError: (:) [], ParentContainsErrorRecordException
    + FullyQualifiedErrorId : UnexpectedToken
```

将同一验收脚本的文本以 UTF-8 BOM 写入临时副本，在相同 cwd 下由 PowerShell 5.1 执行。退出码 1，24 项 PASS，1 项 FAIL，完整输出如下。

```text
=== 1. 文件与语法 ===
PASS  fanout.ps1 存在
PASS  delegate.ps1 存在
PASS  delegate.ps1 语法
PASS  fanout.ps1 语法
=== 2. 关键实现点 ===
PASS  delegate -Agent 接受 auto
PASS  delegate 有路由函数
PASS  delegate 有 -DryRun
PASS  fanout 有 -MaxParallel
PASS  fanout 有 -DryRun
PASS  fanout 解析 JSON
PASS  fanout 产出汇总文件
PASS  SKILL 写了并行扇出
PASS  SKILL 写了前端交给 Claude
=== 3. 路由干跑（不联网、不派单）===
    lab created : C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-front
    DRYRUN agent=claude model=auto perm=workspace lab=C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-front task=C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-front\TASK-90dad86d0c7e4a808d56dfa87205b09b.md
    route: 前端/设计类交给 Claude
PASS  前端任务路由到 claude
    lab created : C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-back
    DRYRUN agent=codex model=auto perm=workspace lab=C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-back task=C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-back\TASK-6c3a9fff9743406f89651816dfe849f6.md
    route: 执行类默认 Codex
PASS  后端任务路由到 codex
PASS  显式指定 agent 不被改写
=== 4. TASK 文件落盘与中文 ===
PASS  TASK 文件已生成  (TASK-90dad86d0c7e4a808d56dfa87205b09b.md)
PASS  TASK 中文没坏
PASS  TASK 含验收段
=== 5. 扇出干跑（3 个任务）===
    PLAN 1 agent=codex lab=C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-fan-01-接口加超时 title=接口加超时
    PLAN 2 agent=claude lab=C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-fan-02-详情页样式 title=详情页样式
    PLAN 3 agent=claude lab=C:\deepseek\publish\dsh-harness-pipeline\skill\harness-pipeline\.verify-lab\v-fan-03-补-README title=补 README
    PLAN_TOTAL 3
PASS  扇出计划数 = 3
PASS  扇出里前端任务给了 claude
PASS  扇出里 codex 任务仍是 codex
PASS  扇出为每个任务建了 lab  (labs=3)
=== 6. 坏输入要明确报错 ===
PASS  坏 JSON 退出码非 0  (exit=-196608)
FAIL  坏 JSON 有可读错误

VERIFY_FAIL  失败项=1
```

独立离线测试使用进程内模拟派单响应与真实 lab 结论文件。三个任务在并发上限 2 时实测峰值 2，全部完成后返回 0。上限 1 时等待超时返回 3，剩余两项未派单。单项包装对象干跑成功。独立传入坏 JSON，退出码 1，输出含「JSON 任务清单解析失败」。全程未发 HTTP。

### 阻断

1. 父脚本是无 BOM 的 UTF-8。本机 Windows PowerShell 5.1 通过 `-File` 加载时按 ANSI 解码，语法检查失败。
2. 父脚本的 `$fanout`（脚本路径）和 `$fanOut`（输出）在 PowerShell 中是同一变量。计划输出覆盖了路径，坏 JSON 检查实际将第一条 PLAN 行传给 `powershell -File`，子进程退出 -196608。父脚本维护者需区分这两个变量并处理编码，才能用指定命令完成验收。

### 可跟进

父脚本修复后重跑原命令；真实看板可用时运行同一份混合清单复验。

### 遗留风险

本次按离线要求使用模拟派单验证调度。真实 Host 对不同模型及权限设置的处理，以及 worker 实际写入完成标记的时序，尚未做联网集成验证。
