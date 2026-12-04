$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$buildPath = Join-Path $root 'templates\android\build-android-ecs.sh'
$readmePath = Join-Path $root 'templates\android\README.md'
$script:failCount = 0

function Check([string]$Name, [bool]$Passed) {
    if ($Passed) {
        Write-Output "PASS  $Name"
    } else {
        Write-Output "FAIL  $Name"
        $script:failCount++
    }
}

$hasBuild = Test-Path -LiteralPath $buildPath -PathType Leaf
$hasReadme = Test-Path -LiteralPath $readmePath -PathType Leaf
Check 'Android 构建脚本存在' $hasBuild
Check 'Android README 存在' $hasReadme
# 用 .NET 保留原始换行，避免读取时把 Bash 文件的换行问题掩盖掉。
$build = ''
if ($hasBuild) { $build = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($buildPath)) }
$readme = ''
if ($hasReadme) { $readme = Get-Content -LiteralPath $readmePath -Raw -Encoding UTF8 }

Check 'Bash shebang 与 LF 换行' ($build.StartsWith("#!/usr/bin/env bash`n") -and -not $build.Contains("`r"))
Check 'Bash 严格模式' ($build -cmatch '(?m)^set -euxo pipefail$')
Check '导出 JDK、SDK 和 PATH' (
    $build -cmatch '(?m)^export JAVA_HOME=' -and $build -cmatch '(?m)^export ANDROID_HOME=' -and
    $build -cmatch '(?m)^export ANDROID_SDK_ROOT=' -and $build -cmatch '(?m)^export PATH='
)
Check 'Node 和 Gradle 内存、单 worker、临时目录' (
    $build.Contains('NODE_OPTIONS=') -and $build.Contains('GRADLE_OPTS=') -and
    $build.Contains('-Xmx900m') -and $build.Contains('-Dorg.gradle.workers.max=1') -and
    $build -cmatch '(?m)^export TMPDIR TEMP=.* TMP='
)
Check '依次安装依赖、构建前端和同步 Capacitor' (
    $build.Contains("npm ci --no-audit --no-fund`nnpm run build`nnpx cap sync android`n")
)
Check '腾讯 Gradle 镜像' ($build.Contains('https://mirrors.cloud.tencent.com/gradle/'))
Check '阿里 Google Maven 镜像' ($build.Contains('https://maven.aliyun.com/repository/google'))
Check 'gradlew 清理 CRLF' ($build -cmatch '(?m)^\s*sed -i ''s/\\r\$//'' gradlew$')
Check 'gradlew 恢复执行权限' ($build -cmatch '(?m)^\s*chmod \+x gradlew$')
Check 'SDK 37 软链检查源目录并避开已有目标' (
    $build.Contains('platforms;android-37.0') -and $build.Contains('-d "$platforms/android-37.0"') -and
    $build.Contains('! -e "$platforms/android-37"') -and $build.Contains('! -L "$platforms/android-37"') -and
    $build.Contains('ln -sT -- android-37.0 "$platforms/android-37"')
)
Check 'Gradle 无常驻 daemon 构建 debug APK' ($build -cmatch '(?m)^\s*\./gradlew --no-daemon assembleDebug$')
Check '最后列出 APK' ($build.TrimEnd().EndsWith('find . -name ''*.apk'' -exec ls -lh {} \;'))
Check 'README 有环境脚本放哪一节' ($readme -cmatch '(?m)^## 环境脚本放哪\r?$')
Check 'README 规定目录、父级预置和 TASK 禁止改列表' (
    $readme.Contains('templates\android\') -and $readme.Contains('templates\linux\') -and
    $readme.Contains('父级') -and $readme.Contains('预置进 lab') -and
    $readme.Contains('TASK') -and $readme.Contains('禁止改')
)
Check 'README 说明 pkill 自杀风险、模式和 PID' (
    $readme.Contains('可能把自己杀掉') -and $readme.Contains('pkill -f ''[s]etup-android[.]sh''') -and
    $readme.Contains('PID')
)
Check 'README 规定收单时核对 node_modules junction' (
    $readme.Contains('Get-Item <lab>\proj\node_modules | Select-Object LinkType,Target') -and
    $readme.Contains('junction') -and $readme.Contains('npm ci')
)

$bytes = [IO.File]::ReadAllBytes($PSCommandPath)
Check '验收脚本带 UTF-8 BOM' (
    $bytes.Length -ge 3 -and [BitConverter]::ToString($bytes, 0, 3) -ceq 'EF-BB-BF'
)
$parseErrors = $null
$null = [Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$null, [ref]$parseErrors)
Check '验收脚本 Parser 0 error' ($parseErrors.Count -eq 0)

if ($script:failCount -gt 0) {
    Write-Output "VERIFY_FAIL ($script:failCount failed)"
    exit 1
}
Write-Output 'VERIFY_PASS'
exit 0
