param(
    [string]$TemplatePath = (Join-Path $PSScriptRoot '..\templates\TASK-template-corpus.md')
)

$ErrorActionPreference = 'Stop'
$template = Get-Content -LiteralPath $TemplatePath -Raw -Encoding UTF8

# 在对应章节内核对条款，避免其他章节的同名词掩盖漏项。
$sections = @{}
foreach ($section in [regex]::Matches($template, '(?ms)^## ([^\r\n]+)\r?\n(.*?)(?=^## |\z)')) {
    $sections[$section.Groups[1].Value] = $section.Groups[2].Value
}

$checks = @(
    ,@('先勘察（必做）', '只读勘察.*分目录真实条数')
    ,@('先勘察（必做）', '实测条数')
    ,@('先勘察（必做）', '勘察结论放 <文件>')
    ,@('先勘察（必做）', '禁止凭目录名或直觉定阈值')
    ,@('许可与来源', 'source.*许可名称及版本.*CC BY-NC-SA 4\.0.*署名')
    ,@('许可与来源', 'SELECT\s+length\(note\)')
    ,@('许可与来源', 'ORDER BY note_length DESC')
    ,@('海外数据集', '下载前先测速')
    ,@('海外数据集', '直连不通.*镜像.*hf-mirror\.com')
    ,@('长任务', '增量落盘')
    ,@('长任务', '每 N 条 flush 一次到 <文件>')
    ,@('长任务', '中断时半成品可用')
    ,@('验收（自己跑到全绿再交）', '先看样本再写判据')
    ,@('验收（自己跑到全绿再交）', '每个断言打印实际值 vs 期望值')
)

$failures = 0
foreach ($check in $checks) {
    $heading, $pattern = $check
    $match = [regex]::Match([string]$sections[$heading], $pattern)
    if ($match.Success) {
        $status = 'PASS'
        $actual = $match.Value
    } else {
        $status = 'FAIL'
        $actual = '未匹配'
        $failures++
    }
    Write-Output "[$status] $heading | 实际值=$actual | 期望值（正则）=$pattern"
}
Write-Output "断言数=$($checks.Count) 失败数=$failures"
if ($failures -gt 0) { exit 1 }
