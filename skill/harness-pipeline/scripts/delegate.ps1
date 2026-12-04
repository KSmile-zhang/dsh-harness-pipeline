param(
  [Parameter(Mandatory = $true)][string]$Title,
  [Parameter(Mandatory = $true)][string]$Task,
  [ValidateSet('codex', 'claude', 'auto')][string]$Agent = 'auto',
  [string]$Lab = '',
  [string]$Target = '',
  [string]$Cwd = '',
  [string]$Model = 'auto',
  [ValidateSet('read-only', 'workspace', 'full')][string]$Perm = 'workspace',
  [string]$Verify = '',
  # 形如 "candidate=C:\path\to\candidate;baseline=C:\path\to\baseline"
  # 只给路径时用目录名做别名。只读评审读不到 cwd 之外的文件，必须先搬到 lab 里。
  [string]$Stage = '',
  [string]$Resume = '',
  [int]$WaitSeconds = 0,
  [string]$SecretVar = '',
  [switch]$DryRun,
  [switch]$RouteOnly
)

$ErrorActionPreference = 'Stop'

function Resolve-AgentRoute {
  param([string]$Text, [string]$Target)
  $keywords = '前端|页面|界面|样式|布局|排版|配色|视觉|组件|交互|动效|动画|响应式|设计稿|(?<![a-z])(?:UI|UX|CSS|Figma|Tailwind|HTML|Vue|React|SFC)(?![a-z])'
  if ("$Text $Target" -imatch $keywords) {
    return @{ Agent = 'claude'; Reason = '前端/设计类交给 Claude' }
  }
  return @{ Agent = 'codex'; Reason = '执行类默认 Codex' }
}

if ($Agent -eq 'auto') {
  $route = Resolve-AgentRoute "$Title $Task" $Target
  $Agent = $route.Agent
} else {
  $route = @{ Agent = $Agent; Reason = "显式指定 $Agent" }
}
if ($RouteOnly) { return $route.Agent }

$keyPattern = 'sk-[A-Za-z0-9_-]{8,}'
$secretNames = @()
if ($SecretVar.Trim()) {
  $secretNames = @($SecretVar.Split(',') | ForEach-Object { $_.Trim() })
  foreach ($name in $secretNames) {
    if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
      [Console]::Error.WriteLine('-SecretVar 需要逗号分隔的环境变量名称')
      exit 4
    }
  }
}
if ($Task -cmatch $keyPattern) {
  if (-not $secretNames.Count) {
    [Console]::Error.WriteLine('任务含明文 key，请补 -SecretVar 指定环境变量名称')
    exit 4
  }
  $Task = $Task -creplace $keyPattern, ('<见环境变量 ' + ($secretNames -join ', ') + '>')
}

$labRoot = if ($env:DSH_LAB_ROOT) { $env:DSH_LAB_ROOT } else { 'C:\deepseek\.dsh\lab' }
$portFile = Join-Path $labRoot '.board-port'
if (-not $DryRun) {
  if (-not (Test-Path $portFile)) { throw "找不到看板端口文件：$portFile（DSH 启动过、且打开过一次看板后才会写入）" }
  $port = (Get-Content $portFile -Raw).Trim()
  if (-not $port) { throw '看板端口为空：先打开一次跨 harness 看板，让 Host 写入端口' }
  $base = 'http://127.0.0.1:' + $port
}

# --- lab 名：没给就按时间生成一个 ---
if (-not $Lab) { $Lab = 'run-' + (Get-Date -Format 'MMdd-HHmmss') }
$labDir = Join-Path $labRoot $Lab
if (-not (Test-Path $labDir)) {
  New-Item -ItemType Directory -Force -Path $labDir | Out-Null
  Write-Output ("lab created : " + $labDir)
}

if ($DryRun) {
  $taskPath = Join-Path $labDir ('TASK-' + [guid]::NewGuid().ToString('N') + '.md')
  @("# $Title", '', '## 目标', $Task, '', '## 边界', $Target, '', '## 验收', $Verify) |
    Set-Content -LiteralPath $taskPath -Encoding UTF8
  Write-Output "DRYRUN agent=$Agent model=$Model perm=$Perm lab=$labDir task=$taskPath"
  Write-Output "route: $($route.Reason)"
  exit 0
}
# --- -Stage：把候选/基线复制进 lab，让只读评审能在 cwd 内读到 ---
if ($Stage) {
  foreach ($item in ($Stage -split ';')) {
    $entry = $item.Trim()
    if (-not $entry) { continue }
    $alias = $null
    $source = $entry
    if ($entry -match '^([^=]+)=(.+)$') {
      $alias = $Matches[1].Trim()
      $source = $Matches[2].Trim()
    }
    if (-not (Test-Path $source)) { throw "Stage 源路径不存在：$source" }
    $resolved = (Resolve-Path $source).Path
    if (-not $alias) { $alias = Split-Path $resolved -Leaf }
    $destination = Join-Path $labDir $alias
    if (Test-Path $destination) { Remove-Item $destination -Recurse -Force }
    Copy-Item $resolved $destination -Recurse -Force
    $count = (Get-ChildItem $destination -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
    Write-Output ("staged      : " + $alias + " <- " + $resolved + " (" + $count + " files)")
  }
}

$body = @{
  lab    = $Lab
  title  = $Title
  text   = $Task
  secretVars = $secretNames
  target = $Target
  cwd    = $Cwd
  verify = $Verify
  agent  = $Agent
  model  = $Model
  perm   = $Perm
  resumeOf = $Resume
} | ConvertTo-Json -Compress

$dispatchUrl = $base + '/harness-board/dispatch'
# PowerShell 5.1 会按 ISO-8859-1 发送字符串，中文会变成 ?；必须显式转 UTF-8 字节
$payload = [System.Text.Encoding]::UTF8.GetBytes($body)
$resp = $null
try {
  $resp = Invoke-WebRequest -Uri $dispatchUrl -Method POST -Body $payload -ContentType 'application/json; charset=utf-8' -Headers @{ 'x-harness-board' = '1' } -UseBasicParsing -TimeoutSec 30
} catch {
  # 5.1 的 $_.ErrorDetails.Message 在非 2xx 时常为空——那是以前"静默失败、空错误"的真因。
  # 必须自己读响应流，Host 的 400 里带着具体拒绝原因。
  $detail = ''
  $response = $_.Exception.Response
  if ($response) {
    try {
      $stream = $response.GetResponseStream()
      $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
      $detail = $reader.ReadToEnd()
    } catch { }
  }
  if (-not $detail) { $detail = $_.ErrorDetails.Message }
  if (-not $detail) { $detail = $_.Exception.Message }
  throw ('派单失败：Host 拒绝（' + $detail + '）')
}

$result = $resp.Content | ConvertFrom-Json
if ($result.error) { throw ('派单被拒绝：' + $result.error) }
if (-not $result.run -or -not $result.run.id) {
  throw ('派单返回里没有 run id，原始响应：' + $resp.Content)
}

$run = $result.run
Write-Output ('DELEGATED  ' + $result.promptWritten)
Write-Output ('run       : ' + $run.id)
Write-Output ('agent     : ' + $run.agent + '  model=' + $run.model + '  perm=' + $run.perm)
if ($run.decision) { Write-Output ('decision  : ' + $run.decision) }
Write-Output ('cwd       : ' + $run.cwd)
Write-Output ('log       : ' + $run.log)
Write-Output ('final     : ' + ($run.log -replace '\.log$', '.final.md'))
Write-Output ('manifest  : ' + (Join-Path $labDir 'MANIFEST.md'))

if ($WaitSeconds -le 0) { return }

$stateUrl = $base + '/harness-board'
$fullUrlBase = $base + '/harness-board/full?run=' + $run.id + '&limit=40'
$deadline = (Get-Date).AddSeconds($WaitSeconds)
while ((Get-Date) -lt $deadline) {
  Start-Sleep -Seconds 2
  $state = (Invoke-WebRequest -Uri $stateUrl -Headers @{ 'x-harness-board' = '1' } -UseBasicParsing -TimeoutSec 10).Content | ConvertFrom-Json
  $current = $state.runs | Where-Object { $_.id -eq $run.id }
  if ($current -and $current.status -ne 'running') {
    Write-Output ('status    : ' + $current.status + '  exit=' + $current.exitCode)
    if ($current.summary) { Write-Output ('summary   : ' + $current.summary) }
    # 优先读完整答复文件，日志里的那行是截断过的
    $finalPath = $run.log -replace '\.log$', '.final.md'
    if (Test-Path $finalPath) {
      Write-Output '--- final answer (完整) ---'
      Get-Content $finalPath -Encoding UTF8 | Select-Object -First 80 | ForEach-Object { Write-Output $_ }
    } else {
      $full = (Invoke-WebRequest -Uri $fullUrlBase -Headers @{ 'x-harness-board' = '1' } -UseBasicParsing -TimeoutSec 10).Content | ConvertFrom-Json
      Write-Output '--- last log lines ---'
      $full.lines | Select-Object -Last 12 | ForEach-Object { Write-Output $_ }
    }
    if (Test-Path (Join-Path $labDir 'MANIFEST.md')) {
      Write-Output '--- MANIFEST（改了哪些文件）---'
      Get-Content (Join-Path $labDir 'MANIFEST.md') -Encoding UTF8 | Select-Object -First 20 | ForEach-Object { Write-Output $_ }
    }
    return
  }
}
Write-Output 'TIMEOUT: still running; watch it live in the cross-harness board.'
