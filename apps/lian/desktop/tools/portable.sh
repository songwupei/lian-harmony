#!/usr/bin/env bash
# 打一个便携包：解压即用，不装包管理器。
#
#   ./tools/portable.sh            # 用 target/release 里已经编好的二进制
#
# 为什么除了 deb 还要这个：deb 只能装在 Debian 系；Arch/Fedora 用户拿到
# 一个目录就能跑，不需要先有包管理器支持。内容物和 deb 里的 `data.tar` 同源。
set -euo pipefail

cd "$(dirname "$0")/.."

BIN="src-tauri/target/release/lian-desktop"
[ -x "$BIN" ] || { echo "先出包：npx tauri build --bundles deb" >&2; exit 2; }

VERSION="$(python3 -c "import json;print(json.load(open('src-tauri/tauri.conf.json'))['version'])")"
STAGE="$PWD/.portable/奁-$VERSION"
OUT="$PWD/.portable/lian-$VERSION-linux-x86_64.tar.gz"

rm -rf "$PWD/.portable"
mkdir -p "$STAGE/usr/bin" "$STAGE/usr/share/applications" \
         "$STAGE/usr/share/icons/hicolor/128x128/apps" \
         "$STAGE/usr/share/icons/hicolor/256x256/apps"

cp "$BIN" "$STAGE/usr/bin/lian-desktop"
cp packaging/lian.desktop "$STAGE/usr/share/applications/lian.desktop"
cp src-tauri/icons/128x128.png "$STAGE/usr/share/icons/hicolor/128x128/apps/lian-desktop.png"
cp src-tauri/icons/128x128@2x.png "$STAGE/usr/share/icons/hicolor/256x256/apps/lian-desktop.png"

cat > "$STAGE/install.sh" <<'SH'
#!/bin/sh
# 装到当前用户目录，不需要 root。
set -e
PREFIX="${PREFIX:-$HOME/.local}"
cd "$(dirname "$0")"
mkdir -p "$PREFIX/bin" "$PREFIX/share/applications" \
         "$PREFIX/share/icons/hicolor/128x128/apps" \
         "$PREFIX/share/icons/hicolor/256x256/apps"
cp usr/bin/lian-desktop "$PREFIX/bin/"
cp usr/share/applications/lian.desktop "$PREFIX/share/applications/"
cp usr/share/icons/hicolor/128x128/apps/lian-desktop.png "$PREFIX/share/icons/hicolor/128x128/apps/"
cp usr/share/icons/hicolor/256x256/apps/lian-desktop.png "$PREFIX/share/icons/hicolor/256x256/apps/"
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$PREFIX/share/applications" || true
echo "装好了：$PREFIX/bin/lian-desktop"
SH
chmod +x "$STAGE/install.sh"

cat > "$STAGE/README.txt" <<TXT
奁（lián）$VERSION · 单文件 HTML 应用容器

装到当前用户目录：
    ./install.sh

直接跑（不装）：
    ./usr/bin/lian-desktop

依赖：libwebkit2gtk-4.1、libgtk-3。Arch 上包名是 webkit2gtk-4.1 / gtk3。
TXT

tar -czf "$OUT" -C "$PWD/.portable" "奁-$VERSION"
echo "$OUT"
ls -la "$OUT"
