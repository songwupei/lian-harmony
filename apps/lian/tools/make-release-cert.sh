#!/usr/bin/env bash
# 从 release profile 里拼出签名要用的证书链 → signature/lian-release.cer
#
#   tools/make-release-cert.sh
#
# ## 为什么需要拼
#
# `hap-sign-tool` 的 `-appCertFile` 要的是**完整链**：
#
#     Huawei CBG Root CA G2
#       └─ Huawei CBG Developer Relations CA G2
#            └─ 开发者的某张证书        ← 这一张才分 debug / release
#
# 而 `.p7b` profile 里只内嵌**叶子那一张**。AGC 会另外给一个 `.cer`，
# 但那个文件也能从已有材料推出来，不必再下一遍：
#
# **debug 和 release 两张叶子是同一个中间 CA 签的**，所以链的上半截
# （根 + 中间 CA）完全一样，唯一不同的是叶子。于是：
#
#     链 = lian-debug.cer 的前两张  +  p7b 里内嵌的叶子
#
# 拼完用 `openssl verify` 验一遍 —— 验过才写文件。
#
# ## 什么时候要重跑
#
# 在 AGC 重新生成发布证书之后（换证书 = 换叶子）。profile 换新了也要跑。
set -euo pipefail

cd "$(dirname "$0")/.."
SIG_DIR="signature"
PROFILE="${1:-$SIG_DIR/lianRelease.p7b}"
DEBUG_CER="$SIG_DIR/lian-debug.cer"
OUT="$SIG_DIR/lian-release.cer"

for f in "$PROFILE" "$DEBUG_CER"; do
  if [ ! -f "$f" ]; then
    echo "缺文件：$f"
    exit 1
  fi
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "==> 从 profile 里取叶子证书"
# profile 是 PKCS#7，profile JSON 躺在第一个 OCTET STRING 里
openssl asn1parse -inform DER -in "$PROFILE" 2>/dev/null \
  | grep "OCTET STRING" | head -1 | sed 's/.*OCTET STRING      ://' > "$TMP/profile.json"

python3 - "$TMP/profile.json" "$TMP/leaf.pem" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cert = d.get('bundle-info', {}).get('distribution-certificate', '')
if 'BEGIN CERTIFICATE' not in cert:
    sys.exit('profile 里没有 distribution-certificate')
open(sys.argv[2], 'w').write(cert)
print('    bundle-name :', d['bundle-info'].get('bundle-name'))
print('    type        :', d.get('type'))
PY

echo "==> 从 lian-debug.cer 取链的上半截（根 + 中间 CA）"
# 按 '-----BEGIN CERTIFICATE-----' 切开；前两张就是根和中间 CA
csplit -s -z -f "$TMP/c-" "$DEBUG_CER" '/-----BEGIN CERTIFICATE-----/' '{*}' 2>/dev/null
# csplit 会留一个内容为空的前导块，只取非空的
openssl x509 -in "$TMP/c-00" -noout -subject >/dev/null 2>&1 || rm -f "$TMP/c-00"
ROOT="$(ls "$TMP"/c-* | head -1)"
MID="$(ls "$TMP"/c-* | sed -n 2p)"

echo "==> 组装"
cat "$ROOT" "$MID" "$TMP/leaf.pem" > "$OUT"

echo "==> 校验链"
openssl verify -CAfile "$ROOT" -untrusted "$MID" "$TMP/leaf.pem"

echo
echo "==> 写好了：$OUT"
grep -c "BEGIN CERTIFICATE" "$OUT" | sed 's/^/    /;s/$/ 张证书/'
openssl x509 -in "$TMP/leaf.pem" -noout -subject -dates | sed 's/^/    /'
echo
echo "还剩一件拿不到的东西：release 的 .p12（私钥）。"
echo "它在 AGC 里只在**创建证书时**能下载一次，之后补不回来 ——"
echo "如果当时没存，只能新建一张发布证书。详见 signature/README.md。"
