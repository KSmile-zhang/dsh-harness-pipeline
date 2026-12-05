$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$verify = Join-Path $root 'templates\verify-template.ps1'
$corpus = Join-Path $root 'templates\TASK-template-corpus.md'
# 独立工单目录只交付改动文件，语料模板从已安装的只读原件检查。
if (-not (Test-Path -LiteralPath $corpus -PathType Leaf) -and
    (Test-Path -LiteralPath (Join-Path $root 'TASK-01.md') -PathType Leaf) -and
    -not (Test-Path -LiteralPath (Join-Path $root 'SKILL.md') -PathType Leaf)) {
    $corpus = Join-Path $HOME '.dsh\skills\harness-pipeline\templates\TASK-template-corpus.md'
}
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
        $selfTestOutput -ccontains 'FAIL 接口状态：业务断言失败 / 期望: "ok" / 实际: null' -and
        $selfTestOutput -ccontains 'FAIL 数据内容：业务断言失败 / 期望: 非空 JSON 数组 / 实际: null'
    ) ($selfTestOutput -join ' / ')

    # 在临时模板中添加示例判据，保留模板的断言实现、入口和汇总。
    $fixture = Join-Path ([IO.Path]::GetTempPath()) ("verify-template-{0}.ps1" -f [guid]::NewGuid())
    $entry = '$implementation = Join-Path'
    $entryIndex = $verifyText.IndexOf($entry, [StringComparison]::Ordinal)
    if ($entryIndex -lt 0) { throw '找不到验收模板的常规入口' }
    $criteria = @'
function Invoke-Py {
    param([string[]]$Arguments)
    [pscustomobject]@{ ExitCode = 0; Stdout = '{"status":"ok","items":[]}' }
}

if ($Scope -eq 'code') {
    Check -Name '布尔通过' -Passed $true -Actual '实际示例' -Expected '期望示例'
    CheckEqual -Name '文本相等' -Actual 'ready' -Expected 'ready'
    CheckEqual -Name '空值相等' -Actual '' -Expected ''
    CheckContains -Name '字面子串存在' -Actual '标记[a*c]存在' -Expected '[a*c]'
    CheckContains -Name '子串在第 200 字符之后' -Actual (('界' * 201) + '标记') -Expected '标记'
    CheckContains -Name '空子串' -Actual '' -Expected ''
    CheckPercentile -Name '延迟通过' -Values ((831.0, 831.0) + (,811.0) * 38) -Max 1000
} else {
    Check -Name '布尔失败' -Passed $false -Actual '现有' -Expected '目标'
    Check -Name '旧式失败' -Passed $false -Detail '原有说明'
    Check -Name '空诊断失败' -Passed $false -Actual '' -Expected ''
    Check -Name '实际为空' -Passed $false -Actual '' -Expected '非空'
    CheckEqual -Name '区分大小写' -Actual 'READY' -Expected 'ready'
    CheckContains -Name '通配符按字面处理' -Actual 'abc' -Expected 'a*c'
    $prefix = '界' * 200
    CheckContains -Name '比较完整文本并截断显示' -Actual ($prefix + '实') -Expected ($prefix + '期')
    CheckPercentile -Name '延迟样本不足' -Values (1..6) -Max 1000
    CheckPercentile -Name '延迟超限' -Values ((1244.0, 1244.0) + (,1234.0) * 38) -Max 1000
}

'@
    $utf8Bom = [Text.UTF8Encoding]::new($true)
    try {
        $fixtureText = $verifyText.Insert($entryIndex, $criteria + "`n")
        [IO.File]::WriteAllText($fixture, $fixtureText, $utf8Bom)

        $passOutput = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $fixture -Scope code)
        $passExit = $LASTEXITCODE
        $passDetail = $passOutput -join ' / '
        foreach ($name in @('布尔通过', '文本相等', '空值相等', '字面子串存在', '子串在第 200 字符之后', '空子串', '接口状态')) {
            Check "$name 输出 PASS" ($passOutput -ccontains "PASS  $name") $passDetail
        }
        Check '成功退出码和汇总' (
            $passExit -eq 0 -and $passOutput -ccontains 'VERIFY_PASS' -and
            $passOutput[-1] -ceq 'ALL CHECKS PASSED'
        ) $passDetail

        $failOutput = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $fixture -Scope data)
        $failExit = $LASTEXITCODE
        $failDetail = $failOutput -join ' / '
        $prefix = '界' * 200
        $expectedFailures = [ordered]@{
            'Check 同时显示两值' = 'FAIL 布尔失败 / 期望: 目标 / 实际: 现有'
            'Check 省略两值保留原说明' = 'FAIL  旧式失败 原有说明'
            'Check 两值为空保留简式' = 'FAIL  空诊断失败'
            'Check 一侧为空仍显示两字段' = 'FAIL 实际为空 / 期望: 非空 / 实际: '
            'CheckEqual 不等时显示两值' = 'FAIL 区分大小写 / 期望: ready / 实际: READY'
            'CheckContains 按字面匹配并显示两值' = 'FAIL 通配符按字面处理 / 期望: a*c / 实际: abc'
            'CheckContains 比较完整字符串且两值各截断到 200 字符' = "FAIL 比较完整文本并截断显示 / 期望: $prefix / 实际: $prefix"
            '模板业务判据显示实际 JSON' = 'FAIL 数据内容：业务断言失败 / 期望: 非空 JSON 数组 / 实际: []'
        }
        foreach ($item in $expectedFailures.GetEnumerator()) {
            Check $item.Key ($failOutput -ccontains $item.Value) $failDetail
        }
        Check '失败退出码和汇总计数' (
            $failExit -eq 1 -and $failOutput -ccontains 'VERIFY_FAIL' -and
            @($failOutput -clike 'FAIL *').Count -eq 10 -and $failOutput[-1] -ceq '10 项失败'
        ) $failDetail

        # 故意放过负对照，确认单条假绿和全部假绿都无法通过自检。
        $predicate = '$passed = & $criterion.Test $value'
        if (-not $verifyText.Contains($predicate)) { throw '找不到要替换的业务判据调用' }
        foreach ($mutation in @(
            @{ Name = '单条假绿'; Code = '$passed = $criterion.Scope -eq ''code'' -or (& $criterion.Test $value)'; Marker = 'SELFTEST_FAIL' }
            @{ Name = '全部假绿'; Code = '$passed = $true'; Marker = 'SELFTEST_FAKE_GREEN' }
        )) {
            [IO.File]::WriteAllText($fixture, $verifyText.Replace($predicate, $mutation.Code), $utf8Bom)
            $output = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $fixture -SelfTest)
            $status = $LASTEXITCODE
            Check "SelfTest 拦截$($mutation.Name)" (
                $status -eq 1 -and $output[-1] -ceq $mutation.Marker
            ) ($output -join ' / ')
        }

        Check 'CheckPercentile 样本不足必 FAIL' (
            $failOutput -ccontains 'FAIL 延迟样本不足 样本不足（n=6 < 20），单次观测不能当分位数'
        ) $failDetail
        Check 'CheckPercentile P95 超限必 FAIL' (
            $failOutput -ccontains 'FAIL 延迟超限 P95=1234.5ms > 上限 1000ms（n=40）'
        ) $failDetail
        Check 'CheckPercentile P95 通过必 PASS' (
            $passOutput -ccontains 'PASS 延迟通过 P95=812.0ms ≤ 1000ms（n=40）'
        ) $passDetail
        Check 'CheckPercentile 计入 Samples 总数' (
            $passOutput -ccontains 'Samples: 8' -and $failOutput -ccontains 'Samples: 10'
        ) "通过用例 $passDetail / 失败用例 $failDetail"
    } finally {
        [IO.File]::Delete($fixture)
    }
}

if ($script:failCount -gt 0) {
    Write-Output 'VERIFY_FAIL'
    exit 1
}
Write-Output 'VERIFY_PASS'
exit 0
