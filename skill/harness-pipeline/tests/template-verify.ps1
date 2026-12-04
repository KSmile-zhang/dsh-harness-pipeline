$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$verify = Join-Path $root 'templates\verify-template.ps1'
$corpus = Join-Path $root 'templates\TASK-template-corpus.md'
$script:failCount = 0

function Check {
    param([string]$Name, [bool]$Passed, [string]$Detail)

    if ($Passed) {
        Write-Output "PASS  $Name"
    } else {
        Write-Output "FAIL  $Name $Detail"
        $script:failCount++
    }
}

$hasVerify = Test-Path -LiteralPath $verify -PathType Leaf
$hasCorpus = Test-Path -LiteralPath $corpus -PathType Leaf
Check 'verify-template.ps1 存在' $hasVerify
Check 'TASK-template-corpus.md 存在' $hasCorpus

$verifyText = if ($hasVerify) { Get-Content -LiteralPath $verify -Raw -Encoding UTF8 }
$corpusText = if ($hasCorpus) { Get-Content -LiteralPath $corpus -Raw -Encoding UTF8 }
Check '验收模板含 -SelfTest' ($verifyText -match '-SelfTest')
Check '验收模板含 SELFTEST_RED_OK' ($verifyText -cmatch '\bSELFTEST_RED_OK\b')
Check '语料模板含库外探针' ($corpusText -match '库外探针')
Check '语料模板含行数对账' ($corpusText -match '行数对账')
Check '语料模板含禁止重复下载' ($corpusText -match '禁止重复下载')

foreach ($path in @($verify, $PSCommandPath)) {
    $name = Split-Path -Leaf $path
    $parseErrors = $null
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        $null = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        $validUtf8 = $false
        if ($hasBom) {
            try {
                $null = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes, 3, $bytes.Length - 3)
                $validUtf8 = $true
            } catch [System.Text.DecoderFallbackException] {
                $validUtf8 = $false
            }
        }
        Check "$name Parser 0 error" ($parseErrors.Count -eq 0) (($parseErrors | ForEach-Object { $_.Message }) -join ' / ')
        Check "$name UTF-8 带 BOM" $validUtf8
    } else {
        Check "$name Parser 0 error" $false '文件缺失'
        Check "$name UTF-8 带 BOM" $false '文件缺失'
    }
}

if ($hasVerify) {
    $selfTestOutput = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $verify -SelfTest -Scope code)
    $selfTestExit = $LASTEXITCODE
    Check 'SelfTest 覆盖全部层并返回 SELFTEST_RED_OK' (
        $selfTestExit -eq 0 -and $selfTestOutput[-1] -ceq 'SELFTEST_RED_OK' -and
        $selfTestOutput -ccontains 'FAIL  接口状态：业务断言失败' -and
        $selfTestOutput -ccontains 'FAIL  数据内容：业务断言失败'
    ) ($selfTestOutput -join ' / ')
}

if ($script:failCount -gt 0) {
    Write-Output 'VERIFY_FAIL'
    exit 1
}
Write-Output 'VERIFY_PASS'
exit 0
