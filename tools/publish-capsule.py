#!/usr/bin/env python3
"""奁胶囊发布一条龙（以周报进度汇总为第一个落地应用）。

用法：
  publish-capsule --config /path/to/weekly-report-src/config.json 1.0.5 \
      --notes "修复..." [--dry-run] [--no-push] [--no-cloud] [--no-pre-upgrade]

流程：
  1. 内部 HTML 升版本 → 自动生成公开干净版（SEED=[]）
  2. 用 pack-capsule.mjs 打公开干净胶囊；基于 seed.capsule 更新内部完整胶囊
  3. 预检：application_id / 干净包 0 记录 / contentHash / sha256
  4. 升级前快照（STD-001 上传到网盘 backups/pre-upgrade/）
  5. 更新私有网盘：apps/<appId>（内部完整版）+ data/<appId>.json 的 code.*
     以及作者自测用 updates/<slug>/（内部更新源）
  6. 更新 Codeberg 公开仓库（干净包 + manifest + SHA256SUMS + README + catalog）
     commit / push / 回读校验
  7. 回写规范源目录 weekly-report-src（internal.html / seed.capsule / config.json）

配置里的 publicUpdateUrl 给公开干净包用；internalUpdateUrl 给内部完整版用
（例如 dav://updates/weekly-report，奁需要已配置同一网盘的同步）。
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import importlib.util
import json
import pathlib
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import urllib.request


SOURCE_ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_DATA_DIR = pathlib.Path.home() / ".local/share/com.songwupei.lian"
DEFAULT_BINARY = pathlib.Path(
    "/home/songwp/harmony/apps/lian/source/apps/lian/desktop/src-tauri/target/release/lian-desktop"
)

SEED_START = "/* ============ 种子数据（历期定稿周报，首次导入） ============ */"
SEED_END = "\n\nasync function seedIfEmpty() {"
CLEAN_HEADER = "/* ============ 公开干净版：不内置历史周报种子数据 ============ */"


class PublishError(Exception):
    pass


def log(msg: str) -> None:
    print(f"[publish] {msg}", flush=True)


def load_cloud_backup():
    path = SOURCE_ROOT / "apps/lian/desktop/tools/cloud-backup.py"
    spec = importlib.util.spec_from_file_location("lian_cloud_backup", path)
    if spec is None or spec.loader is None:
        raise PublishError(f"无法加载 {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def content_hash(text: str) -> str:
    """与 CodeIdentity.ts / Rust ids::content_hash 逐位一致（UTF-16 码元）。"""
    a = 0x811C9DC5
    b = 0x9E3779B9
    raw = text.encode("utf-16-le")
    units = len(raw) // 2
    for i in range(units):
        c = raw[2 * i] | (raw[2 * i + 1] << 8)
        a = (a * 31 + c) & 0xFFFFFFFF
        b = (b * 8191 + c * 7) & 0xFFFFFFFF
    return f"{a:08x}{b:08x}{units:x}"


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def utc_iso_ms() -> str:
    now = dt.datetime.now(dt.timezone.utc)
    return now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}Z"


def version_tuple(v: str) -> tuple[int, ...]:
    try:
        return tuple(int(x) for x in v.split("."))
    except ValueError as e:
        raise PublishError(f"版本号不是 x.y.z：{v}") from e


def bump_version_in_html(html: str, old: str, new: str) -> str:
    needle = f'id="appVersion">v{old}'
    if html.count(needle) != 1:
        raise PublishError(f"内部 HTML 里找不到恰好一处版本标记 {needle!r}")
    return html.replace(needle, f'id="appVersion">v{new}', 1)


def make_clean_html(html: str) -> str:
    i = html.find(SEED_START)
    j = html.find(SEED_END, i if i >= 0 else 0)
    if i < 0 or j < 0:
        raise PublishError("内部 HTML 里找不到种子数据段标记，无法生成公开干净版")
    clean = html[:i] + CLEAN_HEADER + "\nconst SEED = [];" + html[j:]
    if "const SEED = [];" not in clean:
        raise PublishError("生成公开干净版后没有 SEED=[]")
    if SEED_START in clean:
        raise PublishError("公开干净版里仍残留内部种子标记")
    return clean


def check_capsule(path: pathlib.Path, *, clean: bool, app_id: str, version: str,
                  update_url: str, expected_html: str) -> dict:
    con = sqlite3.connect(path)
    try:
        appid = con.execute("PRAGMA application_id").fetchone()[0]
        if appid != 1128353875:
            raise PublishError(f"{path.name}: application_id={appid}，应为 1128353875")
        meta = dict(con.execute("select key, value from app_meta").fetchall())
        ui_rows = con.execute("select id, html, is_active from app_ui").fetchall()
        active = [r for r in ui_rows if r[2] == 1]
        if len(active) != 1:
            raise PublishError(f"{path.name}: app_ui 活跃行数为 {len(active)}")
        html = active[0][1]
        if html != expected_html:
            raise PublishError(f"{path.name}: app_ui.html 与期望 HTML 不一致")
        if meta.get("app_version") != version:
            raise PublishError(f"{path.name}: app_version={meta.get('app_version')} != {version}")
        if update_url and meta.get("update_url") != update_url:
            raise PublishError(f"{path.name}: update_url={meta.get('update_url')} != {update_url}")
        counts = {}
        for table in ("doc_records", "doc_storage", "doc_assets"):
            try:
                counts[table] = con.execute(f"select count(*) from {table}").fetchone()[0]
            except sqlite3.OperationalError:
                counts[table] = 0
        if clean:
            if any(counts.values()):
                raise PublishError(f"{path.name}: 公开干净包仍有预置数据 {counts}")
            try:
                assets = con.execute("select count(*) from app_assets").fetchone()[0]
            except sqlite3.OperationalError:
                assets = 0
            if assets:
                raise PublishError(f"{path.name}: 公开干净包仍有 {assets} 个 app_assets")
        return {
            "appId": app_id,
            "version": meta.get("app_version", ""),
            "contentHash": content_hash(html),
            "sha256": sha256_file(path),
            "size": path.stat().st_size,
            "counts": counts,
            "updateUrl": meta.get("update_url", ""),
            "meta": meta,
        }
    finally:
        con.close()


def build_clean_capsule(cfg: dict, clean_html: str, version: str, stage: pathlib.Path) -> tuple[pathlib.Path, dict]:
    html_path = stage / "clean.html"
    html_path.write_text(clean_html, encoding="utf-8")
    out_path = stage / f"{cfg['slug']}-{version}.capsule"
    pack = cfg.get("packCapsule") or str(SOURCE_ROOT / "tools/pack-capsule.mjs")
    node = shutil.which("node") or "node"
    cmd = [
        node, pack, str(html_path),
        "--id", cfg["appId"],
        "--name", cfg["name"],
        "--version", version,
        "--update-url", cfg["publicUpdateUrl"],
        "-o", str(out_path),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0 or not out_path.exists():
        raise PublishError(f"打公开包失败：{r.stderr.strip() or r.stdout.strip()}")
    info = check_capsule(
        out_path,
        clean=True,
        app_id=cfg["appId"],
        version=version,
        update_url=cfg["publicUpdateUrl"],
        expected_html=clean_html,
    )
    return out_path, info


def build_internal_capsule(cfg: dict, internal_html: str, version: str,
                           stage: pathlib.Path) -> tuple[pathlib.Path, dict]:
    baseline = pathlib.Path(cfg["seedCapsule"])
    if not baseline.is_absolute():
        baseline = pathlib.Path(cfg["_config_dir"]) / baseline
    out_path = stage / f"{cfg['name']}-{version}.capsule"
    shutil.copy2(baseline, out_path)
    update_url = cfg.get("internalUpdateUrl") or cfg["publicUpdateUrl"]
    now_sql = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    con = sqlite3.connect(out_path)
    try:
        con.execute("PRAGMA application_id = 1128353875")
        cur = con.execute("UPDATE app_ui SET html = ? WHERE is_active = 1", (internal_html,))
        if cur.rowcount != 1:
            raise PublishError(f"内部基线 app_ui 活跃行数为 {cur.rowcount}")
        con.execute(
            "INSERT INTO app_meta (key, value) VALUES ('app_version', ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (version,),
        )
        con.execute(
            "INSERT INTO app_meta (key, value) VALUES ('update_url', ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (update_url,),
        )
        con.execute(
            "INSERT INTO app_meta (key, value) VALUES ('updated_at', ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (now_sql,),
        )
        con.commit()
    finally:
        con.close()
    info = check_capsule(
        out_path,
        clean=False,
        app_id=cfg["appId"],
        version=version,
        update_url=update_url,
        expected_html=internal_html,
    )
    if info["counts"].get("doc_records", 0) <= 0:
        raise PublishError("内部完整包没有 doc_records，确认 seed.capsule 是不是内部基线")
    return out_path, info


def update_public_readme(app_dir: pathlib.Path, cfg: dict, version: str, clean_info: dict, notes: str) -> None:
    old_readme = ""
    readme_path = app_dir / "README.md"
    if readme_path.exists():
        old_readme = readme_path.read_text(encoding="utf-8")
    intro = ""
    m = re.search(r"^# .*?\n\n(.*?)\n\n## 包信息", old_readme, re.S)
    if m:
        intro = m.group(1).strip()
    if not intro:
        intro = "周循环进度管理：多期周报档案、按域分组的任务进度、概览统计、跨周状态分布与任务追踪，并可一键导出 750px 周报定稿 HTML。"
    note_lines = [ln.rstrip() for ln in notes.splitlines() if ln.strip()]
    if not note_lines:
        note_lines = ["更新内容见发布记录。"]
    body_notes = "\n".join(ln if ln.lstrip().startswith("- ") else f"- {ln.strip()}" for ln in note_lines)
    readme = f"""# {cfg['name']} {version}

{intro}

## 包信息

- 应用名：`{cfg['name']}`
- appId：`{cfg['appId']}`（由应用名派生，**不要改应用名**）
- 版本：`{version}`
- 文件：`{cfg['slug']}-{version}.capsule`
- 内容指纹：`{clean_info['contentHash']}`
- 预置存档：无（`doc_storage` / `doc_records` / `doc_assets` 均为 0；HTML 内不含历史周报种子数据）
- 自升级源：`{cfg['publicUpdateUrl']}`

## 安装

奁 →「打开文件」→ 选 `{cfg['slug']}-{version}.capsule`。

同名重新导入会替换代码、保留设备上的数据；这个公开包本身不带预置周报数据。

## 升级

在奁首页**长按**「{cfg['name']}」卡片 → 选择「检查更新」。
容器会下载 `manifest.json` 与新版 `.capsule`，校验 `sha256` 后只替换界面代码，
应用里的周报与任务记录原样保留；检查失败时旧版本不受影响。

## {version} 有什么

{body_notes}

## 校验

```bash
sha256sum -c SHA256SUMS
```
"""
    readme_path.write_text(readme, encoding="utf-8")


def update_public_repo(cfg: dict, version: str, clean_capsule: pathlib.Path,
                       clean_info: dict, notes: str, catalog_note: str | None) -> pathlib.Path:
    repo = pathlib.Path(cfg["publicRepo"])
    app_dir = repo / cfg["publicRelDir"]
    if not app_dir.exists():
        raise PublishError(f"公开仓库目录不存在：{app_dir}")
    app_dir.mkdir(parents=True, exist_ok=True)
    file_name = f"{cfg['slug']}-{version}.capsule"
    dest = app_dir / file_name
    shutil.copy2(clean_capsule, dest)
    for old in app_dir.glob(f"{cfg['slug']}-*.capsule"):
        if old.name != file_name:
            old.unlink()
    local_manifest = {
        "appId": cfg["appId"],
        "name": cfg["name"],
        "version": version,
        "file": file_name,
        "contentHash": clean_info["contentHash"],
        "sha256": clean_info["sha256"],
        "seed": False,
    }
    (app_dir / "manifest.json").write_text(
        json.dumps(local_manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    (app_dir / "SHA256SUMS").write_text(f"{clean_info['sha256']}  {file_name}\n", encoding="utf-8")
    update_public_readme(app_dir, cfg, version, clean_info, notes)

    # catalog.json
    cat_path = repo / "catalog.json"
    catalog = json.loads(cat_path.read_text(encoding="utf-8"))
    catalog["generatedAt"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    found = False
    for entry in catalog.get("apps", []):
        if entry.get("appId") == cfg["appId"]:
            entry.update(
                {
                    "version": version,
                    "file": file_name,
                    "contentHash": clean_info["contentHash"],
                    "sha256": clean_info["sha256"],
                    "size": clean_info["size"],
                    "path": f"{cfg['publicRelDir']}/{file_name}",
                }
            )
            if catalog_note:
                entry["note"] = catalog_note
            found = True
            break
    if not found:
        raise PublishError(f"catalog.json 里找不到 {cfg['appId']}")
    cat_path.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    # root README
    readme_path = repo / "README.md"
    if readme_path.exists():
        text = readme_path.read_text(encoding="utf-8")
        lines = text.splitlines()
        new_lines = []
        summary = notes.strip().splitlines()[0].strip() if notes.strip() else "更新"
        for ln in lines:
            if ln.startswith("| 周报进度汇总 |"):
                parts = ln.split("|")
                if len(parts) >= 6:
                    parts[2] = f" {version} "
                    parts[3] = f" `{cfg['publicRelDir']}/{file_name}` "
                    ln = "|".join(parts)
            elif ln.startswith("- 周报进度汇总 "):
                ln = f"- 周报进度汇总 {version}：{summary}"
            new_lines.append(ln)
        readme_path.write_text("\n".join(new_lines) + "\n", encoding="utf-8")
    return dest


def git_commit_push(repo: pathlib.Path, version: str, notes: str) -> str:
    def git(*args: str) -> str:
        r = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
        if r.returncode != 0:
            raise PublishError(f"git {' '.join(args)} 失败：{r.stderr.strip() or r.stdout.strip()}")
        return r.stdout.strip()

    git("add", "-A")
    status = git("status", "--porcelain")
    if not status:
        raise PublishError("公开仓库没有任何改动")
    summary = notes.strip().splitlines()[0].strip() if notes.strip() else f"Release {version}"
    git("-c", "user.name=songwupei", "-c", "user.email=songwupei@163.com", "commit", "-m", f"Release weekly-report {version}: {summary}")
    branch = git("symbolic-ref", "--short", "HEAD")
    git("push", "origin", f"HEAD:{branch}")
    local = git("rev-parse", "HEAD")
    remote = git("ls-remote", "origin", f"refs/heads/{branch}").split()[0]
    if local != remote:
        raise PublishError(f"远端 main 校验失败：local={local} remote={remote}")
    return local


def verify_public_url(cfg: dict, version: str, clean_capsule: pathlib.Path, clean_info: dict) -> None:
    base = cfg["publicUpdateUrl"].rstrip("/")
    headers = {"User-Agent": "lian-capsule-publish/1.0"}

    def get(url: str) -> bytes:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=45) as r:
            return r.read()

    manifest = json.loads(get(f"{base}/manifest.json").decode("utf-8"))
    if manifest.get("version") != version or manifest.get("sha256") != clean_info["sha256"]:
        raise PublishError(f"远端 manifest 校验失败：{manifest}")
    remote = get(f"{base}/{manifest['file']}")
    actual = hashlib.sha256(remote).hexdigest()
    if actual != clean_info["sha256"]:
        raise PublishError(f"远端胶囊 sha256 校验失败：{actual} != {clean_info['sha256']}")
    if remote != clean_capsule.read_bytes():
        raise PublishError("远端胶囊与本地构建不一致")


def update_cloud(cfg: dict, data_dir: pathlib.Path, version: str, internal_html: str,
                 internal_capsule: pathlib.Path, internal_info: dict,
                 clean_capsule: pathlib.Path, clean_info: dict) -> None:
    cloud = load_cloud_backup()
    scfg = cloud.load_sync_config(data_dir)
    dav = cloud.Dav(scfg["url"], scfg["user"], scfg["password"], scfg["dir"])
    app_id = cfg["appId"]

    # 1) 内部完整版代码 → apps/<appId>/index.html + manifest.json
    old_manifest_text = dav.get_text(f"apps/{app_id}/manifest.json")
    old_manifest = json.loads(old_manifest_text) if old_manifest_text else {}
    internal_url = cfg.get("internalUpdateUrl") or cfg["publicUpdateUrl"]
    new_manifest = {
        "appId": app_id,
        "name": cfg["name"],
        "version": version,
        "entry": old_manifest.get("entry", "index.html"),
        "description": old_manifest.get("description", "Capsule 应用"),
        "format": old_manifest.get("format", "capsule"),
        "importedAt": old_manifest.get("importedAt", utc_iso_ms()),
        "contentHash": internal_info["contentHash"],
        "updateUrl": internal_url,
        "origin": old_manifest.get("origin", f"{cfg['slug']}-{version}.capsule"),
    }
    dav.put_bytes(f"apps/{app_id}/index.html", internal_html.encode("utf-8"), "text/html; charset=utf-8")
    dav.put_bytes(
        f"apps/{app_id}/manifest.json",
        (json.dumps(new_manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8"),
    )
    log(f"已更新私有网盘 apps/{app_id} → v{version}（内部完整版，updateUrl={internal_url}）")

    # 2) data/<appId>.json 的 code.version / code.updatedAt：只替换 code 字段，保留字节其余部分
    data_path = f"data/{app_id}.json"
    raw = dav.get_text(data_path)
    if raw is None:
        raise PublishError(f"网盘上找不到 {data_path}")
    stamp = utc_iso_ms()
    replacement = f'"code":{{"version":"{version}","updatedAt":"{stamp}"}}'
    raw2, n = re.subn(
        r'"code":\{"version":"[^"]*","updatedAt":"[^"]*"\}', replacement, raw, count=1
    )
    if n != 1:
        raise PublishError(f"{data_path} 里找不到唯一的 code 块")
    try:
        before = json.loads(raw)
        after = json.loads(raw2)
        before["code"] = after["code"]
        if before != after:
            raise PublishError("更新 code 块时意外改动了其他字段")
    except json.JSONDecodeError as e:
        raise PublishError(f"{data_path} 不是合法 JSON：{e}") from e
    dav.put_bytes(data_path, raw2.encode("utf-8"))
    log(f"已更新 {data_path} code.version=v{version}, updatedAt={stamp}")

    # 3) 作者自测 WebDAV update 源：updates/<slug>/（内部完整胶囊）
    upd_dir = f"updates/{cfg['slug']}"
    dav.ensure_dir(upd_dir)
    upd_file = f"{cfg['slug']}-{version}.capsule"
    upd_manifest = {
        "appId": app_id,
        "name": cfg["name"],
        "version": version,
        "file": upd_file,
        "sha256": internal_info["sha256"],
        "contentHash": internal_info["contentHash"],
        "seed": True,
    }
    dav.put_bytes(
        f"{upd_dir}/{upd_file}", internal_capsule.read_bytes(), "application/octet-stream"
    )
    dav.put_bytes(
        f"{upd_dir}/manifest.json",
        (json.dumps(upd_manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8"),
    )
    log(f"已更新 WebDAV 自测更新源 {upd_dir}/（内部完整胶囊，sha256 {internal_info['sha256'][:12]}…）")


def update_source_dir(cfg: dict, config_path: pathlib.Path, version: str, internal_html: str,
                      internal_capsule: pathlib.Path, internal_info: dict,
                      clean_info: dict, notes: str) -> None:
    src_dir = config_path.parent
    (src_dir / "internal.html").write_text(internal_html, encoding="utf-8")
    shutil.copy2(internal_capsule, src_dir / "seed.capsule")
    cfg = dict(cfg)
    cfg["version"] = version
    cfg.pop("_config_dir", None)
    config_path.write_text(json.dumps(cfg, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    # 根目录留一份内部完整胶囊（和之前 1.0.4 的交付方式一致）
    root_copy = src_dir.parent / f"{cfg['name']}-{version}.capsule"
    shutil.copy2(internal_capsule, root_copy)
    rel_dir = src_dir / "releases"
    rel_dir.mkdir(exist_ok=True)
    record = {
        "appId": cfg["appId"],
        "name": cfg["name"],
        "version": version,
        "publishedAt": utc_iso_ms(),
        "notes": notes,
        "internal": {
            "contentHash": internal_info["contentHash"],
            "sha256": internal_info["sha256"],
            "size": internal_info["size"],
            "docRecords": internal_info["counts"].get("doc_records", 0),
        },
        "public": {
            "contentHash": clean_info["contentHash"],
            "sha256": clean_info["sha256"],
            "size": clean_info["size"],
            "file": f"{cfg['slug']}-{version}.capsule",
            "updateUrl": cfg["publicUpdateUrl"],
        },
        "webdavUpdateUrl": cfg.get("internalUpdateUrl") or cfg["publicUpdateUrl"],
    }
    (rel_dir / f"{version}.json").write_text(
        json.dumps(record, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    log(f"已回写规范源目录：{src_dir}（internal.html / seed.capsule / config.json）")
    log(f"内部完整胶囊副本：{root_copy}")


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="发布奁胶囊（内部/云盘/公开/自测源）")
    p.add_argument("--config", required=True, help="应用源目录里的 config.json")
    p.add_argument("version", help="新版本号 x.y.z")
    p.add_argument("--notes", default="", help="更新说明（可多行）")
    p.add_argument("--catalog-note", default=None, help="覆盖 catalog.json 的 note 字段")
    p.add_argument("--dry-run", action="store_true", help="只构建/预检并打印计划，不改任何远端或源目录")
    p.add_argument("--no-push", action="store_true", help="改公开仓库但不 commit/push")
    p.add_argument("--no-cloud", action="store_true", help="跳过私有网盘更新与 WebDAV 自测源")
    p.add_argument("--no-pre-upgrade", action="store_true", help="跳过升级前快照")
    p.add_argument("--data-dir", default=str(DEFAULT_DATA_DIR))
    p.add_argument("--binary", default=str(DEFAULT_BINARY))
    args = p.parse_args(argv)

    config_path = pathlib.Path(args.config).expanduser().resolve()
    cfg = json.loads(config_path.read_text(encoding="utf-8"))
    cfg["_config_dir"] = str(config_path.parent)
    old_ver = str(cfg.get("version", ""))
    new_ver = args.version.strip()
    if version_tuple(new_ver) <= version_tuple(old_ver):
        raise PublishError(f"新版本 {new_ver} 必须大于当前版本 {old_ver}")
    data_dir = pathlib.Path(args.data_dir).expanduser()

    internal_path = pathlib.Path(cfg["internalHtml"])
    if not internal_path.is_absolute():
        internal_path = config_path.parent / internal_path
    internal_src = internal_path.read_text(encoding="utf-8")
    internal_html = bump_version_in_html(internal_src, old_ver, new_ver)
    clean_html = make_clean_html(internal_html)
    log(f"内部版 {old_ver} → {new_ver}；已生成公开干净版（SEED=[]）")

    with tempfile.TemporaryDirectory(prefix="lian-publish-") as td:
        stage = pathlib.Path(td)
        clean_capsule, clean_info = build_clean_capsule(cfg, clean_html, new_ver, stage)
        internal_capsule, internal_info = build_internal_capsule(cfg, internal_html, new_ver, stage)
        log(
            f"公开干净包：{clean_capsule.name}  {clean_info['size']} 字节  "
            f"sha256={clean_info['sha256']}  contentHash={clean_info['contentHash']}  {clean_info['counts']}"
        )
        log(
            f"内部完整包：{internal_capsule.name}  {internal_info['size']} 字节  "
            f"sha256={internal_info['sha256']}  contentHash={internal_info['contentHash']}  {internal_info['counts']}"
        )

        if args.dry_run:
            log("[dry-run] 将执行：升级前快照 → 私有网盘 apps/data/updates → 公开仓库 commit/push → 回写源目录")
            log(f"[dry-run] 公开仓库目标：{cfg['publicRelDir']}/{cfg['slug']}-{new_ver}.capsule")
            log(f"[dry-run] 私有网盘更新源：{cfg.get('internalUpdateUrl') or cfg['publicUpdateUrl']}")
            return 0

        if not args.no_pre_upgrade:
            backup_script = SOURCE_ROOT / "apps/lian/desktop/tools/cloud-backup.py"
            cmd = [
                sys.executable, str(backup_script),
                "--data-dir", str(data_dir),
                "--binary", str(pathlib.Path(args.binary).expanduser()),
                "pre-upgrade",
                "--app-id", cfg["appId"],
                "--from-version", old_ver,
                "--to-version", new_ver,
            ]
            r = subprocess.run(cmd, capture_output=True, text=True)
            for line in (r.stdout or "").strip().splitlines():
                print(line)
            if r.returncode != 0:
                raise PublishError(f"升级前快照失败：{r.stderr.strip() or r.stdout.strip()}")

        if not args.no_cloud:
            update_cloud(
                cfg, data_dir, new_ver, internal_html, internal_capsule, internal_info,
                clean_capsule, clean_info,
            )
            log("私有网盘更新完成")
        else:
            log("已跳过私有网盘更新（--no-cloud）")

        dest = update_public_repo(
            cfg, new_ver, clean_capsule, clean_info, args.notes, args.catalog_note
        )
        log(f"已更新公开仓库本地文件：{dest}")

        if not args.no_push:
            commit = git_commit_push(pathlib.Path(cfg["publicRepo"]), new_ver, args.notes)
            log(f"公开仓库已 push：{commit[:12]}")
            verify_public_url(cfg, new_ver, clean_capsule, clean_info)
            log("远端 raw manifest / capsule 回读校验通过")

        update_source_dir(
            cfg, config_path, new_ver, internal_html, internal_capsule, internal_info,
            clean_info, args.notes,
        )
        log("发布完成")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except PublishError as e:
        print(f"[publish] 失败: {e}", file=sys.stderr)
        raise SystemExit(1)
