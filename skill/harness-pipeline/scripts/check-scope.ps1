[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Lab,
    [string]$Task,
    [string]$Allowed,
    [switch]$WarnOnly,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Read-TaskPaths([string]$Path) {
    $inList = $false
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        if ($line -match '^\s*-\s+(?:唯一)?可改文件[ \t]*[：:](.*)$') {
            $inList = $true
            $Matches[1]
        } elseif ($inList) {
            # 换行清单遇到空行、标题或下一个字段时结束。
            if ($line -match '^\s*(?:$|#|> |[-*+]\s+[^`]*[：:])') {
                break
            }
            $line -replace '^\s*[-*+]\s+', ''
        }
    }
}

function Read-ManifestPaths([string]$Path) {
    $inSection = $false
    $foundSection = $false
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        if ($line -match '^\s*#{1,2}\s+') {
            $inSection = $line -match '^\s*##\s+(新增|修改)(?:\s|[（(]|$)'
            $foundSection = $foundSection -or $inSection
        } elseif ($inSection -and $line -match '^\s*-\s+(.+)$') {
            $entry = $Matches[1].Trim()
            if ($entry.StartsWith('…') -or $entry.StartsWith('...')) {
                throw 'MANIFEST.md 的改动清单已截断，无法检查范围。'
            }
            if ($entry -and $entry -ne '无') {
                $entry -replace '^`(.+)`$', '$1'
            }
        }
    }
    if (-not $foundSection) {
        throw 'MANIFEST.md 缺少「新增」或「修改」节。'
    }
}

function Read-GitPaths([string]$Directory) {
    # 在 lab 内以 -C . 执行，避免拼接带空格的路径。NUL 分隔保留 Git 的原始路径。
    $git = Get-Command git -CommandType Application | Select-Object -First 1
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $git.Source
    $start.WorkingDirectory = $Directory
    $start.Arguments = '--no-optional-locks -C . status --porcelain=v1 -z --untracked-files=all --ignore-submodules=none'
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $status = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) {
            throw "git status 执行失败，退出码 $($process.ExitCode)。"
        }
    } finally {
        $process.Dispose()
    }

    $records = $status.Split([char]0)
    for ($i = 0; $i -lt ($records.Count - 1); $i++) {
        $record = $records[$i]
        $record.Substring(3)
        # 重命名或复制记录包含第二个路径，只有重命名会移除源路径。
        $kind = $record.Substring(0, 2)
        if ($kind -match '[RC]') {
            $i++
            if ($kind.Contains('R')) {
                $records[$i]
            }
        }
    }
}

function Normalize-Path([string]$Path) {
    return ($Path.Replace('\', '/') -replace '^(?:\./)+', '')
}

try {
    $comparer = if ([IO.Path]::DirectorySeparatorChar -eq '\') {
        [StringComparer]::OrdinalIgnoreCase
    } else {
        [StringComparer]::Ordinal
    }
    $allowedSet = [Collections.Generic.HashSet[string]]::new($comparer)
    $changedSet = [Collections.Generic.HashSet[string]]::new($comparer)

    # 显式传入 -Allowed 时优先使用它，空清单也应报错。
    $entries = if ($PSBoundParameters.ContainsKey('Allowed')) {
        $Allowed
    } elseif ($Task) {
        Read-TaskPaths $Task
    }
    foreach ($line in $entries) {
        # 行内代码、行号备注及占位符内的分隔符不拆开。
        foreach ($entry in [regex]::Matches($line, '(?:`[^`\r\n]+`(?:[ \t]*[（(][^）)\r\n]*[）)])?|<[^>\r\n]+>|[^,，、;；\r\n])+')) {
            $path = $entry.Value.Trim() -replace '^`([^`]+)`(?:\s*[（(].*[）)])?$', '$1'
            if ($path -and $path -ne '无' -and $path -notmatch '^<.*>$') {
                $null = $allowedSet.Add((Normalize-Path $path))
            }
        }
    }
    if ($allowedSet.Count -eq 0 -or $allowedSet.Contains('')) {
        throw '解析不到可改文件，请提供 -Allowed 或在 -Task 中填写「- 可改文件：」。'
    }

    $labItem = Get-Item -LiteralPath $Lab -Force
    if ($labItem -isnot [IO.DirectoryInfo]) {
        throw "Lab 必须是目录：$Lab"
    }
    $paths = if (Test-Path -LiteralPath (Join-Path $labItem.FullName '.git')) {
        Read-GitPaths $labItem.FullName
    } else {
        Read-ManifestPaths (Join-Path $labItem.FullName 'MANIFEST.md')
    }
    foreach ($path in $paths) {
        $null = $changedSet.Add((Normalize-Path $path))
    }
} catch {
    Write-Output "SCOPE_ERROR $($_.Exception.Message)"
    exit 3
}

$allowedPaths = @($allowedSet | Sort-Object -CaseSensitive)
$changedPaths = @($changedSet | Sort-Object -CaseSensitive)
$extraPaths = @($changedPaths | Where-Object { -not $allowedSet.Contains($_) })
$ok = $extraPaths.Count -eq 0

if ($ok) {
    Write-Output 'SCOPE_OK'
} else {
    foreach ($path in $extraPaths) {
        Write-Output "SCOPE_VIOLATION $path"
    }
}

if ($Json) {
    $result = [ordered]@{ ok = $ok; allowed = $allowedPaths; changed = $changedPaths; extra = $extraPaths }
    Write-Output ('SCOPE_JSON ' + (ConvertTo-Json -InputObject $result -Compress))
}

if (-not $ok -and -not $WarnOnly) { exit 2 }
exit 0
