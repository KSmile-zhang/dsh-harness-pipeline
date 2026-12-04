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
        @{ Scope = 'code'; Name = '接口状态'; Test = { param($json) $json.status -is [string] -and $json.status -ceq 'ok' } }
        @{ Scope = 'data'; Name = '数据内容'; Test = { param($json) $json.items -is [array] -and $json.items.Count -gt 0 } }
    )
    $failures = [System.Collections.Generic.List[string]]::new()
    foreach ($criterion in ($criteria | Where-Object { $SelectedScope -eq 'all' -or $_.Scope -eq $SelectedScope })) {
        $result = & $Probe $criterion.Scope
        if ($result.ExitCode -ne 0) {
            $failures.Add("$($criterion.Name)：子命令退出码 $($result.ExitCode)")
        } else {
            $parsed = $false
            try {
                if ([string]::IsNullOrWhiteSpace($result.Stdout)) { throw 'stdout 为空' }
                $json = ConvertFrom-Json -InputObject $result.Stdout -ErrorAction Stop
                $parsed = $true
            } catch {
                $failures.Add("$($criterion.Name)：JSON 解析失败（$($_.Exception.Message)）")
            }
            if ($parsed -and -not (& $criterion.Test $json)) {
                $failures.Add("$($criterion.Name)：业务断言失败")
            }
        }
    }
    $failures
}

if ($SelfTest) {
    $failures = @(Invoke-Criteria -SelectedScope all -Probe {
        [pscustomobject]@{ ExitCode = 0; Stdout = '{}' }
    })
    if ($failures.Count -eq 0) {
        Write-Output 'SELFTEST_FAKE_GREEN'
        exit 1
    }

    $expected = @('接口状态：业务断言失败', '数据内容：业务断言失败')
    $unexpected = @(Compare-Object -ReferenceObject $expected -DifferenceObject $failures -CaseSensitive)
    $positiveFailures = @(Invoke-Criteria -SelectedScope all -Probe {
        [pscustomobject]@{ ExitCode = 0; Stdout = '{"status":"ok","items":["sample"]}' }
    })
    $failures | ForEach-Object { Write-Output "FAIL  $_" }
    if ($unexpected.Count -ne 0 -or $positiveFailures.Count -ne 0) {
        $unexpected | ForEach-Object { Write-Output "自检差异 $($_.SideIndicator) $($_.InputObject)" }
        $positiveFailures | ForEach-Object { Write-Output "正对照失败  $_" }
        Write-Output 'SELFTEST_FAIL'
        exit 1
    }

    Write-Output 'SELFTEST_RED_OK'
    exit 0
}

$implementation = Join-Path $ProjectRoot 'implementation.py'
$failures = @(Invoke-Criteria -SelectedScope $Scope -Probe {
    param($layer)
    Invoke-Py -Arguments @($implementation, $layer)
})
if ($failures.Count -ne 0) {
    $failures | ForEach-Object { Write-Output "FAIL  $_" }
    Write-Output 'VERIFY_FAIL'
    exit 1
}
Write-Output 'VERIFY_PASS'
exit 0
