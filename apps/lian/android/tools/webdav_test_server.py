#!/usr/bin/env python3
"""最小 WebDAV 测试服务：只实现奁同步用到的那几个方法。

不是给生产用的 —— 它故意接受任何 Basic 账号，方便在模拟器上验同步链路。
支持：PROPFIND / MKCOL / PUT / GET / DELETE / HEAD，带 ETag 与 If-Match /
If-None-Match。数据落在 --root 指定的目录。
"""
import argparse
import base64
import hashlib
import os
import shutil
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote, unquote, urlparse

ROOT = Path(".")


def etag_of(path: Path) -> str:
    if path.is_file():
        h = hashlib.md5(path.read_bytes()).hexdigest()
        return f'"{h}"'
    try:
        st = path.stat()
        return f'"d{int(st.st_mtime)}"'
    except OSError:
        return '""'


def href_for(path: Path, is_dir: bool) -> str:
    rel = path.relative_to(ROOT).as_posix()
    if rel == ".":
        rel = ""
    href = "/" + quote(rel)
    if is_dir and not href.endswith("/"):
        href += "/"
    return href


def xml_escape(s: str) -> str:
    return (s.replace("&", "&amp;").replace("<", "&lt;")
            .replace(">", "&gt;").replace('"', "&quot;"))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("[dav] " + (fmt % args) + "\n")

    def _auth_ok(self) -> bool:
        h = self.headers.get("Authorization", "")
        if not h.startswith("Basic "):
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="lian-test"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return False
        return True

    def _fs(self) -> Path:
        raw = unquote(urlparse(self.path).path)
        return ROOT / raw.lstrip("/")

    def _read_body(self) -> bytes:
        n = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(n) if n else b""

    def _send(self, code: int, body: bytes = b"", ctype: str = "text/plain; charset=utf-8",
              extra: dict | None = None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_HEAD(self):
        if not self._auth_ok():
            return
        fs = self._fs()
        if fs.is_file():
            self._send(200, b"", extra={"ETag": etag_of(fs),
                                        "Content-Length": str(fs.stat().st_size)})
        else:
            self._send(404)

    def do_GET(self):
        if not self._auth_ok():
            return
        fs = self._fs()
        if not fs.is_file():
            self._send(404)
            return
        data = fs.read_bytes()
        self._send(200, data, "application/octet-stream",
                   {"ETag": etag_of(fs), "Content-Length": str(len(data))})

    def do_PROPFIND(self):
        if not self._auth_ok():
            return
        # 请求带 XML body；不读干净会残留在 socket 里，被当成下一条请求行
        self._read_body()
        fs = self._fs()
        if not fs.exists():
            self._send(404)
            return
        depth = self.headers.get("Depth", "1")
        entries = [fs]
        if fs.is_dir() and depth != "0":
            entries += sorted(fs.iterdir(), key=lambda p: p.name)
        parts = ['<?xml version="1.0" encoding="utf-8"?>',
                 '<d:multistatus xmlns:d="DAV:">']
        for p in entries:
            is_dir = p.is_dir()
            parts.append("<d:response>")
            parts.append(f"<d:href>{xml_escape(href_for(p, is_dir))}</d:href>")
            parts.append("<d:propstat><d:prop>")
            if is_dir:
                parts.append("<d:resourcetype><d:collection/></d:resourcetype>")
                parts.append("<d:getcontentlength>0</d:getcontentlength>")
            else:
                parts.append("<d:resourcetype/>")
                parts.append(f"<d:getcontentlength>{p.stat().st_size}</d:getcontentlength>")
            parts.append(f"<d:getetag>{xml_escape(etag_of(p))}</d:getetag>")
            parts.append("</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>")
            parts.append("</d:response>")
        parts.append("</d:multistatus>")
        body = "".join(parts).encode()
        self._send(207, body, "application/xml; charset=utf-8")

    def do_MKCOL(self):
        if not self._auth_ok():
            return
        fs = self._fs()
        if fs.exists():
            self._send(405)
            return
        try:
            fs.mkdir(parents=True)
            self._send(201)
        except OSError:
            self._send(409)

    def do_PUT(self):
        if not self._auth_ok():
            return
        fs = self._fs()
        data = self._read_body()
        if_match = self.headers.get("If-Match")
        if_none = self.headers.get("If-None-Match")
        if if_none == "*" and fs.exists():
            self._send(412)
            return
        if if_match and fs.exists() and if_match != etag_of(fs):
            self._send(412)
            return
        fs.parent.mkdir(parents=True, exist_ok=True)
        existed = fs.exists()
        fs.write_bytes(data)
        self._send(204 if existed else 201, b"", extra={"ETag": etag_of(fs)})

    def do_DELETE(self):
        if not self._auth_ok():
            return
        fs = self._fs()
        if not fs.exists():
            self._send(404)
            return
        if fs.is_dir():
            shutil.rmtree(fs)
        else:
            fs.unlink()
        self._send(204)


def main():
    global ROOT
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=".tmp/davroot")
    ap.add_argument("--port", type=int, default=8099)
    args = ap.parse_args()
    ROOT = Path(args.root).resolve()
    ROOT.mkdir(parents=True, exist_ok=True)
    server = ThreadingHTTPServer(("0.0.0.0", args.port), Handler)
    print(f"WebDAV test server: http://0.0.0.0:{args.port}/  root={ROOT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
