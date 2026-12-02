# 已知可用的 Android 模拟器启动脚本（模板）
#
# 用法：复制到 lab 目录，改下面三个 <...> 路径后直接跑。
# 细节与踩坑原因见同目录 emulator-README.md。
#
# 与产品代码无关，纯环境脚本；worker 不需要改它。

$ErrorActionPreference = 'Stop'

# ---- 改这三处 ----
$SdkRoot      = '<ANDROID_SDK>'
$EmulatorExe  = '<ANDROID_SDK>\emulator\emulator.exe'
$AvdName      = 'Speed23'
$Port         = 5576
# --------------------

$env:ANDROID_AVD_HOME      = Join-Path $PSScriptRoot 'avds'
$env:ANDROID_SDK_ROOT      = $SdkRoot
$runDir                    = Join-Path $PSScriptRoot 'runs'
$env:ANDROID_EMULATOR_HOME = Join-Path $runDir 'android-user'
$env:ANDROID_USER_HOME     = $env:ANDROID_EMULATOR_HOME
$env:ANDROID_SDK_HOME      = $runDir
$env:TEMP                  = (New-Item -ItemType Directory -Force (Join-Path $runDir 'temp')).FullName
$env:TMP                   = $env:TEMP
$env:LOCALAPPDATA          = (New-Item -ItemType Directory -Force (Join-Path $runDir 'local-app-data')).FullName

if (-not (Test-Path $EmulatorExe)) { throw "emulator.exe 不存在：$EmulatorExe" }
if (-not (Test-Path (Join-Path $env:ANDROID_AVD_HOME "$AvdName.avd"))) { throw "AVD 不存在：$AvdName（期望 $env:ANDROID_AVD_HOME\$AvdName.avd）" }

$log = Join-Path $runDir ((Get-Date -Format "'$AvdName-'yyyyMMdd-HHmmss"))
$arguments = @(
  "-avd $AvdName",
  "-port $Port",
  '-no-window', '-no-snapshot', '-no-audio', '-no-boot-anim',
  '-gpu swiftshader',
  # netsimd 拒绝访问的主因：关掉这两项
  '-feature -WiFiPacketStream,-BluetoothEmulation'
)

$process = Start-Process $EmulatorExe -ArgumentList $arguments -WindowStyle Hidden `
  -RedirectStandardOutput "$log.log" -RedirectStandardError "$log.err" -PassThru

Write-Output ("emulator pid : " + $process.Id)
Write-Output ("serial       : emulator-$Port")
Write-Output ("stdout       : $log.log")
Write-Output ("stderr       : $log.err")
Write-Output '等待开机后检查： adb -s emulator-' + $Port + ' shell getprop sys.boot_completed'
