#!/usr/bin/env bash
# 桥接自检：导入测试页 → 打开 → 等页面汇报 → 按结果退出。
#
#   ./tools/selftest.sh
#
# 为什么不用 `tauri dev` 手点：桥接是「页面 JS ↔ Rust ↔ SQLite」三者一起才
# 成立的东西，肉眼点一遍只能确认「看起来没坏」。这个脚本跑的是
# tests/bridge.html 里的 15 条断言，全过才退出 0。
#
# XDG_* 全部指到本地临时目录：自检不该碰用户真实的 WebKit 缓存和配置。
set -euo pipefail

cd "$(dirname "$0")/.."

BIN="src-tauri/target/debug/lian-desktop"
if [ ! -x "$BIN" ]; then
  echo "先编译：cd src-tauri && cargo build --bin lian-desktop" >&2
  exit 2
fi

DATA="${LIAN_SELFTEST_DIR:-$PWD/.selftest-data}"
rm -rf "$DATA"
mkdir -p "$DATA/xdg-data" "$DATA/xdg-config" "$DATA/xdg-cache" "$DATA/tmp"

export GSETTINGS_BACKEND=memory
export XDG_DATA_HOME="$DATA/xdg-data"
export XDG_CONFIG_HOME="$DATA/xdg-config"
export XDG_CACHE_HOME="$DATA/xdg-cache"
export TMPDIR="$DATA/tmp"

exec "$BIN" --data-dir "$DATA/app" --selftest tests/bridge.html
