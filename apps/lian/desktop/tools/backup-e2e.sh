#!/usr/bin/env bash
# 备份导出/导入的端到端验证（STD-001）。
#
#   ./tools/backup-e2e.sh
#
# 覆盖：导出信封字段、导出→全新设备导入、重复导入零变化、拿错应用的备份被拒。
set -euo pipefail

cd "$(dirname "$0")/.."

BIN="src-tauri/target/debug/lian-desktop"
[ -x "$BIN" ] || { echo "先编译：cd src-tauri && cargo build --bin lian-desktop" >&2; exit 2; }

BASE="$PWD/.backup-e2e"
rm -rf "$BASE"
mkdir -p "$BASE/xdg-data" "$BASE/xdg-config" "$BASE/xdg-cache" "$BASE/tmp"

export GSETTINGS_BACKEND=memory
export XDG_DATA_HOME="$BASE/xdg-data"
export XDG_CONFIG_HOME="$BASE/xdg-config"
export XDG_CACHE_HOME="$BASE/xdg-cache"
export TMPDIR="$BASE/tmp"

fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "  ✓ $*"; }

# ---- A 设备：导入 + 造数据 ----
"$BIN" --data-dir "$BASE/appA" --import ../dev-samples/kanban.html > "$BASE/import.json" 2>/dev/null \
  || fail "导入失败"
APP_ID=$(python3 -c "import json;print(json.load(open('$BASE/import.json'))['appId'])")

python3 - "$BASE/appA/databases/lian.db" "$BASE/appA/assets" "$APP_ID" <<'PY'
import sqlite3,sys,os,datetime
db,assets_root,app=sys.argv[1],sys.argv[2],sys.argv[3]
now=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]+"Z"
c=sqlite3.connect(db)
for i in (1,2):
    doc='{"title":"记录%d","_id":"row_%d"}'%(i,i)
    c.execute("insert or replace into doc_records (app_id,collection,_id,_created_at,_updated_at,_deleted,data_json) values (?,?,?,?,?,0,?)",
              (app,"items","row_%d"%i,now,now,doc))
c.execute("insert or replace into app_meta (app_id,key,value) values (?,?,?)",(app,"schemaVersion","2"))
c.execute("insert or replace into sync_state (key,value) values (?,?)",(f"metaTs.{app}.schemaVersion",now))
data=b"\xde\xad\xbe\xef"
d=os.path.join(assets_root,app); os.makedirs(d,exist_ok=True)
open(os.path.join(d,"asset_bk.bin"),"wb").write(data)
c.execute("insert or replace into lian_assets (app_id,_id,belongs_to,mime,bytes,created_at,_updated_at,_deleted) values (?,?,?,?,?,?,?,0)",
          (app,"asset_bk.bin","test","application/octet-stream",len(data),now,now))
c.commit()
PY
ok "A 设备备好了 2 行 + 1 个 meta + 1 个附件"

# ---- 导出 ----
"$BIN" --data-dir "$BASE/appA" --export-backup "$BASE/backup.json" > "$BASE/export.json" 2>"$BASE/export.err" \
  || { cat "$BASE/export.err" >&2; fail "导出失败"; }
python3 - "$BASE/backup.json" <<'PY'
import json,sys
raw=open(sys.argv[1],'rb').read()
assert not raw.endswith(b'\n'), "备份文件不能有尾随换行"
d=json.loads(raw)
assert d["magic"]=="songwupei-backup", d.get("magic")
assert d["envelope"]==1 and d["app"]=="lian" and d["appName"]=="奁"
assert d["payloadKind"]=="lian.snapshot" and d["payloadVersion"]==1
assert isinstance(d["payload"]["apps"],list) and d["payload"]["apps"], d
e=d["payload"]["apps"][0]
assert isinstance(e["snapshot"],str) and isinstance(e["html"],str) and isinstance(e["manifest"],str), "三者必须是字符串"
assert e["assets"] and e["assets"][0]["bytes"]==4, e["assets"]
PY
ok "导出信封与 payload 形状符合 STD-001"

# ---- B 设备：导入 ----
"$BIN" --data-dir "$BASE/appB" --import-backup "$BASE/backup.json" > "$BASE/importB.json" 2>"$BASE/importB.err" \
  || { cat "$BASE/importB.err" "$BASE/importB.json" >&2; fail "B 导入失败"; }
python3 - "$BASE/importB.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert not s["failed"], s
assert s["apps"]>=1 and s["rows"]>=2 and s["assets"]>=1, s
PY
ok "B 设备导入成功"

python3 - "$BASE/appB/databases/lian.db" "$BASE/appB/assets" "$APP_ID" <<'PY'
import sqlite3,sys,os
db,assets_root,app=sys.argv[1],sys.argv[2],sys.argv[3]
c=sqlite3.connect(db)
n=c.execute("select count(*) from doc_records where app_id=? and collection='items'",(app,)).fetchone()[0]
assert n==2, f"行数不对: {n}"
meta=c.execute("select value from app_meta where app_id=? and key='schemaVersion'",(app,)).fetchone()
assert meta and meta[0]=="2", meta
blob=open(os.path.join(assets_root,app,"asset_bk.bin"),"rb").read()
assert blob==b"\xde\xad\xbe\xef", blob
PY
ok "B 设备的行 / meta / 附件字节都对得上"

# ---- 重复导入：应该没有变化 ----
"$BIN" --data-dir "$BASE/appB" --import-backup "$BASE/backup.json" > "$BASE/importB2.json" 2>/dev/null \
  || fail "第二次导入失败"
python3 - "$BASE/importB2.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert s["apps"]==0, f"重复导入不该有变化: {s}"
PY
ok "重复导入零变化"

# ---- 拿错应用的备份：必须被拒 ----
python3 - "$BASE/backup.json" "$BASE/foreign.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
d["app"]="zimiao"; d["appName"]="字苗"
json.dump(d,open(sys.argv[2],"w"),ensure_ascii=False)
PY
if "$BIN" --data-dir "$BASE/appB" --import-backup "$BASE/foreign.json" > "$BASE/foreign.out" 2>"$BASE/foreign.err"; then
  fail "别人家的备份被接受了"
fi
grep -q "请到「字苗」里恢复" "$BASE/foreign.err" \
  || { cat "$BASE/foreign.err" >&2; fail "拒绝提示语不对"; }
ok "拿错应用的备份被拒，提示语正确"

echo
echo "备份端到端：全部通过"
