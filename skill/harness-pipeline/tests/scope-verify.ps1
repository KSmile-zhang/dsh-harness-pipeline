$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$checker = Join-Path $root 'scripts/check-scope.ps1'
$engine = (Get-Process -Id $PID).Path
$script:failed = 0

function Check([string]$Name, [bool]$Passed, [string]$Detail = '') {
    if ($Passed) {
        Write-Output "PASS  $Name"
    } else {
        Write-Output "FAIL  $Name $Detail"
        $script:failed++
    }
}

function Invoke-Scope([string[]]$Arguments) {
    $lines = @(& $engine -NoProfile -ExecutionPolicy Bypass -File $checker @Arguments)
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Lines = $lines; Text = $lines -join "`n" }
}

# 所有夹具都在当前 lab 内的独立目录中，完成后清理。
$fixtureName = '.scope-verify-' + [guid]::NewGuid().ToString('N')
$fixture = Join-Path $root $fixtureName
$oldGlobalConfig = $env:GIT_CONFIG_GLOBAL
$oldNoSystem = $env:GIT_CONFIG_NOSYSTEM
try {
    $lab = Join-Path $fixture 'manifest lab'
    $null = New-Item -ItemType Directory -Path $lab
    $manifest = Join-Path $lab 'MANIFEST.md'
    $task = Join-Path $fixture 'TASK-01.md'

    @'
# MANIFEST
## 新增（2）
- scripts\a.ps1
- `目录/file with space.ps1`
## 修改
- b.ps1
- ./scripts/a.ps1
## 删除
- ignored.ps1
## 其他
- metadata.ps1
'@ | Set-Content -LiteralPath $manifest -Encoding UTF8
    @'
# TASK-01
## 边界
- 可改文件：`scripts/a.ps1`，not-changed.ps1、another.ps1;fourth.ps1
  - `目录/file with space.ps1`
  - `b.ps1`（第 1、3 行）
- 禁止改：ignored.ps1
'@ | Set-Content -LiteralPath $task -Encoding UTF8

    $allAllowed = '.\scripts\a.ps1;目录/file with space.ps1;b.ps1'
    $result = Invoke-Scope @('-Lab', $lab, '-Allowed', $allAllowed)
    Check 'MANIFEST 内所有改动均获允许，退出码 0' ($result.ExitCode -eq 0 -and $result.Text -ceq 'SCOPE_OK') $result.Text

    $result = Invoke-Scope @('-Lab', $lab, '-Allowed', 'scripts/a.ps1')
    $violations = @($result.Lines | Where-Object { $_ -clike 'SCOPE_VIOLATION *' })
    Check '越界逐行输出，退出码 2' ($result.ExitCode -eq 2 -and $result.Lines.Count -eq 2 -and
        $violations -ccontains 'SCOPE_VIOLATION b.ps1' -and $violations -ccontains 'SCOPE_VIOLATION 目录/file with space.ps1') $result.Text

    $result = Invoke-Scope @('-Lab', $lab, '-Allowed', 'scripts/a.ps1', '-WarnOnly', '-Json')
    $jsonLines = @($result.Lines | Where-Object { $_ -clike 'SCOPE_JSON *' })
    $data = if ($jsonLines.Count -eq 1) { $jsonLines[0].Substring(11) | ConvertFrom-Json }
    Check 'WarnOnly 保留越界输出，退出码 0' ($result.ExitCode -eq 0 -and
        $result.Lines -ccontains 'SCOPE_VIOLATION b.ps1') $result.Text
    Check 'JSON 单行，字段类型及集合正确' ($null -ne $data -and $data.ok -is [bool] -and -not $data.ok -and
        $data.allowed -is [array] -and ($data.allowed -join ';') -ceq 'scripts/a.ps1' -and
        $data.changed.Count -eq 3 -and $data.extra.Count -eq 2 -and
        $data.extra -ccontains 'b.ps1' -and $data.extra -ccontains '目录/file with space.ps1') $result.Text

    $result = Invoke-Scope @('-Lab', $lab, '-Task', $task, '-Json')
    $data = if ($result.Lines[-1] -clike 'SCOPE_JSON *') { $result.Lines[-1].Substring(11) | ConvertFrom-Json }
    Check 'TASK 解析逗号、顿号、分号和换行' ($result.ExitCode -eq 0 -and $data.ok -eq $true -and
        $data.allowed.Count -eq 6 -and $data.allowed -ccontains 'not-changed.ps1' -and
        $data.allowed -ccontains 'another.ps1' -and $data.allowed -ccontains 'fourth.ps1') $result.Text
    Check 'MANIFEST 只读取新增与修改并去重' ($data.changed.Count -eq 3 -and
        $data.changed -ccontains 'scripts/a.ps1' -and $data.changed -ccontains 'b.ps1' -and
        $data.changed -ccontains '目录/file with space.ps1' -and $data.extra -is [array] -and $data.extra.Count -eq 0) $result.Text

    $result = Invoke-Scope @('-Lab', $lab, '-Allowed', $allAllowed, '-Task', (Join-Path $fixture 'missing.md'))
    Check 'Allowed 优先于 Task' ($result.ExitCode -eq 0 -and $result.Text -ceq 'SCOPE_OK') $result.Text

    '- 可改文件：<未指定，请父级确认>' | Set-Content -LiteralPath $task -Encoding UTF8
    $result = Invoke-Scope @('-Lab', $lab, '-Task', $task)
    Check 'TASK 缺少有效清单，退出码 3 并说明' ($result.ExitCode -eq 3 -and
        $result.Text -like 'SCOPE_ERROR *解析不到可改文件*') $result.Text

    $result = Invoke-Scope @('-Lab', $fixture, '-Allowed', 'a.ps1')
    Check '缺少 MANIFEST 时报告输入错误' ($result.ExitCode -eq 3 -and $result.Text -like 'SCOPE_ERROR *MANIFEST.md*') $result.Text

    # 实际初始化空仓库并暂存文件，全程在本地完成。
    $env:GIT_CONFIG_GLOBAL = Join-Path $fixture 'unused.gitconfig'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $gitLab = Join-Path $fixture 'git lab'
    $null = New-Item -ItemType Directory -Path $gitLab
    & git -C $gitLab init --quiet --template=
    if ($LASTEXITCODE -ne 0) { throw '无法初始化 Git 测试夹具。' }

    $result = Invoke-Scope @('-Lab', $gitLab, '-Allowed', 'a.ps1', '-Json')
    $data = if ($result.Lines[-1] -clike 'SCOPE_JSON *') { $result.Lines[-1].Substring(11) | ConvertFrom-Json }
    Check '干净 Git 仓库返回空改动数组' ($result.ExitCode -eq 0 -and $data.changed -is [array] -and
        $data.changed.Count -eq 0 -and $result.Lines[0] -ceq 'SCOPE_OK') $result.Text

    $subdir = Join-Path $gitLab '目录'
    $null = New-Item -ItemType Directory -Path $subdir
    New-Item -ItemType File -Path (Join-Path $subdir 'allow file.ps1'), (Join-Path $subdir 'extra file.ps1'),
        (Join-Path $gitLab 'staged.ps1') | Out-Null
    '## 新增', '- ignored.ps1' | Set-Content -LiteralPath (Join-Path $gitLab 'MANIFEST.md') -Encoding UTF8
    & git -C $gitLab add -- staged.ps1
    if ($LASTEXITCODE -ne 0) { throw '无法暂存 Git 测试文件。' }

    $result = Invoke-Scope @('-Lab', $gitLab, '-Allowed', '目录\allow file.ps1;MANIFEST.md', '-Json')
    Check 'Git 优先，逐文件读取 Unicode 未跟踪路径和暂存路径' ($result.ExitCode -eq 2 -and
        $result.Lines.Count -eq 3 -and $result.Lines -ccontains 'SCOPE_VIOLATION 目录/extra file.ps1' -and
        $result.Lines -ccontains 'SCOPE_VIOLATION staged.ps1') $result.Text

    Move-Item -LiteralPath (Join-Path $gitLab 'staged.ps1') -Destination (Join-Path $gitLab 'renamed.ps1')
    & git -C $gitLab add --intent-to-add -- renamed.ps1
    if ($LASTEXITCODE -ne 0) { throw '无法准备 Git 重命名测试夹具。' }
    $result = Invoke-Scope @('-Lab', $gitLab, '-Allowed', '目录/allow file.ps1;目录/extra file.ps1;MANIFEST.md')
    Check 'Git 重命名检查源路径和目标路径' ($result.ExitCode -eq 2 -and $result.Lines.Count -eq 2 -and
        $result.Lines -ccontains 'SCOPE_VIOLATION staged.ps1' -and $result.Lines -ccontains 'SCOPE_VIOLATION renamed.ps1') $result.Text
} finally {
    $env:GIT_CONFIG_GLOBAL = $oldGlobalConfig
    $env:GIT_CONFIG_NOSYSTEM = $oldNoSystem
    if (Test-Path -LiteralPath $fixture) {
        $resolved = (Resolve-Path -LiteralPath $fixture).ProviderPath
        if ((Split-Path -Parent $resolved) -eq $root -and (Split-Path -Leaf $resolved) -eq $fixtureName) {
            Remove-Item -LiteralPath $resolved -Recurse -Force
        }
    }
}

if ($script:failed -gt 0) {
    Write-Output 'VERIFY_FAIL'
    exit 1
}
Write-Output 'VERIFY_PASS'
exit 0
