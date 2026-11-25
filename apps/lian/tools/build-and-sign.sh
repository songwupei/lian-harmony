#!/usr/bin/env bash
# 编译 + 签名，一条命令出可以直接装到手机的 hap。
#
# 为什么不用 hvigor 自带的 signingConfigs：hvigor 只接受它自己加密过的密码串
# （要用 DevEco 生成的 material 目录去解密），命令行环境下产生不了那个东西。
# hap-sign-tool 是 SDK 自带的官方签名工具，直接用它更清楚。
#
#   tools/build-and-sign.sh                    编译并签名（调试）
#   tools/build-and-sign.sh --install          顺便装到连着的手上
#   tools/build-and-sign.sh --release          出**发布版**（release 编译 + release 签名）
#   tools/build-and-sign.sh --release --require-beian
#                                              正式提审：备案号没填就拒绝出包
#   tools/build-and-sign.sh --unsigned         只编译，不签名
#
# **`--release` 是提审入口，闸门在这里**：
#
#   1. 源码里 Cap.ets 的 ONLINE 必须是 true —— 1.1.0 起市场版是**联网版**
#      （默认本地 + 可选网盘同步），按联网应用申报备案。纯本地的
#      harmony-market 是 1.0.5 回退线，2026-11-10 起不再用于出包。
#   2. 产物里必须有 ohos.permission.INTERNET —— 联网版市场包必须有它；
#      同时不能有 rawfile/samples/（随包示例 1.0.5 起退出）。
#   3. `--require-beian` 时 services/Beian.ets 的 BEIAN_NO 不能是空串。
#
# 这些闸门都是"已经付过一次代价的规矩"：1.0.4 因为按单机申报却带联网入口
# 被打回（replay/1.0.4.md），1.0.6 的咿呀毅芽把真实数据打进了提审包。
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
# 发布包用独立文件名：两种签名的产物放在一起时，靠文件名就能分辨，
# 不会出现"以为在测发布包、实际装的是调试包"这种事。
SIGNED="$OUT_DIR/entry-default-signed.hap"
RELEASE_SIGNED="$OUT_DIR/entry-default-release.hap"
BUNDLE="com.songwupei.lian"

MODE="debug"
INSTALL=""
REQUIRE_BEIAN=""

for arg in "$@"; do
  case "$arg" in
    --unsigned)      MODE="unsigned" ;;
    --install)       INSTALL="yes" ;;
    --release)       MODE="release" ;;
    --require-beian) REQUIRE_BEIAN="yes" ;;
    *) echo "未知参数：$arg"; echo "用法见文件头的注释"; exit 1 ;;
  esac
done

# ── 分支闸门：提审包只能从联网版分支出 ────────────────────────────────────
#
# 1.1.0 起市场版 = 联网版：默认本地存储，用户主动配置 WebDAV 后才联网；
# 按「联网应用（含用户自配网盘同步）」申报，所以包内必须有 INTERNET。
# 纯本地的 harmony-market 是 1.0.5 回退线，2026-11-10 起不再用于出市场包。
#
# 在 ONLINE=false 的纯本地分支上出提审包，等于送一个"没有网盘功能"的包
# 去对一份"有可选网盘同步"的备案 —— 功能和申报对不上。这里硬拦。
CAP_FILE="entry/src/main/ets/services/Cap.ets"
if [ "$MODE" = "release" ]; then
  if ! grep -qE "ONLINE\s*:\s*boolean\s*=\s*true" "$CAP_FILE"; then
    echo "✗ 当前分支是纯本地回退线（$CAP_FILE 里 ONLINE = false）：出的是没有网盘同步的包。" >&2
    echo "  1.1.0 起市场包请从 harmony 分支构建（那边的 Cap.ets 是 true）。" >&2
    echo "  纯本地 harmony-market 是 1.0.5 的回退线，已不再用于提审。" >&2
    exit 1
  fi

  # ── 备案号闸门（只拦正式提审）──────────────────────────────────────────
  #
  # 备案的硬要求：备案成功后 App 里要在显著位置标注备案编号。位置在
  # services/Beian.ets（只此一处），填了「设置 → 关于」和隐私节才出现。
  # 内部测试包可以先空着；正式提审加 --require-beian，空串直接拒绝出包。
  BEIAN_FILE="entry/src/main/ets/services/Beian.ets"
  if grep -qE "BEIAN_NO\s*:\s*string\s*=\s*''" "$BEIAN_FILE"; then
    if [ "$REQUIRE_BEIAN" = "yes" ]; then
      echo "✗ 备案号还没填：在 $BEIAN_FILE 里填 BEIAN_NO 再出正式包。" >&2
      exit 1
    fi
    echo "==> 注意：BEIAN_NO 还是空串（内部测试包可以；正式提审加 --require-beian）"
  else
    echo "==> 备案号已填"
  fi
fi

# 按模式选签名材料。
#
# **发布版复用调试那份私钥库（`lian-debug.p12`）。** 看起来像在偷懒，其实
# 是 AGC 的证书签发模型决定的：
#
#   AGC 签发证书时用的是**我们提交的 CSR 里的公钥**。也就是说私钥从头到尾
#   都只存在于本地这一份 .p12 里，AGC 那边根本没有、也不需要。所谓
#   "证书只能下载一次"针对的是 AGC 代为生成密钥对的情形 —— 我们不是那种。
#
# 已验证（2026-10-07）：
#
#   lian-release.cer 叶子证书  CN=宋吴培(2052542909542074561)\,Release
#                              CN=habit-debug（p12 里的那份）
#                                公钥 sha256 前 8 字节 均为 e99d3b81829b9098  ← 同一对
#   用 lian-debug.p12 + lian-release.cer + lianRelease.p7b 签名
#     → sign-app success
#     → verify-app: Digest verify result: true / Verify success
#
# habit 和 zimiao 两个工程用的也是这个办法（见各自 signature/README.md）。
case "$MODE" in
  release)
    P12="$SIG_DIR/lian-debug.p12"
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

# 构建戳：生成一个源文件，让「设置 → 关于」能显示"这是哪一次构建"。
#
# ## 为什么不用 BundleInfo.updateTime
#
# 2026-10-08 真机实测：它返回的值比当前时间**晚 58 天**（设备上是
# 1796425260，当时的真实值是 1791423484）。不是单位问题 —— 单位搞错会差
# 1000 倍，而这是差 58 天。SDK 的注释只有一句 "Indicates the hap update time"，
# 连单位都没写，没法判断它想表达什么，也就不该把功能建在它上面。
#
# ## 为什么要这个东西
#
# 版本号只在发版时变，而开发期一个下午能装十几次。真机上行为不对的时候，
# 分不清是"新代码有问题"还是"装的是上一版"，两边都是白花时间。
#
# 这个戳完全由构建决定，不依赖任何系统接口 —— 构建一次变一次，一定能对上。
#
# ## 生成的文件不进版本库
#
# 每次构建都会覆盖它，跟踪的话工作区永远是脏的（和 BuildProfile.ets 同一个
# 问题，见 .gitignore 里那段）。**所以它必须由这个脚本生成** —— 用 DevEco
# 之类的别的入口构建会缺文件、编译失败。这个工程是纯 CLI 的，没关系。
write_build_stamp() {
  local stamp commit
  stamp="$(date '+%Y-%m-%d %H:%M')"
  commit="$(git rev-parse --short HEAD 2>/dev/null || echo 'nogit')"
  # 工作区脏的时候标出来 —— 不然"构建戳对上了但代码不是那次提交的"会误导人
  if ! git diff --quiet 2>/dev/null; then
    commit="${commit}+"
  fi
  cat > entry/src/main/ets/services/BuildStamp.ets <<EOF
/**
 * 构建戳。**由 tools/build-and-sign.sh 生成，每次构建都会覆盖 —— 不要手改。**
 *
 * 生成它的理由写在那个脚本里：BundleInfo.updateTime 在真机上返回的值不可信，
 * 而版本号只在发版时变，开发期分不清设备上装的是哪一次构建。
 */
export const BUILD_STAMP: string = '${stamp}';
export const BUILD_COMMIT: string = '${commit}';
EOF
  echo "==> 构建戳：$stamp  ${commit}"
}

build() {
  write_build_stamp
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
      echo "  发布版要的是上面那三份（证书链 + 发布 Profile），私钥共用 lian-debug.p12。"
      echo "  证书链可以从 Profile 里拆出来：tools/make-release-cert.sh"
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

if [ "$MODE" = "release" ]; then
  OUT_SIGNED="$RELEASE_SIGNED"
else
  OUT_SIGNED="$SIGNED"
fi

echo "==> 签名"
java -jar "$SIGN_TOOL" sign-app \
  -mode localSign \
  -signAlg SHA256withECDSA \
  -appCertFile "$CER" \
  -profileFile "$P7B" \
  -inFile "$UNSIGNED" \
  -outFile "$OUT_SIGNED" \
  -keystoreFile "$P12" \
  -keyAlias "$KEY_ALIAS" \
  -keyPwd "$PWD_SIG" \
  -keystorePwd "$PWD_SIG" \
  -compatibleVersion 18 2>&1 | tail -5

# 签完立刻验一次。签名工具报 "sign-app success" 只说明它把签名块**写进去了**，
# 不代表写进去的东西自洽 —— 验签是独立的一次检查，几秒钟的事。发布流程里
# "签了但没验"是最不该省的一步：提审被打回来才知道，代价是一轮审核周期。
#
# **输出要先整段收下来再判断，不要写成 `... | grep -q`**：`grep -q` 一命中
# 就退出，上游的 java/tee 吃到 SIGPIPE，配上 `pipefail` 就把「验签通过」
# 判成失败。（2026-11-25 出 1.1.5 时连踩两次：先是 /dev/stderr 解析不到，
# 改成 tee >&2 之后又栽在 SIGPIPE 上。包本身一直是验签过的。）
echo "==> 验签"
VERIFY_TMP="$(mktemp -d)"
VERIFY_OUT="$(java -jar "$SIGN_TOOL" verify-app -inFile "$OUT_SIGNED" \
     -outCertChain "$VERIFY_TMP/chain.cer" -outProfile "$VERIFY_TMP/p.p7b" 2>&1 \
   | tail -3)"
printf '%s\n' "$VERIFY_OUT" >&2
if printf '%s' "$VERIFY_OUT" | grep -q "verify-app success"; then
  echo "==> 验签通过"
else
  echo "!! 验签失败。这个包不能提审。" >&2
  rm -rf "$VERIFY_TMP"
  exit 1
fi
rm -rf "$VERIFY_TMP"

ls -lh "$OUT_SIGNED"

# ── 提审包自查：联网版市场包的两条硬要求，在**产物**上再验一次 ────────────
#
# 上面那道闸门查的是源码（ONLINE=true、Beian 非空）。这里查的是真的打出来的
# 那个 hap —— 源码全对、产物不对是可能的：`module.json5` 改了但没提交、或者
# 构建缓存拿的是旧模块描述。**这两个错误都不会让任何一步失败**，只有把包拆开
# 看才发现，而那时候包已经在审核手里了。
#
#   1. 模块里**必须有** ohos.permission.INTERNET —— 1.1.0 起市场版是联网版
#      （默认本地 + 可选网盘同步），按联网应用备案；没有它，用户配了网盘也
#      连不出去，和备案口径对不上
#   2. 包里不能有 rawfile/samples/ —— 随包示例 1.0.5 起整体退出
#      （两个原因：审核把内置示例当"测试数据"打过两轮；市场版是容器，
#       开箱体验靠用户自己导入，不靠预置）
if [ "$MODE" = "release" ]; then
  echo "==> 自查：提审包是联网版"
  FAIL=0
  if unzip -p "$OUT_SIGNED" module.json 2>/dev/null | grep -q "ohos.permission.INTERNET"; then
    echo "   ✓ module.json 有 INTERNET 权限"
  else
    echo "!! 模块里没有 INTERNET 权限 —— 联网版市场包必须有它，检查 module.json5。" >&2
    FAIL=1
  fi
  if unzip -l "$OUT_SIGNED" 2>/dev/null | grep -q "resources/rawfile/samples/"; then
    echo "!! 包里还有 rawfile/samples/ —— 1.0.5 起随包示例整体退出，别让它回来。" >&2
    unzip -l "$OUT_SIGNED" | grep "resources/rawfile/samples/" | head -5 >&2
    FAIL=1
  else
    echo "   ✓ 没有 rawfile/samples/"
  fi
  if [ "$FAIL" = "1" ]; then
    exit 1
  fi
fi

# ---- App Pack（.app）----
#
# 应用市场要的是 .app（App Pack），不是 .hap。.app 是个 zip，里面装着 hap
# 加一份 pack.info —— 光有 hap 传不上去。
#
# 只有发布模式才做：调试包不进市场，没有整包可签。
if [ "$MODE" = "release" ]; then
  echo "==> 打 App Pack（.app）"
  hvigorw assembleApp --no-daemon 2>&1 | grep -E "BUILD|ERROR" | tail -2

  # 前缀来自工程目录名（lian-default-*.app），不是包名 —— 所以动态找，
  # 别硬编码，改了目录名也不至于悄悄失效。
  APP_UNSIGNED="$(ls build/outputs/default/*-unsigned.app 2>/dev/null | head -1)"
  if [ -n "$APP_UNSIGNED" ]; then
    APP_SIGNED="${APP_UNSIGNED/-unsigned/-release}"
    echo "==> 签名 App Pack"
    # .app 是 zip 形态，要 -inForm zip；少了它签名工具会当成 hap 解析然后失败
    java -jar "$SIGN_TOOL" sign-app \
      -mode localSign \
      -signAlg SHA256withECDSA \
      -appCertFile "$CER" \
      -profileFile "$P7B" \
      -inFile "$APP_UNSIGNED" \
      -outFile "$APP_SIGNED" \
      -inForm zip \
      -keystoreFile "$P12" \
      -keyAlias "$KEY_ALIAS" \
      -keyPwd "$PWD_SIG" \
      -keystorePwd "$PWD_SIG" 2>&1 | tail -3

    echo "==> 验签 App Pack"
    VERIFY_APP_TMP="$(mktemp -d)"
    java -jar "$SIGN_TOOL" verify-app -inFile "$APP_SIGNED" \
      -outCertChain "$VERIFY_APP_TMP/chain.cer" \
      -outProfile "$VERIFY_APP_TMP/p.p7b" 2>&1 | tail -2
    rm -rf "$VERIFY_APP_TMP"
    ls -lh "$APP_SIGNED"
    echo "==> 提审交这个：${APP_SIGNED}"
  else
    echo "!! 没找到 .app（检查 assembleApp 的输出路径：build/outputs/default/）" >&2
    exit 1
  fi
fi

if [ "$INSTALL" = "yes" ]; then
  if [ "$MODE" = "release" ]; then
    # 发布 profile 里没有设备白名单，装不装得上取决于设备怎么校验签名 ——
    # 说不出个准话就别假装能。想装机测试用调试签名，发布版是给应用市场用的。
    echo "==> 发布版不自动安装。装机测试请用不带 --release 的调试签名。"
    exit 0
  fi
  echo "==> 安装到设备"
  hdc install -r "$OUT_SIGNED"
  echo "==> 启动"
  hdc shell aa start -a EntryAbility -b "$BUNDLE"
fi
