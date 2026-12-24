#!/usr/bin/env python3
# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

"""Run with a P2 SDK, wasm-tools and Wasmtime 39 on PATH.

python3 tests/wasip2/run_http.py <install-prefix>/wasm32_wasip2_cjnative/static/stdx
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import threading
import time


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.paths.append(self.path)
        if self.path == "/slow":
            time.sleep(1)
        if self.path == "/slow-body":
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"a")
            time.sleep(1)
            return
        body = b"missing" if self.path == "/missing" else b""
        self.send_response(404 if body else 204)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_POST(self):
        self.server.paths.append(self.path)
        self.server.order = self.headers.get_all("X-Order")
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            body = bytearray()
            while True:
                size = int(self.rfile.readline(), 16)
                body.extend(self.rfile.read(size))
                if self.rfile.read(2) != b"\r\n":
                    raise ValueError("Invalid chunk terminator")
                if size == 0:
                    break
        else:
            body = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(201)
        self.send_header("Set-Cookie", "a=1")
        self.send_header("Set-Cookie", "b=2")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main(lib):
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        component = Path(tmp) / "http.wasm"
        sysroot = os.environ.get("CJCJ_WASI_SYSROOT")
        flags = [f"--sysroot={sysroot}"] if sysroot else []
        subprocess.run(["cjc", "--target=wasm32-wasip2", *flags, "--import-path", lib, "-L", lib,
                        "-lstdx.net.http", "-lstdx.encoding.url", Path(__file__).with_name("http.cj"),
                        "-o", component], check=True)
        wit = subprocess.check_output(["wasm-tools", "component", "wit", component], text=True)
        if "import wasi:http/outgoing-handler@0.2.1" not in wit:
            raise AssertionError(wit)
        run = ["wasmtime", "run", "-W", "exceptions=y"]
        denied = subprocess.run([*run, "-S", "http=n", component], text=True, capture_output=True, timeout=30)
        if denied.returncode == 0 or "wasi:http" not in denied.stderr:
            raise AssertionError(denied)
        print("PASS disabled wasi:http refused at instantiation", flush=True)
        server.paths = []
        server.order = None
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            result = subprocess.run([*run, "-S", "http=y", "-S", "inherit-network=y", component,
                                     f"http://127.0.0.1:{server.server_port}"], text=True,
                                    stdout=subprocess.PIPE, timeout=30)
            print(result.stdout, flush=True)
            result.check_returncode()
            if "PASS wasi:http Client.send" not in result.stdout:
                raise AssertionError("Guest did not finish")
            if server.paths != ["/empty?q=a%2Fb", "/echo", "/slow", "/slow-body", "/missing"]:
                raise AssertionError(server.paths)
            if server.order != ["one", "two"]:
                raise AssertionError(server.order)
            print("PASS request paths and duplicate request headers", server.order)
        finally:
            server.shutdown()


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
