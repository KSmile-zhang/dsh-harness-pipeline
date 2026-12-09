param(
  [Parameter(Mandatory = $true)][string]$Title,
  [Parameter(Mandatory = $true)][string]$Task,
  [ValidateSet('codex', 'claude', 'minimax', 'auto')][string]$Agent = 'auto',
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
  [switch]$RouteOnly,
  [switch]$ReadOnlyReview
)

$ErrorActionPreference = 'Stop'

if ($ReadOnlyReview -and $Verify.Trim()) {
  [Console]::Error.WriteLine('-ReadOnlyReview 与 -Verify 不能同时使用：只读评审不执行验收脚本。')
  exit 2
}
$readOnlyInstruction = $ReadOnlyReview -or $Perm -eq 'read-only'

function Write-ArtifactGitStatus {
  param([string]$Root)
  if (-not (Test-Path -LiteralPath (Join-Path $Root '.git'))) {
    Write-Output 'GIT_STATUS (not a git repo)'
    return
  }
  if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
    Write-Output 'GIT_STATUS (找不到 git)'
    return
  }

  # 禁止 git status 刷新索引，避免与正在写入的 worker 争锁。
  $ErrorActionPreference = 'Continue'
  $lines = @(& git --no-optional-locks -C $Root status --porcelain 2>$null)
  if ($LASTEXITCODE -ne 0) {
    Write-Output 'GIT_STATUS (git status 执行失败)'
    return
  }
  Write-Output "GIT_STATUS $($lines.Count) 个文件"
  $lines | Select-Object -First 5
}

function Write-CrashHint {
  param([string]$LogPath, [string]$LabName)
  if ($LogPath -and (Test-Path -LiteralPath $LogPath -PathType Leaf) -and
      (Select-String -LiteralPath $LogPath -Encoding UTF8 -SimpleMatch 'turn.failed' -Quiet -ErrorAction SilentlyContinue)) {
    Write-Output "HINT 同一 lab 崩溃过，重派请换新 lab（-Lab ${LabName}-2）"
  }
}

function Get-RouteText {
  param([string]$Title, [string]$Body)
  $literals = '(?s:```.*?```)|`[^`\r\n]*`|「[^」]*」|“[^”]*”|《[^》]*》'
  return "$Title`n" + ($Body -replace $literals, ' ')
}

function Resolve-AgentRoute {
  param([string]$Text)
  $keywords = '前端|页面|界面|样式|布局|排版|配色|视觉|组件|交互|动效|动画|响应式|设计稿|(?<![a-z])(?:UI|UX|CSS|Figma|Tailwind|HTML|Vue|React|SFC)(?![a-z])'
  if ($Text -imatch $keywords) {
    return @{ Agent = 'minimax'; Reason = '前端/设计类交给 MiniMax' }
  }
  return @{ Agent = 'codex'; Reason = '执行类默认 Codex' }
}

$autoAgent = $Agent -eq 'auto'
$routeText = Get-RouteText $Title "$Task`n$Target"
if ($autoAgent) {
  $route = Resolve-AgentRoute $routeText
  $Agent = $route.Agent
} else {
  $route = @{ Agent = $Agent; Reason = "显式指定 $Agent" }
}

$tiers = @{
  codex  = @{ low = 'gpt-6.2-sol'; mid = 'gpt-6.2-astra'; high = 'gpt-6.2-astra'; 'high+' = 'gpt-6.2-astra' }
  claude = @{ low = 'claude-haiku-5-5'; mid = 'claude-sonnet-5-5'; high = 'claude-opus-5-5'; 'high+' = 'claude-fable-5-1' }
}
$available = @($tiers.codex.Values) + @($tiers.claude.Values) + 'gpt-6.1-terra' | Sort-Object -Unique
$Model = $Model.Trim()
$automatic = $Model -eq 'auto'
$miniModel = $Model -match '^(flash|m3[.-]1|m3|m4)$|MiniMax'
if ($autoAgent -and $miniModel) {
  $Agent = 'minimax'
  $route.Reason = '显式 MiniMax 模型'
}
if ($Agent -eq 'minimax' -and ($miniModel -or $automatic -or -not $autoAgent)) {
  # 前端任务写死 MiniMax-M4：其他 MiniMax 模型实测效果不行，一律拒绝。
  if ($Model -match '^(auto|flash|m3[.-]1|m3|m4)$' -or $Model -match '^MiniMax-M4$') {
    $Model = 'MiniMax-M4'
    $route.Reason = '前端任务固定 MiniMax-M4'
  } else {
    [Console]::Error.WriteLine("MiniMax 前端任务只允许 MiniMax-M4（其他模型效果不行）。可用别名：auto, flash, m3, m4")
    exit 2
  }
} elseif (-not $automatic) {
  $Model = $Model.ToLowerInvariant()
  if ($Model -match '^(opus|sonnet|haiku)-?5[.-]5$') {
    $Model = 'claude-' + $Matches[1] + '-5-5'
  } elseif ($Model -eq 'fable-5-1') {
    $Model = 'claude-fable-5-1'
  }
  if ($Model -notin $available) {
    [Console]::Error.WriteLine("未知模型 '$Model'。可用模型：auto, flash, m3, m4, MiniMax-M4, " + ($available -join ', '))
    exit 2
  }
  if ($Model -like 'claude-*' -and $autoAgent) {
    $Agent = 'claude'
    $route.Reason = '显式 Claude 模型'
  } elseif ($Model -like 'gpt-*' -and $autoAgent) {
    $Agent = 'codex'
    $route.Reason = '显式 Codex 模型'
  }
}
if ($RouteOnly) { return $Agent }

# 只检查工单标题和原始正文，DryRun 和实际派单共用此告警。
if ($Agent -eq 'claude' -and $Perm -eq 'workspace' -and
    (-not $autoAgent -or -not $PSBoundParameters.ContainsKey('Perm')) -and
    "$Title`n$Task" -imatch 'npm|pnpm|yarn|node |node\.|npx|vite|webpack|rollup|build|安装依赖|依赖安装|打包') {
  Write-Output 'WARN  Claude 在 workspace 下跑不了 npm install / node（会卡在批准），前端与构建类任务请改用 -Perm full'
}

$stageEntries = @($Stage -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($Agent -eq 'claude' -and $Perm -eq 'read-only' -and $stageEntries.Count -eq 0) {
  [Console]::Error.WriteLine('Claude 只读派单缺少 -Stage。请加 -Stage 把要审的东西复制进 lab；或在本机 danger-full-access 下改用 -Perm full，并在工单里写死「只读，不许改」。')
  exit 2
}

function Select-TaskModel {
  param([string]$Text, [string]$RouteText, [string]$LabDir)
  if ($RouteText -match '图像|配图|插画|海报|生图|画一张|midjourney|stable diffusion|dall-e') {
    return @{ Type = '图像任务'; Tier = 'high'; Reason = '图像任务 → high' }
  }
  if ($RouteText -match '建库|语料|语料库|数据集|索引|建索引|corpus|dataset|采集|爬取|抓取') {
    return @{ Type = '资料库任务'; Tier = 'mid'; Reason = '资料库/语料任务 → mid' }
  }

  # 其余工单沿用看板的风险、规模和返工轮次评分。
  $body = $Text -replace '不(?:要|必|需要|得)?重构|禁止重构|别重构|no refactor', ' '
  $risk = '安全|鉴权|认证|权限|迁移|数据库|并发|计费|支付|加密|删除|security|auth(?:entication|orization)?|migration|concurren|billing|encrypt'
  $score = [Math]::Min(4, 2 * [regex]::Matches($body, $risk, 'IgnoreCase').Count)
  if ($body -match '重构|新功能|架构|多文件|refactor|architecture|feature') { $score += 2 }
  if ($body -match '格式化|重命名|注释|文档|拼写|typo|format(?:ting)?|rename|comment|docs?\b') { $score -= 2 }
  $lastRound = Get-ChildItem -LiteralPath $LabDir -Filter 'TASK-*.md' -File |
    ForEach-Object { if ($_.Name -match '^TASK-(\d+)\.md$') { [int]$Matches[1] } } |
    Measure-Object -Maximum
  if (('TASK-{0:D2}' -f (1 + [int]$lastRound.Maximum)) -match '^task[-_ ]?0?[2-9]') { $score-- }
  if ($Text.Length -gt 3000) { $score++ }
  if ($Text -match '唯一可改文件[：:]\s*`?([^`\r\n]+)') {
    $file = [IO.Path]::Combine($LabDir, $Matches[1].Trim())
    if ((Get-Item -LiteralPath $file -ErrorAction SilentlyContinue).Length -gt 80KB) { $score++ }
  }
  $tier = if ($score -ge 6) { 'high+' } elseif ($score -ge 4) { 'high' } elseif ($score -ge 2) { 'mid' } else { 'low' }
  return @{ Tier = $tier; Reason = "自动: score=$score → $tier" }
}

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

$reason = '显式指定模型'
if ($automatic -and $Agent -eq 'minimax') {
  $reason = '前端任务固定 MiniMax-M4'
} elseif ($automatic) {
  $selection = Select-TaskModel "$Title`n$Task`n$Target`n$Verify" $routeText $labDir
  $Model = $tiers[$Agent][$selection.Tier]
  $reason = $selection.Reason
  if ($selection.Type) { Write-Output "type: $($selection.Type)" }
}

$switchLine = $null
if ($Resume -and $automatic -and -not $PSBoundParameters.ContainsKey('Model')) {
  if ($DryRun) {
    $stateFile = Join-Path $labRoot '.board-state.json'
    $history = if (Test-Path -LiteralPath $stateFile) {
      (Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json).runs
    }
    $history = @($history)
    [array]::Reverse($history)
  } else {
    $state = Invoke-WebRequest -Uri ($base + '/harness-board') -Headers @{ 'x-harness-board' = '1' } -UseBasicParsing -TimeoutSec 10
    $history = ($state.Content | ConvertFrom-Json).runs
  }
  $source = $history | Where-Object { $_.id -eq $Resume } | Select-Object -First 1
  if (-not $source) {
    foreach ($entry in $history) {
      if ($entry.lab -ne $Lab) { continue }
      $sessionId = $entry.sessionId
      if ($DryRun -and -not $sessionId -and $entry.log -and (Test-Path -LiteralPath $entry.log -PathType Leaf)) {
        $marker = Select-String -LiteralPath $entry.log -Encoding UTF8 -Pattern '🧵 (?:Claude Code|Codex) 会话 ([a-zA-Z0-9-]{8,})' |
          Select-Object -First 1
        if ($marker) {
          $prefix = $marker.Matches[0].Groups[1].Value
          if ($Resume.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $sessionId = $Resume }
        }
      }
      if ($sessionId -eq $Resume) { $source = $entry; break }
    }
  }
  if ($source.model -and $source.model -ne $Model) {
    $switchLine = "MODEL_SWITCH $($source.model) -> $Model reason=$reason"
  }
}

$boundary = if ($readOnlyInstruction) { $Target } else { @(
  if ($Target.Trim()) { $Target } else { '- 可改文件：<未指定，请父级确认>' }
  '- 禁止改：<占位>（只写"只改 Z"不够，必须列禁止列表）'
) -join "`n" }
$acceptance = $Verify
if ($Agent -ne 'codex' -and $Verify.Trim()) {
  Write-Output "WARN  $Agent 跑不了验收脚本，-Verify 已改写为「父级验收」"
  $acceptance = "父级验收：$Verify"
  # Host 会把非空 verify 渲染成 worker 必跑命令。
  $Verify = ''
  $dispatchTask = "$Task`n`n$acceptance"
} else {
  $dispatchTask = $Task
}

if ($DryRun) {
  $taskPath = Join-Path $labDir ('TASK-' + [guid]::NewGuid().ToString('N') + '.md')
  @("# $Title", '', '## 目标', $Task, '', '## 边界', $boundary, '', '## 验收', $acceptance) |
    Set-Content -LiteralPath $taskPath -Encoding UTF8
  Write-Output "DRYRUN agent=$Agent model=$Model perm=$Perm lab=$labDir task=$taskPath"
  Write-Output "route: $($route.Reason)"
  Write-Output "decision: $reason"
  if ($switchLine) { Write-Output $switchLine }
  exit 0
}
# --- -Stage：把候选/基线复制进 lab，让只读评审能在 cwd 内读到 ---
if ($stageEntries.Count) {
  $copies = foreach ($entry in $stageEntries) {
    $alias = $null
    $source = $entry
    if ($entry -match '^([^=]+)=(.+)$') {
      $alias = $Matches[1].Trim()
      $source = $Matches[2].Trim()
    }
    if (-not (Test-Path -LiteralPath $source)) { throw "Stage 源路径不存在：$source" }
    $resolved = (Resolve-Path -LiteralPath $source).ProviderPath
    if (-not $alias) { $alias = Split-Path $resolved -Leaf }
    [pscustomobject]@{ Alias = $alias; Source = $resolved }
  }
  foreach ($group in ($copies | Group-Object Source)) {
    $aliases = @($group.Group.Alias | Select-Object -Unique)
    if ($aliases.Count -gt 1) {
      Write-Output "WARN  Stage 同源：$($aliases -join ', ') <- $($group.Name)"
    }
  }
  foreach ($copy in $copies) {
    $resolved = $copy.Source
    $alias = $copy.Alias
    $destination = Join-Path $labDir $alias
    if (Test-Path $destination) { Remove-Item $destination -Recurse -Force }
    Copy-Item -LiteralPath $resolved -Destination $destination -Recurse -Force
    $count = (Get-ChildItem $destination -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
    Write-Output ("staged      : " + $alias + " <- " + $resolved + " (" + $count + " files)")
  }
}

# Parse only the caller's literal targets, never the generated prompt boundary.
$writeSet = @()
try {
  $baseDir = if ($Cwd) { $Cwd } else { $labDir }
  $baseDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($baseDir)
  $prefix = $baseDir.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
  foreach ($entry in ($Target -split ';')) {
    $item = $entry.Trim()
    if (!$item -or $item -match '[\x00-\x1f<>"|*?]' -or ($item -replace '^[A-Za-z]:[\\/]', '') -match ':') { throw 'Not a literal path' }
    $absolute = [IO.Path]::IsPathRooted($item)
    $full = [IO.Path]::GetFullPath([IO.Path]::Combine($baseDir, $item)).TrimEnd('\','/')
    if ($Resume -and !$Cwd -and ($absolute -or $item -match '(^|[\\/])\.\.([\\/]|$)')) {
      # Only the board knows the inherited cwd; do not rebase against the lab.
      $writeSet += $item.Replace('\','/')
    } elseif ($full -eq $prefix.TrimEnd('\','/')) { $writeSet += '.' }
    elseif ($full.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) { $writeSet += $full.Substring($prefix.Length).Replace('\','/') }
    else { $writeSet += [IO.Path]::GetFullPath([IO.Path]::Combine($baseDir,$item)).Replace('\','/') }
  }
} catch { $writeSet = @() }

$body = @{
  lab    = $Lab
  parentSessionId = [string]$env:DSH_SESSION_ID
  title  = $Title
  text   = $dispatchTask
  secretVars = $secretNames
  target = $boundary
  writeSet = $writeSet
  writeSetDeclared = $writeSet.Count -gt 0
  cwd    = $Cwd
  verify = $Verify
  agent  = $Agent
  model  = $Model
  perm   = $Perm
  readOnlyInstruction = $readOnlyInstruction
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
$artifactDir = if ($run.cwd) { $run.cwd } elseif ($Cwd) { $Cwd } else { $labDir }
$artifactRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($artifactDir)
$absoluteLabRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($labRoot)
# 比较完整目录边界，避免把与 lab 同名前缀的外部目录当成副本。
$separator = [IO.Path]::DirectorySeparatorChar
$labPrefix = $absoluteLabRoot.TrimEnd($separator) + $separator
$copyMode = if (($artifactRoot.TrimEnd($separator) + $separator).StartsWith($labPrefix, [StringComparison]::OrdinalIgnoreCase)) {
  'copy'
} else {
  'worktree'
}
if ($switchLine) { Write-Output $switchLine }
Write-Output ('DELEGATED  ' + $result.promptWritten)
Write-Output ('run       : ' + $run.id)
Write-Output ('agent     : ' + $run.agent + '  model=' + $run.model + '  perm=' + $run.perm)
Write-Output ('decision  : ' + $reason)
Write-Output ('cwd       : ' + $run.cwd)
Write-Output ('log       : ' + $run.log)
Write-Output ('final     : ' + ($run.log -replace '\.log$', '.final.md'))
Write-Output ('manifest  : ' + (Join-Path $labDir 'MANIFEST.md'))
Write-Output "ARTIFACT_ROOT $artifactRoot"
Write-Output "COPY_MODE $copyMode"

if ($WaitSeconds -le 0) {
  Write-ArtifactGitStatus $artifactRoot
  return
}

$stateUrl = $base + '/harness-board'
$fullUrlBase = $base + '/harness-board/full?run=' + $run.id + '&limit=40'
$deadline = (Get-Date).AddSeconds($WaitSeconds)
while ((Get-Date) -lt $deadline) {
  Start-Sleep -Seconds 2
  $state = (Invoke-WebRequest -Uri $stateUrl -Headers @{ 'x-harness-board' = '1' } -UseBasicParsing -TimeoutSec 10).Content | ConvertFrom-Json
  $current = $state.runs | Where-Object { $_.id -eq $run.id }
  if ($current -and $current.status -ne 'running') {
    Write-Output ('status    : ' + $current.status + '  exit=' + $current.exitCode)
    Write-ArtifactGitStatus $artifactRoot
    Write-CrashHint $run.log $Lab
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
Write-ArtifactGitStatus $artifactRoot
Write-CrashHint $run.log $Lab
Write-Output 'TIMEOUT: still running; watch it live in the cross-harness board.'
