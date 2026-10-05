#!/usr/bin/env bash
# 编译 + 签名，一条命令出可以直接装到手机的 hap。
#
# 为什么不用 hvigor 自带的 signingConfigs：hvigor 只接受它自己加密过的密码串
# （要用 DevEco 生成的 material 目录去解密），命令行环境下产生不了那个东西。
# hap-sign-tool 是 SDK 自带的官方签名工具，直接用它更清楚。
#
#   tools/build-and-sign.sh            编译并签名
#   tools/build-and-sign.sh --install  顺便装到用 USB 连着的手机上
#   tools/build-and-sign.sh --unsigned 只编译，不签名
set -euo pipefail

cd "$(dirname "$0")/.."
source "$HOME/harmony/env.sh" >/dev/null 2>&1

SIG_DIR="signature"
SIGN_TOOL="$HARMONY_HOME/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar"
OUT_DIR="entry/build/default/outputs/default"
UNSIGNED="$OUT_DIR/entry-default-unsigned.hap"
SIGNED="$OUT_DIR/entry-default-signed.hap"
BUNDLE="com.songwupei.lian"

build() {
  echo "==> 编译"
  hvigorw assembleHap --no-daemon
}

if [ "${1:-}" = "--unsigned" ]; then
  build
  ls -lh "$UNSIGNED"
  exit 0
fi

# 签名材料。部署到新机器时按 signature/README.md 生成一次。
for f in lian-debug.p12 lian-debug.cer lian-debug.p7b password.txt; do
  if [ ! -f "$SIG_DIR/$f" ]; then
    echo "缺签名材料：$SIG_DIR/$f"
    echo "  生成步骤见 signature/README.md"
    echo "  只想编译不签名：tools/build-and-sign.sh --unsigned"
    exit 1
  fi
done

PWD_SIG="$(cat "$SIG_DIR/password.txt")"

build

echo "==> 签名"
# keyAlias 是 habit-debug：证书库是账号级的，直接复用 habit 项目那一份，
# 里面的别名就是当初生成时的名字。改别名要重新生成 p12，没必要。
java -jar "$SIGN_TOOL" sign-app \
  -mode localSign \
  -signAlg SHA256withECDSA \
  -appCertFile "$SIG_DIR/lian-debug.cer" \
  -profileFile "$SIG_DIR/lian-debug.p7b" \
  -inFile "$UNSIGNED" \
  -outFile "$SIGNED" \
  -keystoreFile "$SIG_DIR/lian-debug.p12" \
  -keyAlias "habit-debug" \
  -keyPwd "$PWD_SIG" \
  -keystorePwd "$PWD_SIG" \
  -compatibleVersion 18 2>&1 | tail -5

ls -lh "$SIGNED"

if [ "${1:-}" = "--install" ]; then
  echo "==> 安装到设备"
  hdc install -r "$SIGNED"
  echo "==> 启动"
  hdc shell aa start -a EntryAbility -b "$BUNDLE"
fi
