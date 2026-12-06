# 父预置验收脚本：并行扇出 + 前端路由
# 用法: 在 skill\harness-pipeline 目录下执行 powershell -NoProfile -ExecutionPolicy Bypass -File tests\fanout-verify.ps1
$ErrorActionPreference = 'Continue'
# 工作目录应是 skill/harness-pipeline（沙箱只允许写 cwd 内）
$root = (Get-Location).Path
$scripts = Join-Path $root 'scripts'
if (-not (Test-Path (Join-Path $scripts 'delegate.ps1'))) {
  $cand = Join-Path (Split-Path -Parent $PSCommandPath) 'skill\harness-pipeline'
  if (Test-Path (Join-Path $cand 'scripts\delegate.ps1')) { $root = $cand; $scripts = Join-Path $cand 'scripts' }
}
$delegate = Join-Path $scripts 'delegate.ps1'
$fanout = Join-Path $scripts 'fanout.ps1'
$skill = Join-Path $root 'SKILL.md'

$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { Write-Output ("PASS  " + $name + $(if ($detail) { "  ($detail)" } else { '' })) }
  else { Write-Output ("FAIL  " + $name + $(if ($detail) { "  $detail" } else { '' })); $script:fail++ }
}
function Parse([string]$path) {
  $errs = $null
  [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errs) | Out-Null
  return , $errs
}

Write-Output '=== 1. 文件与语法 ==='
Check 'fanout.ps1 存在' (Test-Path $fanout)
Check 'delegate.ps1 存在' (Test-Path $delegate)
if (-not (Test-Path $fanout)) { Write-Output 'VERIFY_FAIL'; exit 1 }
$e1 = Parse $delegate
Check 'delegate.ps1 语法' ($e1.Count -eq 0) ($e1 | ForEach-Object { $_.Message } | Select-Object -First 2)
$e2 = Parse $fanout
Check 'fanout.ps1 语法' ($e2.Count -eq 0) ($e2 | ForEach-Object { $_.Message } | Select-Object -First 2)

Write-Output '=== 2. 关键实现点 ==='
$dText = Get-Content $delegate -Raw -Encoding UTF8
$fText = Get-Content $fanout -Raw -Encoding UTF8
Check 'delegate -Agent 接受 codex、claude、minimax、auto' ($dText -match "ValidateSet\('codex',\s*'claude',\s*'minimax',\s*'auto'\)")
Check 'delegate 有路由函数' ($dText -match 'function\s+Resolve-AgentRoute')
Check 'delegate 有 -DryRun' ($dText -match '\$DryRun')
Check 'fanout 有 -MaxParallel' ($fText -match '\$MaxParallel')
Check 'fanout 有 -DryRun' ($fText -match '\$DryRun')
Check 'fanout 解析 JSON' ($fText -match 'ConvertFrom-Json')
Check 'fanout 产出汇总文件' ($fText -match 'fanout-')
$sText = Get-Content $skill -Raw -Encoding UTF8
Check 'SKILL 写了并行扇出' ($sText -match 'fanout\.ps1')
Check 'SKILL 写了前端交给 MiniMax' ($sText -match '(?m)^## 前端 / 设计类任务派给 MiniMax（完整版）\r?$')

Write-Output '=== 3. 路由干跑（不联网、不派单）==='
$env:DSH_LAB_ROOT = Join-Path $root '.verify-lab'
Remove-Item $env:DSH_LAB_ROOT -Recurse -Force -ErrorAction SilentlyContinue
$frontOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $delegate `
  -Title '登录页重做' `
  -Task '把登录页的布局和样式重做：Tailwind 配色、响应式、动效，组件拆成三个。验收：本地起服务截图对比。' `
  -Agent auto -Lab 'v-front' -DryRun 2>&1
$frontOut | ForEach-Object { "    $_" }
Check '前端任务路由到 minimax' (($frontOut -join "`n") -match 'agent=minimax')

$backOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $delegate `
  -Title '修复并发写库' `
  -Task '修复 SQLite 并发写入偶发 database is locked：加 WAL、busy_timeout，补并发单测。验收：50 并发跑三次不报错。' `
  -Agent auto -Lab 'v-back' -DryRun 2>&1
$backOut | ForEach-Object { "    $_" }
Check '后端任务路由到 codex' (($backOut -join "`n") -match 'agent=codex')

$forceOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $delegate `
  -Title '强制 codex' -Task '把这段脚本改成 Python3。' -Agent codex -Lab 'v-force' -DryRun 2>&1
Check '显式指定 agent 不被改写' (($forceOut -join "`n") -match 'agent=codex')

Write-Output '=== 4. TASK 文件落盘与中文 ==='
$taskFile = Get-ChildItem (Join-Path $env:DSH_LAB_ROOT 'v-front') -Filter 'TASK-*.md' -ErrorAction SilentlyContinue | Select-Object -First 1
Check 'TASK 文件已生成' ([bool]$taskFile) $taskFile
if ($taskFile) {
  $raw = Get-Content $taskFile.FullName -Raw -Encoding UTF8
  Check 'TASK 中文没坏' ($raw -match '登录页') ''
  Check 'TASK 含验收段' ($raw -match '验收') ''
}

Write-Output '=== 5. 扇出干跑（3 个任务）==='
$jsonPath = Join-Path $root '.verify-tasks.json'
$tasks = @(
  @{ title = '接口加超时'; task = '给 requests 调用加 10s 超时和一次重试。验收：单测覆盖超时分支。'; agent = 'codex' },
  @{ title = '详情页样式'; task = '详情页的版式、字号、间距按设计稿重做，响应式两档。验收：截图对比。'; agent = 'auto' },
  @{ title = '补 README'; task = '给 scripts 目录补一份 README。验收：文件存在且含用法。'; agent = 'claude' }
) | ConvertTo-Json -Depth 5
[System.IO.File]::WriteAllText($jsonPath, $tasks, (New-Object System.Text.UTF8Encoding($false)))

$fanResult = & powershell -NoProfile -ExecutionPolicy Bypass -File $fanout -Tasks $jsonPath -LabPrefix 'v-fan' -DryRun 2>&1
$fanResult | ForEach-Object { "    $_" }
$fanText = $fanResult -join "`n"
Check '扇出计划数 = 3' ($fanText -match 'PLAN_TOTAL\s+3')
Check '扇出里前端任务给了 minimax' (($fanResult | Where-Object { $_ -match '详情页样式' }) -join '' -match 'agent=minimax')
Check '扇出里 codex 任务仍是 codex' (($fanResult | Where-Object { $_ -match '接口加超时' }) -join '' -match 'agent=codex')
$labs = Get-ChildItem $env:DSH_LAB_ROOT -Directory -Filter 'v-fan*' -ErrorAction SilentlyContinue
Check '扇出为每个任务建了 lab' ($labs.Count -ge 3) ("labs=" + $labs.Count)

Write-Output '=== 6. 坏输入要明确报错 ==='
[System.IO.File]::WriteAllText($jsonPath, '{ 这不是 json', (New-Object System.Text.UTF8Encoding($false)))
$bad = & powershell -NoProfile -ExecutionPolicy Bypass -File $fanout -Tasks $jsonPath -DryRun 2>&1
$badCode = $LASTEXITCODE
Check '坏 JSON 退出码非 0' ($badCode -ne 0) ("exit=" + $badCode)
Check '坏 JSON 有可读错误' (($bad -join "`n") -match 'JSON|解析')

Remove-Item $jsonPath -Force -ErrorAction SilentlyContinue
Remove-Item $env:DSH_LAB_ROOT -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item Env:\DSH_LAB_ROOT -ErrorAction SilentlyContinue

Write-Output ''
if ($fail -eq 0) { Write-Output 'VERIFY_PASS' ; exit 0 } else { Write-Output ("VERIFY_FAIL  失败项=" + $fail); exit 1 }
