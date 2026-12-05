param(
  # 合并后的目标目录（第三份 lab，而不是原件）
  [Parameter(Mandatory = $true)][string]$Merged,
  # 形如 "lab-a=C:\...\lab-a;lab-b=C:\...\lab-b"；只给路径时用目录名做别名
  [Parameter(Mandatory = $true)][string]$From,
  # 合并后要跑的验收脚本（通常就是 verify.ps1）
  [string]$Verify = '',
  [string]$VerifyArgs = '',
  # 只检查不落盘
  [switch]$DryRun,
  # 合并后执行文档与实现对账
  [switch]$DocReview,
  # 文档符号缺失时以退出码 4 失败
  [switch]$DocStrict,
  # 对账时额外参照的目录（默认技能根目录；合并 lab 只有改动文件，靠它判断"符号是否存在"）
  [string]$DocScope = ''
)

$ErrorActionPreference = 'Stop'

# 流水线自己的叙事文件：每个 lab 各写各的，不算冲突，也不参与合并
function Test-PipelineArtifact([string]$file) {
  $f = $file.Replace('/', '\')
  if ($f -match '^runs\\') { return $true }
  if ($f -match '^MANIFEST') { return $true }
  if ($f -match '^(RESULT|TASK)[-_.\w]*\.md$') { return $true }
  return $false
}

function Read-ManifestFiles([string]$path) {
  if (-not (Test-Path $path)) { throw "找不到 MANIFEST：$path（先让那一轮跑完）" }
  $lines = Get-Content $path -Encoding UTF8
  $result = @{ added = @(); modified = @(); removed = @() }
  $section = ''
  foreach ($line in $lines) {
    if ($line -match '^##\s*(新增|修改|删除)') {
      $section = switch ($Matches[1]) {
        '新增' { 'added' }
        '修改' { 'modified' }
        '删除' { 'removed' }
      }
      continue
    }
    if ($line -match '^##\s') { $section = ''; continue }
    if ($section -and $line -match '^-\s+(.+)$') {
      $file = $Matches[1].Trim()
      if ($file -and $file -ne '无' -and -not $file.StartsWith('…')) {
        $result[$section] += $file
      }
    }
  }
  return $result
}

# --- 解析 -From ---
$sources = @()
foreach ($item in ($From -split ';')) {
  $entry = $item.Trim()
  if (-not $entry) { continue }
  $alias = $null
  $path = $entry
  if ($entry -match '^([^=]+)=(.+)$') { $alias = $Matches[1].Trim(); $path = $Matches[2].Trim() }
  if (-not (Test-Path $path)) { throw "来源不存在：$path" }
  $resolved = (Resolve-Path $path).Path
  if (-not $alias) { $alias = Split-Path $resolved -Leaf }
  $sources += [pscustomobject]@{ Alias = $alias; Root = $resolved }
}
if ($sources.Count -lt 2) { throw '至少要两个来源才谈得上合并（-From "a=...;b=...")' }

# --- 收集并断言不相交 ---
$owners = @{}
$conflicts = @()
foreach ($src in $sources) {
  $manifestPath = Join-Path $src.Root 'MANIFEST.md'
  $files = Read-ManifestFiles $manifestPath
  $changed = @(@($files.added) + @($files.modified) | Where-Object { -not (Test-PipelineArtifact $_) })
  $skipped = (@($files.added) + @($files.modified) | Where-Object { Test-PipelineArtifact $_ }).Count
  Write-Output ("[" + $src.Alias + "] 改动 " + $changed.Count + " 个文件（新增 " + @($files.added).Count + " / 修改 " + @($files.modified).Count + " / 删除 " + @($files.removed).Count + "；忽略流水线文件 " + $skipped + " 个）")
  foreach ($file in $changed) {
    $key = $file.Replace('/', '\').ToLowerInvariant()
    if ($owners.ContainsKey($key)) {
      $conflicts += ("  " + $file + "  ← " + $owners[$key] + " 与 " + $src.Alias + " 都改了")
    } else {
      $owners[$key] = $src.Alias
      $owners[$key + '#src'] = $src.Root
    }
  }
  $src | Add-Member -NotePropertyName Files -NotePropertyValue $changed -Force
}

if ($conflicts.Count -gt 0) {
  Write-Output 'MERGE_BLOCKED: 两份 lab 改了同一个文件，必须人工决定保留哪份'
  $conflicts | ForEach-Object { Write-Output $_ }
  exit 2
}
Write-Output '文件集不相交，可以合并'

if ($DryRun) {
  Write-Output 'DRY RUN: 未落盘'
  exit 0
}

# --- 合并到目标目录 ---
if (-not (Test-Path $Merged)) { New-Item -ItemType Directory -Force -Path $Merged | Out-Null }
$Merged = (Resolve-Path $Merged).Path
foreach ($src in $sources) {
  foreach ($file in $src.Files) {
    $relative = $file.Replace('/', '\')
    $from = Join-Path $src.Root $relative
    $to = Join-Path $Merged $relative
    if (-not (Test-Path $from)) {
      Write-Output ("MISSING: " + $file + "（" + $src.Alias + " 的 MANIFEST 里有，但磁盘上不存在）")
      continue
    }
    $dir = Split-Path $to -Parent
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Copy-Item $from $to -Force
    Write-Output ("  + " + $relative + "  (" + $src.Alias + ")")
  }
}

# --- 文档与实现对账 ---
if ($DocReview) {
  $report = Join-Path $Merged 'DOC-REVIEW.md'
  $files = @(Get-ChildItem -LiteralPath $Merged -Recurse -File | Sort-Object FullName)
  $docFiles = @($files | Where-Object { $_.Extension -eq '.md' -and $_.FullName -ne $report })
  $implFiles = @($files | Where-Object {
      $_.Extension.ToLowerInvariant() -in @('.ps1', '.js', '.mjs', '.py', '.json', '.yml')
    })
  $implText = @{}
  $parameterNames = @{}
  foreach ($impl in $implFiles) {
    $implText[$impl.FullName] = [string](Get-Content -LiteralPath $impl.FullName -Raw -Encoding UTF8)
    if ($impl.Extension -eq '.ps1') {
      $ast = [System.Management.Automation.Language.Parser]::ParseInput($implText[$impl.FullName], [ref]$null, [ref]$null)
      foreach ($parameter in $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] }, $true)) {
        $parameterNames['-' + $parameter.Name.VariablePath.UserPath] = $true
      }
    }
  }
  $missingSymbols = @()
  $missingScripts = @()
  $numberMismatches = @()
  $unresolvedNumbers = @()
  $checked = @()
  # 符号存在性要看"全量树"，合并 lab 只有改动文件，否则满屏假阳性。
  $scopeRoots = @($Merged)
  if (-not $DocScope) { $DocScope = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }
  if ($DocScope -and (Test-Path -LiteralPath $DocScope)) { $scopeRoots += (Resolve-Path -LiteralPath $DocScope).Path }
  $scopeFiles = @()
  foreach ($scopeRoot in ($scopeRoots | Sort-Object -Unique)) {
    # 测试目录里的字符串会把"缺失符号"伪装成存在，必须排除
    # 文档自身不能当成"符号存在"的证据；测试目录同理
    $scopeFiles += @(Get-ChildItem -LiteralPath $scopeRoot -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -ne '.md' -and $_.FullName -notmatch '\\tests?\\' })
  }
  $scopeNames = @($scopeFiles | ForEach-Object { $_.Name.ToLowerInvariant() } | Sort-Object -Unique)
  # 路径也要参与匹配：文档里写 templates\xxx.ps1 时，文件本身可能没在任何源码里出现过
  $scopePathText = @()
  foreach ($scopeRoot in ($scopeRoots | Sort-Object -Unique)) {
    $scopePathText += @(Get-ChildItem -LiteralPath $scopeRoot -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '\\tests?\\' } |
        ForEach-Object { $_.FullName.ToLowerInvariant().Replace('/', '\') })
  }
  $scopePathText = ($scopePathText -join "`n")
  # 参数名同样要收全量树，否则 -Target / -StopOnError 这类会假缺失
  foreach ($scopePs1 in @($scopeFiles | Where-Object { $_.Extension -eq '.ps1' })) {
    try {
      $scopeAst = [System.Management.Automation.Language.Parser]::ParseFile($scopePs1.FullName, [ref]$null, [ref]$null)
      foreach ($scopeParameter in $scopeAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] }, $true)) {
        $parameterNames['-' + $scopeParameter.Name.VariablePath.UserPath] = $true
      }
    } catch { }
  }
  $scopeText = [System.Text.StringBuilder]::new()
  foreach ($scopeFile in $scopeFiles) {
    # 运行日志可能记录了缺失符号，不能用日志正文证明符号存在。
    if ($scopeFile.Extension -eq '.log' -or $scopeFile.Length -gt 2MB) { continue }
    [void]$scopeText.AppendLine([string](Get-Content -LiteralPath $scopeFile.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue))
  }
  $scopeText = $scopeText.ToString()
  $symbolPattern = '^(?<token>-?[A-Za-z0-9_][A-Za-z0-9_.\\/-]*)$'
  $allImplText = ($implText.Values -join "`n")
  $implNames = @($implFiles | ForEach-Object { $_.Name.ToLowerInvariant() })
  $fencePattern = '(?im)^[ \t]{0,3}(?<fence>`{3,}|~{3,})(?<language>[^\r\n]*)\r?\n(?<body>(?s:.*?))^[ \t]{0,3}\k<fence>[`~]*[ \t]*\r?$'
  $filePattern = '(?i)[\w.-]+\.(?:ps1|js|mjs|py|json|yml)(?![\w.-])'

  foreach ($doc in $docFiles) {
    $relativeDoc = $doc.FullName.Substring($Merged.Length).TrimStart('\', '/')
    $text = [string](Get-Content -LiteralPath $doc.FullName -Raw -Encoding UTF8)
    $prose = [regex]::Replace($text, $fencePattern, '')
    # 负例行（"不可用：xxx"、"禁止 xxx"）不是缺失，是在提醒别用
    $prose = [regex]::Replace($prose, '(?m)^.*(?:不可用|禁止|不要|别用|unrecognized|拒绝).*$', '')
    foreach ($match in [regex]::Matches($prose, '(?<!`)(`+)([^`\s]+)\1(?!`)')) {
      $symbol = $match.Groups[2].Value
      if (-not $symbol) { continue }
      # 只把"像标识符/路径"的 token 当符号：纯数字、CSS 伪类、中文散文、占位符都不算
      $symbolMatch = [regex]::Match($symbol, $symbolPattern)
      if (-not $symbolMatch.Success) { continue }
      $token = $symbolMatch.Groups['token'].Value
      $looksLikeSymbol = ($token -match '\.') -or ($token -match '[\\/]') -or ($token -match '^-')
      if (-not $looksLikeSymbol) { continue }
      # 目录引用（runs/、templates/）不是符号
      if ($token -match '[\\/]$') { continue }
      # 时间/通配占位符是模式，不是真实文件
      if ($token -match '(?i)yyyy|MMdd|HHmm|\*|[<>]') { continue }
      $nameHit = $implNames -contains $token.ToLowerInvariant() -or $scopeNames -contains $token.ToLowerInvariant()
      $textHit = $allImplText.IndexOf($token, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                 $scopeText.IndexOf($token, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                 $scopePathText.Contains($token.ToLowerInvariant().Replace('/', '\'))
      if ($nameHit -or $textHit -or $parameterNames.ContainsKey($token)) { $checked += "符号 $token <- $relativeDoc" }
      else { $missingSymbols += "$token <- $relativeDoc" }
    }
    foreach ($block in [regex]::Matches($text, $fencePattern)) {
      if ($block.Groups['language'].Value.Trim() -notin @('powershell', 'json', 'text')) { continue }
      $firstLine = ($block.Groups['body'].Value -split '\r?\n', 2)[0]
      foreach ($fileMatch in [regex]::Matches($firstLine, $filePattern)) {
        $scriptName = $fileMatch.Value
        # 用户自己准备的清单文件（文档里的示例名），仓库里不该有
        if ($scriptName -in @('tasks.json')) { continue }
        if ($implNames -contains $scriptName.ToLowerInvariant() -or $scopeNames -contains $scriptName.ToLowerInvariant()) { $checked += "脚本 $scriptName <- $relativeDoc" }
        else { $missingScripts += "$scriptName <- $relativeDoc" }
      }
    }
    foreach ($line in ($prose -split '\r?\n')) {
      foreach ($number in [regex]::Matches($line, '(?<op>共|≥|>=|不少于|约)?[ \t]*(?<count>[0-9]+)[ \t]*(?<unit>项|条|个|行)(?<files>[ \t]*实现文件)?')) {
        $claim = $number.Value.Trim()
        $written = 0L
        $actual = $null
        if ($number.Groups['files'].Success -and $number.Groups['unit'].Value -in @('个', '项')) {
          $actual = $implFiles.Count
        } else {
          $names = @([regex]::Matches($line, $filePattern) | ForEach-Object { $_.Value } | Sort-Object -Unique)
          if ($names.Count -eq 1) {
            $targets = @($implFiles | Where-Object { $_.Name -eq $names[0] })
            if ($targets.Count -eq 1) {
              $target = $targets[0]
              if ($number.Groups['unit'].Value -eq '行') {
                $actual = @(Get-Content -LiteralPath $target.FullName -Encoding UTF8).Count
              } elseif ($target.Extension -eq '.json' -and $implText[$target.FullName].TrimStart().StartsWith('[')) {
                try {
                  $items = ConvertFrom-Json -InputObject ('{"items":' + $implText[$target.FullName] + '}')
                  $actual = $items.items.Count
                } catch {
                  # 无法解析的 JSON 留给人工判断
                }
              }
            }
          }
        }
        $op = $number.Groups['op'].Value
        if ($null -eq $actual -or $op -eq '约' -or -not [long]::TryParse($number.Groups['count'].Value, [ref]$written)) {
          $unresolvedNumbers += "$claim <- $relativeDoc（待人工判断）"
        } elseif ($written -eq $actual -or ($op -in @('≥', '>=', '不少于') -and $actual -ge $written)) {
          $checked += "数字 $claim vs $actual <- $relativeDoc"
        } else {
          $numberMismatches += "$claim vs $actual <- $relativeDoc"
        }
      }
    }
  }

  $missingSymbols = @($missingSymbols | Sort-Object -Unique)
  $missingScripts = @($missingScripts | Sort-Object -Unique)
  $numberMismatches = @($numberMismatches | Sort-Object -Unique)
  $unresolvedNumbers = @($unresolvedNumbers | Sort-Object -Unique)
  $reportLines = @('# 文档对账报告', '', '## 符号缺失')
  if ($missingSymbols.Count) { $reportLines += ($missingSymbols | ForEach-Object { "- $_" }) } else { $reportLines += '- 无' }
  $reportLines += @('', '## 脚本缺失')
  if ($missingScripts.Count) { $reportLines += ($missingScripts | ForEach-Object { "- $_" }) } else { $reportLines += '- 无' }
  $reportLines += @('', '## 数字对不上')
  $numberFindings = $numberMismatches + $unresolvedNumbers
  if ($numberFindings.Count) { $reportLines += ($numberFindings | ForEach-Object { "- $_" }) } else { $reportLines += '- 无' }
  $reportLines += @('', '## 已核对')
  if ($checked.Count) { $reportLines += ($checked | Select-Object -First 20 | ForEach-Object { "- $_" }) } else { $reportLines += '- 无' }
  [System.IO.File]::WriteAllLines($report, $reportLines, (New-Object System.Text.UTF8Encoding($true)))
  foreach ($item in $missingSymbols) { Write-Output ("DOC_SYMBOL_MISSING " + $item) }
  foreach ($item in $missingScripts) { Write-Output ("DOC_FILE_MISSING   " + $item) }
  foreach ($item in $numberMismatches) { Write-Output ("DOC_NUMBER_MISMATCH " + $item) }
  if ($missingSymbols.Count -eq 0 -and $missingScripts.Count -eq 0 -and $numberMismatches.Count -eq 0) { Write-Output 'DOC_REVIEW_OK' }
  if ($DocStrict -and $missingSymbols.Count -gt 0) { exit 4 }
}

# --- 合并后验收 ---
if ($Verify) {
  if (-not (Test-Path $Verify)) { throw "验收脚本不存在：$Verify" }
  Write-Output '--- 合并后验收 ---'
  $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Verify)
  if ($VerifyArgs) { $argList += ($VerifyArgs -split ' ' | Where-Object { $_ }) }
  & powershell @argList
  $code = $LASTEXITCODE
  if ($code -ne 0) {
    Write-Output ("MERGE_FAIL: 验收退出码 $code")
    exit 1
  }
  Write-Output 'MERGE_OK: 合并后验收通过'
} else {
  Write-Output '合并完成；没有传 -Verify，请自己跑一次验收'
}
