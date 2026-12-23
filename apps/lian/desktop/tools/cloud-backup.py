#!/usr/bin/env python3
"""奁 · 网盘备份（STD-001 整盒快照 + 升级前快照）。

用法：
  cloud-backup.py daily          # 定时器入口：sync → 整盒导出 → 变化才上传 → 保留 7 天
  cloud-backup.py pre-upgrade --app-id capsule.app-717fb649 --from-version 1.0.4 --to-version 1.0.5

配置来自桌面版奁自己的数据目录：
  <data-dir>/sync.json   url / user / dir
  <data-dir>/.davpass    WebDAV 应用密码（0600，不进日志）

网盘布局：
  奁/backups/daily/lian-YYYY-MM-DD.json
  奁/backups/pre-upgrade/<appId>-<old>-to-<new>-<YYYYMMDD-HHMMSS>.json

注意：lian-desktop 的 --dav-sync / --export-backup 虽然是 CLI，仍会初始化
GTK（tauri 应用外壳）。定时器运行环境里没有桌面会话变量时，脚本会尝试
补齐 XDG_RUNTIME_DIR / WAYLAND_DISPLAY / DISPLAY；仍失败则记日志退出。
"""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET


DEFAULT_DATA_DIR = pathlib.Path.home() / ".local/share/com.songwupei.lian"
DEFAULT_BINARY = pathlib.Path(
    "/home/songwp/harmony/apps/lian/source/apps/lian/desktop/src-tauri/target/release/lian-desktop"
)
STATE_DIR = pathlib.Path(os.environ.get("XDG_STATE_HOME", pathlib.Path.home() / ".local/state")) / "lian-cloud-backup"

DAILY_RE = re.compile(r"^lian-(\d{4}-\d{2}-\d{2})\.json$")


class BackupError(Exception):
    pass


class DavError(BackupError):
    def __init__(self, status: int, message: str):
        super().__init__(f"WebDAV {status}: {message}")
        self.status = status


def log(msg: str) -> None:
    print(f"[lian-backup] {msg}", flush=True)


def redact(text: str) -> str:
    # 只用于兜底：调用方本来就不该把密码拼进日志
    return text


class Dav:
    """最小可用的 WebDAV 客户端（坚果云实测：Basic auth + PROPFIND/GET/PUT/DELETE）。"""

    def __init__(self, url: str, user: str, password: str, root: str):
        if not url.startswith(("http://", "https://")):
            raise BackupError("sync.json 里的网盘地址不是 http/https")
        if not user or not password:
            raise BackupError("网盘用户名或应用密码为空，先配置桌面版同步")
        self.base = url.rstrip("/") + "/"
        self.user = user
        self.password = password
        self.root = (root or "奁").strip("/") or "奁"
        self.auth = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()

    def _url(self, path: str, as_dir: bool = False) -> str:
        parts = [p for p in (self.root + "/" + path).split("/") if p]
        out = self.base + "".join(urllib.parse.quote(p, safe="") + "/" for p in parts)
        return out if as_dir else out.rstrip("/")

    def request(
        self,
        method: str,
        path: str,
        *,
        body: bytes | None = None,
        headers: dict[str, str] | None = None,
        as_dir: bool = False,
        timeout: int = 60,
    ) -> tuple[int, bytes]:
        url = self._url(path, as_dir=as_dir)
        h = {"Authorization": self.auth}
        if headers:
            h.update(headers)
        req = urllib.request.Request(url, data=body, method=method, headers=h)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.status, resp.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()
        except urllib.error.URLError as e:
            raise DavError(0, f"连不上网盘：{e.reason}") from e

    def ensure_dir(self, path: str) -> None:
        cur = ""
        for part in [p for p in path.strip("/").split("/") if p]:
            cur = f"{cur}/{part}" if cur else part
            code, _ = self.request("MKCOL", cur, as_dir=True)
            if code not in (200, 201, 301, 405, 409):
                raise DavError(code, f"建目录失败：{cur}")

    def list_dir(self, path: str) -> list[dict]:
        xml = b"""<?xml version="1.0" encoding="utf-8"?>
<d:propfind xmlns:d="DAV:">
  <d:prop><d:resourcetype/><d:getcontentlength/><d:getetag/></d:prop>
</d:propfind>"""
        code, data = self.request(
            "PROPFIND", path, body=xml, headers={"Depth": "1", "Content-Type": "application/xml; charset=utf-8"}, as_dir=True
        )
        if code == 404:
            return []
        if code not in (200, 207):
            raise DavError(code, f"列目录失败：{path}")
        self_url = urllib.parse.urlsplit(self._url(path, as_dir=True)).path.rstrip("/")
        try:
            root = ET.fromstring(data)
        except ET.ParseError as e:
            raise DavError(code, f"列目录响应不是合法 XML：{e}") from e
        out: list[dict] = []
        for resp in root.iter():
            if not _local(resp.tag) == "response":
                continue
            href = ""
            is_dir = False
            size = 0
            etag = ""
            for el in resp.iter():
                ln = _local(el.tag)
                if ln == "href" and el.text:
                    href = el.text.strip()
                elif ln == "collection":
                    is_dir = True
                elif ln == "getcontentlength" and el.text:
                    try:
                        size = int(el.text.strip())
                    except ValueError:
                        pass
                elif ln == "getetag" and el.text:
                    etag = el.text.strip()
            if not href:
                continue
            href_path = urllib.parse.unquote(urllib.parse.urlsplit(href).path).rstrip("/")
            if href_path == self_url:
                continue
            name = href_path.rsplit("/", 1)[-1]
            if not name:
                continue
            out.append({"name": name, "is_dir": is_dir, "size": size, "etag": etag})
        return out

    def get_bytes(self, path: str) -> bytes | None:
        code, data = self.request("GET", path)
        if code == 404:
            return None
        if code != 200:
            raise DavError(code, f"读取失败：{path}")
        return data

    def get_text(self, path: str) -> str | None:
        data = self.get_bytes(path)
        return None if data is None else data.decode("utf-8")

    def put_bytes(self, path: str, data: bytes, content_type: str = "application/json; charset=utf-8") -> None:
        parent = path.rsplit("/", 1)[0] if "/" in path else ""
        if parent:
            self.ensure_dir(parent)
        code, msg = self.request("PUT", path, body=data, headers={"Content-Type": content_type})
        if code not in (200, 201, 204):
            raise DavError(code, f"上传失败：{path}（{msg[:120]!r}）")

    def delete(self, path: str) -> None:
        code, _ = self.request("DELETE", path)
        if code not in (200, 204, 404):
            raise DavError(code, f"删除失败：{path}")


def _local(tag: str) -> str:
    return tag.rsplit("}", 1)[-1]


def load_sync_config(data_dir: pathlib.Path) -> dict:
    cfg_path = data_dir / "sync.json"
    pass_path = data_dir / ".davpass"
    if not cfg_path.exists() or not pass_path.exists():
        raise BackupError(
            f"桌面版奁还没配置网盘同步（缺 {cfg_path.name} / {pass_path.name}）"
        )
    try:
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    except Exception as e:
        raise BackupError(f"读 sync.json 失败：{e}") from e
    password = pass_path.read_text(encoding="utf-8").strip()
    return {
        "url": str(cfg.get("url", "")).strip(),
        "user": str(cfg.get("user", "")).strip(),
        "dir": str(cfg.get("dir", "奁")).strip() or "奁",
        "password": password,
    }


def cli_env() -> dict[str, str]:
    env = os.environ.copy()
    uid = os.getuid()
    runtime = pathlib.Path(f"/run/user/{uid}")
    if not env.get("XDG_RUNTIME_DIR") and runtime.is_dir():
        env["XDG_RUNTIME_DIR"] = str(runtime)
    if not env.get("WAYLAND_DISPLAY"):
        for name in ("wayland-1", "wayland-0"):
            if (runtime / name).exists():
                env["WAYLAND_DISPLAY"] = name
                break
    if not env.get("DISPLAY"):
        env["DISPLAY"] = ":0"
    return env


def run_lian(binary: pathlib.Path, data_dir: pathlib.Path, args: list[str]) -> subprocess.CompletedProcess:
    if not binary.exists():
        raise BackupError(f"找不到桌面版奁：{binary}")
    cmd = [str(binary), "--data-dir", str(data_dir), *args]
    try:
        return subprocess.run(cmd, capture_output=True, text=True, env=cli_env(), timeout=300)
    except subprocess.TimeoutExpired as e:
        raise BackupError(f"lian-desktop {' '.join(args)} 超时") from e


def sync_desktop(binary: pathlib.Path, data_dir: pathlib.Path, cfg: dict) -> None:
    payload = {
        "url": cfg["url"],
        "user": cfg["user"],
        "dir": cfg["dir"],
        "password": cfg["password"],
    }
    fd, path = tempfile.mkstemp(prefix="lian-dav-", suffix=".json", dir="/tmp")
    try:
        os.chmod(path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f)
        r = run_lian(binary, data_dir, ["--dav-sync", path])
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    if r.returncode != 0:
        detail = (r.stderr or r.stdout or "").strip().splitlines()
        raise BackupError(f"网盘同步失败（rc={r.returncode}）：" + (" / ".join(detail[-3:]) if detail else "无输出"))
    try:
        summary = json.loads(r.stdout[r.stdout.find("{"):]) if "{" in r.stdout else {}
    except Exception:
        summary = {}
    s = summary.get("summary", summary) if isinstance(summary, dict) else {}
    log(
        "桌面端同步完成"
        + (f"：{s.get('apps', '?')} 应用，上传 {s.get('uploaded', 0)}，冲突 {s.get('conflicts', 0)}" if isinstance(s, dict) else "")
    )


def export_backup(binary: pathlib.Path, data_dir: pathlib.Path) -> tuple[str, int]:
    with tempfile.TemporaryDirectory(prefix="lian-backup-") as td:
        out = pathlib.Path(td) / "backup.json"
        r = run_lian(binary, data_dir, ["--export-backup", str(out)])
        if r.returncode != 0 or not out.exists():
            detail = (r.stderr or r.stdout or "").strip().splitlines()
            raise BackupError(f"整盒导出失败（rc={r.returncode}）：" + (" / ".join(detail[-3:]) if detail else "无输出"))
        text = out.read_text(encoding="utf-8")
        apps = 0
        try:
            apps = len(json.loads(text).get("payload", {}).get("apps", []))
        except Exception:
            pass
        return text, apps


def payload_hash(text: str) -> str:
    """只对 payload 算指纹：exportedAt / device / appVersion 变化不算数据变了。"""
    try:
        doc = json.loads(text)
    except Exception as e:
        raise BackupError(f"备份不是合法 JSON：{e}") from e
    payload = doc.get("payload")
    if payload is None:
        raise BackupError("备份缺少 payload")
    canonical = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def remote_hash(dav: Dav, path: str) -> str | None:
    text = dav.get_text(path)
    if text is None:
        return None
    try:
        return payload_hash(text)
    except BackupError:
        return None


def write_state(data: dict) -> None:
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        (STATE_DIR / "last-run.json").write_text(
            json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )
    except OSError:
        pass


def cmd_daily(args: argparse.Namespace) -> int:
    data_dir = pathlib.Path(args.data_dir).expanduser()
    binary = pathlib.Path(args.binary).expanduser()
    cfg = load_sync_config(data_dir)
    if not args.no_sync:
        sync_desktop(binary, data_dir, cfg)
    text, apps = export_backup(binary, data_dir)
    h = payload_hash(text)
    dav = Dav(cfg["url"], cfg["user"], cfg["password"], cfg["dir"])
    dav.ensure_dir("backups")
    dav.ensure_dir("backups/daily")
    entries = [
        e for e in dav.list_dir("backups/daily") if not e["is_dir"] and DAILY_RE.match(e["name"])
    ]
    entries.sort(key=lambda e: e["name"], reverse=True)
    today = dt.date.today()
    today_name = f"lian-{today.isoformat()}.json"
    latest = entries[0]["name"] if entries else None
    latest_hash = remote_hash(dav, f"backups/daily/{latest}") if latest else None
    changed = latest_hash != h
    uploaded = False
    if changed:
        if args.dry_run:
            log(f"[dry-run] 上传 backups/daily/{today_name}（payload {h[:12]}…，{len(text.encode())} 字节，{apps} 应用）")
        else:
            dav.put_bytes(f"backups/daily/{today_name}", text.encode("utf-8"))
            uploaded = True
            log(f"已上传 backups/daily/{today_name}（payload {h[:12]}…，{len(text.encode())} 字节，{apps} 应用）")
    else:
        log(f"内容没变（payload {h[:12]}…，最新备份 {latest}），跳过上传")

    # 保留：最近 7 个自然日（含今天）的文件 + 永远保留最新的一份
    cutoff = today - dt.timedelta(days=max(args.daily_keep - 1, 0))
    entries = [
        e for e in dav.list_dir("backups/daily") if not e["is_dir"] and DAILY_RE.match(e["name"])
    ]
    entries.sort(key=lambda e: e["name"], reverse=True)
    newest = entries[0]["name"] if entries else None
    pruned = []
    for e in entries:
        m = DAILY_RE.match(e["name"])
        assert m is not None
        date = dt.date.fromisoformat(m.group(1))
        if date < cutoff and e["name"] != newest:
            pruned.append(e["name"])
            if args.dry_run:
                log(f"[dry-run] 清理过期备份 backups/daily/{e['name']}")
            else:
                dav.delete(f"backups/daily/{e['name']}")
                log(f"已清理过期备份 backups/daily/{e['name']}")
    write_state(
        {
            "ranAt": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
            "payloadHash": h,
            "apps": apps,
            "uploaded": uploaded,
            "file": f"backups/daily/{today_name}" if changed else (latest or ""),
            "pruned": pruned,
        }
    )
    return 0


def cmd_pre_upgrade(args: argparse.Namespace) -> int:
    data_dir = pathlib.Path(args.data_dir).expanduser()
    binary = pathlib.Path(args.binary).expanduser()
    cfg = load_sync_config(data_dir)
    if not args.no_sync:
        sync_desktop(binary, data_dir, cfg)
    text, apps = export_backup(binary, data_dir)
    h = payload_hash(text)
    dav = Dav(cfg["url"], cfg["user"], cfg["password"], cfg["dir"])
    dav.ensure_dir("backups")
    dav.ensure_dir("backups/pre-upgrade")
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    app_id = re.sub(r"[^A-Za-z0-9._-]+", "_", args.app_id)
    name = f"{app_id}-{args.from_version}-to-{args.to_version}-{stamp}.json"
    path = f"backups/pre-upgrade/{name}"
    if args.dry_run:
        log(f"[dry-run] 上传升级前快照 {path}（payload {h[:12]}…，{apps} 应用）")
        return 0
    dav.put_bytes(path, text.encode("utf-8"))
    log(f"已保存升级前快照 {path}（payload {h[:12]}…，{apps} 应用）")

    # 升级前快照保留 30 天（至少保留最新 1 份）
    entries = [e for e in dav.list_dir("backups/pre-upgrade") if not e["is_dir"]]
    entries.sort(key=lambda e: e["name"], reverse=True)
    newest = entries[0]["name"] if entries else name
    cutoff = dt.datetime.now().timestamp() - max(args.pre_keep_days, 0) * 86400
    for e in entries:
        if e["name"] == newest:
            continue
        m = re.search(r"-(\d{8})-(\d{6})\.json$", e["name"])
        if not m:
            continue
        try:
            ts = dt.datetime.strptime(m.group(1) + m.group(2), "%Y%m%d%H%M%S").timestamp()
        except ValueError:
            continue
        if ts < cutoff:
            dav.delete(f"backups/pre-upgrade/{e['name']}")
            log(f"已清理过期升级前快照 backups/pre-upgrade/{e['name']}")
    write_state(
        {
            "ranAt": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
            "kind": "pre-upgrade",
            "payloadHash": h,
            "apps": apps,
            "file": path,
        }
    )
    return 0


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="奁 · 网盘备份")
    p.add_argument("--data-dir", default=str(DEFAULT_DATA_DIR))
    p.add_argument("--binary", default=str(DEFAULT_BINARY))
    p.add_argument("--dry-run", action="store_true")
    sub = p.add_subparsers(dest="cmd", required=True)

    d = sub.add_parser("daily", help="每日整盒 STD-001 备份（变化才传，保留 7 天）")
    d.add_argument("--no-sync", action="store_true", help="跳过桌面端同步（只验证导出/上传）")
    d.add_argument("--daily-keep", type=int, default=7)
    d.set_defaults(func=cmd_daily)

    pre = sub.add_parser("pre-upgrade", help="升级前快照")
    pre.add_argument("--app-id", required=True)
    pre.add_argument("--from-version", required=True)
    pre.add_argument("--to-version", required=True)
    pre.add_argument("--no-sync", action="store_true")
    pre.add_argument("--pre-keep-days", type=int, default=30)
    pre.set_defaults(func=cmd_pre_upgrade)

    args = p.parse_args(argv)
    try:
        return int(args.func(args))
    except BackupError as e:
        print(f"[lian-backup] 失败: {e}", file=sys.stderr)
        write_state(
            {
                "ranAt": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
                "error": str(e),
            }
        )
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
