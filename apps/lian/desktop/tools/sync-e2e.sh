#!/usr/bin/env bash
# 网盘同步的端到端验证：真起一个 WebDAV 服务器，让宿主跑完整同步。
#
#   ./tools/sync-e2e.sh
#
# 覆盖：
#   1. 首次同步把应用代码 + 快照 + 归属标记推上去
#   2. 「另一台设备」改了远端 → 本机合并、写回数据库
#   3. 再同步一轮 → 稳态零写入（全部跳过）
#   4. 第二台设备：同一份文件得到同一个 appId，双向同步后收敛
#
# 为什么要有这个脚本：合并规则的单测能证明「函数算得对」，证明不了
# 「PUT/GET/PROPFIND 的时序对」。而同步错时序的后果是静默的数据覆盖。
set -euo pipefail

cd "$(dirname "$0")/.."

BIN="src-tauri/target/debug/lian-desktop"
[ -x "$BIN" ] || { echo "先编译：cd src-tauri && cargo build --bin lian-desktop" >&2; exit 2; }

BASE="$PWD/.e2e"
PORT="${LIAN_E2E_PORT:-18765}"
rm -rf "$BASE"
mkdir -p "$BASE/dav" "$BASE/app" "$BASE/appB" "$BASE/xdg-data" "$BASE/xdg-config" "$BASE/xdg-cache" "$BASE/tmp"

export GSETTINGS_BACKEND=memory
export XDG_DATA_HOME="$BASE/xdg-data"
export XDG_CONFIG_HOME="$BASE/xdg-config"
export XDG_CACHE_HOME="$BASE/xdg-cache"
export TMPDIR="$BASE/tmp"

python3 tools/mock-dav.py --root "$BASE/dav" --port "$PORT" --user u --pass p > "$BASE/dav.log" 2>&1 &
SRV=$!
trap 'kill $SRV 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do
  grep -q listening "$BASE/dav.log" 2>/dev/null && break
  sleep 0.1
done

fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "  ✓ $*"; }

sync_run() {
  local data_dir="$1" out="$2"
  "$BIN" --data-dir "$data_dir" --dav-sync "$BASE/cfg.json" > "$out" 2>"$out.err" || {
    cat "$out" "$out.err" >&2
    fail "$data_dir 同步失败"
  }
}

# ---- 1. 导入一个应用 ----
"$BIN" --data-dir "$BASE/app" --import ../dev-samples/kanban.html > "$BASE/import.json" 2>"$BASE/import.err" \
  || { cat "$BASE/import.err" >&2; fail "导入失败"; }
APP_ID=$(python3 -c "import json;print(json.load(open('$BASE/import.json'))['appId'])")
ok "导入 $APP_ID"

cat > "$BASE/cfg.json" <<EOF
{"url":"http://127.0.0.1:$PORT/dav","user":"u","password":"p","dir":"奁"}
EOF

# ---- 2. 首次同步 ----
sync_run "$BASE/app" "$BASE/sync1.json"
python3 - "$BASE/sync1.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert s["apps"] >= 1, s
assert s["uploaded"] == 1, s
assert not s["errors"], s
PY
ok "首次同步：1 个应用已上传"

[ -f "$BASE/dav/奁/lian-sync.json" ] || fail "缺归属标记"
[ -f "$BASE/dav/奁/data/$APP_ID.json" ] || fail "缺快照"
[ -f "$BASE/dav/奁/apps/$APP_ID/index.html" ] || fail "缺应用代码"
ok "远端文件齐全（标记 / 快照 / 代码）"

python3 - "$BASE/dav/奁/data/$APP_ID.json" <<'PY'
import json,sys
raw=open(sys.argv[1],'rb').read()
assert not raw.endswith(b'\n'), "快照不能有尾随换行"
d=json.loads(raw)
assert d["v"]==1 and d["appId"].startswith("html.app-"), d
assert set(["collections","meta","metaTs","assets","code"]).issubset(d), d.keys()
PY
ok "快照是无尾随换行的 canonical JSON"

# ---- 3. 模拟另一台设备改远端 ----
python3 - "$BASE/dav/奁/data/$APP_ID.json" <<'PY'
import json,sys,datetime
path=sys.argv[1]
d=json.load(open(path))
now=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]+"Z"
d.setdefault("collections",{})["items"]=[{
    "_id":"phone_row_1",
    "_created_at":now,
    "_updated_at":now,
    "_deleted":0,
    "doc":"{\"title\":\"来自手机\",\"_id\":\"phone_row_1\"}"
}]
d.setdefault("meta",{})["fromPhone"]="1"
d.setdefault("metaTs",{})["fromPhone"]=now
json.dump(d,open(path,"w"),ensure_ascii=False,separators=(",",":"))
PY
ok "已在远端加入一行 + 一个 meta（模拟手机端）"

# ---- 4. 再同步：应该把远端的新东西合并进本机 ----
sync_run "$BASE/app" "$BASE/sync2.json"
python3 - "$BASE/app/databases/lian.db" "$APP_ID" <<'PY'
import sqlite3,sys
db,app=sys.argv[1],sys.argv[2]
c=sqlite3.connect(db)
row=c.execute("select data_json from doc_records where app_id=? and collection='items' and _id='phone_row_1'",(app,)).fetchone()
assert row, "远端新增的行没有落到本机"
assert "来自手机" in row[0], row
meta=c.execute("select value from app_meta where app_id=? and key='fromPhone'",(app,)).fetchone()
assert meta and meta[0]=="1", meta
print("  本机已合并远端新增的行和 meta")
PY
ok "合并结果已写回本机数据库"

# ---- 5. 第三轮：稳态零写入 ----
sync_run "$BASE/app" "$BASE/sync3.json"
python3 - "$BASE/sync3.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert not s["errors"], s
assert s["uploaded"] == 0, f"稳态不该再上传: {s}"
assert s["skipped"] >= 1, f"稳态应该跳过: {s}"
PY
ok "第三轮全部跳过（没有重复上传）"

# ---- 5b. 附件同步 + 历史快照 ----
python3 - "$BASE/app/databases/lian.db" "$BASE/app/assets" "$APP_ID" <<'PY'
import sqlite3,sys,datetime,os
db,assets_root,app=sys.argv[1],sys.argv[2],sys.argv[3]
now=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]+"Z"
data=b"\x01\x02\x03\x04"
d=os.path.join(assets_root,app)
os.makedirs(d,exist_ok=True)
with open(os.path.join(d,"asset_test.bin"),"wb") as f:
    f.write(data)
c=sqlite3.connect(db)
c.execute("insert or replace into lian_assets (app_id,_id,belongs_to,mime,bytes,created_at,_updated_at,_deleted) values (?,?,?,?,?,?,?,0)",
          (app,"asset_test.bin","test","application/octet-stream",len(data),now,now))
c.commit()
PY

sync_run "$BASE/app" "$BASE/sync5.json"
[ -f "$BASE/dav/奁/assets/$APP_ID/asset_test.bin" ] || fail "附件没有上传"
python3 - "$BASE/dav/奁/assets/$APP_ID/asset_test.bin" <<'PY'
import sys
assert open(sys.argv[1],"rb").read()==b"\x01\x02\x03\x04"
PY
ok "附件字节已上传且内容一致"

COUNT=$(find "$BASE/dav/奁/.history/$APP_ID" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l)
[ "$COUNT" -ge 1 ] || fail "覆盖远端前没有写历史快照"
[ "$COUNT" -le 3 ] || fail "历史快照超过 3 版（$COUNT）"
ok "历史快照已保留（$COUNT 版，上限 3）"

# ---- 6. 第二台设备：双向收敛 ----
"$BIN" --data-dir "$BASE/appB" --import ../dev-samples/kanban.html > "$BASE/importB.json" 2>/dev/null \
  || fail "B 设备导入失败"
APP_B=$(python3 -c "import json;print(json.load(open('$BASE/importB.json'))['appId'])")
[ "$APP_B" = "$APP_ID" ] || fail "同一份文件在两台设备上得到了不同的 appId：$APP_ID vs $APP_B"
ok "B 设备导入同一文件，appId 一致"

sync_run "$BASE/appB" "$BASE/syncB1.json"
python3 - "$BASE/appB/databases/lian.db" "$APP_ID" <<'PY'
import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
row=c.execute("select data_json from doc_records where app_id=? and _id='phone_row_1'",(sys.argv[2],)).fetchone()
assert row, "B 没有拉到远端的行"
PY
ok "B 首次同步拉到了远端数据"
python3 - "$BASE/appB/assets/$APP_ID/asset_test.bin" <<'PY'
import sys
assert open(sys.argv[1],"rb").read()==b"\x01\x02\x03\x04"
PY
ok "B 拉到了附件字节"

# B 自己写一行（模拟 B 上的应用写数据）
python3 - "$BASE/appB/databases/lian.db" "$APP_ID" <<'PY'
import sqlite3,sys,datetime,json
db,app=sys.argv[1],sys.argv[2]
now=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]+"Z"
doc=json.dumps({"title":"来自B","_id":"b_row_1"},ensure_ascii=False,separators=(",",":"))
c=sqlite3.connect(db)
c.execute(
    "insert or replace into doc_records "
    "(app_id,collection,_id,_created_at,_updated_at,_deleted,data_json) values (?,?,?,?,?,0,?)",
    (app,"items","b_row_1",now,now,doc),
)
c.commit()
PY

sync_run "$BASE/appB" "$BASE/syncB2.json"
python3 - "$BASE/syncB2.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert not s["errors"], s
assert s["uploaded"] == 1, s
PY
ok "B 把新数据推了上去"

sync_run "$BASE/app" "$BASE/sync4.json"
python3 - "$BASE/app/databases/lian.db" "$APP_ID" <<'PY'
import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
rows={r[0]:r[1] for r in c.execute("select _id,data_json from doc_records where app_id=? and collection='items'",(sys.argv[2],))}
assert "phone_row_1" in rows and "b_row_1" in rows, rows
assert "来自B" in rows["b_row_1"], rows["b_row_1"]
print("  A 现在同时有：", ", ".join(sorted(rows)))
PY
ok "A 拉到了 B 写的数据"

# 收敛：两边再各同步一次都应该全部跳过
for DEV in app appB; do
  sync_run "$BASE/$DEV" "$BASE/conv-$DEV.json"
  python3 - "$BASE/conv-$DEV.json" "$DEV" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert not s["errors"], s
assert s["uploaded"] == 0 and s["skipped"] >= 1, f"{sys.argv[2]} 未收敛: {s}"
PY
done
ok "A/B 都进入稳态（零上传）"


# ---- 7. 历史回滚 ----
# history / restore 走的是「已保存的配置」，所以先把它落到数据目录里
python3 - "$BASE/app" "$PORT" <<'PY'
import json,sys,os
app,port=sys.argv[1],sys.argv[2]
json.dump({"url":f"http://127.0.0.1:{port}/dav","user":"u","dir":"奁"},
          open(os.path.join(app,"sync.json"),"w"))
open(os.path.join(app,".davpass"),"w").write("p")
PY

"$BIN" --data-dir "$BASE/app" --dav-history "$APP_ID" > "$BASE/history.json" 2>"$BASE/history.err" \
  || { cat "$BASE/history.err"; fail "取历史列表失败"; }
NAME=$(python3 -c "import json;h=json.load(open('$BASE/history.json'))['history'];assert h,'远端没有历史快照';print(h[0]['name'])") \
  || fail "历史列表为空"
ok "远端历史列表：$NAME"

START=$(date -u +%Y-%m-%dT%H:%M:%S)
"$BIN" --data-dir "$BASE/app" --dav-restore "$APP_ID" --history "$NAME" > "$BASE/restore.json" 2>"$BASE/restore.err" \
  || { cat "$BASE/restore.err"; fail "回滚失败"; }
ok "回滚完成：$(python3 -c "import json;print(json.load(open('$BASE/restore.json'))['restored'])")"

python3 - "$BASE/app/databases/lian.db" "$APP_ID" "$START" <<'PY'
import sqlite3,sys
db,app,start=sys.argv[1],sys.argv[2],sys.argv[3]
c=sqlite3.connect(db)
rows=[r[0] for r in c.execute("select _updated_at from doc_records where app_id=?",(app,))]
assert rows, "回滚后本机一行都没有，样例前提不成立"
assert any(r >= start for r in rows), f"时间戳没有盖成 now：{rows[:3]}"
ledger=c.execute("select count(*) from sync_state where key in (?,?)",
                 (f"etag.{app}", f"fp.{app}")).fetchone()[0]
assert ledger==0, "etag/fp 账本没清，下一轮会跳过回滚"
print("  行时间戳已盖 now，账本已清")
PY
ok "回滚的时间戳与账本符合契约 §7.12"

# 账本清干净了，下一轮必须真的推上去
sync_run "$BASE/app" "$BASE/sync-restore.json"
python3 - "$BASE/sync-restore.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert not s["errors"], s
assert s["uploaded"]==1, f"回滚后没有推上去: {s}"
PY
ok "回滚结果已推回远端"


# ---- 8. 错误路径 ----
# 8a. 密码错：必须给出可读的提示，而不是一句「同步失败」
python3 - "$BASE" "$PORT" <<'PY'
import json,sys,os
base,port=sys.argv[1],sys.argv[2]
json.dump({"url":f"http://127.0.0.1:{port}/dav","user":"u","password":"wrong","dir":"奁"},
          open(os.path.join(base,"wrong.json"),"w"))
PY
if "$BIN" --data-dir "$BASE/app" --dav-sync "$BASE/wrong.json" > "$BASE/wrong.out" 2>"$BASE/wrong.err"; then
  fail "错误密码居然同步成功"
fi
grep -q "401\|密码" "$BASE/wrong.err" || { cat "$BASE/wrong.err"; fail "错误密码的提示不清楚"; }
ok "错误密码被拒，提示可读"

# 8b. 远端坏文件：必须跳过这个应用，**本机一个字都不动**
python3 - "$BASE/app/databases/lian.db" "$APP_ID" > "$BASE/count-before.txt" <<'PY'
import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
print(c.execute("select count(*) from doc_records where app_id=? and _deleted=0",(sys.argv[2],)).fetchone()[0])
PY
printf '{ this is not json' > "$BASE/dav/奁/data/$APP_ID.json"
"$BIN" --data-dir "$BASE/app" --dav-sync "$BASE/cfg.json" > "$BASE/corrupt.json" 2>/dev/null || true
python3 - "$BASE/corrupt.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert s["errors"], f"坏快照没有被报出来: {s}"
assert any("合法的 JSON" in e for e in s["errors"]), s["errors"]
PY
python3 - "$BASE/app/databases/lian.db" "$APP_ID" "$BASE/count-before.txt" <<'PY'
import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
after=c.execute("select count(*) from doc_records where app_id=? and _deleted=0",(sys.argv[2],)).fetchone()[0]
before=int(open(sys.argv[3]).read().strip())
assert after==before, f"坏快照把本机数据改了：{before} → {after}"
PY
ok "坏快照被跳过，本机数据未动"

echo
echo "同步端到端：全部通过"
