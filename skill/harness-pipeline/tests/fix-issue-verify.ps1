$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$libPath = Join-Path $root 'scripts\gh-lib.ps1'
if (-not (Test-Path -LiteralPath $libPath)) {
  $libPath = Join-Path $env:USERPROFILE '.dsh\skills\harness-pipeline\scripts\gh-lib.ps1'
}
$fixPath = Join-Path $root 'scripts\fix-issue.ps1'
. $libPath

function Assert-Check {
  param([bool]$Condition, [string]$Name)

  if (-not $Condition) { throw "FAIL $Name" }
  Write-Output "PASS $Name"
}

$tempPath = Join-Path ([IO.Path]::GetTempPath()) ('fix-issue-verify-' + [guid]::NewGuid().ToString('N'))
$fakeGh = Join-Path $tempPath 'fake gh.cmd'
$pathGh = Join-Path $tempPath 'gh.cmd'
$fixturePath = Join-Path $tempPath 'issue.json'
$logPath = Join-Path $tempPath 'calls.txt'
$mockFixPath = Join-Path $tempPath 'fix-issue.ps1'
$mockLibPath = Join-Path $tempPath 'gh-lib.ps1'
$mockDelegatePath = Join-Path $tempPath 'delegate.ps1'
$labRoot = Join-Path $tempPath 'lab-root'
$labPath = Join-Path $labRoot 'issue-42'
$taskPath = Join-Path $labPath 'TASK-01.md'
$savedGh = $env:DSH_GH_EXE
$savedPath = $env:Path
$savedRoot = $env:DSH_LAB_ROOT
$savedFixture = $env:FIX_ISSUE_VERIFY_FIXTURE
$savedLog = $env:FIX_ISSUE_VERIFY_LOG
try {
  New-Item -ItemType Directory -Path $tempPath | Out-Null
  Copy-Item -LiteralPath $fixPath -Destination $mockFixPath
  Copy-Item -LiteralPath $libPath -Destination $mockLibPath
  @'
@echo off
echo %~1 %~2>>"%FIX_ISSUE_VERIFY_LOG%"
if not "%~2"=="view" exit /b 0
if not exist "%FIX_ISSUE_VERIFY_FIXTURE%" goto missing
type "%FIX_ISSUE_VERIFY_FIXTURE%"
exit /b 0
:missing
echo fixture missing 1>&2
exit /b 7
'@ | Set-Content -LiteralPath $fakeGh -Encoding Ascii

  $env:DSH_GH_EXE = $fakeGh
  $env:DSH_LAB_ROOT = $labRoot
  $env:FIX_ISSUE_VERIFY_FIXTURE = $fixturePath
  $env:FIX_ISSUE_VERIFY_LOG = $logPath

  Copy-Item -LiteralPath $fakeGh -Destination $pathGh
  $env:Path = "$tempPath;$savedPath"
  Assert-Check ((Get-Command gh -CommandType Application | Select-Object -First 1).Source -ieq $pathGh) 'PATH 中存在备用假 gh'
  Assert-Check ((Get-GhExe) -ceq $fakeGh) 'Get-GhExe 优先使用 DSH_GH_EXE'
  $env:DSH_GH_EXE = $null
  Assert-Check ((Get-GhExe) -ieq $pathGh) 'Get-GhExe 回退到 PATH 中的 gh'
  $env:DSH_GH_EXE = $fakeGh

  $unlabelled = '{"number":42,"title":"离线工单","body":"Reproduction steps","state":"OPEN","labels":[{"name":"bug"}],"url":"https://example.invalid/issues/42"}'
  $utf8 = [Text.UTF8Encoding]::new($false)
  [IO.File]::WriteAllText($fixturePath, $unlabelled, $utf8)
  $out, $code = Invoke-Gh -Arguments @('issue', 'view', '42')
  Assert-Check ($code -eq 0) 'Invoke-Gh 返回退出码'
  Assert-Check ((ConvertFrom-Json -InputObject $out).number -eq 42) 'Invoke-Gh 返回原生输出'

  # 默认口径：没有 auto-fix 标签的 open issue 也是待修工单（用户 2026-12-05 明确要求）
  $output = @(& $mockFixPath -Issue 42 -DryRun)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 0) '无标签的 open issue 直接可处理'
  Assert-Check ($output -ccontains 'DRYRUN issue=#42 title=离线工单') '无标签也输出 DRYRUN'

  $needsHuman = $unlabelled.Replace('"bug"', '"needs-human"')
  [IO.File]::WriteAllText($fixturePath, $needsHuman, $utf8)
  $output = @(& $mockFixPath -Issue 42 -DryRun)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 2) 'needs-human 退出 2'
  Assert-Check (($output -join "`n").Contains('SKIP #42 已标记 needs-human')) 'needs-human 输出 SKIP'
  Assert-Check (($output -like 'DRYRUN *').Count -eq 0) 'SKIP 不输出派单计划'

  $output = @(& $mockFixPath -Issue 42 -DryRun -Force)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 0) '-Force 跳过 needs-human 门禁'
  Assert-Check ($output -ccontains 'DRYRUN issue=#42 title=离线工单') '-Force 输出 DRYRUN'

  $closed = $needsHuman.Replace('"OPEN"', '"CLOSED"')
  [IO.File]::WriteAllText($fixturePath, $closed, $utf8)
  $output = @(& $mockFixPath -Issue 42 -DryRun)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 2) '已关闭 issue 退出 2'
  Assert-Check (($output -join "`n").Contains('SKIP #42 该 issue 已关闭')) '已关闭 issue 输出 SKIP'

  [IO.File]::WriteAllText($fixturePath, $unlabelled.Replace('"bug"', '"auto-fix"'), $utf8)
  $output = @(& $mockFixPath -Issue 42 -DryRun)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 0) '有 auto-fix 标签退出 0'
  Assert-Check ($output -ccontains 'DRYRUN issue=#42 title=离线工单') 'DRYRUN 输出 issue 和中文标题'
  Assert-Check ($output -ccontains "DRYRUN lab=$labPath") 'DRYRUN 输出 lab 路径'
  Assert-Check ($output -ccontains "DRYRUN task=$taskPath") 'DRYRUN 输出 task 路径'

  [IO.File]::WriteAllText($fixturePath, $unlabelled.Replace('"bug"', '"feedback"'), $utf8)
  $output = @(& $mockFixPath -Issue 42 -DryRun -RequireLabel auto-fix)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 2) '-RequireLabel 不匹配退出 2'
  Assert-Check (($output -join "`n").Contains('SKIP #42 缺少 auto-fix 标签')) '-RequireLabel 输出 SKIP'

  [IO.File]::WriteAllText($fixturePath, $unlabelled, $utf8)
  $output = @(& $mockFixPath -Issue 42 -DryRun -Force)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 0) '-Force 跳过标签门禁'
  Assert-Check ($output -ccontains 'DRYRUN issue=#42 title=离线工单') '-Force 输出 DRYRUN'
  Assert-Check (-not (Test-Path -LiteralPath $env:DSH_LAB_ROOT)) 'DRYRUN 未创建 lab'
  Assert-Check (((Get-Content -LiteralPath $logPath) | Select-Object -Unique) -ceq 'issue view') 'DRYRUN 只调用 issue view'

  Remove-Item -LiteralPath $fixturePath
  $out, $code = Invoke-Gh -Arguments @('issue', 'view', '42')
  Assert-Check ($code -eq 7 -and $out -match 'fixture missing') "Invoke-Gh 捕获 stderr 和非零退出码 (exit=$code, out=$out)"
  $output = @(& $mockFixPath -Issue 42 -DryRun)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 1 -and (($output -join "`n") -match 'BLOCKED #42 .*fixture missing')) 'gh 失败输出 BLOCKED 并退出 1'
  $calls = @(Get-Content -LiteralPath $logPath)
  Assert-Check (($calls[-2..-1] -join '|') -ceq 'issue comment|issue edit') '阻断时评论并添加标签'

  [IO.File]::WriteAllText($fixturePath, $unlabelled, $utf8)
  @'
param($Lab, $Title, $Task, $Agent, $Perm, $Model, $WaitSeconds, $Cwd)
if ($Lab -ne 'issue-42' -or $Title -ne 'issue #42 离线工单' -or $Agent -ne 'codex' -or
    $Perm -ne 'read-only' -or $Model -ne 'low' -or $Cwd -ne 'C:\deepseek\publish\dsh-harness-pipeline') { exit 90 }
$taskFile = Join-Path $env:DSH_LAB_ROOT "$Lab\TASK-01.md"
if ((Get-Content -LiteralPath $taskFile -Raw -Encoding UTF8) -cne $Task) { exit 91 }
if ($WaitSeconds -eq 1) { exit 4 }
if ($WaitSeconds -eq 2) { Write-Output 'TIMEOUT: still running'; return }
Write-Output 'status    : failed  exit=9'
'@ | Set-Content -LiteralPath $mockDelegatePath -Encoding UTF8

  $mockParams = @{ Issue = 42; Force = $true; NoPush = $true; Perm = 'read-only'; Model = 'low' }
  $output = @(& $mockFixPath @mockParams -Timeout 1)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 4 -and ($output -match '^BLOCKED #42 .*exit 4')) '透传 delegate 退出码并报告阻断'
  $content = Get-Content -LiteralPath $taskPath -Raw -Encoding UTF8
  Assert-Check ($content -match '(?s)## 目标.+## 边界.+## 验收.+## 原 issue.+Reproduction steps') 'TASK-01 含目标、边界、验收和 issue 原文'
  $output = @(& $mockFixPath @mockParams -Timeout 2)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 1 -and ($output -match '^BLOCKED #42 .*超时')) '识别 delegate 输出的超时'
  $output = @(& $mockFixPath @mockParams -Timeout 3)
  $code = $LASTEXITCODE
  Assert-Check ($code -eq 1 -and ($output -match '^BLOCKED #42 .*exit=9')) '识别 delegate 输出的 worker 失败'

  foreach ($path in @($libPath, $fixPath, $PSCommandPath)) {
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
    Assert-Check ($parseErrors.Count -eq 0) "Parser 0 error $(Split-Path -Leaf $path)"
    $bytes = [IO.File]::ReadAllBytes($path)
    Assert-Check (($bytes[0..2] -join ',') -eq '239,187,191') "UTF-8 BOM $(Split-Path -Leaf $path)"
  }

  $source = Get-Content -LiteralPath $fixPath -Raw -Encoding UTF8
  Assert-Check ($source.Contains("'needs-human'")) '阻断标签 needs-human'
  Assert-Check ($source -match "'-c',\s*'http\.postBuffer=524288000'") 'push 参数 -c http.postBuffer=524288000'
  Assert-Check ($source -match "'-c',\s*'http\.version=HTTP/1\.1'") 'push 参数 -c http.version=HTTP/1.1'
  Assert-Check ($source.Contains("'--no-thin'")) 'push 参数 --no-thin'
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($fixPath, [ref]$tokens, [ref]$parseErrors)
  $statusFunction = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-DelegateStatus'
  }, $false)
  . ([scriptblock]::Create($statusFunction.Extent.Text))
  Assert-Check (Test-DelegateStatus 'status    : done  exit=') 'done 空退出码通过'
  Assert-Check (Test-DelegateStatus 'status : done exit=0') 'done 退出码 0 通过'
  Assert-Check (-not (Test-DelegateStatus 'status : done exit=2')) 'done 非零退出码阻断'
  Assert-Check (-not (Test-DelegateStatus 'status : timeout exit=0')) 'timeout 退出码 0 阻断'
  Assert-Check (-not (Test-DelegateStatus 'status : failed exit=1')) 'failed 退出码 1 阻断'
  Assert-Check ($source.Contains("'--remove-label', 'needs-human'")) '关闭前移除 needs-human'
  Assert-Check ($source.Contains('VERIFY_GATE')) '包含 VERIFY_GATE'
  $permParam = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Perm' }
  Assert-Check ($permParam.DefaultValue.Value -ceq 'full') '默认 -Perm 为 full'
} finally {
  $env:DSH_GH_EXE = $savedGh
  $env:Path = $savedPath
  $env:DSH_LAB_ROOT = $savedRoot
  $env:FIX_ISSUE_VERIFY_FIXTURE = $savedFixture
  $env:FIX_ISSUE_VERIFY_LOG = $savedLog
  Remove-Item -LiteralPath $fakeGh, $pathGh, $fixturePath, $logPath, $mockFixPath, $mockLibPath, $mockDelegatePath, $taskPath -ErrorAction SilentlyContinue
  foreach ($dir in @($labPath, $labRoot, $tempPath)) {
    if ((Test-Path -LiteralPath $dir) -and -not (Get-ChildItem -LiteralPath $dir -Force)) {
      Remove-Item -LiteralPath $dir
    }
  }
}

  $fixSource = Get-Content -LiteralPath $fixPath -Raw -Encoding UTF8
  Assert-Check ($fixSource.Contains('PROGRESS')) 'TASK 要求 worker 回报 PROGRESS 剩余条数'
  Assert-Check ($fixSource.Contains('PARTIAL #')) '还有剩余时输出 PARTIAL 并保持 open'
  Assert-Check ($fixSource.Contains('$remaining -gt 0')) '剩余判定为 > 0 才不关单'

Write-Output 'VERIFY_PASS'
