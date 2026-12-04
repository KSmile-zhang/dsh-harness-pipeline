# Android 项目的 javac 版验收脚本

## 为什么需要它

`workspace-write` 沙箱只能写工作目录，**写不了 `~/.gradle` 缓存**，所以 `gradlew assembleDebug` 在受限 worker 里必然失败（Gradle 连守护进程和缓存目录都碰不到）。

试过的替代方案都不行：

- 让 worker 自己跑 `gradlew` → 失败，且报错很长、误导性很强
- 放宽到 `-Perm full` → 能跑，但为了编译把整个沙箱打开，不值得

可行的是**父 agent 在派单前预置一个只依赖 JDK 的 `javac` 校验脚本**，worker 只负责跑它。它不做完整构建（不打包、不跑 lint），但能抓住类型错误、拼写错误、漏 import、方法签名不匹配——这些正是返工最常见的原因。

## 用法

```powershell
powershell -NoProfile -File templates\android\verify.ps1 `
  -ProjectRoot D:\your-project `
  -Toolchain  D:\android-toolchain
```

- `-Toolchain`：含 `sdk\platforms\<ver>\android.jar` 和 `jdk\<ver>\bin\javac.exe` 的目录。不给就依次试 `ANDROID_HOME`、`%LOCALAPPDATA%\Android\Sdk`、`<项目>\toolchain`、`<项目>\..\toolchain`
- `-Classpath`：**第三方依赖必须由父 agent 显式传**（AAR 解出的 `classes.jar`、Gradle 缓存里的 jar），多个用 `;` 分隔。这是本脚本唯一的硬性前提
- `-SourceDir` / `-MaxErrors`：可选覆盖

在工单里写死这一条验收：

```markdown
## 验收
1. 运行 `powershell -NoProfile -File <lab>\verify.ps1 -ProjectRoot <项目> -Toolchain <tc> -Classpath "<jars>"`，退出码必须为 0
2. 不允许修改 verify.ps1 本身（它是父 agent 预置的基线设施）
```

## 它做什么 / 不做什么

| 做 | 不做 |
|---|---|
| 找到 `android.jar`（从 `ANDROID_HOME` / `ANDROID_SDK_ROOT` / 常见路径） | 不打包 APK |
| 编译 `app/src/main/java` 下所有 `.java` 到临时目录 | 不跑 lint / unit test |
| 把 `libs/*.jar` 和 `build/generated` 加进 classpath | 不处理 AIDL / KAPT / 注解处理器 |
| 输出前 30 条编译错误并退出码 1 | 不保证与 Gradle 完全等价 |

如果项目用了注解处理器（Room / Hilt / DataBinding），javac 直编会缺生成类——这时把 `build/generated/source/**` 一起加进源码路径（脚本已默认带上，若目录不存在会跳过）。

## 已知边界

- 依赖 `android.jar` 存在；找不到就直接报错退出，不会静默通过
- 不校验资源（`res/`）、清单（`AndroidManifest.xml`）和签名
- 因此**它只替代"编译能不能过"，不替代"能不能装上真机"**——真机/模拟器验证仍然要放在最终审查之前单独做（见 SKILL.md 的验收阶梯）

## 环境脚本放哪

- `templates\android\` 放 Android 构建和模拟器脚本，`templates\linux\` 放其他 Linux 构建脚本。父级在派单前统一预置进 lab，在 TASK 的「禁止改」列表里逐项列出预置脚本的路径。
- `pkill -f` 匹配整条命令行。调用它的 shell 命令行也含同一模式时，可能把自己杀掉。用 `pkill -f '[s]etup-android[.]sh'`，或先确认目标 PID 再按 PID 结束进程。
- 收单时用 `Get-Item <lab>\proj\node_modules | Select-Object LinkType,Target` 检查。worker 可能用 junction 指向已有的依赖目录，绕过 `npm ci`。

在 ECS 上先准备项目所需的 JDK 和 Android SDK，并将 `JAVA_HOME` 和 `ANDROID_HOME`（或 `ANDROID_SDK_ROOT`）设置为绝对路径。用 `bash templates/android/build-android-ecs.sh "$PROJECT_ROOT"` 构建 debug APK。省略项目路径时使用当前目录。
