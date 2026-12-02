[CmdletBinding(DefaultParameterSetName = 'Lab')]
param(
  [Parameter(Mandatory, ParameterSetName = 'Lab')][string]$Lab,
  [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
  [Parameter(Mandatory)][string]$Run,
  [ValidateRange(0, 2147483647)][int]$Timeout = 1800,
  [ValidateRange(1, 2147483647)][int]$Interval = 2
)

$labRoot = if ($env:DSH_LAB_ROOT) { $env:DSH_LAB_ROOT } else { 'C:\deepseek\.dsh\lab' }
$labDir = if ($PSCmdlet.ParameterSetName -eq 'Lab') { Join-Path $labRoot $Lab } else { $Path }
if (-not (Test-Path -LiteralPath $labDir -PathType Container)) {
  [Console]::Error.WriteLine("lab 目录不存在：$labDir")
  exit 2
}
$runsDir = Join-Path (Resolve-Path -LiteralPath $labDir).ProviderPath 'runs'
$markers = @((Join-Path $runsDir "$Run.aborted.md"), (Join-Path $runsDir "$Run.final.md"))
$timer = [Diagnostics.Stopwatch]::StartNew()
while ($true) {
  foreach ($marker in $markers) {
    if (Test-Path -LiteralPath $marker -PathType Leaf) {
      Write-Output $marker
      exit 0
    }
  }
  $remaining = $Timeout * 1000L - $timer.ElapsedMilliseconds
  if ($remaining -le 0) { break }
  Start-Sleep -Milliseconds ([int][Math]::Min(2147483647L, [Math]::Min($remaining, $Interval * 1000L)))
}
Write-Output "TIMEOUT $Run"
exit 3
