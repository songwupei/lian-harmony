#!/usr/bin/env bash
# 把出好的产物归档到 apps/lian/releases/<ver>/desktop/ 并写 BUILD.json。
#
#   ./tools/archive.sh
#
# 为什么要有脚本：归档是**唯一会被事后追溯的一步**。手抄 size/sha256 一定会
# 抄错一次，而 BUILD.json 存在的意义就是「这个包到底是哪次构建出的」。
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION=$(python3 -c "import json;print(json.load(open('src-tauri/tauri.conf.json'))['version'])")
DEST="$(cd ../../../.. && pwd)/releases/$VERSION/desktop"
BUNDLE="$PWD/src-tauri/target/release/bundle"
mkdir -p "$DEST"

copied=()
copy() { # $1 源，$2 目标名
  [ -f "$1" ] || return 1
  cp "$1" "$DEST/$2"
  copied+=("$2")
  echo "  $2"
}

echo "归档 $VERSION → $DEST"
copy "$BUNDLE/deb/lian_${VERSION}_amd64.deb" "奁-${VERSION}-linux-x86_64.deb" || true
copy "$PWD/.portable/lian-${VERSION}-linux-x86_64.tar.gz" "lian-${VERSION}-linux-x86_64.tar.gz" || true
copy "$PWD/packaging/arch/lian-desktop-bin-${VERSION}-1-x86_64.pkg.tar.zst" \
  "lian-desktop-bin-${VERSION}-1-x86_64.pkg.tar.zst" || true
copy "$BUNDLE/nsis/lian_${VERSION}_x64-setup.exe" "lian_${VERSION}_x64-setup.exe" || true
copy "$BUNDLE/dmg/lian_${VERSION}_universal.dmg" "lian_${VERSION}_universal.dmg" || true
copy "$BUNDLE/appimage/lian_${VERSION}_amd64.AppImage" "lian_${VERSION}_amd64.AppImage" || true

if [ ${#copied[@]} -eq 0 ]; then
  echo "没有任何产物可归档；先出包（见 docs/RELEASE.md）" >&2
  exit 1
fi

# 同名 SHA256SUMS：只算二进制产物，不算 BUILD.json 自己
( cd "$DEST" && rm -f SHA256SUMS && sha256sum "${copied[@]}" > SHA256SUMS )

GIT_COMMIT=$(git -C ../../.. rev-parse --short HEAD 2>/dev/null || echo "")
if [ -n "$(git -C ../../.. status --porcelain 2>/dev/null)" ]; then
  GIT_DIRTY=true
else
  GIT_DIRTY=false
fi

python3 - "$DEST" "$VERSION" "$GIT_COMMIT" "$GIT_DIRTY" "${copied[@]}" <<'PY'
import hashlib, json, os, sys, datetime
dest, version, commit, dirty, *files = sys.argv[1:]
arts = []
for f in files:
    p = os.path.join(dest, f)
    arts.append({
        "file": f,
        "bytes": os.path.getsize(p),
        "sha256": hashlib.sha256(open(p, "rb").read()).hexdigest(),
    })
files = [a["file"] for a in arts]
platforms = set()
if any(f.endswith(".deb") or f.endswith(".AppImage") or ".pkg." in f or f.endswith(".tar.gz") for f in files):
    platforms.add("linux")
if any(f.endswith(".exe") for f in files):
    platforms.add("windows")
if any(f.endswith(".dmg") for f in files):
    platforms.add("macos")
platform = "multi" if len(platforms) > 1 else (platforms.pop() if platforms else "linux")

data = {
    "app": "lian",
    "name": "奁",
    "version": version,
    "platform": platform,
    "arch": "x86_64",
    "gitCommit": commit,
    "gitDirty": dirty == "true",
    "builtAt": datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec="seconds"),
    "signed": False,
    "artifacts": arts,
    "notes": [
        f"桌面版 {version}：应用库 / 三种格式导入 / 权限 / .capsule 导出",
        "应用自升级（STD-002）：支持 HTTPS 公开源与 dav:// 鉴权 WebDAV 更新源，只换代码、保留数据",
        "修复 Windows 打开应用窗口白屏且关不掉（同步命令里创建 WebView2 死锁，改为异步建窗）",
        "WebDAV 同步：canonical 逐字节、合并、附件、历史回滚",
        "STD-001 备份导入导出",
        "Linux：deb / AppImage / 便携 tar.gz / Arch 包；Windows：NSIS；macOS：universal dmg",
        "均未签名：Windows SmartScreen 提示，macOS 需右键打开",
    ],
}
open(os.path.join(dest, "BUILD.json"), "w").write(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
print(json.dumps(data, ensure_ascii=False, indent=2))
PY
echo "SHA256SUMS:"
cat "$DEST/SHA256SUMS"
