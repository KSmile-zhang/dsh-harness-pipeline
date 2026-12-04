$ErrorActionPreference = 'Stop'
$workspace = Split-Path -Parent $PSScriptRoot
$waitRun = Join-Path $workspace 'scripts\wait-run.ps1'
$root = Join-Path $workspace ('.wait-run verify-' + [guid]::NewGuid().ToString('N'))
$previousLabRoot = $env:DSH_LAB_ROOT
$pass = 0
$fail = 0
$warn = 'WARN 日志里没有验收通过标记，别把 worker 自述当验收'
$hint = 'HINT 同一 lab 崩溃过，重派请换新 lab'

function Check([string]$Name, [bool]$Ok) {
  if ($Ok) { Write-Output "PASS $Name"; $script:pass++ }
  else { Write-Output "FAIL $Name"; $script:fail++ }
}

function New-Lab([string]$Name, [hashtable]$Files) {
  $dir = Join-Path $root $Name
  $null = [IO.Directory]::CreateDirectory((Join-Path $dir 'runs'))
  foreach ($file in $Files.Keys) {
    [IO.File]::WriteAllText((Join-Path $dir $file), $Files[$file])
  }
  return $dir
}

function Invoke-WaitRun([hashtable]$Location) {
  $lines = @(& $waitRun @Location -Run sample -Timeout 0)
  $code = $LASTEXITCODE
  $summaryLines = @($lines | Where-Object { $_ -clike 'RESULT_JSON *' })
  if ($summaryLines.Count -ne 1 -or $lines[-1] -cne $summaryLines[0]) {
    throw ('预期最后一行是唯一的 RESULT_JSON，实际输出：' + ($lines -join ' | '))
  }
  [pscustomobject]@{
    Code = $code
    Lines = $lines
    Summary = $summaryLines[0].Substring('RESULT_JSON '.Length) | ConvertFrom-Json
  }
}

try {
  $env:DSH_LAB_ROOT = $root

  # Lab 模式固定 run，同时覆盖两种轮次标记与混合行。
  $lab = New-Lab '通过' @{
    'runs\sample.final.md' = '完成'
    'runs\sample.result.md' = '结果'
    'runs\sample.log' = @('[12:00:00] · system', '[12:00:01] 💬 消息', '[12:00:02] · system 💬', 'ALL CHECKS PASSED') -join "`n"
    'runs\newer.result.md' = ''
  }
  (Get-Item -LiteralPath (Join-Path $lab 'runs\newer.result.md')).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(1)
  $run = Invoke-WaitRun @{ Lab = '通过' }
  $final = Join-Path $lab 'runs\sample.final.md'
  Check '完成时先打印原路径且退出 0' ($run.Code -eq 0 -and $run.Lines[0] -ceq $final -and $run.Summary.final -ceq $final)
  Check 'JSON 包含指定五个字段' (($run.Summary.PSObject.Properties.Name -join ',') -ceq 'final,result,verify_ok,turn_failed,turns')
  Check 'Lab 模式检查当前 run 的非空结果' ($run.Summary.result -is [bool] -and $run.Summary.result)
  Check '日志中的 ALL CHECKS PASSED 表示验收通过' ($run.Summary.verify_ok -is [bool] -and $run.Summary.verify_ok)
  Check '普通完成没有失败标记，也不打印 WARN 或 HINT' ($run.Summary.turn_failed -is [bool] -and -not $run.Summary.turn_failed -and $run.Lines.Count -eq 2)
  Check '两种轮次标记混排时每行计一次' (($run.Summary.turns -is [int] -or $run.Summary.turns -is [long]) -and $run.Summary.turns -eq 3)

  $lab = New-Lab '待验收' @{
    'runs\sample.final.md' = '完成'
    'runs\sample.result.md' = ''
    'runs\other.result.md' = '最新结果'
    'runs\sample.log' = 'turnXfailed'
    'runs\other.log' = 'VERIFY_PASS turn.failed 💬'
  }
  (Get-Item -LiteralPath (Join-Path $lab 'runs\sample.result.md')).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-1)
  $run = Invoke-WaitRun @{ Path = $lab }
  Check 'Path 模式选最新结果并识别非空' ($run.Summary.result)
  Check '有结果但没有验收标记时打印 WARN' (-not $run.Summary.verify_ok -and $run.Lines -ccontains $warn)
  Check '只检查当前 run 日志且失败标记里的点按字面匹配' (-not $run.Summary.turn_failed -and $run.Summary.turns -eq 0 -and $run.Lines -cnotcontains $hint)

  $lab = New-Lab '已终止' @{
    'runs\sample.final.md' = '完成'
    'runs\sample.aborted.md' = '终止'
    'runs\sample.log' = "· turn.failed`n💬 失败前的消息"
  }
  $run = Invoke-WaitRun @{ Path = $lab }
  $aborted = Join-Path $lab 'runs\sample.aborted.md'
  Check '终止标记优先并保留退出 0' ($run.Code -eq 0 -and $run.Lines[0] -ceq $aborted -and $run.Summary.final -ceq $aborted)
  Check '没有结果时仍报告 turn.failed 并打印 HINT' (-not $run.Summary.result -and -not $run.Summary.verify_ok -and $run.Summary.turn_failed -and $run.Lines -ccontains $hint)
  Check '失败时仍统计轮次，缺少结果时没有 WARN' ($run.Summary.turns -eq 1 -and $run.Lines -cnotcontains $warn)

  $lab = New-Lab '报告验收' @{
    'runs\sample.final.md' = '完成'
    'runs\sample.result.md' = '结果'
    'RESULT.md' = 'VERIFY OK turn.failed 💬'
  }
  $run = Invoke-WaitRun @{ Path = $lab }
  Check '无日志时采用 RESULT.md 的 VERIFY OK' ($run.Summary.result -and $run.Summary.verify_ok -and $run.Lines -cnotcontains $warn)
  Check '报告中的失败和轮次标记不计入日志字段' (-not $run.Summary.turn_failed -and $run.Summary.turns -eq 0)

  $lab = New-Lab '超时' @{
    'runs\sample.result.md' = ''
    'runs\older.result.md' = '旧结果'
    'runs\sample.log' = 'VERIFY_PASS'
  }
  (Get-Item -LiteralPath (Join-Path $lab 'runs\older.result.md')).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-1)
  $run = Invoke-WaitRun @{ Path = $lab }
  Check '超时保留原消息和退出 3，final 为 null' ($run.Code -eq 3 -and $run.Lines[0] -ceq 'TIMEOUT sample' -and $null -eq $run.Summary.final)
  Check '最新结果为空时不回退到较旧文件' (-not $run.Summary.result)
  Check '超时摘要仍识别日志中的 VERIFY_PASS' ($run.Summary.verify_ok -and $run.Summary.turns -eq 0)
} finally {
  $env:DSH_LAB_ROOT = $previousLabRoot
  if (Test-Path -LiteralPath $root -PathType Container) {
    $resolved = (Resolve-Path -LiteralPath $root).ProviderPath
    if ($resolved -eq $root -and (Split-Path -Parent $resolved) -eq $workspace) {
      Remove-Item -LiteralPath $resolved -Recurse -Force
    }
  }
}

if ($fail) { Write-Output "VERIFY_FAIL ($fail failed)"; exit 1 }
Write-Output "VERIFY_PASS ($pass checks)"
exit 0
