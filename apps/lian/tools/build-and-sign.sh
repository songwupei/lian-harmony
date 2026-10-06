#!/usr/bin/env bash
# 编译 + 签名，一条命令出可以直接装到手机的 hap。
#
# 为什么不用 hvigor 自带的 signingConfigs：hvigor 只接受它自己加密过的密码串
# （要用 DevEco 生成的 material 目录去解密），命令行环境下产生不了那个东西。
# hap-sign-tool 是 SDK 自带的官方签名工具，直接用它更清楚。
#
#   tools/build-and-sign.sh            编译并签名（调试）
#   tools/build-and-sign.sh --install  顺便装到连着的手上
#   tools/build-and-sign.sh --release  出**发布版**（release 编译 + release 签名）
#   tools/build-and-sign.sh --unsigned 只编译，不签名
#
# 两种签名的区别：
#
#             profile         证书            能否 hdc install
#   调试      lian-debug.p7b   Development     能（profile 里有设备白名单）
#   发布      lianRelease.p7b  Release         视设备而定，见下
set -euo pipefail

cd "$(dirname "$0")/.."
source "$HOME/harmony/env.sh" >/dev/null 2>&1

SIG_DIR="signature"
SIGN_TOOL="$HARMONY_HOME/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar"
OUT_DIR="entry/build/default/outputs/default"
UNSIGNED="$OUT_DIR/entry-default-unsigned.hap"
SIGNED="$OUT_DIR/entry-default-signed.hap"
BUNDLE="com.songwupei.lian"

MODE="debug"
INSTALL=""

case "${1:-}" in
  --unsigned) MODE="unsigned" ;;
  --install)  INSTALL="yes" ;;
  --release)  MODE="release" ;;
  "")         ;;
  *) echo "未知参数：$1"; echo "用法见文件头的注释"; exit 1 ;;
esac

# 按模式选签名材料。发布版是另一套（另一张证书 + 另一个 profile）。
case "$MODE" in
  release)
    P12="$SIG_DIR/lianRelease.p12"
    CER="$SIG_DIR/lian-release.cer"
    P7B="$SIG_DIR/lianRelease.p7b"
    BUILD_ARGS=(--no-daemon -p buildMode=release)
    ;;
  *)
    P12="$SIG_DIR/lian-debug.p12"
    CER="$SIG_DIR/lian-debug.cer"
    P7B="$SIG_DIR/lian-debug.p7b"
    BUILD_ARGS=(--no-daemon)
    ;;
esac

build() {
  echo "==> 编译（$MODE）"
  hvigorw assembleHap "${BUILD_ARGS[@]}"
}

if [ "$MODE" = "unsigned" ]; then
  build
  ls -lh "$UNSIGNED"
  exit 0
fi

# 签名材料。部署到新机器时按 signature/README.md 生成一次。
for f in "$P12" "$CER" "$P7B" "$SIG_DIR/password.txt"; do
  if [ ! -f "$f" ]; then
    echo "缺签名材料：$f"
    if [ "$MODE" = "release" ]; then
      echo
      echo "  发布版的私钥（.p12）只能从 AGC 拿到，而且**只在创建证书时能下载一次**。"
      echo "  证书链可以自己拼：tools/make-release-cert.sh"
      echo "  详细说明见 signature/README.md 的「发布版签名」一节。"
    else
      echo "  生成步骤见 signature/README.md"
      echo "  只想编译不签名：tools/build-and-sign.sh --unsigned"
    fi
    exit 1
  fi
done

PWD_SIG="$(cat "$SIG_DIR/password.txt")"

# **别名从密钥库里读，不写死。**
#
# 调试那份的别名是 `habit-debug`（证书库是从 habit 项目复制过来的，
# 里面的别名是当初生成时的名字）。发布那份是 AGC 现生成的，别名是什么
# 取决于当时填的，猜不到 —— 与其让人去 keytool 里查了再回来改脚本，
# 不如直接读出来。
detect_alias() {
  local out
  out="$(keytool -list -keystore "$1" -storetype PKCS12 -storepass "$2" 2>/dev/null \
    | grep -E ', *PrivateKeyEntry' | head -1 | sed 's/,.*//' | tr -d '\r')"
  if [ -z "$out" ]; then
    echo "读不出密钥库里的别名（密码不对？）：$1" >&2
    return 1
  fi
  echo "$out"
}

KEY_ALIAS="$(detect_alias "$P12" "$PWD_SIG")"
echo "==> 密钥库别名：$KEY_ALIAS"

build

echo "==> 签名"
java -jar "$SIGN_TOOL" sign-app \
  -mode localSign \
  -signAlg SHA256withECDSA \
  -appCertFile "$CER" \
  -profileFile "$P7B" \
  -inFile "$UNSIGNED" \
  -outFile "$SIGNED" \
  -keystoreFile "$P12" \
  -keyAlias "$KEY_ALIAS" \
  -keyPwd "$PWD_SIG" \
  -keystorePwd "$PWD_SIG" \
  -compatibleVersion 18 2>&1 | tail -5

ls -lh "$SIGNED"

if [ "$INSTALL" = "yes" ]; then
  if [ "$MODE" = "release" ]; then
    # 发布 profile 里没有设备白名单，装不装得上取决于设备怎么校验签名 ——
    # 说不出个准话就别假装能。想装机测试用调试签名，发布版是给应用市场用的。
    echo "==> 发布版不自动安装。装机测试请用不带 --release 的调试签名。"
    exit 0
  fi
  echo "==> 安装到设备"
  hdc install -r "$SIGNED"
  echo "==> 启动"
  hdc shell aa start -a EntryAbility -b "$BUNDLE"
fi
