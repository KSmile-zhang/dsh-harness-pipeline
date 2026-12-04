param(
  [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Tasks,
  [ValidateRange(1, 2147483647)][int]$MaxParallel = 4,
  [ValidateRange(0, 2147483647)][int]$WaitSeconds = 1800,
  [string]$LabPrefix = 'fan',
  [switch]$DryRun,
  [switch]$PreReview,
  [ValidateRange(1, 2147483647)][int]$PreReviewTimeout = 600,
  [switch]$PreReviewStrict
)

$ErrorActionPreference = 'Stop'
$delegate = Join-Path $PSScriptRoot 'delegate.ps1'
$root = if ($env:DSH_LAB_ROOT) { $env:DSH_LAB_ROOT } else { 'C:\deepseek\.dsh\lab' }
$rows = New-Object System.Collections.ArrayList
$labs = @{}
$tasksPath = ''
try {
  $json = $Tasks.Trim()
  if ($json -notmatch '^[\[{]') {
    $tasksPath = (Get-Item -LiteralPath $Tasks).FullName
    $json = [IO.File]::ReadAllText($tasksPath)
  }
  $inputObject = ConvertFrom-Json -InputObject $json
  if ($json.TrimStart().StartsWith('{')) { $inputObject = $inputObject.tasks }
  if ($inputObject -isnot [array]) { throw '需要任务数组或含 tasks 数组的对象' }
  foreach ($item in $inputObject) {
    $n = $rows.Count + 1
    foreach ($name in 'title','task') {
      if ($item.$name -isnot [string] -or [string]::IsNullOrWhiteSpace($item.$name)) {
        throw "第 $n 项需要非空字符串 $name"
      }
    }
    $slug = ($item.title -replace '[^\p{L}\p{Nd}]+','-').Trim('-')
    if (-not $slug) { $slug = [string]$n }
    $slug = $slug.Substring(0, [Math]::Min(40, $slug.Length))
    $lab = '{0}-{1:D2}-{2}' -f $LabPrefix, $n, $slug
    if ($item.lab) { $lab = $item.lab }
    if ($lab -isnot [string] -or $lab.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or
        $lab -match '[. ]$' -or $lab -match '^(runs$|(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$))' -or $labs.ContainsKey($lab)) {
      throw "第 $n 项 lab 名无效或重复：$lab"
    }
    $labs[$lab] = $true
    $params = @{ Title = $item.title; Task = $item.task; Lab = $lab; WaitSeconds = 0; Model = 'auto' }
    foreach ($name in 'target','agent','perm','model','verify') {
      if ($null -ne $item.$name) {
        if ($item.$name -isnot [string]) { throw "第 $n 项 $name 必须是字符串" }
        $params[$name] = $item.$name
      }
    }
    $agent = & $delegate @params -RouteOnly
    [void]$rows.Add([pscustomobject]@{
      Params = $params; Lab = Join-Path $root $lab; Agent = $agent; Model = $params.Model
      Status = '未派单'; Run = ''; Final = ''; Summary = ''
    })
  }
} catch {
  [Console]::Error.WriteLine("JSON 任务清单解析失败：$($_.Exception.Message)")
  exit 1
}

if ($PreReview) {
  if ($DryRun) {
    Write-Output "PREREVIEW PLAN agent=claude perm=read-only stage=tasks.json timeout=$PreReviewTimeout"
  } else {
    $reviewRoot = [IO.Directory]::CreateDirectory($root).FullName
    $reviewRuns = [IO.Directory]::CreateDirectory((Join-Path $reviewRoot 'runs')).FullName
    $reviewLab = 'prereview-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
    $reviewSource = $tasksPath
    $temporarySource = $false
    if (-not $reviewSource) {
      $reviewSource = [IO.Path]::GetTempFileName()
      [IO.File]::WriteAllText($reviewSource, $json, (New-Object Text.UTF8Encoding($false)))
      $temporarySource = $true
    }
    $reviewParams = @{
      Title = '评审检查点 A'
      Task = '请审阅相对路径 tasks.json 中的计划。检查每项 target 是否两两相交、验收是否可断言、依赖是否合法、是否需要拆单。请给出明确结论 PASS 或 阻断，并列出依据。'
      Agent = 'claude'; Perm = 'read-only'; Lab = $reviewLab
      Stage = ('tasks.json=' + $reviewSource); WaitSeconds = $PreReviewTimeout
      # 预审是"挑错"，别让 auto 选型降到 haiku：默认真用 sonnet
      Model = $(if ($env:DSH_PREREVIEW_MODEL) { $env:DSH_PREREVIEW_MODEL } else { 'sonnet-5-5' })
    }
    $reviewOutput = @()
    $reviewText = ''
    $reviewFailed = $false
    try {
      if ($env:DSH_PREREVIEW_FAKE) {
        $reviewText = $env:DSH_PREREVIEW_FAKE
      } else {
        $reviewOutput = @(& $delegate @reviewParams 2>&1)
        $reviewText = ($reviewOutput -join "`n")
        $finalLine = $reviewOutput | Where-Object { $_ -match '^final\s+:\s+(\S+)' } | Select-Object -First 1
        if ($finalLine -and $Matches[1] -and (Test-Path -LiteralPath $Matches[1])) {
          $reviewText += "`n" + [IO.File]::ReadAllText($Matches[1])
        }
      }
    } catch {
      $reviewFailed = $true
      $reviewText = $_.Exception.Message
    } finally {
      if ($temporarySource) { Remove-Item -LiteralPath $reviewSource -Force -ErrorAction SilentlyContinue }
    }
    $blocked = $reviewFailed -or ($reviewText -match '(?i)阻断|\bBLOCK\b|TIMEOUT:\s*still running')
    $state = if ($blocked) { 'blocked' } else { 'pass' }
    while ($true) {
      $report = Join-Path $reviewRuns ("prereview-{0}.md" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
      try { $reportStream = [IO.File]::Open($report, 'CreateNew', 'Write', 'None'); break }
      catch [IO.IOException] {
        if (-not [IO.File]::Exists($report)) { throw }
        Start-Sleep -Milliseconds 250
      }
    }
    $reportBody = @(
      '# 评审检查点 A'
      ''
      "结论：$state"
      "评审 lab：$reviewLab"
      ''
      '## 评审输出'
      $reviewText
    ) -join "`n"
    $reportWriter = New-Object IO.StreamWriter($reportStream, (New-Object Text.UTF8Encoding($true)))
    try { $reportWriter.Write($reportBody) } finally { $reportWriter.Dispose() }
    Write-Output "PREREVIEW $state $report"
    if ($blocked -and $PreReviewStrict) { exit 4 }
  }
}

for ($i = 0; $i -lt $rows.Count; $i++) {
  $row = $rows[$i]
  $params = $row.Params
  if ($DryRun) {
    & $delegate @params -DryRun | Out-Null
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
  }
  $title = $params.Title -replace '[\r\n]+', ' '
  Write-Output "PLAN $($i + 1) agent=$($row.Agent) lab=$($row.Lab) title=$title"
}
if ($DryRun) { Write-Output "PLAN_TOTAL $($rows.Count)"; exit 0 }

$active = New-Object System.Collections.ArrayList
$next = 0
$code = 0
$dispatchFailed = $false
$deadline = [DateTime]::UtcNow.AddSeconds($WaitSeconds)
while ($active.Count -or ($next -lt $rows.Count -and -not $dispatchFailed)) {
  foreach ($row in $active.ToArray()) {
    foreach ($suffix in 'aborted','final') {
      $path = Join-Path $row.Lab "runs\$($row.Run).$suffix.md"
      if ([IO.File]::Exists($path)) {
        $summary = ([IO.File]::ReadAllText($path) -replace '\s+', ' ').Trim()
        $row.Summary = $summary.Substring(0, [Math]::Min(120, $summary.Length))
        $row.Final = $path
        $row.Status = $suffix
        if ($suffix -eq 'aborted') { $code = 1 }
        $active.Remove($row)
        break
      }
    }
  }
  if (-not $active.Count -and ($next -eq $rows.Count -or $dispatchFailed)) { break }
  if ([DateTime]::UtcNow -ge $deadline) {
    foreach ($row in $active) { $row.Status = '等待超时' }
    $code = 3
    break
  }
  if ($dispatchFailed -or $next -ge $rows.Count -or $active.Count -ge $MaxParallel) {
    Start-Sleep -Milliseconds 250
    continue
  }
  $row = $rows[$next]
  $next++
  $params = $row.Params
  try {
    $output = & $delegate @params
    foreach ($line in $output) {
      if ($line -match '^run\s+: (\S+)\s*$') { $row.Run = $Matches[1] }
      if ($line -match '^agent\s+: (\S+)  model=(.*?)  perm=') {
        $row.Agent = $Matches[1]
        $row.Model = $Matches[2]
      }
    }
    if (-not $row.Run) { throw 'delegate 未返回 run id' }
    $row.Status = '运行中'
    [void]$active.Add($row)
  } catch {
    $row.Status = '派单失败'
    $row.Summary = $_.Exception.Message
    # 响应丢失时 worker 可能已经启动，停止补单以维持并发上限。
    $dispatchFailed = $true
    $code = 1
  }
}

$table = @(
  'lab | agent | model | 状态 | 结论前 120 字 | final 路径'
  '--- | --- | --- | --- | --- | ---'
  foreach ($row in $rows) {
    ($row.Lab, $row.Agent, $row.Model, $row.Status, $row.Summary, $row.Final |
      ForEach-Object { ($_ -replace '[\r\n]+',' ') -replace '\|','\|' }) -join ' | '
  }
)
$dir = [IO.Directory]::CreateDirectory((Join-Path $root 'runs'))
# 独占创建，避免同一秒内的另一次扇出覆盖报告。
while ($true) {
  $report = Join-Path $dir.FullName ("fanout-{0:yyyyMMdd-HHmmss}.md" -f (Get-Date))
  try { $stream = [IO.File]::Open($report, 'CreateNew', 'Write', 'None'); break }
  catch [IO.IOException] {
    if (-not [IO.File]::Exists($report)) { throw }
    Start-Sleep -Milliseconds 250
  }
}
$writer = New-Object IO.StreamWriter($stream, [Text.Encoding]::UTF8)
try { foreach ($line in $table) { $writer.WriteLine($line) } } finally { $writer.Dispose() }
$table
Write-Output "PLAN_TOTAL $($rows.Count)"
exit $code
