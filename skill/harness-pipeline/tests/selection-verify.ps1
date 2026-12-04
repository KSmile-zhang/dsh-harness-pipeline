$ErrorActionPreference = 'Stop'
$delegate = (Resolve-Path (Join-Path $PSScriptRoot '..\scripts\delegate.ps1')).Path
$oldRoot = $env:DSH_LAB_ROOT
$temp = [IO.Path]::GetTempPath()
$root = Join-Path $temp ('selection-' + [guid]::NewGuid().ToString('N'))
$count = 0

function Check([bool]$ok, [string]$name) {
  if (-not $ok) { throw "FAIL $name" }
  $script:count++
  Write-Host "PASS $name"
}
function Preview([string]$task, [hashtable]$options = @{}) {
  & $delegate -Title test -Task $task -Lab sample -DryRun @options
}

try {
  $env:DSH_LAB_ROOT = $root
  $null = New-Item -ItemType Directory -Path $root
  $errors = $null
  $null = [Management.Automation.Language.Parser]::ParseFile($delegate, [ref]$null, [ref]$errors)
  Check ($errors.Count -eq 0) 'parser 0 errors'
  Check ([BitConverter]::ToString([IO.File]::ReadAllBytes($delegate), 0, 3) -eq 'EF-BB-BF') 'UTF-8 BOM'
  foreach ($word in '建库','语料库建图索引','CORPUS','dataset','采集','爬取','抓取') {
    $out = Preview $word @{ Agent = 'claude' }
    Check (($out -contains 'type: 资料库任务') -and ($out -contains 'decision: 资料库/语料任务 → mid') -and ($out -match 'model=claude-sonnet-5-5 ')) "mid $word"
  }
  foreach ($word in '配图','建库配图','Stable Diffusion') {
    $out = Preview $word @{ Agent = 'claude' }
    Check (($out -contains 'decision: 图像任务 → high') -and ($out -match 'model=claude-opus-5-5 ') -and -not ($out -match '资料库任务|资料库/语料任务')) "high $word"
  }
  $out = Preview '图'
  Check ([bool]($out -match 'model=gpt-6.2-sol ')) 'bare 图'
  Check ([bool]($out -match '^route:')) 'dry-run route'
  foreach ($family in 'opus','sonnet','haiku') {
    foreach ($version in '5.5','5-5','-5-5') {
      $out = Preview '建库' @{ Model = "$family$version" }
      Check ([bool]($out -match "agent=claude model=claude-$family-5-5 ")) "alias $family$version"
    }
  }

  $state = @{ runs = @(@{ id = 'previous'; lab = 'sample'; sessionId = 'session'; model = 'claude-opus-5-5' }) }
  $state | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $root '.board-state.json') -Encoding UTF8
  $switch = 'MODEL_SWITCH claude-opus-5-5 -> claude-sonnet-5-5 reason=资料库/语料任务 → mid'
  $out = Preview '建库' @{ Agent = 'claude'; Resume = 'previous' }
  Check (@($out -ceq $switch).Count -eq 1) 'resume switch'
  $log = Join-Path $root 'previous.log'
  Set-Content -LiteralPath $log -Encoding UTF8 -Value '🧵 Claude Code 会话 12345678'
  @{ runs = @(@{ id = 'previous'; lab = 'sample'; log = $log; model = 'claude-opus-5-5' }) } |
    ConvertTo-Json -Depth 4 | Set-Content (Join-Path $root '.board-state.json') -Encoding UTF8
  $out = Preview '建库' @{ Agent = 'claude'; Resume = '12345678-0000-0000-0000-000000000000' }
  Check ($out -ccontains $switch) 'offline session log'
  $out = Preview '配图' @{ Agent = 'claude'; Resume = 'previous' }
  Check (-not ($out -match '^MODEL_SWITCH ')) 'resume same model'
  $out = Preview '配图' @{ Model = 'claude-haiku-5-5'; Resume = 'previous' }
  Check (($out -match 'model=claude-haiku-5-5 ') -and -not ($out -match '^MODEL_SWITCH ')) 'explicit model on resume'

  $errFile = Join-Path $root 'error.txt'
  $proc = Start-Process -FilePath powershell -WindowStyle Hidden -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',("`"$delegate`""),'-Title','test','-Task','test','-Model','unknown') -RedirectStandardError $errFile -PassThru -Wait
  Check ($proc.ExitCode -eq 2) 'unknown exit 2'
  $errText = [IO.File]::ReadAllText($errFile)
  Check (($errText -match 'gpt-6.2-astra') -and ($errText -match 'claude-sonnet-5-5')) 'available models on stderr'

  # 用看板接口形状的本地替身检查实际派单分支。
  Set-Content (Join-Path $root '.board-port') '1'
  $capture = @{}
  function Invoke-WebRequest($Uri, $Method, $Body, $ContentType, $Headers, [switch]$UseBasicParsing, $TimeoutSec) {
    if ($Uri -like '*/harness-board') { return @{ Content = ($state | ConvertTo-Json -Depth 4) } }
    if ($Uri -notlike '*/dispatch' -or $Method -ne 'POST') { throw "unexpected request $Uri" }
    $capture.Request = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
    return @{ Content = '{"run":{"id":"next","log":"next.log"}}' }
  }
  $out = & $delegate -Title test -Task '建库' -Agent claude -Lab sample -Resume session
  $sent = $capture.Request
  Check ($sent.model -eq 'claude-sonnet-5-5' -and $sent.resumeOf -eq 'session') 'dispatch payload'
  Check ($out -ccontains $switch) 'dispatch session switch'
} finally {
  $env:DSH_LAB_ROOT = $oldRoot
  if ((Test-Path -LiteralPath $root) -and (Split-Path (Resolve-Path -LiteralPath $root).Path) -eq $temp.TrimEnd('\')) {
    Remove-Item -LiteralPath $root -Recurse -Force
  }
}
Write-Output "$count assertions passed"
Write-Output 'VERIFY_PASS'
