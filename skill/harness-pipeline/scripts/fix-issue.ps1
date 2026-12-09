param(
  [Parameter(Mandatory = $true, ParameterSetName = 'Explicit')][ValidateRange(1, 2147483647)][int]$Issue,
  [Parameter(Mandatory = $true, ParameterSetName = 'Auto')][switch]$Auto,
  [string]$Repo = 'KSmile-zhang/dsh-harness-pipeline',
  [string]$Perm = 'full',
  [string]$Model = 'auto',
  [string]$RequireLabel = '',
  [switch]$DryRun,
  [switch]$Force,
  [switch]$NoPush,
  [ValidateRange(1, 2147483647)][int]$Timeout = 1800
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'gh-lib.ps1')

function Invoke-GhChecked {
  param([string]$Step, [string[]]$Arguments)

  $out, $code = Invoke-Gh -Arguments $Arguments
  if ($code -ne 0) {
    throw "$Step (exit $code) $out"
  }
  return $out
}

function Remove-NeedsHumanLabel {
  $json = Invoke-GhChecked '读取关闭前的 issue 标签失败' @('issue', 'view', $Issue, '--repo', $Repo, '--json', 'labels')
  $currentIssue = ConvertFrom-Json -InputObject $json
  if ('needs-human' -in $currentIssue.labels.name) {
    Invoke-GhChecked '移除 needs-human 标签失败' @('issue', 'edit', $Issue, '--repo', $Repo, '--remove-label', 'needs-human') | Out-Null
  }
}

function Test-DelegateStatus {
  param([string]$StatusLine)

  return $StatusLine -match '^\s*status\s*:\s*done\s+exit=(?:0)?\s*$'
}

function Write-PartialFeedback([string]$Sha) {
  if ($null -eq $remaining) {
    Invoke-GhChecked '添加 needs-human 标签失败' @('issue', 'edit', $Issue, '--repo', $Repo, '--add-label', 'needs-human') | Out-Null
    $left = '最终结果缺少合法 PROGRESS 剩余条数，issue 保持 open，需人工确认。'
    $count = 'unknown'
  } else {
    $left = "本轮只落地了一条，issue 保持 open；预计还剩 $remaining 条，下一轮继续。如果某条你认为不该做或做不了，直接在那条下面回一句话，父级会跳过。"
    $count = $remaining
  }
  Invoke-GhChecked '发送进度评论失败' @('issue', 'comment', $Issue, '--repo', $Repo, '--body', $left) | Out-Null
  Write-Output "PARTIAL #$Issue $Sha 剩余=$count"
}

function Invoke-RepoGit {
  param([string[]]$Arguments)

  $ErrorActionPreference = 'Continue'
  $PSNativeCommandUseErrorActionPreference = $false
  $global:LASTEXITCODE = 1
  $out = & git -C $repoPath @Arguments 2>&1
  $code = $global:LASTEXITCODE
  if ($code -ne 0) {
    throw "git $($Arguments[0]) (exit $code) $($out -join ' ')"
  }
  return ($out | Where-Object { $_ -is [string] })
}

function Select-NextIssue {
  # 默认口径：任何 open issue 都是待修工单；只跳过 needs-human（避免死循环）与显式要求之外的标签。
  $json = Invoke-GhChecked '列出 issue 失败' @('issue', 'list', '--repo', $Repo, '--state', 'open',
    '--json', 'number,title,labels', '--limit', '50')
  $items = @(ConvertFrom-Json -InputObject $json)
  $candidates = @($items | Where-Object {
      $names = @($_.labels | ForEach-Object { $_.name })
      if (-not $Force -and ('needs-human' -in $names)) { return $false }
      if ($RequireLabel -and ($RequireLabel -notin $names)) { return $false }
      return $true
    } | Sort-Object number)
  return $candidates | Select-Object -First 1
}

$repoPath = 'C:\deepseek\publish\dsh-harness-pipeline'
$failureCode = 1
try {
  if ($Auto) {
    $pick = Select-NextIssue
    if (-not $pick) {
      Write-Output 'NO_ISSUE 没有可处理的 open issue'
      exit 0
    }
    $Issue = [int]$pick.number
    Write-Output "PICK #$Issue $($pick.title)"
  }

  $json = Invoke-GhChecked '读取 issue 失败' @('issue', 'view', $Issue, '--repo', $Repo, '--json', 'number,title,body,state,labels,url')
  $issueData = ConvertFrom-Json -InputObject $json
  $labels = @($issueData.labels | ForEach-Object { $_.name })

  if ([string]$issueData.state -eq 'CLOSED') {
    Write-Output "SKIP #$Issue 该 issue 已关闭"
    exit 2
  }
  if (-not $Force -and ('needs-human' -cin $labels)) {
    Write-Output "SKIP #$Issue 已标记 needs-human（加 -Force 可强行重试）"
    exit 2
  }
  if ($RequireLabel -and ($RequireLabel -cnotin $labels)) {
    Write-Output "SKIP #$Issue 缺少 $RequireLabel 标签"
    exit 2
  }

  $labName = "issue-$Issue"
  $labRoot = if ($env:DSH_LAB_ROOT) { $env:DSH_LAB_ROOT } else { 'C:\deepseek\.dsh\lab' }
  $labPath = Join-Path $labRoot $labName
  $taskPath = Join-Path $labPath 'TASK-01.md'
  $title = $issueData.title
  if ($DryRun) {
    Write-Output "DRYRUN issue=#$Issue title=$title"
    Write-Output "DRYRUN lab=$labPath"
    Write-Output "DRYRUN task=$taskPath"
    exit 0
  }

  $body = [string]$issueData.body
  # 反馈类 issue（多节建议）不能当"一次做完"的工单：只挑最小可落地的一条。
  $isFeedback = ($labels -ccontains 'feedback') -or ($body -match '(?m)^#{1,6}\s*(建议|改进|痛点)')
  $goalDetail = $body -split '\r?\n' | Where-Object { $_ -match '^\s*[^#\s`]' } | Select-Object -First 1
  $boundary = if ($isFeedback) {
    @'
这是反馈类 issue（一份建议清单），**不要试图一次全部实现**：
- 只挑其中「最具体、最小、能在本仓库直接落地」的一条来改；
- 在最终结果的「## 验收结果」里写明你实现的是哪一条；
- 其余建议不实现、不改文件；若没有一条能明确落地，什么都不要改并说明原因（父级会按"无需改动"处理）。
- 不允许修改 `scripts\gh-lib.ps1` 与 `tests\` 里的既有断言，除非该条建议本身就在说它们。
'@
  } else {
    @'
只修改 issue 明确指出的文件；issue 没说清就停下来说明，不要猜。
- 禁止修改 `scripts\gh-lib.ps1` 与 `tests\` 里的既有断言，除非 issue 本身就在说它们。
'@
  }
  $task = @"
## 目标

修复 #$Issue $title
$goalDetail

## 边界

$boundary

## 验收

先运行 tests\ 下的全部测试，再运行 issue 中列出的复现命令。
在最终结果的「## 验收结果」一节写明执行的命令、结果和阻断项。遇到阻断时停止并报告。

在最终结果的**最后一行**写：`PROGRESS 已完成=<本次落地条数> 剩余=<本文档里仍然值得做但本次没做的条数>`。
剩余 > 0 时父级会让 issue 保持 open 并在下一轮继续，所以你不需要一次做完；剩余 = 0 才会关单。

## 原 issue

#$Issue $title
$($issueData.url)

$body
"@

  $resultPath = Join-Path $labPath 'runs\codex-final.md'
  $previousWriteTime = (Get-Item -LiteralPath $resultPath -ErrorAction SilentlyContinue).LastWriteTimeUtc
  New-Item -ItemType Directory -Path $labPath -Force | Out-Null
  $absoluteTaskPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($taskPath)
  [IO.File]::WriteAllText($absoluteTaskPath, $task, [Text.UTF8Encoding]::new($true))

  $delegatePath = Join-Path $PSScriptRoot 'delegate.ps1'
  $global:LASTEXITCODE = 0
  $delegateOutput = @(& $delegatePath -Lab $labName -Title "issue #$Issue $title" -Task $task `
    -Agent codex -Perm $Perm -Model $Model -WaitSeconds $Timeout -Cwd $repoPath)
  if ($global:LASTEXITCODE -ne 0) {
    $failureCode = $global:LASTEXITCODE
    throw "delegate.ps1 失败 (exit $failureCode)"
  }

  # 基准 delegate 通过输出报告 worker 状态，超时也会正常返回。
  $statusLine = $delegateOutput | Where-Object { $_ -match '^\s*status\s*:' } | Select-Object -First 1
  if (-not $statusLine -and ($delegateOutput -like 'TIMEOUT:*')) {
    throw "delegate.ps1 等待 worker 超时 (${Timeout}s)"
  }
  if (-not (Test-DelegateStatus $statusLine)) {
    throw "delegate.ps1 报告 worker 失败。$statusLine"
  }
  if ($statusLine -match 'exit=\s*$') {
    Write-Output 'WARN 未捕获退出码，改为按结果文件与测试判定'
  }

  # delegate 在日志出现 ✅ 时就返回，runner 还要再花约 10s 才写完 final/result 侧车文件。
  $deadline = (Get-Date).AddSeconds(90)
  while ($true) {
    $candidate = Get-Item -LiteralPath $resultPath -ErrorAction SilentlyContinue
    if ($candidate -and (-not $previousWriteTime -or $candidate.LastWriteTimeUtc -gt $previousWriteTime)) { break }
    if ((Get-Date) -ge $deadline) { break }
    Start-Sleep -Seconds 2
  }

  $resultItem = Get-Item -LiteralPath $resultPath -ErrorAction SilentlyContinue
  if (-not $resultItem -or ($previousWriteTime -and $previousWriteTime -ge $resultItem.LastWriteTimeUtc)) {
    $finalLine = $delegateOutput | Where-Object { $_ -match '^final\s+:\s+' } | Select-Object -First 1
    $reportedPath = $finalLine -replace '^final\s+:\s+', ''
    if (-not $statusLine -or -not $reportedPath -or $reportedPath -ieq $resultPath -or
        -not (Test-Path -LiteralPath $reportedPath -PathType Leaf)) {
      throw "delegate.ps1 未生成本次结果文件 $resultPath"
    }
    New-Item -ItemType Directory -Path (Split-Path -Parent $resultPath) -Force | Out-Null
    Copy-Item -LiteralPath $reportedPath -Destination $resultPath -Force
  }
  $result = ([string](Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8)).Trim()
  if (-not $result -and -not $isFeedback) {
    throw "结果文件为空 $resultPath"
  }
  Write-Output "RESULT_FILE $resultPath"

  Push-Location -LiteralPath $repoPath
  try {
    $testsRoot = if (Test-Path -LiteralPath (Join-Path $repoPath 'skill\harness-pipeline\tests')) {
      Join-Path $repoPath 'skill\harness-pipeline\tests'
    } elseif (Test-Path -LiteralPath (Join-Path $repoPath 'tests')) {
      Join-Path $repoPath 'tests'
    } else {
      throw '没有找到验收脚本目录（skill\harness-pipeline\tests 或 tests）'
    }
    $suites = @(Get-ChildItem -LiteralPath $testsRoot -Filter '*-verify.ps1' -File -Recurse | Sort-Object FullName)
    if ($suites.Count -eq 0) { throw '没有找到验收脚本 tests\*-verify.ps1' }
    # 各测试脚本按「技能根目录」为 cwd 找文件（相对路径），必须切过去跑。
    $suiteCwd = Split-Path -Parent $testsRoot
    foreach ($suite in $suites) {
      Push-Location -LiteralPath $suiteCwd
      try {
        & powershell -NoProfile -ExecutionPolicy Bypass -File $suite.FullName
        $suiteExit = $LASTEXITCODE
      } finally {
        Pop-Location
      }
      if ($suiteExit -ne 0) {
        throw "验收失败 $($suite.FullName) (exit $suiteExit)"
      }
    }
  } finally {
    Pop-Location
  }
  Write-Output "VERIFY_GATE $($suites.Count) 套全绿"
  $remaining = $null
  if ($isFeedback -and $result -cmatch '(?m)^[ \t]*PROGRESS[ \t]+(?:[^\r\n]*?[ \t]+)?剩余[ \t]*=[ \t]*([0-9]+)\z') {
    $parsed = 0
    if ([int]::TryParse($Matches[1], [ref]$parsed)) { $remaining = $parsed }
  }
  $partial = $isFeedback -and ($null -eq $remaining -or $remaining -gt 0)
  $changes = @(Invoke-RepoGit @('status', '--porcelain', '--untracked-files=all'))
  if ($changes.Count -eq 0) {
    # 验收已全绿但代码没变：说明该问题在当前代码里已经不存在，按「已修复」处理。
    $noopBody = "已确认：当前代码里该问题不存在，$($suites.Count) 套验收脚本全绿，本次无需改动。"
    if ($partial) { $noopBody = "本轮无代码改动，$($suites.Count) 套验收脚本全绿。" }
    Invoke-GhChecked '发送无改动评论失败' @('issue', 'comment', $Issue, '--repo', $Repo, '--body', $noopBody) | Out-Null
    if ($partial) {
      Write-PartialFeedback ((Invoke-RepoGit @('rev-parse', 'HEAD')).Trim())
      exit 0
    }
    Remove-NeedsHumanLabel
    try { Invoke-GhChecked '关闭 issue 失败' @('issue', 'close', $Issue, '--repo', $Repo) | Out-Null } catch { Write-Warning $_.Exception.Message }
    Write-Output "NOOP #$Issue 已存在实现"
    exit 0
  }
  if ($NoPush) {
    Write-Output "LOCAL_PATCH $($changes.Count) 个文件"
    exit 0
  }

  Invoke-RepoGit @('add', '-A') | Out-Null
  Invoke-RepoGit @('commit', '-m', "fix(issue #${Issue}): $title") | Out-Null
  $sha = (Invoke-RepoGit @('rev-parse', 'HEAD')).Trim()

  # git 的 -c 全局选项必须放在 push 前面。
  $pushArgs = @('-c', 'http.postBuffer=524288000', '-c', 'http.version=HTTP/1.1', 'push', '--no-thin')
  for ($attempt = 0; $attempt -le 3; $attempt++) {
    try {
      Invoke-RepoGit $pushArgs | Out-Null
      break
    } catch {
      if ($attempt -eq 3) { throw "git push 重试 3 次后仍失败。$($_.Exception.Message)" }
    }
  }

  $summary = $result
  if ($result -match '(?ms)^#{2,6}[ \t]+验收结果[ \t]*\r?\n(.+?)(?=^#{1,6}[ \t]|\z)') {
    $summary = $Matches[1].Trim()
  }
  if ($summary.Length -gt 1800) { $summary = $summary.Substring(0, 1800) + '…' }

  $comment = "已修：$sha`n`n验收摘要`n`n$summary"
  Invoke-GhChecked '发送修复评论失败' @('issue', 'comment', $Issue, '--repo', $Repo, '--body', $comment) | Out-Null
  if ($partial) {
    Write-PartialFeedback $sha
    exit 0
  }
  Remove-NeedsHumanLabel
  Invoke-GhChecked '关闭 issue 失败' @('issue', 'close', $Issue, '--repo', $Repo) | Out-Null
  Write-Output "FIXED #$Issue $sha"
  exit 0
} catch {
  $reason = (($_.Exception.Message -replace '\s+', ' ').Trim())
  if ($reason.Length -gt 1800) { $reason = $reason.Substring(0, 1800) + '…' }
  foreach ($report in @(
    @{ Step = '发送阻断评论失败'; Arguments = @('issue', 'comment', $Issue, '--repo', $Repo, '--body', "阻断：$reason") },
    @{ Step = '添加 needs-human 标签失败'; Arguments = @('issue', 'edit', $Issue, '--repo', $Repo, '--add-label', 'needs-human') }
  )) {
    try {
      Invoke-GhChecked @report | Out-Null
    } catch {
      Write-Warning $_.Exception.Message
    }
  }
  Write-Output "BLOCKED #$Issue $reason"
  exit $failureCode
}
