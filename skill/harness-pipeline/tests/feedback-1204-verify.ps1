$ErrorActionPreference = 'Stop'
$skillPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'SKILL.md'
$skill = Get-Content -LiteralPath $skillPath -Raw -Encoding UTF8
$script:passed = 0
$script:failed = 0

function Check([string]$Name, [bool]$Condition) {
  if ($Condition) {
    Write-Output "PASS $Name"
    $script:passed++
  } else {
    Write-Output "FAIL $Name"
    $script:failed++
  }
}

# 按小节核对，避免旧段落中的同名关键词误过验收。
$rules = [regex]::Match($skill, '(?ms)^## 实战规约（2026-12-04 · 一个 19 run 的项目）\r?\n(.*?)(?=^## |\z)')
$dispatch = [regex]::Match($skill, '(?ms)^## 快速派单\r?\n(.*?)(?=^## |\z)').Groups[1].Value
$rulesText = $rules.Groups[1].Value

Check '实战规约标题' $rules.Success
Check '实战规约共九条' ([regex]::Matches($rulesText, '(?m)^- \*\*').Count -eq 9)
Check 'Codex 崩溃信号' ($rulesText.Contains('turn.failed') -and $rulesText.Contains('thread not found'))
Check '崩溃后换新 lab' ($rulesText.Contains('新 `-Lab`'))
Check '只读沙箱拒绝及失败耗时' ($rulesText.Contains('Bash/Read') -and $rulesText.Contains('23 秒'))
Check '只读评审的两种做法' ($rulesText.Contains('-Stage') -and $rulesText.Contains('-Perm full') -and $rulesText.Contains('只读，不许改'))
Check '产物位置及派单输出' ($rulesText.Contains('<lab>\proj') -and $rulesText.Contains('ARTIFACT_ROOT') -and $rulesText.Contains('GIT_STATUS'))
Check '禁用逐帧 DOM 的两种交互方式' ($rulesText.Contains('3D') -and $rulesText.Contains('hover()') -and $rulesText.Contains('boundingBox'))
Check '按下后校验状态并重试' ($rulesText.Contains('按下后校验状态') -and $rulesText.Contains('重试'))
Check '禁改清单及收单比对' ($rulesText.Contains('禁改清单') -and $rulesText.Contains('check-scope.ps1'))
Check 'junction 绕过 npm ci' ($rulesText.Contains('node_modules') -and $rulesText.Contains('junction') -and $rulesText.Contains('npm ci'))
Check '核查链接类型和目标' ($rulesText.Contains('LinkType') -and $rulesText.Contains('Target'))
Check 'pkill 自匹配及解决方式' ($rulesText.Contains('pkill -f') -and $rulesText.Contains('自身命令行') -and $rulesText.Contains('字符类') -and $rulesText.Contains('PID'))
Check 'Claude 视觉验收及父级结构化结论' ($rulesText.Contains('不能读图') -and $rulesText.Contains('截图验收必须派 Claude') -and $rulesText.Contains('父级只读') -and $rulesText.Contains('结构化结论'))
Check 'Gradle/AGP 测速和镜像' ($rulesText.Contains('先测速') -and $rulesText.Contains('Gradle 用腾讯') -and $rulesText.Contains('AGP 用阿里'))
Check '派单小节有范围检查命令' ($dispatch -match '(?m)^\.\\scripts\\check-scope\.ps1 -Lab \$artifactRoot -Task \$taskPath -Json\r?$')
Check '范围检查参数已登记' ($dispatch.Contains('-Allowed') -and $dispatch.Contains('-WarnOnly') -and $dispatch.Contains('-Json'))
Check '范围检查结果标记已说明' ($dispatch.Contains('SCOPE_OK') -and $dispatch.Contains('SCOPE_VIOLATION') -and $dispatch.Contains('SCOPE_JSON'))
Check 'wait-run 退出摘要已说明' ($dispatch -match 'wait-run\.ps1` 退出前打印一行 `RESULT_JSON')
Check 'result 字段已说明' ($dispatch.Contains('`result` 表示'))
Check 'verify_ok 字段已说明' ($dispatch.Contains('`verify_ok` 表示'))
Check 'turn_failed 字段已说明' ($dispatch.Contains('`turn_failed` 表示'))
Check 'turns 字段已说明' ($dispatch.Contains('`turns` 统计'))

if ($script:failed -gt 0) {
  Write-Output "VERIFY_FAIL ($script:passed passed, $script:failed failed)"
  exit 1
}
Write-Output "VERIFY_PASS ($script:passed checks)"
exit 0
