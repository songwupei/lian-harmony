#!/usr/bin/env python3
"""给 CSP 测试用的最小 HTTP 服务：带 CORS 头，回 "pong"。

为什么需要它：验证「network 权限关掉时 fetch 真的发不出去」不能拿公网
地址测 —— 分不清是 CSP 拦的还是网络不通。本地一个固定地址，拦没拦一目了然。
"""
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        body = b"pong\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        # 页面的 origin 是 lian://localhost，跨源请求必须有这个头；
        # 否则「允许」那一档会被 CORS 拦掉，测的就不是 CSP 了
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18799
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
