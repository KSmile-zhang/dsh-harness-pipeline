<#
.SYNOPSIS
  Android 项目的 javac 版验收：不碰 Gradle 缓存，只用 JDK + android.jar。

.DESCRIPTION
  给 workspace-write 沙箱里的 worker 用。Gradle 需要写 ~/.gradle，
  在受限沙箱里必然失败；这个脚本只做类型检查级别的编译验证。

.EXAMPLE
  powershell -NoProfile -File verify.ps1 -ProjectRoot D:\your-project
#>
param(
  [Parameter(Mandatory = $true)][string]$ProjectRoot,
  [string]$Toolchain = '',
  [string]$AndroidJar = '',
  [string]$Classpath = '',
  [string]$SourceDir = '',
  [int]$MaxErrors = 30
)

$ErrorActionPreference = 'Stop'

function Fail([string]$message) {
  Write-Output "VERIFY_FAIL: $message"
  exit 1
}

if (-not (Test-Path $ProjectRoot)) { Fail "项目目录不存在：$ProjectRoot" }
$ProjectRoot = (Resolve-Path $ProjectRoot).Path

# --- 定位 android.jar ---
if (-not $AndroidJar) {
  $candidates = @()
  # 便携 toolchain：sdk/ 与 jdk/ 一起放在项目外（本项目实际做法）
  $toolchainDirs = @()
  if ($Toolchain) { $toolchainDirs += $Toolchain }
  foreach ($guess in @((Join-Path $ProjectRoot 'toolchain'), (Join-Path $ProjectRoot '..\toolchain'), (Join-Path $ProjectRoot '..\..\toolchain'))) {
    if (Test-Path $guess) { $toolchainDirs += $guess }
  }
  foreach ($tc in $toolchainDirs) {
    $platforms = Join-Path $tc 'sdk\platforms'
    if (Test-Path $platforms) {
      $candidates += Get-ChildItem $platforms -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'android.jar' }
    }
  }
  foreach ($envName in @('ANDROID_HOME', 'ANDROID_SDK_ROOT')) {
    $root = [Environment]::GetEnvironmentVariable($envName)
    if ($root -and (Test-Path (Join-Path $root 'platforms'))) {
      $candidates += Get-ChildItem (Join-Path $root 'platforms') -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'android.jar' }
    }
  }
  $candidates += @(
    "$env:LOCALAPPDATA\Android\Sdk\platforms\*\android.jar"
  )
  foreach ($pattern in @("$env:LOCALAPPDATA\Android\Sdk\platforms\*\android.jar", "$env:USERPROFILE\AppData\Local\Android\Sdk\platforms\*\android.jar")) {
    $candidates += Get-ChildItem $pattern -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | ForEach-Object { $_.FullName }
  }
  $AndroidJar = $candidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}
if (-not $AndroidJar -or -not (Test-Path $AndroidJar)) {
  Fail '找不到 android.jar：请设置 ANDROID_HOME，或用 -AndroidJar 指定'
}
Write-Output "android.jar : $AndroidJar"

# --- 定位源码 ---
$javaRoots = @()
if ($SourceDir) {
  $javaRoots = @($SourceDir)
} else {
  foreach ($rel in @('android\app\src\main\java', 'app\src\main\java', 'android\src\main\java', 'src\main\java', 'android\app\src\main\kotlin')) {
    $full = Join-Path $ProjectRoot $rel
    if (Test-Path $full) { $javaRoots += $full }
  }
  # 注解处理器生成的源码（存在就带上）
  foreach ($pattern in @('android\app\build\generated\source\**', 'app\build\generated\source\**')) {
    $generated = Get-ChildItem (Join-Path $ProjectRoot $pattern) -Recurse -Directory -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -in @('java', 'kotlin') }
    foreach ($g in $generated) { $javaRoots += $g.FullName }
  }
}
$javaRoots = $javaRoots | Where-Object { Test-Path $_ } | Select-Object -Unique
if ($javaRoots.Count -eq 0) { Fail "没找到 Java 源码目录（尝试过 android/app/src/main/java 等）" }
Write-Output ("源码目录    : " + ($javaRoots -join '; '))

$sources = @()
foreach ($root in $javaRoots) {
  $sources += Get-ChildItem $root -Recurse -Filter *.java -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }
}
$sources = $sources | Select-Object -Unique
if ($sources.Count -eq 0) { Fail '源码目录里没有 .java 文件' }
Write-Output ("源文件数    : " + $sources.Count)

# --- 依赖 jar ---
# 注意：PowerShell 变量名大小写不敏感，这里绝不能用 $classpath（会覆盖 -Classpath 参数）
$cpEntries = @()
if ($AndroidJar) { $cpEntries += $AndroidJar }
foreach ($libPattern in @('android\app\libs\*.jar', 'app\libs\*.jar', 'libs\*.jar')) {
  $jars = Get-ChildItem (Join-Path $ProjectRoot $libPattern) -ErrorAction SilentlyContinue
  foreach ($jar in $jars) { $cpEntries += $jar.FullName }
}
# 第三方依赖（AAR 解出来的 classes.jar、Gradle 缓存里的 jar）必须由父 agent 用 -Classpath 明确传入
if ($Classpath) {
  foreach ($entry in ($Classpath -split ';')) {
    $trimmed = $entry.Trim()
    if ($trimmed -and (Test-Path $trimmed)) { $cpEntries += $trimmed }
  }
}
$cpEntries = @($cpEntries | Where-Object { $_ } | Select-Object -Unique)
Write-Output ("classpath   : " + ($cpEntries -join ';'))

# --- 编译 ---
$javacPath = $null
$javacCmd = (Get-Command javac -ErrorAction SilentlyContinue)
if ($javacCmd) { $javacPath = $javacCmd.Source }
if (-not $javacPath) {
  # 便携 toolchain 里的 JDK
  $tcDirs = @()
  if ($Toolchain) { $tcDirs += $Toolchain }
  foreach ($guess in @((Join-Path $ProjectRoot 'toolchain'), (Join-Path $ProjectRoot '..\toolchain'), (Join-Path $ProjectRoot '..\..\toolchain'))) {
    if (Test-Path $guess) { $tcDirs += $guess }
  }
  foreach ($tc in $tcDirs) {
    $jdk = Get-ChildItem (Join-Path $tc 'jdk') -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($jdk) {
      $candidate = Join-Path $jdk.FullName 'bin\javac.exe'
      if (Test-Path $candidate) { $javacPath = $candidate; break }
    }
  }
}
if (-not $javacPath) { Fail '找不到 javac：把 JDK 的 bin 加进 PATH，或用 -Toolchain 指向含 jdk/ 的目录' }
Write-Output "javac       : $javacPath"

$outDir = Join-Path ([System.IO.Path]::GetTempPath()) ("verify-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$argFile = Join-Path $outDir 'sources.txt'
$sources | Set-Content -Path $argFile -Encoding utf8
# 注意：Windows PowerShell 5.1 的 -Encoding utf8 会写 BOM，javac 会把 BOM 当成参数的一部分
# （报错"无效的标记: ﻿路径"）。这里强制无 BOM 重写一次。
[System.IO.File]::WriteAllLines($argFile, [string[]]$sources, (New-Object System.Text.UTF8Encoding($false)))

$cp = ($cpEntries -join ';')
# Windows PowerShell 5.1 会把原生程序的 stderr 变成 NativeCommandError 终止脚本，
# 这里临时放宽，改由我们自己判断退出码和错误文本。
$savedPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$output = & $javacPath -encoding UTF-8 -nowarn -Xmaxerrs $MaxErrors -d $outDir -cp $cp "@$argFile" 2>&1 | ForEach-Object { "$_" }
$code = $LASTEXITCODE
$ErrorActionPreference = $savedPreference

if ($code -ne 0) {
  Write-Output '--- javac 输出（前 30 条）---'
  $output | Select-Object -First 30 | ForEach-Object { Write-Output $_ }
  $count = ($output | Select-String -Pattern 'error:' -SimpleMatch).Count
  Write-Output "VERIFY_FAIL: javac 退出码 $code（错误行 $count）"
  exit 1
}

$classes = (Get-ChildItem $outDir -Recurse -Filter *.class -File -ErrorAction SilentlyContinue | Measure-Object).Count
Write-Output "生成 class  : $classes"
Write-Output 'VERIFY_OK: javac 通过（仅类型检查，不代表可打包/可安装）'
Remove-Item $outDir -Recurse -Force -ErrorAction SilentlyContinue
exit 0
