$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$merge = Join-Path $root 'scripts\merge-labs.ps1'
$base = Join-Path $root ('.doc-review-verify-' + [guid]::NewGuid().ToString('N'))
$powershell = Join-Path $PSHOME ((Get-Process -Id $PID).ProcessName + '.exe')
$pass = 0
$fail = 0
function Check([string]$name, [bool]$ok) {
  if ($ok) { Write-Output "PASS  $name"; $script:pass++ }
  else { Write-Output "FAIL  $name"; $script:fail++ }
}
function WriteUtf8([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($true)))
}
function NewLab([string]$name, [hashtable]$files) {
  $dir = Join-Path $base $name
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  foreach ($file in $files.Keys) { WriteUtf8 (Join-Path $dir $file) $files[$file] }
  $manifest = @('# MANIFEST', '', '## 新增') + @($files.Keys | Sort-Object | ForEach-Object { "- $_" })
  WriteUtf8 (Join-Path $dir 'MANIFEST.md') ($manifest -join "`n")
  return $dir
}
function InvokeMerge([string]$name, [string]$source, [string[]]$options) {
  $merged = Join-Path $base $name
  $output = & $powershell -NoProfile -ExecutionPolicy Bypass -File $merge -Merged $merged -From $source @options
  $code = $LASTEXITCODE
  [pscustomobject]@{ Code = $code; Output = $output; Report = (Join-Path $merged 'DOC-REVIEW.md') }
}

try {
  $labA = NewLab 'a' @{
    'guide.md' = @'
`delegate.ps1`, `-WaitSeconds`, `MODEL_SWITCH`, `TASK.md`.
`delegate.ps1` 共 2 行。
`items.json` ≥1 项。

```powershell
.\delegate.ps1 -WaitSeconds 2
ignored.ps1
```
'@
    'delegate.ps1' = 'param([int]$WaitSeconds)' + "`n" + '# MODEL_SWITCH TASK.md'
    'items.json' = '[{"name":"a"},{"name":"b"}]'
  }
  $labB = NewLab 'b' @{ 'example.md' = @'
`ghost.ps1`

```text
.\ghost.ps1
```

```json
{"script":"phantom.ps1"}
```

`items.json` 共 3 项。
还有 ≥12 项。
'@ }
  $sources = "a=$labA;b=$labB"
  $review = InvokeMerge 'review' $sources @('-DocReview')
  Write-Output ($review.Output | Where-Object { $_ -like 'DOC_*' })
  Check 'advisory exit 0' ($review.Code -eq 0)
  Check 'inline missing symbol' ($review.Output -ccontains 'DOC_SYMBOL_MISSING ghost.ps1 <- example.md')
  Check 'PowerShell-style script in text fence' ($review.Output -ccontains 'DOC_FILE_MISSING   ghost.ps1 <- example.md')
  Check 'script in JSON fence' ($review.Output -ccontains 'DOC_FILE_MISSING   phantom.ps1 <- example.md')
  Check 'numeric mismatch' ($review.Output -ccontains 'DOC_NUMBER_MISMATCH 共 3 项 vs 2 <- example.md')
  Check 'report exists' (Test-Path -LiteralPath $review.Report)
  $report = Get-Content -LiteralPath $review.Report -Raw -Encoding UTF8
  foreach ($heading in @('符号缺失', '脚本缺失', '数字对不上', '已核对')) {
    Check "report heading $heading" ($report -match "(?m)^## $heading\r?$")
  }
  Check 'unresolved number is listed' ($report -match '≥12 项.*待人工判断')
  Check 'lower bound counts as verified' ($report -match '数字 ≥1 项 vs 2')
  Check 'file line count is verified' ($report -match '数字 共 2 行 vs 2')

  $strict = InvokeMerge 'strict' $sources @('-DocReview', '-DocStrict')
  Check 'strict missing symbol exit 4' ($strict.Code -eq 4)
  WriteUtf8 (Join-Path $labB 'example.md') @'
```powershell
.\ghost.ps1
```
'@
  $scriptOnly = InvokeMerge 'script-only' $sources @('-DocReview', '-DocStrict')
  Check 'strict script-only warning exits 0' ($scriptOnly.Code -eq 0 -and $scriptOnly.Output -ccontains 'DOC_FILE_MISSING   ghost.ps1 <- example.md')
  WriteUtf8 (Join-Path $labB 'example.md') '使用 `delegate.ps1`。'
  $clean = InvokeMerge 'clean' $sources @('-DocReview', '-DocStrict')
  Write-Output ($clean.Output | Where-Object { $_ -like 'DOC_*' })
  Check 'clean review marker' ($clean.Output -ccontains 'DOC_REVIEW_OK')
  Check 'strict clean exit 0' ($clean.Code -eq 0)
  $repeat = InvokeMerge 'clean' $sources @('-DocReview', '-DocStrict')
  Check 'repeat review ignores its own report' ($repeat.Code -eq 0 -and $repeat.Output -ccontains 'DOC_REVIEW_OK')
  $plain = InvokeMerge 'plain' $sources @()
  Check 'plain exit 0' ($plain.Code -eq 0)
  Check 'plain merge creates no report' (-not (Test-Path -LiteralPath $plain.Report))
} finally {
  if (Test-Path -LiteralPath $base) {
    $resolved = (Resolve-Path -LiteralPath $base).ProviderPath
    if ($resolved -eq $base -and [System.IO.Path]::GetDirectoryName($resolved) -eq $root) {
      Remove-Item -LiteralPath $resolved -Recurse -Force
    }
  }
}
if ($fail) { Write-Output "VERIFY_FAIL ($fail failed)"; exit 1 }
Write-Output "VERIFY_PASS ($pass checks)"
exit 0
