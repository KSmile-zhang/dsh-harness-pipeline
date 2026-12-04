$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$path = Join-Path $root 'SKILL.md'
$bytes = [IO.File]::ReadAllBytes($path)
$text = [Text.Encoding]::UTF8.GetString($bytes)
$lines = $text -split "`r?`n"
$script:fail = 0
$script:n = 0
function Check($name, $ok) {
  $script:n++
  if ($ok) { Write-Output "PASS $name" } else { Write-Output "FAIL $name"; $script:fail++ }
}
function Section($title) {
  $i = [Array]::IndexOf($lines, $title)
  if ($i -lt 0) { return -1 }
  $j = $lines.Length
  for ($k = $i + 1; $k -lt $lines.Length; $k++) { if ($lines[$k] -match '^## ') { $j = $k; break } }
  return ($j - $i)
}
$heads = @('## 并行扇出（完整版）', '## 前端 / 设计类任务派给 Claude（完整版）', '## 评审放在哪个检查点', '## 资料库 / 语料类任务')
foreach ($h in $heads) {
  Check "heading exists: $h" ($lines -contains $h)
  Check "section >=15 lines: $h" ((Section $h) -ge 15)
}
Check 'contains sonnet-5-5' ($text.Contains('sonnet-5-5'))
Check 'contains 库外名篇探针' ($text.Contains('库外名篇探针'))
Check 'contains 行数对账' ($text.Contains('行数对账'))
Check 'no C:\chatgpt' (-not $text.Contains('C:\chatgpt'))
Check 'no C:\deepseek\refs' (-not $text.Contains('C:\deepseek\refs'))
Check 'no sk- plaintext' (-not $text.Contains('sk-'))
Check 'no real project name' (-not ($text -cmatch 'bili'))
Check ('total lines >=380 (' + $lines.Length + ')') ($lines.Length -ge 380)
Check 'UTF-8 BOM' ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
Check 'agent table has corpus row' ($text.Contains('资料库 / 语料 / 建索引'))
Check 'corpus template referenced' ($text.Contains('templates\TASK-template-corpus.md'))
Check 'wrong model names flagged' ($text.Contains('unrecognized_model'))
Check 'no old duplicate heading' (-not ($lines -contains '## 并行扇出'))
if ($script:fail -eq 0) { Write-Output ('VERIFY_PASS (' + $script:n + ' checks)'); exit 0 }
Write-Output ('VERIFY_FAIL (' + $script:fail + ' failed)'); exit 1
