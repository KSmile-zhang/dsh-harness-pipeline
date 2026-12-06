#!/usr/bin/env bash
set -euxo pipefail

# 可从任意目录调用，首个参数为含 package-lock.json 的 Capacitor 项目根目录。
cd -- "${1:-.}"

# 使用 ECS 上预装的 JDK 和 Android SDK，路径由调用方提供。
export JAVA_HOME="${JAVA_HOME:?请将 JAVA_HOME 指向 JDK 目录}"
export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:?请将 ANDROID_HOME 或 ANDROID_SDK_ROOT 指向 Android SDK 目录}}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export PATH="$JAVA_HOME/bin:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH"

# 限制 Node、Gradle 启动 JVM 和构建 JVM 的堆内存，只开一个 Gradle worker。
export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=768}"
export GRADLE_OPTS="${GRADLE_OPTS:+$GRADLE_OPTS }-Xmx900m -Dorg.gradle.jvmargs=-Xmx900m -Dorg.gradle.daemon=false -Dorg.gradle.workers.max=1"
temp_dir="${TMPDIR:-${TEMP:-${TMP:-/tmp}}}"
mkdir -p -- "$temp_dir"
TMPDIR="$(cd -- "$temp_dir" && pwd -P)"
export TMPDIR TEMP="$TMPDIR" TMP="$TMPDIR"

# sdkmanager 的 'platforms;android-37.0' 可能安装成 android-37.0，
# 但 compileSdk 37 查找 android-37。已有目录或软链时保留原状。
platforms="$ANDROID_HOME/platforms"
if [[ -d "$platforms/android-37.0" && ! -e "$platforms/android-37" && ! -L "$platforms/android-37" ]]; then
    ln -sT -- android-37.0 "$platforms/android-37"
fi

# Reuse npm's user cache across project copies, fetching missing packages as needed.
export npm_config_prefer_offline="${npm_config_prefer_offline:-true}"
npm ci --no-audit --no-fund
npm run build
npx cap sync android

# Gradle 分发包下载慢时，在 android/gradle/wrapper/gradle-wrapper.properties
# 中把 distributionUrl 的前缀换成 https://mirrors.cloud.tencent.com/gradle/，保留压缩包文件名。
# AGP 下载慢时，在项目声明插件仓库的位置将
# maven { url = uri("https://maven.aliyun.com/repository/google") } 加到 google() 前。
(
    cd android
    # 清理 Windows 换行并恢复 wrapper 的执行权限。
    sed -i 's/\r$//' gradlew
    chmod +x gradlew
    ./gradlew --no-daemon assembleDebug
)

find . -name '*.apk' -exec ls -lh {} \;
