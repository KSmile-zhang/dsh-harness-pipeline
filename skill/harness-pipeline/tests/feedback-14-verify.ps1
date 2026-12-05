param([string]$SkillPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'SKILL.md'))

$ErrorActionPreference = 'Stop'
$skill = Get-Content -LiteralPath $SkillPath -Raw -Encoding UTF8
$passed = 0
$failed = 0

# 限定到对应二级标题，防止其他章节的旧规则掩盖漏项。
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

$rules = Get-Section '换方案 / 重构 / 数据类任务（2026-12-04 第二阶段）'
$dispatch = Get-Section '快速派单'
Check '换方案触发条件' $rules '用户改主意.*七项'
Check '形态和规模' $rules '形态（skill / app / 服务）、规模（数据量与并发）'
Check '技术与运行约束' $rules '是否用 LLM、数据库选型、许可、性能目标、部署方式'
Check '派单前提' $rules '七个答案齐全再派单'
Check '候选优先级' $rules '先看用户点名的候选，再看其余候选'
Check '候选适用范围' $rules '候选能用在哪一段.*?决策记录'
Check '选型结论' $rules '都无法满足.*?没有现成的'
Check '冻结快照' $rules '旧实现对应的输出冻结为 `baseline/` 快照'
Check '字段对照' $rules '相同输入.*?逐条比对关键字段'
Check '保护旧回归' $rules '旧回归脚本.*?禁改清单.*?每轮重跑'
Check '勘察后定阈值' $rules '先勘察.*?真实条数.*?再写验收阈值'
Check '数据镜像' $rules '海外数据集预留镜像'
Check '记录溯源' $rules '许可与来源写进记录字段'
Check '文本体检' $rules '自由文本字段定期.*?length\(\)'
Check '增量与中断' $rules '增量落盘.*?abort.*?半成品可用'
Check '用样本定判据' $rules '先看样本再写判据.*?同名即脏数据'
Check '断言输出' $rules '每个断言打印「期望 vs 实际」'
Check '默认服务配置' $rules '默认配置.*?mock.*?测试服务开关.*?VITE_USE_MOCK=0.*?指向真实服务'
Check '前端权限' $rules 'Claude 前端构建.*?-Perm workspace.*?跑不了.*?npm install.*?node.*?一开始就给 `-Perm full`'
Check '参数表权限登记' $dispatch '(?m)^\| `-Perm [^\r\n]+?Claude 前端构建.*?首次派单就给 `-Perm full`'
Check '快捷模板入口' $dispatch '重构或抽包工单使用 `templates\\TASK-template-refactor\.md`'

if ($failed) {
    Write-Output "VERIFY_FAIL ($passed passed, $failed failed)"
    exit 1
}
Write-Output "VERIFY_PASS ($passed checks)"
exit 0
