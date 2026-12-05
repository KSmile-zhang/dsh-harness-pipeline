param(
    [string]$TemplatePath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'templates\TASK-template-refactor.md')
)

$ErrorActionPreference = 'Stop'
$script:failCount = 0

function Check {
    param([string]$Name, [bool]$Passed)

    if ($Passed) {
        Write-Output "PASS  $Name"
    } else {
        Write-Output "FAIL  $Name"
        $script:failCount++
    }
}

$hasTemplate = Test-Path -LiteralPath $TemplatePath -PathType Leaf
Check 'TASK-template-refactor.md 存在' $hasTemplate

# Markdown 允许带或不带 BOM，两种情况都严格校验 UTF-8。
$utf8 = [System.Text.UTF8Encoding]::new($false, $true)
$template = ''
$validMarkdown = $false
if ($hasTemplate) {
    $resolvedTemplate = (Resolve-Path -LiteralPath $TemplatePath).ProviderPath
    try {
        $template = $utf8.GetString([System.IO.File]::ReadAllBytes($resolvedTemplate)).TrimStart([char]0xFEFF)
        $validMarkdown = $true
    } catch [System.Text.DecoderFallbackException] {
        Write-Output 'Markdown 含无效的 UTF-8 字节'
    }
}
Check 'Markdown 为有效 UTF-8（BOM 可选）' $validMarkdown

# 按二级标题限定断言范围，避免其他段落的关键词误过检查。
$sections = @{}
foreach ($section in [regex]::Matches($template, '(?ms)^## ([^\r\n]+)\r?\n(.*?)(?=^## |\z)')) {
    $sections[$section.Groups[1].Value] = $section.Groups[2].Value
}
$goal = $sections['目标']
$baseline = $sections['基线（父级已冻结，禁止改动）']
$boundary = $sections['边界']
$acceptance = $sections['验收']
$delivery = $sections['交付']

Check '目标含模块拆分、薄封装和对外契约不变' (
    $goal -match '<原实现>.*<N 个模块>.*薄封装' -and $goal -match '对外契约不变'
)
Check '基线由父级在改动前冻结到 baseline/，含 N 份 JSON/文本' (
    $baseline -match '父级.*改动前.*N 份 JSON/文本.*baseline/'
)
Check '基线要求逐条比对 id|confidence|score' (
    $baseline -match '逐条比对.*id\|confidence\|score'
)
Check '边界逐项列出可改文件' ($boundary -match '可改文件.*逐项列出')
Check '边界禁止改旧验收脚本、调用方入口和基线' (
    $boundary -match '禁止改.*旧验收脚本.*调用方入口.*baseline/'
)
Check '边界禁止顺手优化 JSON 字段顺序、键名或退出码' (
    $boundary -match '禁止.*顺手优化.*JSON.*字段顺序.*键名.*退出码'
)
Check '验收要求新旧输出逐条 diff 为 0 条差异' (
    $acceptance -match '新旧输出逐条 diff 为 0 条差异'
)
Check '验收含比对脚本命令和基线、新输出参数' (
    $acceptance -match '(?m)^\s*powershell\b[^\r\n]* -File \S+\.ps1 -Baseline \S+ -Actual \S+\s*$'
)
Check '验收要求旧回归用例全绿' ($acceptance -match '旧回归.*全绿')
Check '验收要求逐个 import 且无循环依赖' (
    $acceptance -match '逐个 import.*无循环依赖'
)
Check '交付要求模块清单、每模块行数和比对实际输出' (
    $delivery -match '模块清单.*每模块行数.*比对.*实际输出'
)

# PowerShell 脚本必须带 UTF-8 BOM，且正文必须能严格解码。
$scriptBytes = [System.IO.File]::ReadAllBytes($PSCommandPath)
$hasBom = $scriptBytes.Length -ge 3 -and
    $scriptBytes[0] -eq 0xEF -and $scriptBytes[1] -eq 0xBB -and $scriptBytes[2] -eq 0xBF
$validScript = $false
if ($hasBom) {
    try {
        $null = $utf8.GetString($scriptBytes, 3, $scriptBytes.Length - 3)
        $validScript = $true
    } catch [System.Text.DecoderFallbackException] {
        Write-Output 'PowerShell 脚本含无效的 UTF-8 字节'
    }
}
Check 'refactor-template-verify.ps1 为 UTF-8 带 BOM' $validScript

$parseErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$null, [ref]$parseErrors)
Check "refactor-template-verify.ps1 Parser 错误数为 0（实际 $($parseErrors.Count)）" ($parseErrors.Count -eq 0)
$parseErrors | ForEach-Object { Write-Output $_.Message }

if ($script:failCount -gt 0) {
    Write-Output "VERIFY_FAIL ($script:failCount failed)"
    exit 1
}

Write-Output 'VERIFY_PASS'
exit 0
