$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$fanout = Join-Path $root 'scripts\fanout.ps1'
$labRoot = Join-Path $root '.prereview-verify-lab'
$tasksPath = Join-Path $root '.prereview-verify-tasks.json'
$passed = 0
$failed = 0

function Check([string]$Name, [bool]$Condition, [string]$Detail = '') {
  if ($Condition) { Write-Output "PASS $Name"; $script:passed++ }
  else { Write-Output "FAIL $Name $Detail"; $script:failed++ }
}

Remove-Item $labRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $tasksPath -Force -ErrorAction SilentlyContinue
$env:DSH_LAB_ROOT = $labRoot
@(@{ title = '计划一'; task = '检查一'; target = 'a.ps1'; verify = '存在' }, @{ title = '计划二'; task = '检查二'; target = 'b.ps1'; verify = '存在' }) |
  ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $tasksPath -Encoding UTF8

$noReview = & powershell -NoProfile -ExecutionPolicy Bypass -File $fanout -Tasks $tasksPath -DryRun 2>&1
Check '无 PreReview 行为成功' ($LASTEXITCODE -eq 0 -and ($noReview -notmatch 'PREREVIEW'))
Check '无 PreReview 不产报告' (-not (Get-ChildItem (Join-Path $labRoot 'runs') -Filter 'prereview-*' -ErrorAction SilentlyContinue))

$dry = & powershell -NoProfile -ExecutionPolicy Bypass -File $fanout -Tasks $tasksPath -PreReview -DryRun 2>&1
Check 'PreReview DryRun 只计划评审' ($LASTEXITCODE -eq 0 -and ($dry -match '^PREREVIEW PLAN '))
Check 'PreReview DryRun 不创建报告' (-not (Get-ChildItem (Join-Path $labRoot 'runs') -Filter 'prereview-*' -ErrorAction SilentlyContinue))

$env:DSH_PREREVIEW_FAKE = 'PASS 计划可执行'
$pass = & powershell -NoProfile -ExecutionPolicy Bypass -File $fanout -Tasks $tasksPath -PreReview -PreReviewTimeout 12 2>&1
$passReport = Get-ChildItem (Join-Path $labRoot 'runs') -Filter 'prereview-*' -File | Select-Object -Last 1
Check '正常路径打印 PREREVIEW pass' (($pass -join "`n") -match 'PREREVIEW pass ')
Check '正常路径落评审报告' ($null -ne $passReport -and (Get-Content $passReport.FullName -Raw) -match '结论：pass')

$env:DSH_PREREVIEW_FAKE = '阻断：target 重叠'
$strict = & powershell -NoProfile -ExecutionPolicy Bypass -File $fanout -Tasks $tasksPath -PreReview -PreReviewStrict 2>&1
Check '严格阻断 exit 4' ($LASTEXITCODE -eq 4 -and ($strict -match 'PREREVIEW blocked '))
Check '阻断报告包含结论' ((Get-Content ((Get-ChildItem (Join-Path $labRoot 'runs') -Filter 'prereview-*' -File | Sort-Object LastWriteTime | Select-Object -Last 1).FullName) -Raw) -match '阻断')

$text = Get-Content $fanout -Raw -Encoding UTF8
$parseErrors = @()
$tokens = $null
[void][Management.Automation.Language.Parser]::ParseFile($fanout, [ref]$tokens, [ref]$parseErrors)
Check 'fanout Parser 0 error' (@($parseErrors).Count -eq 0)
Check 'fanout UTF-8 BOM' ([BitConverter]::ToString([IO.File]::ReadAllBytes($fanout), 0, 3) -eq 'EF-BB-BF')
Check '新参数和假桩注入存在' ($text -match '\$PreReviewTimeout' -and $text -match 'DSH_PREREVIEW_FAKE')

Remove-Item $labRoot -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $tasksPath -Force -ErrorAction SilentlyContinue
Remove-Item Env:DSH_PREREVIEW_FAKE -ErrorAction SilentlyContinue
Remove-Item Env:DSH_LAB_ROOT -ErrorAction SilentlyContinue
Write-Output "VERIFY $passed passed, $failed failed"
if ($failed) { exit 1 }
