param([string]$ManifestPath)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$delegate = Join-Path $root 'scripts\delegate.ps1'
$previousRoot = $env:DSH_LAB_ROOT
$temp = [IO.Path]::GetTempPath()
$labRoot = Join-Path $temp ('round2-' + [guid]::NewGuid().ToString('N'))
$failed = 0
function Check([string]$name, [bool]$ok) {
  if ($ok) { Write-Output "PASS $name" }
  else { Write-Output "FAIL $name"; $script:failed++ }
}
try {
  $env:DSH_LAB_ROOT = $labRoot
  foreach ($literal in '「图像与器物」','“图像与器物”','《图像与器物》','`图像与器物`',(' ```text','图像与器物','```' -join "`n")) {
    $out = & $delegate -Title 核对 -Task "核对字段 $literal" -Lab literals -DryRun
    Check "引用字段 $($literal.Trim() -replace '\s+', ' ')" ([bool]($out -match 'agent=codex model=gpt-6.2-sol '))
  }
  $out = & $delegate -Title 核对 -Task '读《索引》和「样式」' -Lab literals -DryRun
  Check '资料库和前端字段' ([bool]($out -match 'agent=codex model=gpt-6.2-sol '))
  $out = & $delegate -Title 改版 -Task '把详情页的样式重做' -RouteOnly
  Check '正文样式路由 MiniMax' ($out -eq 'minimax')
  foreach ($agent in 'claude', 'minimax') {
    $out = & $delegate -Title 核对 -Task 核对 -Agent $agent -Verify x -Lab "verify-$agent" -DryRun
    Check "$agent 验收警告" ([bool]($out -match "^WARN\s+$agent 跑不了验收脚本，-Verify 已改写为「父级验收」$"))
    $task = Get-Content (Join-Path $labRoot "verify-$agent\TASK-*.md") -Raw -Encoding UTF8
    Check "$agent 父级验收行" ($task -match '## 验收\s+父级验收：x\s*$')
    $boundary = [regex]::Match($task, '(?ms)^## 边界\s+(.*?)^## 验收').Groups[1].Value
    Check "$agent 禁止改占位" ($boundary.Contains('- 禁止改：<占位>'))
    Check "$agent 未指定可改文件" ($boundary.Contains('- 可改文件：<未指定，请父级确认>'))
  }

  # 拦截正式派单请求，在本机核对看板收到的字段。
  Set-Content (Join-Path $labRoot '.board-port') '1'
  $capture = @{}
  function Invoke-WebRequest($Uri, $Method, $Body, $Headers, $ContentType, [switch]$UseBasicParsing, $TimeoutSec) {
    $capture.Request = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
    @{ Content = '{"run":{"id":"test","log":"test.log"}}' }
  }
  foreach ($agent in 'claude', 'minimax') {
    $expectedAgent = $agent
    $null = & $delegate -Title 核对 -Task '改样式' -Target 'a.css' -Agent $agent -Verify x -Lab review
    $sent = $capture.Request
    Check "$expectedAgent 正式派单路由" ($sent.agent -eq $expectedAgent)
    Check "$expectedAgent 正式派单父级验收" ($sent.text.EndsWith('父级验收：x') -and $sent.verify -eq '')
    Check "$expectedAgent 正式派单保留目标和禁止清单" ($sent.target.StartsWith("a.css`n- 禁止改：") -and -not $sent.target.Contains('未指定'))
  }
  $null = & $delegate -Title 核对 -Task 核对 -Agent codex -Verify x -Lab review
  Check 'Codex 保留验收命令' ($capture.Request.verify -eq 'x')
  $skill = Get-Content (Join-Path $root 'SKILL.md') -Raw -Encoding UTF8
  foreach ($term in '合并后对账','禁止改','不挂 `-Verify`') { Check "SKILL $term" ($skill.Contains($term)) }
  foreach ($file in Get-ChildItem $root -Filter *.ps1 -File -Recurse) {
    $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors)
    Check "$($file.Name) Parser" ($errors.Count -eq 0)
    Check "$($file.Name) BOM" ([BitConverter]::ToString([IO.File]::ReadAllBytes($file.FullName), 0, 3) -eq 'EF-BB-BF')
  }
  $scope = '- 口径: cwd 全量 start/end 差异，不归因到单个 run（并行时另一条 run 的改动也会出现）'
  if ($ManifestPath) {
    $manifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8
    Check 'MANIFEST 文件头口径' (($manifest -split '(?m)^## ',2)[0].Contains($scope))
  } else {
    # 离线验收直接检查 Host 的 MANIFEST 头模板。可传入新生成的文件复核。
    # Host 插件可能在 ~\.dsh\plugins、<仓库>\plugins，或 DSH 主目录下；
    # 从 skill 目录向上找 6 层，逐层试 <祖先>\.dsh\plugins\harness-board\index.js。
    $candidates = @(
      (Join-Path $env:USERPROFILE '.dsh\plugins\harness-board\index.js'),
      (Join-Path (Split-Path (Split-Path $root)) 'plugins\harness-board\index.js')
    )
    $probe = $root
    for ($i = 0; $i -lt 6 -and $probe; $i++) {
      $probe = Split-Path $probe -Parent
      if (-not $probe) { break }
      $candidates += (Join-Path $probe '.dsh\plugins\harness-board\index.js')
    }
    $hostPath = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $header = ''
    if ($hostPath) {
      $source = Get-Content -LiteralPath $hostPath -Raw -Encoding UTF8
      $header = [regex]::Match($source, '(?s)`# MANIFEST · .*?(?=## 新增)').Value
      Check 'Host writeManifest 文件头口径' ($header.Contains($scope))
    } else {
      Write-Output '  SKIP  Host writeManifest 文件头口径（本机未安装 harness-board 插件，且仓库未带 plugins\）'
    }
  }
} finally {
  $env:DSH_LAB_ROOT = $previousRoot
  if ((Test-Path -LiteralPath $labRoot) -and (Split-Path (Resolve-Path -LiteralPath $labRoot).Path) -eq $temp.TrimEnd('\')) {
    Remove-Item -LiteralPath $labRoot -Force -Recurse
  }
}
if ($failed) { Write-Output "VERIFY_FAIL ($failed failed)"; exit 1 }
Write-Output 'VERIFY_PASS'
