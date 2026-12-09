$ErrorActionPreference = 'Stop'
$bytes = [IO.File]::ReadAllBytes($PSCommandPath)
if ([BitConverter]::ToString($bytes, 0, 3) -ne 'EF-BB-BF') { throw 'Expected UTF-8 BOM for Windows PowerShell 5.1' }
$root = Split-Path -Parent $PSScriptRoot
$shared = @('-Stage', '-Perm full -ReadOnlyReview', '权限不等于写许可', '实际调用视觉 Read',
    '首行', 'VISION_OK <path>', 'VISION_UNAVAILABLE <path> <原因>', '独特锚点',
    '停止该图全部视觉结论', '不写 REVIEW.md 或 RESULT.md', 'delegate.ps1 -Resume <session-id>',
    '上轮结构化结论、缺陷编号和新截图清单', '原生一次性 subagent 不得承诺可追问',
    '两种续评都须对新图重新执行上述逐图门禁', '-Agent claude -Perm read-only -ReadOnlyReview',
    '工单独立行写 `DSH_VISION_IMAGE: <lab相对路径>`，每图一行，可多张',
    'run-agent 将确切路径文本与对应 image block 绑定', '实际看到绑定到该路径的附件像素并核对调用方的独特锚点',
    '无需声称文件 Read 成功', '附件未到达、无法解码、路径绑定不清或锚点不符',
    '无图片指令时沿用旧文本模式', '未声明显式附件的图必须逐图实际调用视觉 Read',
    '来源不明附件不算像素证据', '禁止用 DOM、源码或文件名推断像素',
    '工具不存在、空返回、错图、缺图或无法辨认锚点', '整单视觉未验收')
foreach ($file in 'SKILL.md', 'templates/REVIEW-prompt.md') {
    $text = Get-Content -LiteralPath (Join-Path $root $file) -Raw -Encoding UTF8
    $required = $shared
    if ($file -eq 'SKILL.md') {
        $required += @('截图先用 `-Stage` 复制进 lab，工单只给相对路径', '该图直接失败，不回退到 Read')
    } else {
        $required += @('截图输入清单', '截图相对路径 | 视口宽×高（CSS px） | 页面状态',
            '直接输出 VISION_UNAVAILABLE，不回退到 Read', '必须输出 VISION_UNAVAILABLE',
            'DOM 指标 | 视觉结论', '不得关闭已有编号',
            '缺陷编号 | 缺陷矩形 (x, y, width, height)', '预置不同的可见锚点')
        foreach ($header in 'VISION_OK <path>', 'VISION_UNAVAILABLE <path> <原因>') {
            if ($text -cnotmatch ('(?m)^' + [regex]::Escape($header) + '\r?$')) { throw "${file}: $header must start a record" }
        }
    }
    foreach ($term in $required) {
        if (-not $text.Contains($term)) { throw "${file}: missing $term" }
    }
}
Write-Output 'PASS visual-review-verify'
