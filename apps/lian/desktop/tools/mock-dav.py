#!/usr/bin/env python3
"""最小 WebDAV 服务器，只用来跑奁的同步端到端测试。

支持 PROPFIND（Depth 0/1）、GET、PUT、MKCOL、DELETE、HEAD，Basic 认证，
If-Match 前置条件。**不是通用 WebDAV 实现**，不实现锁、COPY/MOVE、PROPPATCH。

    python3 tools/mock-dav.py --root /tmp/dav --port 8765 --user u --pass p

放在仓库里而不是依赖外部服务：端到端测试要能离线跑，而且要能直接改磁盘上
的文件来模拟「另一台设备改了数据」。
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import os
import posixpath
import shutil
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from xml.sax.saxutils import escape

ROOT = ""
USER = ""
PASSWORD = ""


def fs_path(url_path: str) -> str:
    """把 /dav/奁/data/x.json 映射到 <root>/奁/data/x.json"""
    path = urllib.parse.unquote(url_path)
    if path.startswith("/dav"):
        path = path[len("/dav"):]
    path = posixpath.normpath("/" + path.lstrip("/"))
    if path == "/":
        path = ""
    parts = [p for p in path.split("/") if p not in ("", ".", "..")]
    return os.path.join(ROOT, *parts)


def etag_of(path: str) -> str:
    st = os.stat(path)
    if os.path.isdir(path):
        digest = hashlib.sha1(f"{st.st_mtime_ns}".encode()).hexdigest()[:16]
    else:
        with open(path, "rb") as f:
            digest = hashlib.sha1(f.read()).hexdigest()
    return f'"{digest}"'


def href_of(url_path: str, is_dir: bool) -> str:
    quoted = urllib.parse.quote(url_path)
    if is_dir and not quoted.endswith("/"):
        quoted += "/"
    return quoted


def entry_xml(url_path: str, path: str) -> str:
    is_dir = os.path.isdir(path)
    href = href_of(url_path, is_dir)
    if is_dir:
        return f"""<D:response><D:href>{escape(href)}</D:href>
<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"""
    size = os.path.getsize(path)
    etag = escape(etag_of(path))
    return f"""<D:response><D:href>{escape(href)}</D:href>
<D:propstat><D:prop><D:resourcetype/><D:getcontentlength>{size}</D:getcontentlength>
<D:getetag>{etag}</D:getetag></D:prop>
<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # 安静点，测试输出才看得清
        if os.environ.get("MOCK_DAV_VERBOSE"):
            sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def _auth_ok(self) -> bool:
        header = self.headers.get("Authorization", "")
        if not header.startswith("Basic "):
            return False
        try:
            raw = base64.b64decode(header[6:]).decode()
        except Exception:
            return False
        return raw == f"{USER}:{PASSWORD}"

    def _require_auth(self) -> bool:
        if self._auth_ok():
            return True
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="mock"')
        self.send_header("Content-Length", "0")
        self.end_headers()
        return False

    def _body(self) -> bytes:
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    def _send(self, code: int, body: bytes = b"", ctype="text/plain; charset=utf-8"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    # ---- 方法 ----

    def do_PROPFIND(self):
        if not self._require_auth():
            return
        self._body()
        path = fs_path(self.path)
        if not os.path.exists(path):
            self._send(404, b"not found")
            return
        depth = self.headers.get("Depth", "infinity")

        url_path = self.path.split("?")[0]
        entries = [entry_xml(url_path.rstrip("/") or "/", path)]
        if depth != "0" and os.path.isdir(path):
            for name in sorted(os.listdir(path)):
                child = os.path.join(path, name)
                child_url = url_path.rstrip("/") + "/" + urllib.parse.quote(name)
                if os.path.isdir(child):
                    child_url += "/"
                entries.append(entry_xml(urllib.parse.unquote(child_url), child))

        body = (
            '<?xml version="1.0" encoding="utf-8"?>'
            '<D:multistatus xmlns:D="DAV:">' + "".join(entries) + "</D:multistatus>"
        ).encode()
        self._send(207, body, "application/xml; charset=utf-8")

    def do_GET(self):
        if not self._require_auth():
            return
        path = fs_path(self.path)
        if not os.path.isfile(path):
            self._send(404, b"not found")
            return
        with open(path, "rb") as f:
            data = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("ETag", etag_of(path))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def do_HEAD(self):
        self.do_GET()

    def do_PUT(self):
        if not self._require_auth():
            return
        path = fs_path(self.path)
        parent = os.path.dirname(path)
        if not os.path.isdir(parent):
            self._send(409, b"conflict: parent missing")
            return

        data = self._body()

        if_match = self.headers.get("If-Match")
        if if_match and os.path.exists(path):
            if if_match.strip() == "*":
                pass
            elif if_match.strip() != etag_of(path):
                if os.environ.get("MOCK_DAV_VERBOSE"):
                    sys.stderr.write(
                        f"If-Match mismatch: sent={if_match!r} actual={etag_of(path)!r}\n"
                    )
                self._send(412, b"precondition failed")
                return
        elif if_match and if_match.strip() != "*":
            # 要求匹配但资源不存在
            self._send(412, b"precondition failed")
            return

        existed = os.path.exists(path)
        with open(path, "wb") as f:
            f.write(data)
        self.send_response(204 if existed else 201)
        self.send_header("Content-Length", "0")
        self.send_header("ETag", etag_of(path))
        self.end_headers()

    def do_MKCOL(self):
        if not self._require_auth():
            return
        self._body()
        path = fs_path(self.path)
        if os.path.isdir(path):
            self._send(405, b"already exists")
            return
        if os.path.exists(path):
            self._send(405, b"already exists")
            return
        if not os.path.isdir(os.path.dirname(path)):
            self._send(409, b"conflict: parent missing")
            return
        os.makedirs(path)
        self._send(201)

    def do_DELETE(self):
        if not self._require_auth():
            return
        path = fs_path(self.path)
        if not os.path.exists(path):
            self._send(404, b"not found")
            return
        if os.path.isdir(path):
            shutil.rmtree(path)
        else:
            os.remove(path)
        self._send(204)


def main():
    global ROOT, USER, PASSWORD
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--user", default="u")
    parser.add_argument("--pass", dest="password", default="p")
    args = parser.parse_args()

    ROOT = os.path.abspath(args.root)
    USER = args.user
    PASSWORD = args.password
    os.makedirs(ROOT, exist_ok=True)

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(f"mock-dav listening on http://127.0.0.1:{args.port}/dav root={ROOT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
