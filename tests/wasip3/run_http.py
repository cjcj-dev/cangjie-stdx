#!/usr/bin/env python3
# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.

"""Live WASI 0.3 HTTP verification on Wasmtime 51+ (`-W exceptions=y -W component-model-async=y -S p3=y -S http=y`).

Usage:
    python3 tests/wasip3/run_http.py <install-prefix>/wasm32_wasip3_cjnative/static/stdx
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

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
WIRER = ROOT / "src/wasip3/net/http/wire_component.py"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        with self.server.lock:
            self.server.paths.append(self.path)
        if self.path == "/trailers":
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
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"a")
            self.wfile.flush()
            if self.path == "/slow-body":
                time.sleep(1)
            return
        body = b"missing" if self.path == "/missing" else b""
        self.send_response(404 if body else 204)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_POST(self):
        if self.path.startswith("/concurrent/"):
            idx = self.headers.get("X-Spawn-Id", "?")
            expected_byte = int(idx) + 1
            payload = self.rfile.read(int(self.headers["Content-Length"]))
            if any(b != expected_byte for b in payload):
                raise ValueError(f"corrupted concurrent upload for fiber {idx}")
            with self.server.lock:
                self.server.concurrent_inflight += 1
                if self.server.concurrent_inflight > self.server.max_concurrent:
                    self.server.max_concurrent = self.server.concurrent_inflight
                self.server.concurrent_paths.add(self.path)
            try:
                # Barrier proves all 4 spawned fibers enter client.send concurrently;
                # if requests serialized, wait(timeout=3.0) would raise BrokenBarrierError.
                self.server.barrier.wait(timeout=3.0)
                reply = f"ack-{idx}:{len(payload)}".encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Length", str(len(reply)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(reply)
            finally:
                with self.server.lock:
                    self.server.concurrent_inflight -= 1
            return

        with self.server.lock:
            self.server.paths.append(self.path)
        if self.path == "/reject":
            # Return an early 413 without reading any of the 8 MiB upload and hold the socket open
            # past the 2s writeTimeout so only a client racing sendSubtask against stream writes succeeds.
            self.send_response(413)
            self.send_header("Content-Length", "9")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"too large")
            self.wfile.flush()
            time.sleep(2.5)
            return
        if self.path == "/stall-upload":
            # Hold the socket open without reading the 8 MiB body or sending headers past the 150ms writeTimeout.
            time.sleep(1.0)
            return

        self.server.order = self.headers.get_all("X-Order")
        custom = self.headers.get("X-Custom-P3", "")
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
        if custom:
            self.send_header("X-Echo-Custom", custom)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)


def find_wasmtime() -> str:
    env_wt = os.environ.get("WASMTIME")
    if env_wt:
        return env_wt
    local_wt = Path("/root/.local/wasmtime/wasmtime")
    if local_wt.is_file():
        return str(local_wt)
    found = shutil.which("wasmtime")
    if not found:
        raise RuntimeError("wasmtime 51+ not found (set WASMTIME or PATH)")
    return found


def check_mock_http(tmp: Path) -> None:
    probe = tmp / "mock_http"
    subprocess.run(
        ["cc", "-std=c11", "-O1", "-Wall", "-Wextra", "-Werror", HERE / "mock_http.c", "-o", probe],
        check=True,
    )
    subprocess.run([probe], check=True, timeout=10)


def main(lib: Path) -> None:
    wasmtime = find_wasmtime()
    with tempfile.TemporaryDirectory() as tmp_str, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        tmp = Path(tmp_str)
        check_mock_http(tmp)

        unwired = tmp / "http_unwired.wasm"
        component = tmp / "http.wasm"
        sysroot = os.environ.get("CJCJ_WASI_SYSROOT")
        flags = [f"--sysroot={sysroot}"] if sysroot else []
        subprocess.run(
            [
                "cjc",
                "-O2",
                "--target=wasm32-wasip3",
                *flags,
                "--import-path",
                str(lib),
                "-L",
                str(lib),
                "-lstdx.net.http",
                "-lstdx.encoding.url",
                str(HERE / "http.cj"),
                "-o",
                str(unwired),
            ],
            check=True,
        )

        run_base = [wasmtime, "run", "-W", "exceptions=y", "-W", "component-model-async=y", "-S", "p3=y"]

        # Unwired component must fail closed with HttpException instead of trapping on a null funcref.
        unwired_run = subprocess.run(
            [*run_base, str(unwired), "http://127.0.0.1:1", "--expect-unwired"],
            text=True,
            capture_output=True,
            timeout=30,
        )
        unwired_run.check_returncode()
        if "PASS wasi:http@0.3.0 unwired guard" not in unwired_run.stdout:
            raise AssertionError(unwired_run.stdout + unwired_run.stderr)
        print("PASS unwired component fails closed with HttpException", flush=True)

        # Wire WASI 0.3 HTTP imports (`wasi:http/{types,client}@0.3.0`).
        subprocess.run([sys.executable, str(WIRER), str(unwired), "-o", str(component)], check=True)
        raw_bytes = component.read_bytes()
        for required in (b"wasi:http/types@0.3.0", b"wasi:http/client@0.3.0", b"wasi:cli/run@0.3.0"):
            if required not in raw_bytes:
                raise AssertionError(f"missing {required!r} in wired component")

        denied = subprocess.run(
            [*run_base, "-S", "http=n", str(component)],
            text=True,
            capture_output=True,
            timeout=30,
        )
        if denied.returncode == 0 or "wasi:http" not in denied.stderr:
            raise AssertionError(denied)
        print("PASS disabled wasi:http@0.3.0 refused at instantiation", flush=True)

        server.lock = threading.Lock()
        server.paths = []
        server.order = None
        server.concurrent_inflight = 0
        server.max_concurrent = 0
        server.concurrent_paths = set()
        server.barrier = threading.Barrier(4)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            result = subprocess.run(
                [
                    *run_base,
                    "-S",
                    "http=y",
                    "-S",
                    "inherit-network=y",
                    str(component),
                    f"http://127.0.0.1:{server.server_port}",
                ],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=45,
            )
            print(result.stdout, flush=True)
            if result.returncode != 0:
                sys.stderr.write(result.stderr)
            result.check_returncode()
            if "PASS wasi:http@0.3.0 Client.send" not in result.stdout:
                raise AssertionError("Guest did not finish")
            expected_paths = [
                "/empty?q=a%2Fb",
                "/echo",
                "/reject",
                "/truncated",
                "/trailers",
                "/slow",
                "/slow-body",
                "/stall-upload",
                "/missing",
            ]
            if server.paths != expected_paths:
                raise AssertionError(f"unexpected sequential paths: {server.paths}")
            if server.order != ["one", "two"]:
                raise AssertionError(f"unexpected header order: {server.order}")
            if server.concurrent_paths != {f"/concurrent/{i}" for i in range(4)} or server.max_concurrent < 4:
                raise AssertionError(
                    f"concurrent spawn requests did not overlap 4-way: "
                    f"paths={server.concurrent_paths}, max_concurrent={server.max_concurrent}"
                )
            print(
                f"PASS request paths, headers {server.order}, and 4-way concurrent spawn overlap "
                f"(max_concurrent={server.max_concurrent})",
                flush=True,
            )
        finally:
            server.shutdown()


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
