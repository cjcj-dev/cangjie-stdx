#!/usr/bin/env python3
# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

"""Run with a P2 SDK, a native C compiler, wasm-tools and Wasmtime 39 on PATH.

python3 tests/wasip2/run_http.py <install-prefix>/wasm32_wasip2_cjnative/static/stdx
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.paths.append(self.path)
        if self.path == "/trailers":
            self.protocol_version = "HTTP/1.1"
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Trailer", "X-End")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"2\r\nok\r\n0\r\nX-End: yes\r\n\r\n")
            return
        if self.path == "/slow":
            time.sleep(1)
        if self.path in ("/slow-body", "/truncated"):
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"a")
            if self.path == "/slow-body":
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
        if self.path == "/reject":
            # Send a final response without consuming any of the upload.
            self.send_response(413)
            self.send_header("Content-Length", "9")
            self.end_headers()
            self.wfile.write(b"too large")
            # Keep the read side open past the write deadline. Closing with
            # unread data can reset TCP before the client sees the response.
            self.connection.shutdown(socket.SHUT_WR)
            time.sleep(2)
            return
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


def check_early_response(tmp, sysroot):
    if not sysroot:
        sdk = os.environ.get("CANGJIE_HOME") or Path(shutil.which("cjc")).resolve().parents[1]
        sysroot = Path(sdk) / "third_party/wasi-sysroot"
    # Use the host libc headers and only fall back to WASI for the generated bindings.
    include = Path(sysroot) / "include/wasm32-wasip2"
    probe = Path(tmp) / "early-response"
    subprocess.run(["cc", "-std=c11", "-idirafter", include,
                    Path(__file__).with_name("early-response.c"), "-o", probe], check=True)
    subprocess.run([probe], check=True, timeout=5)


def main(lib):
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        component = Path(tmp) / "http.wasm"
        sysroot = os.environ.get("CJCJ_WASI_SYSROOT")
        check_early_response(tmp, sysroot)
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
            if server.paths != ["/empty?q=a%2Fb", "/echo", "/reject", "/truncated", "/trailers",
                                "/slow", "/slow-body", "/missing"]:
                raise AssertionError(server.paths)
            if server.order != ["one", "two"]:
                raise AssertionError(server.order)
            print("PASS request paths and duplicate request headers", server.order)
        finally:
            server.shutdown()


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
