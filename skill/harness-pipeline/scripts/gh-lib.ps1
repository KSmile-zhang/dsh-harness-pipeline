function Get-GhExe {
  if ($env:DSH_GH_EXE -and (Test-Path -LiteralPath $env:DSH_GH_EXE -PathType Leaf)) {
    return $env:DSH_GH_EXE
  }

  $command = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($command) {
    return $command.Source
  }

  $wingetGh = 'C:\Users\jason\AppData\Local\Microsoft\WinGet\Packages\GitHub.cli_Microsoft.Winget.Source_8wekyb3d8bbwe\bin\gh.exe'
  if (Test-Path -LiteralPath $wingetGh -PathType Leaf) {
    return $wingetGh
  }

  throw '找不到 gh，请先 winget install GitHub.cli'
}

function Invoke-Gh {
  param([Parameter(Mandatory = $true)][string[]]$Arguments)

  $ghExe = Get-GhExe
  $ErrorActionPreference = 'Continue'
  $PSNativeCommandUseErrorActionPreference = $false
  $global:LASTEXITCODE = 1
  $encoding = [Console]::OutputEncoding
  try {
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    $out = & $ghExe @Arguments 2>&1
    $code = $global:LASTEXITCODE
  } finally {
    [Console]::OutputEncoding = $encoding
  }
  return (($out | ForEach-Object { [string]$_ }) -join "`n"), $code
}
