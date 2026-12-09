$ErrorActionPreference = 'Stop'
$delegate = Join-Path (Split-Path $PSScriptRoot) 'scripts\delegate.ps1'
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$testDir = Join-Path $temp ('delegate-verify-' + [guid]::NewGuid().ToString('N'))
$labRoot = Join-Path $testDir 'lab'
$oldRoot = $env:DSH_LAB_ROOT
$oldGitConfig = $env:GIT_CONFIG_GLOBAL
$oldGitNoSystem = $env:GIT_CONFIG_NOSYSTEM
$count = 0

function Check([string]$Name, [bool]$Passed) {
  if (-not $Passed) { throw "FAIL $Name" }
  $script:count++
  Write-Output "PASS $Name"
}

try {
  $env:DSH_LAB_ROOT = $labRoot
  $null = New-Item -ItemType Directory -Path $labRoot -Force
  $env:GIT_CONFIG_GLOBAL = Join-Path $testDir 'gitconfig'
  $env:GIT_CONFIG_NOSYSTEM = '1'
  Set-Content -LiteralPath $env:GIT_CONFIG_GLOBAL -Value '' -Encoding ASCII

  # 不建端口文件，确认拒绝发生在写工单或连接看板之前。
  $stderr = [Console]::Error
  $buffer = New-Object IO.StringWriter
  try {
    [Console]::SetError($buffer)
    $null = & $delegate -Title 评审 -Task 核对 -Agent claude -Perm read-only -Lab rejected
    $rejectedCode = $LASTEXITCODE
    $null = & $delegate -Title 评审 -Task 核对 -Agent claude -Perm read-only -Stage ' ; ' -Lab rejected -DryRun
    $blankStageCode = $LASTEXITCODE
    $message = $buffer.ToString()
  } finally {
    [Console]::SetError($stderr)
    $buffer.Dispose()
  }
  Check '缺少 Stage 退出 2' ($rejectedCode -eq 2)
  Check '只有分隔符的 Stage 退出 2' ($blankStageCode -eq 2)
  Check '拒绝不创建 lab' (-not (Test-Path -LiteralPath (Join-Path $labRoot 'rejected')))
  Check '拒绝说明复制方案' ($message.Contains('加 -Stage 把要审的东西复制进 lab'))
  Check '拒绝说明本机 full 方案' ($message -match 'danger-full-access.*-Perm full.*只读，不许改')

  $source = Join-Path $testDir 'review.txt'
  Set-Content -LiteralPath $source -Value '待审内容' -Encoding UTF8
  $staged = "review.txt=$source"
  $out = & $delegate -Title 评审 -Task 核对 -Agent claude -Perm read-only -Stage $staged -Lab sample -DryRun
  Check '带 Stage 的只读 DryRun 成功' ($LASTEXITCODE -eq 0 -and ($out -match '^DRYRUN .*perm=read-only'))

  Set-Content -LiteralPath (Join-Path $labRoot '.board-port') -Value '1'
  $sampleDir = Join-Path $labRoot 'sample'
  $nested = New-Item -ItemType Directory -Path (Join-Path $sampleDir 'snapshot')
  $external = New-Item -ItemType Directory -Path (Join-Path $testDir 'lab-external')
  $gitDir = Join-Path $testDir 'git-metadata'
  & git -C $external.FullName -c init.defaultBranch=main init --quiet --separate-git-dir $gitDir
  if ($LASTEXITCODE -ne 0) { throw '测试仓库初始化失败' }
  $log = Join-Path $sampleDir 'run.log'
  $capture = @{ Cwd = $sampleDir; Status = 'running' }

  # 用函数替身执行真实派单和收单分支，禁止发出网络请求。
  function Invoke-WebRequest($Uri, $Method, $Body, $ContentType, $Headers, [switch]$UseBasicParsing, $TimeoutSec) {
    if ($Uri -like '*/dispatch' -and $Method -eq 'POST') {
      $capture.Request = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
      return @{ Content = (@{ run = @{ id = 'next'; log = $log; cwd = $capture.Cwd }; promptWritten = 'TASK-01.md' } |
        ConvertTo-Json -Depth 4 -Compress) }
    }
    if ($Uri -like '*/harness-board') {
      if ($capture.Status -eq 'failed') {
        Set-Content -LiteralPath (Join-Path $external.FullName 'after-wait.txt') -Value '新产物'
      }
      return @{ Content = (@{ runs = @(@{ id = 'next'; status = $capture.Status; exitCode = 1 }) } |
        ConvertTo-Json -Depth 4 -Compress) }
    }
    throw "意外请求 $Uri"
  }

  $out = & $delegate -Title 评审 -Task 核对 -Agent claude -Perm read-only -Stage $staged -Lab sample
  Check '显式 Claude 带 Stage 的只读请求派出' ($capture.Request.agent -eq 'claude' -and $capture.Request.perm -eq 'read-only' -and ($out -contains 'DELEGATED  TASK-01.md'))
  Check '待审文件确实复制进 lab' ((Get-Content -LiteralPath (Join-Path $sampleDir 'review.txt') -Raw -Encoding UTF8).Trim() -eq '待审内容')
  Check '默认产物根为绝对 lab 路径' ($out -ccontains "ARTIFACT_ROOT $sampleDir")
  Check '默认 cwd 是 copy' ($out -ccontains 'COPY_MODE copy')
  Check '无 .git 显示指定状态' ($out -ccontains 'GIT_STATUS (not a git repo)')
  Check 'empty Target is undeclared' ($capture.Request.writeSetDeclared -eq $false -and $capture.Request.writeSet.Count -eq 0)
  $null = & $delegate -Title write -Task edit -Target ".\src\..\one.js;$sampleDir\dir\two.js" -Agent codex -Lab sample -Cwd $sampleDir
  Check 'raw targets normalized against cwd' ($capture.Request.writeSetDeclared -eq $true -and ($capture.Request.writeSet -join ';') -ceq 'one.js;dir/two.js')
  $null = & $delegate -Title write -Task edit -Target 'ok.js;*.js' -Agent codex -Lab sample
  Check 'one ambiguous target invalidates the whole declaration' ($capture.Request.writeSetDeclared -eq $false -and $capture.Request.writeSet.Count -eq 0)

  $workspaceWarning = 'WARN  Claude 在 workspace 下跑不了 npm install / node（会卡在批准），前端与构建类任务请改用 -Perm full'

  $out = & $delegate -Title '运行 NPM' -Task 核对 -Agent claude -Perm workspace -Lab sample
  Check 'Claude workspace 标题命中时输出一次告警' (@($out -ceq $workspaceWarning).Count -eq 1)
  Check 'Claude workspace 告警后仍然派单' ($capture.Request.perm -eq 'workspace' -and ($out -ccontains 'DELEGATED  TASK-01.md'))

  $out = & $delegate -Title 评审 -Task 核对 -Target 'build.js' -Agent claude -Perm workspace -Lab sample
  Check '只有目标路径命中时无告警' (-not ($out -match '^WARN '))

  $out = & $delegate -Title 评审 -Task '运行 npm install' -Agent codex -Perm workspace -Lab sample
  Check 'Codex workspace 命中时无告警' (-not ($out -match '^WARN '))

  $out = & $delegate -Title 评审 -Task '运行 npm install' -Agent claude -Perm full -Lab sample
  Check 'Claude 显式 full 命中时无告警' (-not ($out -match '^WARN '))

  $out = & $delegate -Title '更新页面' -Task '运行 `node.js`' -Agent auto -Lab sample
  Check '前端 auto 路由到 MiniMax，权限默认 workspace' ($capture.Request.agent -eq 'minimax' -and $capture.Request.perm -eq 'workspace' -and ($out -contains 'DELEGATED  TASK-01.md'))

  $out = & $delegate -Title 评审 -Task '安装依赖' -Agent claude -Perm workspace -Lab sample -DryRun
  Check 'DryRun 正文命中时输出一次告警并继续' ($LASTEXITCODE -eq 0 -and @($out -ceq $workspaceWarning).Count -eq 1 -and ($out -match '^DRYRUN .*perm=workspace'))

  $capture.Cwd = $nested.FullName
  $out = & $delegate -Title 测试 -Task 核对 -Agent codex -Lab sample -Cwd $nested.FullName
  Check '显式 lab 子目录是 copy' ($out -ccontains 'COPY_MODE copy')
  Check '显式子目录为产物根' ($out -ccontains "ARTIFACT_ROOT $($nested.FullName)")

  $capture.Cwd = $external.FullName
  $out = & $delegate -Title 测试 -Task 核对 -Agent codex -Lab sample -Cwd $external.FullName
  Check 'lab 同名前缀的外部目录是 worktree' ($out -ccontains 'COPY_MODE worktree')
  Check '外部工作目录为产物根' ($out -ccontains "ARTIFACT_ROOT $($external.FullName)")
  Check '识别 .git 文件和干净工作目录' ($out -ccontains 'GIT_STATUS 0 个文件')

  foreach ($i in 1..7) {
    Set-Content -LiteralPath (Join-Path $external.FullName "file-$i.txt") -Value '变更'
  }
  @('· turn.failed') + (1..50 | ForEach-Object { "日志行 $_" }) |
    Set-Content -LiteralPath $log -Encoding UTF8
  $out = & $delegate -Title 测试 -Task 核对 -Agent codex -Lab sample
  $rows = @($out -match '^\?\? ')
  Check '采用看板返回的 cwd 并统计全部 7 行' (($out -ccontains "ARTIFACT_ROOT $($external.FullName)") -and ($out -ccontains 'GIT_STATUS 7 个文件'))
  Check '仅输出前 5 行 Git porcelain' (($rows -join '|') -ceq ((1..5 | ForEach-Object { "?? file-$_.txt" }) -join '|'))
  Check '异步派单不打印崩溃提示' (-not ($out -match '^HINT '))

  $capture.Status = 'failed'
  Set-Content -LiteralPath (Join-Path $sampleDir 'run.final.md') -Value '收单正文' -Encoding UTF8
  $out = & $delegate -Title 测试 -Task 核对 -Agent codex -Lab sample -WaitSeconds 10
  Check '同步收单统计等待期间生成的文件' ($out -ccontains 'GIT_STATUS 8 个文件')
  Check '同步收单从完整日志输出一次新 lab 提示' (@($out -ceq 'HINT 同一 lab 崩溃过，重派请换新 lab（-Lab sample-2）').Count -eq 1)
  Check '崩溃提示与完整答复同时输出' ($out -ccontains '收单正文')

  $capture.Status = 'done'
  Set-Content -LiteralPath $log -Value '· turn.completed' -Encoding UTF8
  $out = & $delegate -Title 测试 -Task 核对 -Agent codex -Lab sample -WaitSeconds 10
  Check '正常结束没有崩溃提示' (-not ($out -match '^HINT '))
} finally {
  $env:DSH_LAB_ROOT = $oldRoot
  $env:GIT_CONFIG_GLOBAL = $oldGitConfig
  $env:GIT_CONFIG_NOSYSTEM = $oldGitNoSystem
  if (Test-Path -LiteralPath $testDir -PathType Container) {
    $resolved = (Resolve-Path -LiteralPath $testDir).ProviderPath
    if ((Split-Path $resolved) -eq $temp.TrimEnd([IO.Path]::DirectorySeparatorChar)) {
      Remove-Item -LiteralPath $resolved -Recurse -Force
    }
  }
}
Write-Output "$count assertions passed"
Write-Output 'VERIFY_PASS'
