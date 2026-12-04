$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$path = Join-Path $root 'SKILL.md'
$bytes = [IO.File]::ReadAllBytes($path)
$text = [Text.Encoding]::UTF8.GetString($bytes)
$lines = $text -split "`r?`n"
$script:fail = 0
$script:n = 0
function Check([string]$name, [bool]$ok) {
  $script:n++
  if ($ok) { Write-Output "PASS $name" } else { Write-Output "FAIL $name"; $script:fail++ }
}
Check 'contains -DocReview' ($text.Contains('-DocReview'))
Check 'contains DOC-REVIEW.md' ($text.Contains('DOC-REVIEW.md'))
Check 'contains -DocStrict' ($text.Contains('-DocStrict'))
Check 'contains -PreReview' ($text.Contains('-PreReview'))
Check 'contains -PreReviewStrict' ($text.Contains('-PreReviewStrict'))
Check 'contains 自动触发 checkpoint A' ($text.Contains('检查点 A 已可自动触发'))
Check 'contains four doc review categories' ($text.Contains('符号缺失') -and $text.Contains('脚本缺失') -and $text.Contains('数字对不上') -and $text.Contains('已核对'))
Check 'contains exit 4 gate' ($text.Contains('exit 4') -and $text.Contains('不派单'))
Check 'contains worthwhile conditions' ($text.Contains('至少 3 张单') -and $text.Contains('跨模块') -and $text.Contains('会动接口'))
Check 'new content line budget' ($lines.Length -ge 529)
Check 'no C:\chatgpt' (-not $text.Contains('C:\chatgpt'))
Check 'no C:\deepseek\refs' (-not $text.Contains('C:\deepseek\refs'))
Check 'no sk- plaintext' (-not $text.Contains('sk-'))
Check 'no real project name' (-not ($text -cmatch 'bili'))
Check 'UTF-8 BOM' ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
if ($script:fail -eq 0) { Write-Output ('VERIFY_PASS (' + $script:n + ' checks)'); exit 0 }
Write-Output ('VERIFY_FAIL (' + $script:fail + ' failed)'); exit 1
