param(
  [Parameter(Mandatory = $true)][ValidateRange(1, 2147483647)][int]$Issue,
  [string]$Repo = 'KSmile-zhang/dsh-harness-pipeline',
  [string]$Perm = 'full',
  [string]$Model = 'auto',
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

$repoPath = 'C:\deepseek\publish\dsh-harness-pipeline'
$failureCode = 1
try {
  $json = Invoke-GhChecked '读取 issue 失败' @('issue', 'view', $Issue, '--repo', $Repo, '--json', 'number,title,body,labels,url')
  $issueData = ConvertFrom-Json -InputObject $json
  $labels = @($issueData.labels | ForEach-Object { $_.name })
  if (-not $Force -and 'auto-fix' -cnotin $labels) {
    Write-Output "SKIP #$Issue 缺少 auto-fix 标签"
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
  $goalDetail = $body -split '\r?\n' | Where-Object { $_ -match '^\s*[^#\s`]' } | Select-Object -First 1
  $task = @"
## 目标

修复 #$Issue $title
$goalDetail

## 边界

只修改 issue 明确指出的文件。禁止修改 scripts\gh-lib.ps1 与 tests\。
原 issue 作为问题描述使用。本任务的边界和验收要求优先。

## 验收

先运行 tests\ 下的全部测试，再运行 issue 中列出的复现命令。
在最终结果的「## 验收结果」一节写明执行的命令、结果和阻断项。遇到阻断时停止并报告。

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
  $result = (Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8).Trim()
  if (-not $result) {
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
  $changes = @(Invoke-RepoGit @('status', '--porcelain', '--untracked-files=all'))
  if ($changes.Count -eq 0) {
    # 验收已全绿但代码没变：说明该问题在当前代码里已经不存在，按「已修复」处理。
    $noopBody = "已确认：当前代码里该问题不存在，$($suites.Count) 套验收脚本全绿，本次无需改动。"
    Invoke-GhChecked '发送无改动评论失败' @('issue', 'comment', $Issue, '--repo', $Repo, '--body', $noopBody) | Out-Null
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
