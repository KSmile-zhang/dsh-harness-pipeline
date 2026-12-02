# Android 模拟器：可复用的启动模板

## 为什么单列一份

有一次真实任务，真正的耗时黑洞不是模型，是 AVD：旧实例 `0xc0000005` 崩溃链，新 AVD 又连踩三个独立问题。codex 花了约 25 分钟定位。这些坑与业务代码无关，**每次重踩都是纯浪费**。

本模板把那次跑通的配置固定下来，下次直接改路径就能用。

## 已知可用的启动方式

`start-emulator.ps1` 的要点（都是踩坑换来的）：

| 设置 | 为什么必须 |
|---|---|
| 显式 `ANDROID_AVD_HOME` | 默认在 `%USERPROFILE%\.android\avd`，多实例会互相锁 |
| 显式 `ANDROID_SDK_ROOT` | 便携 toolchain 里的 sdk，不设会去找不存在的全局 SDK |
| `ANDROID_EMULATOR_HOME` / `ANDROID_USER_HOME` / `ANDROID_SDK_HOME` 指向工作区 | 默认用户目录创建 feature-flags 锁时报 **错误 5（拒绝访问）** |
| `TEMP` / `TMP` 指向工作区 | 临时目录权限问题会让启动中途失败 |
| `LOCALAPPDATA` 指向工作区 | 同上，模拟器会写 crash db |
| 完整 `system-image/`（含 `encryptionkey.img`） | 临时镜像缺这个文件 → 加密分区初始化失败 |
| `-feature -WiFiPacketStream,-BluetoothEmulation` | `netsimd` 启动报拒绝访问的主要来源 |
| `-gpu swiftshader -no-window -no-snapshot -no-audio -no-boot-anim` | 无头、可脚本化、避免快照损坏 |
| 固定 `-port 5576` | 后续 `adb -s emulator-5576` 不用猜 |

## 用法

```powershell
# 复制到 lab 后改三处路径：SDK、emulator.exe、avd 目录
powershell -NoProfile -ExecutionPolicy Bypass -File start-emulator.ps1
```

注意 `emulator.exe` **不一定在** `sdk\emulator\`——2.4 那次它在
`<项目>\..\speed\emulator-restore\emulator\emulator.exe`，是解包出来的独立副本。
模板里 `$EmulatorExe` 留成显式变量，就是为此。

```powershell
# 等开机（约 30 秒）
& $adb -s emulator-5576 wait-for-device
& $adb -s emulator-5576 shell getprop sys.boot_completed   # 期望 1
```

## 验收阶梯里的定位顺序

端到端失败时**先怀疑设备，再怀疑代码**：

1. `sys.boot_completed` 是否为 1
2. `adb install` 是否 Success、`dumpsys package` 的 versionName 是否为新包
3. 设备内 DNS：`ping` 不通**不代表** TCP 不通，用 `nc <ip> 443` 才算判据
4. 真机/服务器探针复核耗时——**模拟器数字不能当产品结论**（同一份 PCM：2 核 Linux 105s，2 核模拟器 782s，差 7 倍）

## `adb` 取二进制文件的正确写法

PowerShell 的 `>` 重定向会把 SQLite 写成文本，读出来 malformed。必须走 `cmd /c` 并保持字节流：

```powershell
cmd /c "\"$adb\" -s emulator-5576 exec-out run-as app.transcript.mobile cat databases/library.db > out.db"
```

## 残留风险

- 该 AVD 关闭了蓝牙模拟；需要蓝牙的场景要另配
- 设备内 DNS 可解析不等于 HTTPS 业务可达：2.4 那次 DNS 通过但 443 超时，需在宿主侧同域名复测
