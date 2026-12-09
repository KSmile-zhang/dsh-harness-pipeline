param([string]$FixPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\fix-issue.ps1'))
$ErrorActionPreference = 'Stop'
$temp = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')))).FullName
$oldLab = $env:DSH_LAB_ROOT
try {
  $env:DSH_LAB_ROOT = $temp
  $copy = Join-Path $temp 'fix-issue.ps1'
  $source = Get-Content -Raw -Encoding UTF8 -LiteralPath $FixPath
  $literal = "'C:\deepseek\publish\dsh-harness-pipeline'"
  if (-not $source.Contains($literal)) { throw 'Cannot isolate repository path' }
  $source.Replace($literal, '$PSScriptRoot') | Set-Content $copy -Encoding UTF8
  Set-Content (Join-Path $temp 'gh-lib.ps1') ''
  Set-Content (Join-Path $temp 'delegate.ps1') @(
    '$runs = New-Item -Force -ItemType Directory (Join-Path $env:DSH_LAB_ROOT "issue-42/runs")'
    'Set-Content (Join-Path $runs.FullName "codex-final.md") $report -Encoding UTF8'
    '"status : done exit=0"'
  )
  $suite = New-Item -ItemType Directory (Join-Path $temp 'tests')
  Set-Content (Join-Path $suite.FullName 'fixture-verify.ps1') 'exit 0'
  function git {
    $global:LASTEXITCODE = 0
    if ($args -contains 'status') { if ($changed) { ' M example' }; return }
    if ($args -contains 'rev-parse') { 'abc123'; return }
    if ($args -contains 'push') { $calls.Add('push'); return }
    if ($args -notcontains 'add' -and $args -notcontains 'commit') { throw "Unexpected git $args" }
  }
  function Invoke-Gh($Arguments) {
    $calls.Add(($Arguments -join ' '))
    return '{"number":42,"state":"OPEN","labels":[{"name":"feedback"},{"name":"needs-human"}],"title":"test","body":"test"}', 0
  }
  foreach ($changed in @($true, $false)) {
    foreach ($case in @(
      @('missing','unknown'), @('PROGRESS 剩余=0.5','unknown'), @('PROGRESS 剩余=999999999999999999999999','unknown'),
      @('PROGRESS 已完成=1 剩余=2','2'), @('PROGRESS 已完成=1 剩余=0','0')
    )) {
      $report, $expected = $case
      $calls = [Collections.Generic.List[string]]::new()
      $output = @(& $copy -Issue 42 -Force)
      $code = $LASTEXITCODE
      $close = $expected -eq '0'
      $unknown = $expected -eq 'unknown'
      $comments = @($calls -like 'issue comment *')
      if ($code -ne 0 -or ($calls.Contains('push') -ne $changed) -or
          @($calls -like 'issue close *').Count -ne [int]$close -or
          @($calls -like '*--json labels').Count -ne [int]$close -or
          @($calls -like '*--remove-label needs-human').Count -ne [int]$close -or
          @($calls -like '*--add-label needs-human').Count -ne [int]$unknown -or
          ($unknown -and ($comments.Count -ne 2 -or $comments[1] -notmatch 'PROGRESS.*人工')) -or
          (-not $close -and $output -cnotcontains "PARTIAL #42 abc123 剩余=$expected") -or
          ($close -and $changed -and $output -cnotcontains 'FIXED #42 abc123')) {
        throw "FAIL changed=$changed report=$report exit=$code output=$output calls=$calls"
      }
      "PASS changed=$changed report=$report"
    }
  }
} finally {
  $env:DSH_LAB_ROOT = $oldLab
  if ((Split-Path -Parent (Resolve-Path $temp).Path) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
      (Split-Path -Leaf $temp) -match '^[a-f0-9]{32}$') { Remove-Item -LiteralPath $temp -Recurse -Force }
}
Write-Output 'VERIFY_PASS'
