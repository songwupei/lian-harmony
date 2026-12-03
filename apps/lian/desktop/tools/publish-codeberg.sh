#!/usr/bin/env bash
# 把 releases/<ver>/desktop 里的产物发到 Codeberg。
#
#   ./tools/publish-codeberg.sh            # 演练：只列清单，不碰网络写入
#   ./tools/publish-codeberg.sh --apply    # 真的建 release 并上传
#   ./tools/publish-codeberg.sh --apply --reuse   # release 已存在，只补传缺的资产
#   ./tools/publish-codeberg.sh --apply --draft   # 建**草稿** release（不公开），便于先核对
#   ./tools/publish-codeberg.sh --apply --release-id 14179207   # 往已有 release 追加资产
#   ./tools/publish-codeberg.sh --apply --publish-id 14179207   # 把草稿 release 公开发布
#   ./tools/publish-codeberg.sh --apply --release-id <id> --force  # 同名资产强制重传
#
# 设计成默认演练：发 release 是**对外可见**的动作，不该因为多打一个回车就
# 发生。真正执行时才会去读 token。
#
# token：环境变量 CODEBERG_API_KEY，或 ~/.config/bashrc/custom/.secrets.env
# 里同名的一行。脚本不打印它。
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(cd ../../../.. && pwd)"          # ~/harmony/apps/lian
VERSION=$(python3 -c "import json;print(json.load(open('src-tauri/tauri.conf.json'))['version'])")
TAG="v$VERSION"
REPO="songwupei/lian-harmony"
API="https://codeberg.org/api/v1/repos/$REPO"
REF="${LIAN_RELEASE_REF:-harmony}"
SRC="$ROOT/releases/$VERSION/desktop"
NOTES="$ROOT/releases/$VERSION/RELEASE-NOTES.md"
STAGE="$ROOT/releases/$VERSION/dist"

APPLY=0
REUSE=0
DRAFT=0
FORCE=0
RELEASE_ID_ARG=""
PUBLISH_ID=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --reuse) REUSE=1 ;;
    --draft) DRAFT=1 ;;
    --force) FORCE=1 ;;
    --release-id) RELEASE_ID_ARG="${2:-}"; shift ;;
    --publish-id) PUBLISH_ID="${2:-}"; shift ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

[ -d "$SRC" ] || { echo "没有产物目录：$SRC（先出包并归档）" >&2; exit 2; }
[ -f "$NOTES" ] || { echo "缺发布说明：$NOTES" >&2; exit 2; }

rm -rf "$STAGE"
mkdir -p "$STAGE"
staged=()
add() { # $1 源文件名，$2 资产名（ASCII）
  if [ -f "$SRC/$1" ]; then
    cp "$SRC/$1" "$STAGE/$2"
    staged+=("$2")
  fi
}
add "奁-${VERSION}-linux-x86_64.deb"                  "lian_${VERSION}_amd64.deb"
add "lian-${VERSION}-linux-x86_64.tar.gz"             "lian_${VERSION}_x86_64.tar.gz"
add "lian-desktop-bin-${VERSION}-1-x86_64.pkg.tar.zst" "lian_${VERSION}_x86_64.pkg.tar.zst"
add "lian_${VERSION}_amd64.AppImage"                  "lian_${VERSION}_amd64.AppImage"
add "lian_${VERSION}_x64-setup.exe"                   "lian_${VERSION}_x64-setup.exe"
add "lian_${VERSION}_universal.dmg"                   "lian_${VERSION}_universal.dmg"

if [ ${#staged[@]} -eq 0 ]; then
  echo "没有可发布的文件；先跑 tools/archive.sh" >&2
  exit 2
fi
( cd "$STAGE" && sha256sum "${staged[@]}" > SHA256SUMS )
staged+=("SHA256SUMS")

echo "仓库    $REPO"
echo "tag     $TAG  (target: $REF)"
echo "版本    $VERSION"
echo "产物"
for f in "${staged[@]}"; do
  printf '  %-42s %10s 字节\n' "$f" "$(stat -c%s "$STAGE/$f")"
done
echo "说明    $NOTES ($(wc -c < "$NOTES") 字节)"

if [ "$APPLY" -eq 0 ]; then
  echo
  if [ -n "$PUBLISH_ID" ]; then
    echo "演练：加 --apply 会把草稿 release #$PUBLISH_ID 公开发布。"
  else
    echo "演练结束。加 --apply 才会真的创建 release 并上传。"
  fi
  exit 0
fi

# ---- 真正执行 ----
TOKEN="${CODEBERG_API_KEY:-}"
if [ -z "$TOKEN" ] && [ -f "$HOME/.config/bashrc/custom/.secrets.env" ]; then
  # 那个文件里是 `export KEY=...`，还可能带引号/CRLF
  TOKEN=$(grep -E '^[[:space:]]*(export[[:space:]]+)?CODEBERG_API_KEY=' \
            "$HOME/.config/bashrc/custom/.secrets.env" | tail -1 \
          | sed -E 's/^[[:space:]]*(export[[:space:]]+)?CODEBERG_API_KEY=//' \
          | tr -d '\r' | sed -E 's/^["'\'']//; s/["'\'']$//')
fi
[ -n "$TOKEN" ] || { echo "没有 CODEBERG_API_KEY" >&2; exit 2; }

api() { # $1 方法，$2 路径，其余交给 curl
  local method="$1" path="$2"; shift 2
  curl -sS -X "$method" "$API$path" \
    -H "Authorization: token $TOKEN" \
    -H "Accept: application/json" \
    "$@"
}

if [ -n "$RELEASE_ID_ARG" ]; then
  RELEASE_ID="$RELEASE_ID_ARG"
  echo "往已有 release #$RELEASE_ID 追加资产"
else
if [ -n "$PUBLISH_ID" ]; then
  echo "发布草稿 release #$PUBLISH_ID"
  out=$(api PATCH "/releases/$PUBLISH_ID" \
    -H "Content-Type: application/json" --data '{"draft":false}')
  printf '%s' "$out" | python3 -c "import json,sys; d=json.load(sys.stdin); print('draft=',d.get('draft'),'url=',d.get('html_url'))"
  exit 0
fi

existing=$(api GET "/releases/tags/$TAG" -o /tmp/lian-rel.json -w '%{http_code}' || true)
if [ "$existing" = "200" ] && [ "$REUSE" -eq 0 ]; then
  echo "release $TAG 已存在。要补传资产请加 --reuse；要重发请先在网页上删掉它。" >&2
  exit 2
fi

if [ "$existing" = "200" ]; then
  RELEASE_ID=$(python3 -c "import json;print(json.load(open('/tmp/lian-rel.json'))['id'])")
  echo "复用 release #$RELEASE_ID"
else
  python3 - "$NOTES" "$TAG" "$REF" "$VERSION" "$DRAFT" > /tmp/lian-release-body.json <<'PY'
import json,sys
notes,tag,ref,version,draft=sys.argv[1:6]
body=open(notes,encoding="utf-8").read()
print(json.dumps({
    "tag_name": tag,
    "target_commitish": ref,
    "name": f"奁 {version} · 桌面版首发",
    "body": body,
    "draft": draft == "1",
    "prerelease": False,
}, ensure_ascii=False))
PY
  created=$(api POST "/releases" \
    -H "Content-Type: application/json" \
    --data @/tmp/lian-release-body.json)
  RELEASE_ID=$(printf '%s' "$created" | python3 -c "import json,sys;print(json.load(sys.stdin)['id'])")
  if [ "$DRAFT" -eq 1 ]; then
    echo "已创建**草稿** release #$RELEASE_ID（不公开，核对后在网页上发布）"
  else
    echo "已创建 release #$RELEASE_ID"
  fi
fi
fi

# 先查一遍已有资产：Gitea 允许同名重复上传，不查会传出一堆同名文件
api GET "/releases/$RELEASE_ID" -o /tmp/lian-assets-before.json
python3 - <<'PY' > /tmp/lian-assets.tsv
import json
for a in json.load(open("/tmp/lian-assets-before.json")).get("assets", []):
    print(f"{a['name']}\t{a['id']}\t{a['size']}")
PY

for f in "${staged[@]}"; do
  size=$(stat -c%s "$STAGE/$f")
  skip=0
  while IFS=$'\t' read -r name _id rsize; do
    [ "$name" = "$f" ] || continue
    if [ "$rsize" = "$size" ]; then skip=1; break; fi
  done < /tmp/lian-assets.tsv
  if [ "$skip" -eq 1 ] && [ "$FORCE" -eq 0 ]; then
    echo "跳过 $f（已存在，字节数一致）"
    continue
  fi
  while IFS=$'\t' read -r name id rsize; do
    [ "$name" = "$f" ] || continue
    echo "替换 $f（旧 $rsize 字节）"
    api DELETE "/releases/$RELEASE_ID/assets/$id" -o /dev/null || true
  done < /tmp/lian-assets.tsv

  echo "上传 $f"
  code=$(api POST "/releases/$RELEASE_ID/assets?name=$f" \
    -F "attachment=@$STAGE/$f" -o /tmp/lian-asset.json -w '%{http_code}' || true)
  case "$code" in
    201|200) echo "  ok" ;;
    409) echo "  已存在，跳过" ;;
    *) cat /tmp/lian-asset.json >&2; echo "  上传失败（HTTP $code）" >&2; exit 1 ;;
  esac
done

echo
echo "回读核对："
api GET "/releases/$RELEASE_ID" -o /tmp/lian-rel-final.json
python3 - "$STAGE" "${staged[@]}" <<'PY'
import json,sys,os
stage=sys.argv[1]; want=sys.argv[2:]
d=json.load(open("/tmp/lian-rel-final.json"))
got={a["name"]:a["size"] for a in d.get("assets",[])}
bad=0
for name in want:
    size=os.path.getsize(os.path.join(stage,name))
    if got.get(name)!=size:
        print(f"  ✗ {name}: 远端 {got.get(name)} / 本地 {size}")
        bad=1
    else:
        print(f"  ✓ {name} ({size} 字节)")
if bad: sys.exit(1)
print(f"\n{d.get('html_url','')}")
PY
