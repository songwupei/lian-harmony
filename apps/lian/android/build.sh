#!/usr/bin/env bash
# 奁 Android 版：本地 debug/release 构建。
#
# 工具链复用咿呀毅芽那套（SDK / Gradle / 依赖缓存），不额外下载。
# 构建前从鸿蒙工程的 rawfile 同步设计系统与桥接垫片 —— 这两份只有一份来源。
#
#   ./build.sh            # debug
#   ./build.sh release    # release（当前复用 debug 签名，和内测口径一致）
set -euo pipefail

cd "$(dirname "$0")"
APPS="$(cd ../../../../.. && pwd)"          # ~/harmony/apps
TOOLS="$APPS/yiyayiya"
SDK="$TOOLS/.android-sdk"
GRADLE="$TOOLS/.gradle-dist/gradle-8.11.1/bin/gradle"
HARMONY="$(cd .. && pwd)"                # source/apps/lian（鸿蒙工程）

if [ ! -x "$GRADLE" ]; then
  echo "缺 Gradle：$GRADLE" >&2
  exit 1
fi
if [ ! -d "$SDK/platforms/android-35" ]; then
  echo "缺 Android SDK：$SDK/platforms/android-35" >&2
  exit 1
fi

# 设计系统 + 桥接垫片：唯一来源是鸿蒙工程的 rawfile/v1
mkdir -p app/src/main/assets/v1
cp "$HARMONY/entry/src/main/resources/rawfile/v1/design-system.css" app/src/main/assets/v1/
cp "$HARMONY/entry/src/main/resources/rawfile/v1/capsule-shim.js" app/src/main/assets/v1/

# Bento 运行时的随包快照：线上 bento.page 不可达时用它兜底。
mkdir -p app/src/main/assets/bento
cp "$HARMONY/entry/src/main/resources/rawfile/bento/Bento_Slides.bento.html" app/src/main/assets/bento/

# Android 版隐私政策：平台口径不同（Keystore / INTERNET / Bento 运行时更新），
# 单独一份，不去改鸿蒙市场版那份。
cp privacy-android.md app/src/main/assets/privacy.md

export ANDROID_HOME="$SDK"
# 固定到工程目录：debug keystore 不随仓库搬家而重新生成，升级签名稳定
export ANDROID_USER_HOME="$PWD/.android-home"
export GRADLE_USER_HOME="$TOOLS/.gradle-home"
export JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$(which java)")")")"

MODE="${1:-debug}"
if [ "$MODE" = "release" ]; then
  TASK=":app:assembleRelease"
  APK="app/build/outputs/apk/release/app-release.apk"
else
  TASK=":app:assembleDebug"
  APK="app/build/outputs/apk/debug/app-debug.apk"
fi

"$GRADLE" --no-daemon "$TASK"

VERSION_NAME="$(sed -n 's/.*versionName = "\(.*\)"/\1/p' app/build.gradle.kts | head -1)"
DIST="$(pwd)/dist"
mkdir -p "$DIST"
# 只保留当前版本：测试包会反复出，旧包堆着容易装错
rm -f "$DIST"/奁-*.apk
OUT="$DIST/奁-${VERSION_NAME}.android.apk"
cp "$APK" "$OUT"
echo
echo "APK: $OUT"
