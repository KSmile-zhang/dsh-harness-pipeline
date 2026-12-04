[CmdletBinding(DefaultParameterSetName = 'Lab')]
param(
  [Parameter(Mandatory, ParameterSetName = 'Lab')][string]$Lab,
  [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
  [Parameter(Mandatory)][string]$Run,
  [ValidateRange(0, 2147483647)][int]$Timeout = 1800,
  [ValidateRange(1, 2147483647)][int]$Interval = 2
)

$byPath = $PSCmdlet.ParameterSetName -eq 'Path'
$labDir = if ($byPath) {
  $Path
} else {
  $labRoot = if ($env:DSH_LAB_ROOT) { $env:DSH_LAB_ROOT } else { Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
  Join-Path $labRoot $Lab
}

function Write-RunSummary($Final, $RunsDir) {
  $summary = [ordered]@{ final = $Final; result = $false; verify_ok = $false; turn_failed = $false; turns = 0 }
  if ($RunsDir) {
    $verifyPattern = 'ALL CHECKS PASSED|VERIFY OK|VERIFY_PASS'
    $failedPattern = 'turn\.failed'
    $turnPattern = '· system|💬'
    $log = Join-Path $RunsDir "$Run.log"

    # 逐行检查当前 run 的日志，每行最多计一个轮次。
    Select-String -LiteralPath $log -Encoding UTF8 -Pattern "$verifyPattern|$failedPattern|$turnPattern" -ErrorAction SilentlyContinue |
      ForEach-Object {
        if ($_.Line -match $verifyPattern) { $summary.verify_ok = $true }
        if ($_.Line -match $failedPattern) { $summary.turn_failed = $true }
        if ($_.Line -match $turnPattern) { $summary.turns++ }
      }
    if (-not $summary.verify_ok) {
      $report = Join-Path $labDir 'RESULT.md'
      $summary.verify_ok = [bool](Select-String -LiteralPath $report -Encoding UTF8 -Pattern $verifyPattern -Quiet -ErrorAction SilentlyContinue)
    }

    # 路径模式使用该 lab 的最新结果，Lab 模式只检查指定 run。
    $resultFile = if ($byPath) {
      Get-ChildItem -LiteralPath $RunsDir -Filter '*.result.md' -File -Force -ErrorAction SilentlyContinue |
        Sort-Object -Property LastWriteTimeUtc, Name -Descending | Select-Object -First 1
    } else {
      Get-Item -LiteralPath (Join-Path $RunsDir "$Run.result.md") -Force -ErrorAction SilentlyContinue
    }
    $summary.result = ($resultFile -is [IO.FileInfo] -and $resultFile.Length -gt 0)
  }

  if ($summary.result -and -not $summary.verify_ok) {
    Write-Output 'WARN 日志里没有验收通过标记，别把 worker 自述当验收'
  }
  if ($summary.turn_failed) {
    Write-Output 'HINT 同一 lab 崩溃过，重派请换新 lab'
  }
  Write-Output ('RESULT_JSON ' + (ConvertTo-Json -InputObject $summary -Compress))
}

if (-not (Test-Path -LiteralPath $labDir -PathType Container)) {
  [Console]::Error.WriteLine("lab 目录不存在：$labDir")
  Write-RunSummary $null $null
  exit 2
}
$runsDir = Join-Path (Resolve-Path -LiteralPath $labDir).ProviderPath 'runs'
$markers = @((Join-Path $runsDir "$Run.aborted.md"), (Join-Path $runsDir "$Run.final.md"))
$timer = [Diagnostics.Stopwatch]::StartNew()
while ($true) {
  foreach ($marker in $markers) {
    if (Test-Path -LiteralPath $marker -PathType Leaf) {
      Write-Output $marker
      Write-RunSummary $marker $runsDir
      exit 0
    }
  }
  $remaining = $Timeout * 1000L - $timer.ElapsedMilliseconds
  if ($remaining -le 0) { break }
  Start-Sleep -Milliseconds ([int][Math]::Min(2147483647L, [Math]::Min($remaining, $Interval * 1000L)))
}
Write-Output "TIMEOUT $Run"
Write-RunSummary $null $runsDir
exit 3
