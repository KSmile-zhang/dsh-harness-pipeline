$ErrorActionPreference = 'Stop'
$scripts = Join-Path (Split-Path $PSScriptRoot) 'scripts'
$runner = Join-Path $scripts 'run-agent.mjs'
$delegate = Join-Path $scripts 'delegate.ps1'
$tempRoot = [IO.Path]::GetTempPath()
$dir = Join-Path $tempRoot ('minimax-verify-' + [guid]::NewGuid())
$oldProfile, $oldPath, $oldLab = $env:USERPROFILE, $env:Path, $env:DSH_LAB_ROOT
$configPath = Join-Path $dir '.dsh\secrets\minimax.json'
$log = Join-Path $dir 'run.log'
$prompt = Join-Path $dir 'prompt.txt'
$config = @{ baseUrl = 'https://offline.invalid'; apiKey = 'fixture-token'; model = 'MiniMax-Configured'; smallModel = 'MiniMax-Small' }

function Check($condition, $label) {
  if (-not $condition) { throw "FAIL $label" }
}
function Run-Agent($model, $perm, $expectedCode) {
  $modelArgs = if ($model) { '--model', $model }
  $ErrorActionPreference = 'Continue'
  $script:messages = @(& node $runner --agent minimax --cwd $dir --prompt-file $prompt --log $log --perm $perm @modelArgs 2>&1 | ForEach-Object { "$_" })
  Check ($LASTEXITCODE -eq $expectedCode) "runner exit code for $model / $perm"
}
try {
  New-Item -Type Directory (Split-Path $configPath), (Join-Path $dir '.claude') -Force | Out-Null
  $env:USERPROFILE = $dir
  $env:Path = "$dir;$oldPath"
  $env:DSH_LAB_ROOT = $dir
  Set-Content $prompt 'offline' -Encoding Ascii
  Set-Content (Join-Path $dir '.claude\settings.json') '{"env":{"ANTHROPIC_AUTH_TOKEN":"stale","ANTHROPIC_MODEL":"stale","ANTHROPIC_BASE_URL":"stale"}}' -Encoding Ascii
  Set-Content (Join-Path $dir 'claude.cmd') '@node "%~dp0probe.cjs" %*' -Encoding Ascii
  @'
const fs = require('node:fs');
const env = Object.fromEntries(Object.entries(process.env).filter(([k]) =>
  k.startsWith('ANTHROPIC_') || ['API_TIMEOUT_MS', 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'].includes(k)));
fs.writeFileSync('capture.json', JSON.stringify({env, argv: process.argv.slice(2)}));
process.stdin.resume();
console.log(JSON.stringify({type:'result', subtype:'success', result:'offline answer'}));
'@ | Set-Content (Join-Path $dir 'probe.cjs') -Encoding Ascii
  foreach ($missing in 'file','key') {
    if ($missing -eq 'key') {
      $empty = $config.Clone()
      $empty.apiKey = ' '
      $empty | ConvertTo-Json | Set-Content $configPath -Encoding UTF8
    }
    Run-Agent auto workspace 2
    Check ($messages -ccontains "MINIMAX_CONFIG_MISSING $configPath") "missing $missing"
    Check (-not (Test-Path (Join-Path $dir 'capture.json'))) "no CLI on missing $missing"
  }
  $config | ConvertTo-Json | Set-Content $configPath -Encoding UTF8
  Run-Agent unknown workspace 2
  Check ([bool]($messages -match 'auto, flash, m3, m4, MiniMax-M4')) 'available models'
  $m4 = 'MiniMax-M4'
  $cases = @(
    @('auto',$m4,'workspace','acceptEdits'), @('flash',$m4,'read-only','dontAsk'),
    @('m3.1',$m4,'full','bypassPermissions'), @('m3-1',$m4,'workspace','acceptEdits'),
    @('m3',$m4,'workspace','acceptEdits'), @('m4',$m4,'full','bypassPermissions'),
    @('MiniMax-M4',$m4,'workspace','acceptEdits'),
    @('', $m4,'workspace','acceptEdits')
  )
  foreach ($case in $cases) {
    $alias, $selected, $perm, $mode = $case
    Run-Agent $alias $perm 0
    $capture = Get-Content (Join-Path $dir 'capture.json') -Raw | ConvertFrom-Json
    $expected = @{
      ANTHROPIC_BASE_URL = $config.baseUrl; ANTHROPIC_AUTH_TOKEN = $config.apiKey; ANTHROPIC_API_KEY = $config.apiKey
      ANTHROPIC_MODEL = $selected; ANTHROPIC_DEFAULT_SONNET_MODEL = $selected; ANTHROPIC_DEFAULT_OPUS_MODEL = $selected
      ANTHROPIC_DEFAULT_HAIKU_MODEL = $config.smallModel; ANTHROPIC_SMALL_FAST_MODEL = $config.smallModel
      API_TIMEOUT_MS = '3000000'; CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = '1'
    }
    foreach ($name in $expected.Keys) { Check ($capture.env.$name -ceq $expected[$name]) "$alias $name" }
    Check (($capture.argv -join ' ') -match "--permission-mode $mode\b") "$perm permission"
    Check ((Get-Content (Join-Path $dir 'run.final.md') -Raw) -match 'offline answer') 'stream result'
    if ($alias) {
      $preview = & $delegate -Title UI -Task offline -Model $alias -Lab preview -DryRun
      Check ([bool]($preview -cmatch "DRYRUN agent=minimax model=$([regex]::Escape($selected)) ")) "delegate $alias"
    }
  }
  # 写死 M4：其他 MiniMax 模型必须被拒
  Run-Agent 'MiniMax-M3.1-Flash' workspace 2
  Check ([bool]($messages -match 'MINIMAX_MODEL_NOT_ALLOWED')) 'runner rejects non-M4 model'
  $ErrorActionPreference = 'Continue'
  $null = & $delegate -Title UI -Task offline -Model Custom-MiniMax-X -Lab preview -DryRun 2>&1
  Check ($LASTEXITCODE -eq 2) 'delegate rejects non-M4 MiniMax model'
  $ErrorActionPreference = 'Stop'
  Write-Output 'VERIFY_PASS'
} finally {
  $env:USERPROFILE, $env:Path, $env:DSH_LAB_ROOT = $oldProfile, $oldPath, $oldLab
  if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($dir)) -eq $tempRoot.TrimEnd('\') -and
      (Split-Path $dir -Leaf) -match '^minimax-verify-[0-9a-f-]{36}$') { Remove-Item -LiteralPath $dir -Recurse -Force }
}
