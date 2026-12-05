<#
最小可失败性：父级预置验收脚本后，必须先对故意空的实现跑一次全部判据，
确认它因预期的业务断言而红。断言写错、路径写错等导致的红同样是缺陷。
-SelfTest 固定运行全部判据。空假实现返回合法但空的 JSON，再用正对照验证断言。

复制为项目根目录的 verify.ps1 后，按任务契约替换示例命令、判据和自检样本。
示例入口 implementation.py 接受 code 或 data，并按相应判据返回 JSON。
-Scope code 跑代码接口判据，跳过数据判据。
-Scope data 跑数据内容判据，跳过代码接口判据。
-Scope all 跑全部判据，是父级终裁固定档位，也是默认值。
#>
param(
    [switch]$SelfTest,
    [ValidateSet('code', 'data', 'all')]
    [string]$Scope = 'all',
    [string]$ProjectRoot = $PSScriptRoot,
    [string]$Python = 'python'
)

$ErrorActionPreference = 'Stop'

$script:failCount = 0
$script:sampleCount = 0

function Check {
    param([string]$Name, [bool]$Passed, [string]$Detail, [string]$Actual, [string]$Expected, [string]$ResultDetail)

    $script:sampleCount++
    if (-not $Passed) { $script:failCount++ }
    if ($ResultDetail -ne '') {
        $status = if ($Passed) { 'PASS' } else { 'FAIL' }
        Write-Output "$status $Name $ResultDetail"
        return
    }

    if ($Passed) {
        Write-Output "PASS  $Name"
        return
    }

    if ($Expected -ne '' -or $Actual -ne '') {
        Write-Output "FAIL $Name / 期望: $Expected / 实际: $Actual"
    } elseif ($Detail -ne '') {
        Write-Output "FAIL  $Name $Detail"
    } else {
        Write-Output "FAIL  $Name"
    }
}

function CheckEqual {
    param([string]$Name, [string]$Actual, [string]$Expected)

    $passed = [string]::Equals($Actual, $Expected, [StringComparison]::Ordinal)
    Check -Name $Name -Passed $passed -Actual $Actual -Expected $Expected
}

function CheckContains {
    param([string]$Name, [string]$Actual, [string]$Expected)

    # 先比较完整字符串，再限制失败时显示的字符数。
    $passed = $Actual.Contains($Expected)
    if (-not $passed) {
        $Actual = $Actual.Substring(0, [Math]::Min($Actual.Length, 200))
        $Expected = $Expected.Substring(0, [Math]::Min($Expected.Length, 200))
    }
    Check -Name $Name -Passed $passed -Actual $Actual -Expected $Expected
}

function CheckPercentile {
    param(
        [string]$Name,
        [AllowEmptyCollection()][double[]]$Values,
        [double]$Max,
        [ValidateRange(1, 2147483647)][int]$MinSamples = 20
    )

    $count = $Values.Count
    if ($count -lt $MinSamples) {
        Check -Name $Name -Passed $false -ResultDetail "样本不足（n=$count < $MinSamples），单次观测不能当分位数"
        return
    }

    $sorted = @($Values | Sort-Object)
    # numpy.percentile 默认的 linear 算法使用从 0 开始的索引。
    $rank = ($count - 1) * 0.95
    $lower = [int][Math]::Floor($rank)
    $upper = [int][Math]::Ceiling($rank)
    $p95 = $sorted[$lower] + ($rank - $lower) * ($sorted[$upper] - $sorted[$lower])
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $p95Text = $p95.ToString('F1', $culture)
    $maxText = $Max.ToString('G', $culture)
    if ($p95 -le $Max) {
        Check -Name $Name -Passed $true -ResultDetail "P95=${p95Text}ms ≤ ${maxText}ms（n=$count）"
    } else {
        Check -Name $Name -Passed $false -ResultDetail "P95=${p95Text}ms > 上限 ${maxText}ms（n=$count）"
    }
}

function Invoke-Py {
    param([string[]]$Arguments)

    try {
        $executable = Get-Command -Name $Python -CommandType Application | Select-Object -First 1
        # Windows PowerShell 将重定向的原生 stderr 包装成 ErrorRecord。
        $ErrorActionPreference = 'Continue'
        $PSNativeCommandUseErrorActionPreference = $false
        # 原生命令更新全局退出码，先清除旧值以识别启动失败。
        $global:LASTEXITCODE = $null
        $output = @(& $executable.Source @Arguments 2>&1)
        $exitCode = $global:LASTEXITCODE
        if ($null -eq $exitCode) { $exitCode = 1 }
    } catch {
        $output = @($_)
        $exitCode = 1
    }

    $stderr = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } |
        ForEach-Object { $_.ToString() })
    $stdout = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    if ($exitCode -ne 0) {
        $stderr -split '\r?\n' | Select-Object -Last 3 | ForEach-Object { Write-Host $_ }
    }
    [pscustomobject]@{ ExitCode = $exitCode; Stdout = $stdout; Stderr = $stderr }
}

function Invoke-Criteria {
    param([string]$SelectedScope, [scriptblock]$Probe)

    $criteria = @(
        @{ Scope = 'code'; Name = '接口状态'; Field = 'status'; Expected = '"ok"'; Test = { param($value) $value -is [string] -and $value -ceq 'ok' } }
        @{ Scope = 'data'; Name = '数据内容'; Field = 'items'; Expected = '非空 JSON 数组'; Test = { param($value) $value -is [array] -and $value.Count -gt 0 } }
    )
    foreach ($criterion in ($criteria | Where-Object { $SelectedScope -eq 'all' -or $_.Scope -eq $SelectedScope })) {
        $result = & $Probe $criterion.Scope
        if ($result.ExitCode -ne 0) {
            Check -Name "$($criterion.Name)：子命令退出码 $($result.ExitCode)" -Passed $false
            continue
        }
        try {
            if ([string]::IsNullOrWhiteSpace($result.Stdout)) { throw 'stdout 为空' }
            $json = ConvertFrom-Json -InputObject $result.Stdout -ErrorAction Stop
        } catch {
            Check -Name "$($criterion.Name)：JSON 解析失败（$($_.Exception.Message)）" -Passed $false
            continue
        }
        $value = $json.($criterion.Field)
        $passed = & $criterion.Test $value
        if ($passed) {
            Check -Name $criterion.Name -Passed $true
        } else {
            # Windows PowerShell 的 ConvertTo-Json 对空值没有输出。
            $actual = if ($null -eq $value) { 'null' } else { ConvertTo-Json -InputObject $value -Compress }
            Check -Name "$($criterion.Name)：业务断言失败" -Passed $false -Expected $criterion.Expected -Actual $actual
        }
    }
}

if ($SelfTest) {
    # 只接受预期的两条业务失败，并用有效样本验证正对照。
    $negative = @(Invoke-Criteria -SelectedScope all -Probe {
        [pscustomobject]@{ ExitCode = 0; Stdout = '{}' }
    })
    $negative
    if ($script:failCount -eq 0) {
        Write-Output 'SELFTEST_FAKE_GREEN'
        exit 1
    }

    $expected = @(
        'FAIL 接口状态：业务断言失败 / 期望: "ok" / 实际: null'
        'FAIL 数据内容：业务断言失败 / 期望: 非空 JSON 数组 / 实际: null'
    )
    $unexpected = @(Compare-Object -ReferenceObject $expected -DifferenceObject $negative -CaseSensitive)
    $script:failCount = 0
    $script:sampleCount = 0
    $positive = @(Invoke-Criteria -SelectedScope all -Probe {
        [pscustomobject]@{ ExitCode = 0; Stdout = '{"status":"ok","items":["sample"]}' }
    })
    if ($unexpected.Count -ne 0 -or $script:failCount -ne 0) {
        $unexpected | ForEach-Object { Write-Output "自检差异 $($_.SideIndicator) $($_.InputObject)" }
        $positive | Where-Object { $_ -clike 'FAIL *' } | ForEach-Object { Write-Output "正对照失败  $_" }
        Write-Output 'SELFTEST_FAIL'
        exit 1
    }

    Write-Output 'SELFTEST_RED_OK'
    exit 0
}

$implementation = Join-Path $ProjectRoot 'implementation.py'
Invoke-Criteria -SelectedScope $Scope -Probe {
    param($layer)
    Invoke-Py -Arguments @($implementation, $layer)
}
Write-Output "Samples: $script:sampleCount"
if ($script:failCount -ne 0) {
    Write-Output 'VERIFY_FAIL'
    Write-Output "$script:failCount 项失败"
    exit 1
}
Write-Output 'VERIFY_PASS'
Write-Output 'ALL CHECKS PASSED'
exit 0
