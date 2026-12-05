param([string]$SkillPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'SKILL.md'))

$ErrorActionPreference = 'Stop'
$skill = Get-Content -LiteralPath $SkillPath -Raw -Encoding UTF8
$passed = 0
$failed = 0

function Get-Section([string]$Title) {
    $pattern = '(?ms)^## ' + [regex]::Escape($Title) + '\r?\n(.*?)(?=^## |\z)'
    [regex]::Match($skill, $pattern).Groups[1].Value
}

function Check([string]$Name, [string]$Content, [string]$Pattern) {
    $match = [regex]::Match($Content, $Pattern)
    if ($match.Success) {
        $script:passed++
        Write-Output "PASS $Name | 期望 $Pattern | 实际 $($match.Value)"
    } else {
        $script:failed++
        Write-Output "FAIL $Name | 期望 $Pattern | 实际 未匹配"
    }
}

$rules = Get-Section '知识库 / 服务类任务（2026-12-05 实测）'
Check '源码根目录' $rules '派活前核实源码根目录'
Check '工单目录' $rules '分列「运行目录」和「改动目录」.*从改动目录确认能读到目标源码'
Check '阈值与取样' $rules '阈值/取样类任务'
Check '验证分支' $rules '该版本的真实样本跑一遍.*确认触发目标分支后再派单'
Check '性能验收' $rules '性能验收.*记录样本数与重复次数.*单次观测不能算 P95'
Check '百分位校验' $rules '多次观测的耗时.*verify-template\.ps1.*CheckPercentile.*P95'
Check '冷缓存' $rules '缓存类验收从空库起跑'
Check '上游调用' $rules '上游调用次数.*首请求让计数增加一次.*重复请求让计数保持不变'
Check '鉴权冒烟' $rules '鉴权冒烟每次使用独立会话库.*旧缓存会掩盖鉴权错误'
Check '鉴权反例请求' $rules '本次测试新建会话库.*无效凭据.*断言服务拒绝访问'
Check '并发改造' $rules '并发改造前先找出依赖串行顺序的旧断言'
Check '可改文件' $rules '这些断言所在的测试列入工单的「可改文件」'
Check '沙箱预检' $rules 'Windows 沙箱预检要真跑构建.*spawn EPERM'
Check '构建与临时目录' $rules '沙箱里执行 `npm run build`.*pytest 临时目录.*可继承的 ACL.*WinError 5'
Check '截图驱动' $rules '截图验收先验证浏览器驱动可解析'
Check '截图数量门槛' $rules '父级用固定样例校准截图数量门槛.*worker 不得自行降低门槛'
Check '截图结果' $rules '分别记录「图是否生成」和「脚本退出码」'
Check '服务清理' $rules '按 PID 清理服务，禁用 `taskkill /IM`'

if ($failed) {
    Write-Output "VERIFY_FAIL ($passed passed, $failed failed)"
    exit 1
}
Write-Output "VERIFY_PASS ($passed checks)"
exit 0
