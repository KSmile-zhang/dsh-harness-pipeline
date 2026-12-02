param(
  # 合并后的目标目录（第三份 lab，而不是原件）
  [Parameter(Mandatory = $true)][string]$Merged,
  # 形如 "lab-a=C:\...\lab-a;lab-b=C:\...\lab-b"；只给路径时用目录名做别名
  [Parameter(Mandatory = $true)][string]$From,
  # 合并后要跑的验收脚本（通常就是 verify.ps1）
  [string]$Verify = '',
  [string]$VerifyArgs = '',
  # 只检查不落盘
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# 流水线自己的叙事文件：每个 lab 各写各的，不算冲突，也不参与合并
function Test-PipelineArtifact([string]$file) {
  $f = $file.Replace('/', '\')
  if ($f -match '^runs\\') { return $true }
  if ($f -match '^MANIFEST') { return $true }
  if ($f -match '^(RESULT|TASK)[-_.\w]*\.md$') { return $true }
  return $false
}

function Read-ManifestFiles([string]$path) {
  if (-not (Test-Path $path)) { throw "找不到 MANIFEST：$path（先让那一轮跑完）" }
  $lines = Get-Content $path -Encoding UTF8
  $result = @{ added = @(); modified = @(); removed = @() }
  $section = ''
  foreach ($line in $lines) {
    if ($line -match '^##\s*(新增|修改|删除)') {
      $section = switch ($Matches[1]) {
        '新增' { 'added' }
        '修改' { 'modified' }
        '删除' { 'removed' }
      }
      continue
    }
    if ($line -match '^##\s') { $section = ''; continue }
    if ($section -and $line -match '^-\s+(.+)$') {
      $file = $Matches[1].Trim()
      if ($file -and $file -ne '无' -and -not $file.StartsWith('…')) {
        $result[$section] += $file
      }
    }
  }
  return $result
}

# --- 解析 -From ---
$sources = @()
foreach ($item in ($From -split ';')) {
  $entry = $item.Trim()
  if (-not $entry) { continue }
  $alias = $null
  $path = $entry
  if ($entry -match '^([^=]+)=(.+)$') { $alias = $Matches[1].Trim(); $path = $Matches[2].Trim() }
  if (-not (Test-Path $path)) { throw "来源不存在：$path" }
  $resolved = (Resolve-Path $path).Path
  if (-not $alias) { $alias = Split-Path $resolved -Leaf }
  $sources += [pscustomobject]@{ Alias = $alias; Root = $resolved }
}
if ($sources.Count -lt 2) { throw '至少要两个来源才谈得上合并（-From "a=...;b=...")' }

# --- 收集并断言不相交 ---
$owners = @{}
$conflicts = @()
foreach ($src in $sources) {
  $manifestPath = Join-Path $src.Root 'MANIFEST.md'
  $files = Read-ManifestFiles $manifestPath
  $changed = @(@($files.added) + @($files.modified) | Where-Object { -not (Test-PipelineArtifact $_) })
  $skipped = (@($files.added) + @($files.modified) | Where-Object { Test-PipelineArtifact $_ }).Count
  Write-Output ("[" + $src.Alias + "] 改动 " + $changed.Count + " 个文件（新增 " + @($files.added).Count + " / 修改 " + @($files.modified).Count + " / 删除 " + @($files.removed).Count + "；忽略流水线文件 " + $skipped + " 个）")
  foreach ($file in $changed) {
    $key = $file.Replace('/', '\').ToLowerInvariant()
    if ($owners.ContainsKey($key)) {
      $conflicts += ("  " + $file + "  ← " + $owners[$key] + " 与 " + $src.Alias + " 都改了")
    } else {
      $owners[$key] = $src.Alias
      $owners[$key + '#src'] = $src.Root
    }
  }
  $src | Add-Member -NotePropertyName Files -NotePropertyValue $changed -Force
}

if ($conflicts.Count -gt 0) {
  Write-Output 'MERGE_BLOCKED: 两份 lab 改了同一个文件，必须人工决定保留哪份'
  $conflicts | ForEach-Object { Write-Output $_ }
  exit 2
}
Write-Output '文件集不相交，可以合并'

if ($DryRun) {
  Write-Output 'DRY RUN: 未落盘'
  exit 0
}

# --- 合并到目标目录 ---
if (-not (Test-Path $Merged)) { New-Item -ItemType Directory -Force -Path $Merged | Out-Null }
$Merged = (Resolve-Path $Merged).Path
foreach ($src in $sources) {
  foreach ($file in $src.Files) {
    $relative = $file.Replace('/', '\')
    $from = Join-Path $src.Root $relative
    $to = Join-Path $Merged $relative
    if (-not (Test-Path $from)) {
      Write-Output ("MISSING: " + $file + "（" + $src.Alias + " 的 MANIFEST 里有，但磁盘上不存在）")
      continue
    }
    $dir = Split-Path $to -Parent
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Copy-Item $from $to -Force
    Write-Output ("  + " + $relative + "  (" + $src.Alias + ")")
  }
}

# --- 合并后验收 ---
if ($Verify) {
  if (-not (Test-Path $Verify)) { throw "验收脚本不存在：$Verify" }
  Write-Output '--- 合并后验收 ---'
  $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Verify)
  if ($VerifyArgs) { $argList += ($VerifyArgs -split ' ' | Where-Object { $_ }) }
  & powershell @argList
  $code = $LASTEXITCODE
  if ($code -ne 0) {
    Write-Output ("MERGE_FAIL: 验收退出码 $code")
    exit 1
  }
  Write-Output 'MERGE_OK: 合并后验收通过'
} else {
  Write-Output '合并完成；没有传 -Verify，请自己跑一次验收'
}
