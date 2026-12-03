#!/usr/bin/env bash
# 验证「network 权限」是真的执行层约束，不是界面上的装饰。
#
#   ./tools/network-e2e.sh
#
# 两档：
#   1. 默认（未授权）→ 页面 fetch 必须被 CSP 拦下来
#   2. 授权后       → 同一个 fetch 必须成功
#
# 用本地固定端口而不是公网地址：分得清「CSP 拦的」和「网络不通」。
set -euo pipefail

cd "$(dirname "$0")/.."

BIN="src-tauri/target/debug/lian-desktop"
[ -x "$BIN" ] || { echo "先编译：cd src-tauri && cargo build --bin lian-desktop" >&2; exit 2; }

BASE="$PWD/.network-e2e"
PORT="${LIAN_CSP_PORT:-18799}"
rm -rf "$BASE"
mkdir -p "$BASE/pages" "$BASE/app" "$BASE/xdg-data" "$BASE/xdg-config" "$BASE/xdg-cache" "$BASE/tmp"

export GSETTINGS_BACKEND=memory
export XDG_DATA_HOME="$BASE/xdg-data"
export XDG_CONFIG_HOME="$BASE/xdg-config"
export XDG_CACHE_HOME="$BASE/xdg-cache"
export TMPDIR="$BASE/tmp"

python3 tools/csp-server.py "$PORT" > "$BASE/server.log" 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null || true' EXIT
sleep 0.6

fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "  ✓ $*"; }

for f in network-blocked network-allowed; do
  sed "s/__PORT__/$PORT/g" "tests/$f.html" > "$BASE/pages/$f.html"
done

# ---- 1. 未授权 ----
OUT=$("$BIN" --data-dir "$BASE/app" --selftest "$BASE/pages/network-blocked.html" 2>/dev/null || true)
echo "$OUT" | grep -q "0 failed" || fail "未授权时 fetch 没有被拦住：$OUT"
ok "未授权：fetch 被 CSP 拦下"

# ---- 2. 授权 ----
"$BIN" --data-dir "$BASE/app" --import "$BASE/pages/network-allowed.html" > "$BASE/imp.json" 2>/dev/null \
  || fail "导入联网测试页失败"
APP_ID=$(python3 -c "import json;print(json.load(open('$BASE/imp.json'))['appId'])")

python3 - "$BASE/app/databases/lian.db" "$APP_ID" <<'PY'
import sqlite3,sys,datetime
db,app=sys.argv[1],sys.argv[2]
now=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]+"Z"
c=sqlite3.connect(db)
c.execute("insert or replace into lian_permissions (app_id,permission,reason,granted,asked_at) values (?,?,?,1,?)",
          (app,"network","访问网络",now))
c.commit()
PY

OUT=$("$BIN" --data-dir "$BASE/app" --selftest "$BASE/pages/network-allowed.html" 2>/dev/null || true)
echo "$OUT" | grep -q "0 failed" || fail "授权后 fetch 仍然失败：$OUT"
ok "授权后：fetch 成功拿到 pong"

echo
echo "权限执行层验证：全部通过"
