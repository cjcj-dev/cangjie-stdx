#!/usr/bin/env python3
"""
Public-consumer regression harness for the 14 HTTP/WebSocket backports.
Uses only Python 3 standard library + openssl CLI for ephemeral localhost certs.
"""

import argparse
import base64
from contextlib import ExitStack
import hashlib
import os
import select
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time

H2_PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
FRAME_DATA = 0x0
FRAME_HEADERS = 0x1
FRAME_RST_STREAM = 0x3
FRAME_SETTINGS = 0x4
FRAME_PUSH_PROMISE = 0x5
FRAME_PING = 0x6
FRAME_GOAWAY = 0x7
FRAME_WINDOW_UPDATE = 0x8
FRAME_CONTINUATION = 0x9

FLAG_END_STREAM = 0x1
FLAG_ACK = 0x1
FLAG_END_HEADERS = 0x4


def hpack_int(val: int, prefix_bits: int) -> bytes:
    max_first = (1 << prefix_bits) - 1
    if val < max_first:
        return bytes([val])
    out = bytearray([max_first])
    val -= max_first
    while val >= 128:
        out.append((val & 0x7F) | 0x80)
        val >>= 7
    out.append(val)
    return bytes(out)


def hpack_str(data: bytes) -> bytes:
    return hpack_int(len(data), 7) + data


def hpack_encode(headers: list[tuple[str, str]]) -> bytes:
    out = bytearray()
    for k, v in headers:
        out.append(0x00)  # literal without indexing, new name
        out.extend(hpack_str(k.encode("ascii")))
        out.extend(hpack_str(v.encode("ascii")))
    return bytes(out)


def h2_frame(ftype: int, flags: int, stream_id: int, payload: bytes = b"") -> bytes:
    n = len(payload)
    header = bytes([(n >> 16) & 0xFF, (n >> 8) & 0xFF, n & 0xFF, ftype, flags])
    header += struct.pack("!I", stream_id & 0x7FFFFFFF)
    return header + payload


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"unexpected EOF after {len(buf)}/{n} bytes")
        buf.extend(chunk)
    return bytes(buf)


def recv_h2_frame(sock: socket.socket) -> tuple[int, int, int, bytes]:
    hdr = recv_exact(sock, 9)
    length = (hdr[0] << 16) | (hdr[1] << 8) | hdr[2]
    ftype = hdr[3]
    flags = hdr[4]
    stream_id = struct.unpack("!I", hdr[5:9])[0] & 0x7FFFFFFF
    payload = recv_exact(sock, length) if length else b""
    return ftype, flags, stream_id, payload


def generate_self_signed_cert(cert_dir: str) -> tuple[str, str]:
    cert_path = os.path.join(cert_dir, "cert.pem")
    key_path = os.path.join(cert_dir, "key.pem")
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", key_path, "-out", cert_path, "-days", "1",
            "-subj", "/CN=127.0.0.1",
            "-addext", "subjectAltName=IP:127.0.0.1,DNS:localhost",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return cert_path, key_path


def run_consumer(binary: str, args: list[str], timeout: float = 15.0, stdin=None) -> str:
    proc = subprocess.run(
        [binary, *args],
        stdin=stdin,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if proc.returncode != 0 or f"PASS {args[0]}" not in proc.stdout:
        raise AssertionError(
            f"consumer {args[0]} failed (rc={proc.returncode})\n"
            f"stdout: {proc.stdout}\nstderr: {proc.stderr}"
        )
    return proc.stdout


class StdxServer:
    def __init__(self, binary: str, mode: str, extra_args: list[str] | None = None):
        self.binary = binary
        self.mode = mode
        self.extra_args = extra_args or []
        self.proc = None
        self.port = 0

    def __enter__(self):
        self.proc = subprocess.Popen(
            [self.binary, self.mode, *self.extra_args],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            r, _, _ = select.select([self.proc.stdout], [], [], 0.2)
            if r:
                line = self.proc.stdout.readline()
                if not line:
                    break
                if line.startswith("READY "):
                    self.port = int(line.split()[1])
                    return self
            if self.proc.poll() is not None:
                break
        self.proc.kill()
        self.proc.wait(timeout=3)
        stderr = self.proc.stderr.read() if self.proc.stderr else ""
        raise RuntimeError(f"stdx {self.mode} failed to start: {stderr}")

    def query_mem(self, timeout: float = 5.0) -> int:
        assert self.proc is not None and self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write("mem\n")
        self.proc.stdin.flush()
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            r, _, _ = select.select([self.proc.stdout], [], [], 0.2)
            if r:
                line = self.proc.stdout.readline()
                if not line:
                    break
                if line.startswith("MEM "):
                    return int(line.split()[1])
        raise RuntimeError(f"stdx {self.mode} did not answer MEM query")

    def query_fired(self, timeout: float = 5.0) -> int:
        assert self.proc is not None and self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write("fired\n")
        self.proc.stdin.flush()
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            r, _, _ = select.select([self.proc.stdout], [], [], 0.2)
            if r:
                line = self.proc.stdout.readline()
                if not line:
                    break
                if line.startswith("FIRED "):
                    return int(line.split()[1])
        raise RuntimeError(f"stdx {self.mode} did not answer FIRED query")

    def query_paused(self, timeout: float = 5.0) -> int:
        assert self.proc is not None and self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write("paused\n")
        self.proc.stdin.flush()
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            r, _, _ = select.select([self.proc.stdout], [], [], 0.2)
            if r:
                line = self.proc.stdout.readline()
                if not line:
                    break
                if line.startswith("PAUSED "):
                    return int(line.split()[1])
        raise RuntimeError(f"stdx {self.mode} did not answer PAUSED query")

    def release(self, timeout: float = 5.0) -> None:
        assert self.proc is not None and self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write("release\n")
        self.proc.stdin.flush()
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            r, _, _ = select.select([self.proc.stdout], [], [], 0.2)
            if r:
                line = self.proc.stdout.readline()
                if not line:
                    break
                if line.strip() == "RELEASED":
                    return
        raise RuntimeError(f"stdx {self.mode} did not answer RELEASED")

    def __exit__(self, exc_type, exc, tb):
        if self.proc and self.proc.poll() is None:
            try:
                self.proc.stdin.write("stop\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=8)
            except Exception:
                self.proc.kill()
                self.proc.wait(timeout=3)


def read_h1_request(conn: socket.socket) -> tuple[str, str, dict[str, str], bytes, dict[str, str]]:
    buf = bytearray()
    while b"\r\n\r\n" not in buf:
        chunk = conn.recv(4096)
        if not chunk:
            raise EOFError("empty request")
        buf.extend(chunk)
    head, rest = bytes(buf).split(b"\r\n\r\n", 1)
    lines = head.decode("latin1").split("\r\n")
    parts = lines[0].split(" ")
    method, target = parts[0], parts[1]
    headers: dict[str, str] = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()

    body = bytearray()
    trailers: dict[str, str] = {}
    if "chunked" in headers.get("transfer-encoding", "").lower():
        data = bytearray(rest)
        while True:
            while b"\r\n" not in data:
                chunk = conn.recv(4096)
                if not chunk:
                    raise EOFError("incomplete chunk size")
                data.extend(chunk)
            size_line, _, tail = data.partition(b"\r\n")
            data = bytearray(tail)
            sz = int(size_line.split(b";", 1)[0].strip(), 16)
            if sz == 0:
                while b"\r\n\r\n" not in b"\r\n" + data:
                    if data.startswith(b"\r\n"):
                        break
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    data.extend(chunk)
                tr_raw = bytes(data).split(b"\r\n\r\n", 1)[0]
                for tline in tr_raw.decode("latin1").split("\r\n"):
                    if ":" in tline:
                        tk, tv = tline.split(":", 1)
                        trailers[tk.strip().lower()] = tv.strip()
                break
            while len(data) < sz + 2:
                chunk = conn.recv(4096)
                if not chunk:
                    raise EOFError("incomplete chunk data")
                data.extend(chunk)
            body.extend(data[:sz])
            del data[:sz + 2]
    elif "content-length" in headers:
        cl = int(headers["content-length"])
        body.extend(rest)
        while len(body) < cl:
            chunk = conn.recv(cl - len(body))
            if not chunk:
                break
            body.extend(chunk)
        body = body[:cl]
    return method, target, headers, bytes(body), trailers


class MockH1Server:
    def __init__(self, cross_port: int = 0):
        self.cross_port = cross_port
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(16)
        self.stop_event = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *args):
        self.stop_event.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self.thread.join(timeout=3)

    def _serve(self):
        self.sock.settimeout(0.2)
        while not self.stop_event.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket):
        conn.settimeout(5.0)
        try:
            while not self.stop_event.is_set():
                try:
                    method, target, headers, body, trailers = read_h1_request(conn)
                except (EOFError, OSError):
                    break
                if target == "/redirect":
                    loc = f"http://fixture:secret@127.0.0.1:{self.port}/auth"
                    resp = (
                        f"HTTP/1.1 302 Found\r\nLocation: {loc}\r\n"
                        f"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    ).encode("ascii")
                    conn.sendall(resp)
                    break
                elif target == "/auth":
                    val = headers.get("authorization", "none").encode("ascii")
                    resp = (
                        f"HTTP/1.1 200 OK\r\nContent-Length: {len(val)}\r\n"
                        f"Connection: close\r\n\r\n"
                    ).encode("ascii") + val
                    conn.sendall(resp)
                    break
                elif target == "/no-location":
                    resp = (
                        b"HTTP/1.1 302 Found\r\nContent-Length: 8\r\n"
                        b"Connection: close\r\n\r\noriginal"
                    )
                    conn.sendall(resp)
                    break
                elif target == "/normal":
                    resp = (
                        b"HTTP/1.1 302 Found\r\nLocation: /plain\r\n"
                        b"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    )
                    conn.sendall(resp)
                    break
                elif target == "/multi-location":
                    resp = (
                        b"HTTP/1.1 302 Found\r\nLocation: /plain\r\nLocation: /auth\r\n"
                        b"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    )
                    conn.sendall(resp)
                    break
                elif target == "/plain":
                    resp = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                    conn.sendall(resp)
                    break
                elif target == "/lf-response":
                    resp = b"HTTP/1.1 200 OK\nContent-Length: 2\nConnection: close\n\nok"
                    conn.sendall(resp)
                    break
                elif target == "/redir-307":
                    resp = (
                        b"HTTP/1.1 307 Temporary Redirect\r\nLocation: /echo-trailer\r\n"
                        b"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    )
                    conn.sendall(resp)
                    break
                elif target == "/redir-308":
                    resp = (
                        b"HTTP/1.1 308 Permanent Redirect\r\nLocation: /echo-trailer\r\n"
                        b"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    )
                    conn.sendall(resp)
                    break
                elif target == "/redir-302":
                    resp = (
                        b"HTTP/1.1 302 Found\r\nLocation: /echo-trailer\r\n"
                        b"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    )
                    conn.sendall(resp)
                    break
                elif target == "/redir-303":
                    resp = (
                        b"HTTP/1.1 303 See Other\r\nLocation: /echo-trailer\r\n"
                        b"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    )
                    conn.sendall(resp)
                    break
                elif target == "/redir-cross-307":
                    loc = f"http://127.0.0.1:{self.cross_port}/echo-trailer-strict"
                    resp = (
                        f"HTTP/1.1 307 Temporary Redirect\r\nLocation: {loc}\r\n"
                        f"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    ).encode("ascii")
                    conn.sendall(resp)
                    break
                elif target == "/redir-cross-308":
                    loc = f"http://127.0.0.1:{self.cross_port}/echo-trailer-strict"
                    resp = (
                        f"HTTP/1.1 308 Permanent Redirect\r\nLocation: {loc}\r\n"
                        f"Content-Length: 0\r\nConnection: close\r\n\r\n"
                    ).encode("ascii")
                    conn.sendall(resp)
                    break
                elif target == "/echo-trailer":
                    mark = trailers.get("x-check", "missing")
                    payload = f"{body.decode('latin1')}|{mark}".encode("ascii")
                    resp = (
                        f"HTTP/1.1 200 OK\r\nContent-Length: {len(payload)}\r\n"
                        f"Connection: close\r\n\r\n"
                    ).encode("ascii") + payload
                    conn.sendall(resp)
                    break
                elif target == "/echo-trailer-strict":
                    mark = trailers.get("x-check", "missing")
                    thdr = "has-trailer-hdr" if "trailer" in headers else "no-trailer-hdr"
                    payload = f"{body.decode('latin1')}|{mark}|{thdr}".encode("ascii")
                    resp = (
                        f"HTTP/1.1 200 OK\r\nContent-Length: {len(payload)}\r\n"
                        f"Connection: close\r\n\r\n"
                    ).encode("ascii") + payload
                    conn.sendall(resp)
                    break
                elif target == "/chunked-resp-trailers":
                    resp = (
                        b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n"
                        b"Trailer: X-Declared\r\nConnection: close\r\n\r\n"
                        b"a\r\nchunked-ok\r\n0\r\n"
                        b"X-Declared: d1\r\nX-Undeclared: u1\r\nAuthorization: secret\r\n\r\n"
                    )
                    conn.sendall(resp)
                    break
                elif target == "/first":
                    resp = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nfirst"
                    conn.sendall(resp)
                elif target == "/second":
                    resp = b"HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: keep-alive\r\n\r\nsecond"
                    conn.sendall(resp)
                else:
                    conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                    break
        finally:
            try:
                conn.close()
            except OSError:
                pass


def ws_frame(opcode: int, payload: bytes, fin: bool = True) -> bytes:
    b0 = (0x80 if fin else 0x00) | (opcode & 0x0F)
    n = len(payload)
    if n < 126:
        hdr = bytes([b0, n])
    elif n < 65536:
        hdr = struct.pack("!BBH", b0, 126, n)
    else:
        hdr = struct.pack("!BBQ", b0, 127, n)
    return hdr + payload


def read_ws_client_frame(conn: socket.socket) -> tuple[int, bool, bytes]:
    b0, b1 = recv_exact(conn, 2)
    fin = bool(b0 & 0x80)
    opcode = b0 & 0x0F
    masked = bool(b1 & 0x80)
    length = b1 & 0x7F
    if length == 126:
        length = struct.unpack("!H", recv_exact(conn, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", recv_exact(conn, 8))[0]
    mask = recv_exact(conn, 4) if masked else b"\x00\x00\x00\x00"
    raw = recv_exact(conn, length) if length else b""
    if masked:
        raw = bytes(raw[i] ^ mask[i % 4] for i in range(len(raw)))
    return opcode, fin, raw


def run_ws_case(binary: str, mode: str, send_frames: list[bytes] | None = None,
                expect_client_frames=None) -> None:
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(8.0)

    received: list[tuple[int, bool, bytes]] = []
    srv_err: list[Exception] = []

    def worker():
        try:
            conn, _ = srv.accept()
            conn.settimeout(5.0)
            try:
                _, _, headers, _, _ = read_h1_request(conn)
                key = headers["sec-websocket-key"]
                accept = base64.b64encode(
                    hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
                ).decode("ascii")
                conn.sendall(
                    f"HTTP/1.1 101 Switching Protocols\r\n"
                    f"Upgrade: websocket\r\n"
                    f"Connection: Upgrade\r\n"
                    f"Sec-WebSocket-Accept: {accept}\r\n\r\n".encode("ascii")
                )
                if send_frames:
                    for fr in send_frames:
                        conn.sendall(fr)
                while True:
                    try:
                        received.append(read_ws_client_frame(conn))
                    except (EOFError, OSError, socket.timeout):
                        break
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, [mode, f"ws://127.0.0.1:{port}/ws"])
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    if expect_client_frames is not None:
        expect_client_frames(received)


def send_raw_h1(port: int, chunks: list[bytes]) -> bytes:
    with socket.create_connection(("127.0.0.1", port), timeout=5.0) as s:
        s.settimeout(5.0)
        for i, chunk in enumerate(chunks):
            s.sendall(chunk)
            if i + 1 < len(chunks):
                time.sleep(0.02)
        out = bytearray()
        while True:
            try:
                data = s.recv(4096)
                if not data:
                    break
                out.extend(data)
                if b"\r\n\r\n" in out:
                    head, rest = bytes(out).split(b"\r\n\r\n", 1)
                    cl = None
                    for line in head.decode("latin1").split("\r\n")[1:]:
                        if line.lower().startswith("content-length:"):
                            cl = int(line.split(":", 1)[1].strip())
                    if cl is not None and len(rest) >= cl:
                        break
            except socket.timeout:
                break
        return bytes(out)


def make_h2_server_ctx(cert_path: str, key_path: str) -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert_path, key_path)
    ctx.set_alpn_protocols(["h2"])
    return ctx


def make_h2_client_ctx(cert_path: str) -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.load_verify_locations(cert_path)
    ctx.set_alpn_protocols(["h2"])
    return ctx


def run_h2_peer_limit(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)
    srv_err: list[Exception] = []
    streams_seen: list[int] = []

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(5.0)
            try:
                preface = recv_exact(conn, len(H2_PREFACE))
                assert preface == H2_PREFACE, "bad h2 preface"
                # Advertise SETTINGS_MAX_HEADER_LIST_SIZE (0x6) = 384
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HI", 0x6, 384)))
                got_client_ack = False
                pending_end_streams: list[int] = []
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS:
                        if flags & FLAG_ACK:
                            got_client_ack = True
                            for psid in pending_end_streams:
                                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, psid, hpack_encode([(":status", "200")])))
                                conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, psid, b"ok"))
                            pending_end_streams.clear()
                        else:
                            conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype in (FRAME_HEADERS, FRAME_DATA):
                        if flags & FLAG_END_STREAM:
                            streams_seen.append(sid)
                            if got_client_ack:
                                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                                conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"ok"))
                            else:
                                pending_end_streams.append(sid)
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, ["h2-peer-header-limit", f"https://127.0.0.1:{port}", cert_path])
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    # Expect exactly 3 completed streams (/warmup, /limits, /control); /head and /tail are rejected before sending
    assert len(streams_seen) == 3, f"expected 3 completed H2 streams, got {streams_seen}"


def run_h2_peer_limit_concurrent(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(15.0)
    srv_err: list[Exception] = []
    streams_opened: list[int] = []
    streams_completed: list[int] = []

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(8.0)
            try:
                preface = recv_exact(conn, len(H2_PREFACE))
                assert preface == H2_PREFACE, "bad h2 preface"
                # Advertise SETTINGS_MAX_HEADER_LIST_SIZE (0x6) = 8388608 (8 MiB)
                # and SETTINGS_MAX_FRAME_SIZE (0x5) = 65536 to transmit large valid header blocks cleanly
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HIHI", 0x6, 8388608, 0x5, 65536)))
                got_client_ack = False
                end_stream_sids: set[int] = set()
                end_headers_sids: set[int] = set()
                responded: set[int] = set()
                pending_reply: list[int] = []

                def maybe_reply(sid: int):
                    if sid in end_stream_sids and sid in end_headers_sids and sid not in responded:
                        responded.add(sid)
                        streams_completed.append(sid)
                        if got_client_ack:
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"ok"))
                        else:
                            pending_reply.append(sid)

                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS:
                        if flags & FLAG_ACK:
                            got_client_ack = True
                            for psid in pending_reply:
                                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, psid, hpack_encode([(":status", "200")])))
                                conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, psid, b"ok"))
                            pending_reply.clear()
                        else:
                            conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        if sid not in streams_opened:
                            if streams_opened and sid <= streams_opened[-1]:
                                raise AssertionError(
                                    f"non-monotonic H2 stream id {sid} after {streams_opened[-1]}: {streams_opened}"
                                )
                            streams_opened.append(sid)
                        if flags & FLAG_END_STREAM:
                            end_stream_sids.add(sid)
                        if flags & FLAG_END_HEADERS:
                            end_headers_sids.add(sid)
                        maybe_reply(sid)
                    elif ftype == FRAME_CONTINUATION:
                        if flags & FLAG_END_HEADERS:
                            end_headers_sids.add(sid)
                        maybe_reply(sid)
                    elif ftype == FRAME_DATA:
                        if flags & FLAG_END_STREAM:
                            end_stream_sids.add(sid)
                        maybe_reply(sid)
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, ["h2-peer-header-limit-concurrent", f"https://127.0.0.1:{port}", cert_path], timeout=30.0)
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    # 1 warmup + 8 waves * 3 normal streams (slow, mid, after); 8 oversized streams cancelled locally
    assert len(streams_completed) == 25, f"expected 25 completed streams, got {len(streams_completed)}: {streams_completed}"
    assert streams_opened == sorted(streams_opened) and len(set(streams_opened)) == 25, (
        f"stream ids not strictly increasing: {streams_opened}"
    )


def run_h2_peer_rst_cursor(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(15.0)
    srv_err: list[Exception] = []
    streams_opened: list[int] = []
    streams_completed: list[int] = []
    streams_reset: list[int] = []

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(8.0)
            try:
                preface = recv_exact(conn, len(H2_PREFACE))
                assert preface == H2_PREFACE, "bad h2 preface"
                # SETTINGS_INITIAL_WINDOW_SIZE (0x4) = 131072, SETTINGS_MAX_HEADER_LIST_SIZE (0x6) = 8388608;
                # keep default SETTINGS_MAX_FRAME_SIZE = 16384 so 32768B POST splits into 2 DATA frames.
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HIHI", 0x4, 131072, 0x6, 8388608)))
                got_client_ack = False
                expect_drain = True
                wave_gets = 0
                end_stream_sids: set[int] = set()
                end_headers_sids: set[int] = set()
                responded: set[int] = set()
                reset_sids: set[int] = set()
                pending_reply: list[int] = []

                def maybe_reply(sid: int):
                    nonlocal expect_drain, wave_gets
                    if (
                        sid in end_stream_sids
                        and sid in end_headers_sids
                        and sid not in responded
                        and sid not in reset_sids
                    ):
                        responded.add(sid)
                        streams_completed.append(sid)
                        if expect_drain:
                            expect_drain = False
                        else:
                            wave_gets += 1
                            if wave_gets == 3:
                                wave_gets = 0
                                expect_drain = True
                        if got_client_ack:
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"ok"))
                        else:
                            pending_reply.append(sid)

                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS:
                        if flags & FLAG_ACK:
                            got_client_ack = True
                            for psid in pending_reply:
                                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, psid, hpack_encode([(":status", "200")])))
                                conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, psid, b"ok"))
                            pending_reply.clear()
                        else:
                            conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        if sid not in streams_opened:
                            if streams_opened and sid <= streams_opened[-1]:
                                raise AssertionError(
                                    f"non-monotonic H2 stream id {sid} after {streams_opened[-1]}: {streams_opened}"
                                )
                            streams_opened.append(sid)
                        if not expect_drain and not (flags & FLAG_END_STREAM) and sid not in reset_sids:
                            # Opened multi-frame POST stream: legally reset it from the peer immediately,
                            # pause briefly so the client read thread purges the stream, then open conn window.
                            reset_sids.add(sid)
                            streams_reset.append(sid)
                            conn.sendall(h2_frame(FRAME_RST_STREAM, 0, sid, struct.pack("!I", 0x8)))
                            time.sleep(0.05)
                            conn.sendall(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 32768)))
                            continue
                        if flags & FLAG_END_STREAM:
                            end_stream_sids.add(sid)
                        if flags & FLAG_END_HEADERS:
                            end_headers_sids.add(sid)
                        maybe_reply(sid)
                    elif ftype == FRAME_CONTINUATION:
                        if flags & FLAG_END_HEADERS:
                            end_headers_sids.add(sid)
                        maybe_reply(sid)
                    elif ftype == FRAME_DATA:
                        if sid in reset_sids:
                            continue
                        if flags & FLAG_END_STREAM:
                            end_stream_sids.add(sid)
                        maybe_reply(sid)
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, ["h2-peer-rst-cursor", f"https://127.0.0.1:{port}", cert_path], timeout=30.0)
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert len(streams_reset) == 3, f"expected 3 peer-reset streams, got {streams_reset}"
    assert len(streams_completed) == 12, f"expected 12 completed streams, got {streams_completed}"
    assert streams_opened == sorted(streams_opened) and len(set(streams_opened)) == 15, (
        f"stream ids not strictly increasing: {streams_opened}"
    )


def run_h2_client_local_cancel_zero_window(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)

    srv_err: list[Exception] = []
    seen_headers: list[int] = []
    seen_rst: list[int] = []
    seen_data_s3: list[int] = []
    window_updates_sent = [0]

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                # Per-stream window 131072 > 65535; connection window remains default 65535.
                # Server NEVER sends any connection WINDOW_UPDATE.
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HI", 0x4, 131072)))
                drain_bytes = 0
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        seen_headers.append(sid)
                        if sid == 5:
                            # Follow-up stream B arrived while connection window is still 0!
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"after-cancel-ok"))
                    elif ftype == FRAME_DATA:
                        if sid == 1:
                            drain_bytes += len(payload)
                            if flags & FLAG_END_STREAM:
                                assert drain_bytes == 65535, f"expected 65535 drain bytes, got {drain_bytes}"
                                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, hpack_encode([(":status", "200")])))
                                conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"drained"))
                        elif sid == 3:
                            seen_data_s3.append(len(payload))
                    elif ftype == FRAME_RST_STREAM:
                        seen_rst.append(sid)
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, ["h2-client-local-cancel-zero-window", f"https://127.0.0.1:{port}", cert_path], timeout=15.0)
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert window_updates_sent[0] == 0, "server must not send connection WINDOW_UPDATE"
    assert seen_headers == [1, 3, 5], f"expected HEADERS [1, 3, 5], got {seen_headers}"
    assert 3 in seen_rst, f"expected RST_STREAM for locally cancelled stream 3, got {seen_rst}"
    assert not seen_data_s3, f"expected zero DATA frames on cancelled stream 3, got {seen_data_s3}"


def run_h2_client_response_close_zero_window(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)

    srv_err: list[Exception] = []
    seen_headers: list[int] = []
    seen_rst: list[int] = []
    seen_data_s3: list[int] = []

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                # Per-stream window 131072 > 65535; connection window stays default 65535.
                # Server NEVER sends any connection WINDOW_UPDATE.
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HI", 0x4, 131072)))
                drain_bytes = 0
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        seen_headers.append(sid)
                        if sid == 3:
                            # Return early response HEADERS (no END_STREAM) so client receives
                            # HttpResponse while request DATA(3) is parked on zero connection window.
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 3, hpack_encode([(":status", "200")])))
                        elif sid == 5:
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 5, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 5, b"after-resp-close-ok"))
                    elif ftype == FRAME_DATA:
                        if sid == 1:
                            drain_bytes += len(payload)
                            if flags & FLAG_END_STREAM:
                                assert drain_bytes == 65535, f"expected 65535 drain bytes, got {drain_bytes}"
                                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, hpack_encode([(":status", "200")])))
                                conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"drained"))
                        elif sid == 3:
                            seen_data_s3.append(len(payload))
                    elif ftype == FRAME_RST_STREAM:
                        seen_rst.append(sid)
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, ["h2-client-response-close-zero-window", f"https://127.0.0.1:{port}", cert_path], timeout=15.0)
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert seen_headers == [1, 3, 5], f"expected HEADERS [1, 3, 5], got {seen_headers}"
    assert 3 in seen_rst, f"expected RST_STREAM for response-closed stream 3, got {seen_rst}"
    assert not seen_data_s3, f"expected zero DATA frames on response-closed stream 3, got {seen_data_s3}"


def run_h2_client_early_empty_response_close_zero_window(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)

    srv_err: list[Exception] = []
    seen_headers: list[int] = []
    seen_rst: list[int] = []
    seen_data_s3: list[int] = []

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                # Per-stream window 131072 > 65535; connection window stays default 65535.
                # Server NEVER sends any connection WINDOW_UPDATE.
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HI", 0x4, 131072)))
                drain_bytes = 0
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        seen_headers.append(sid)
                        if sid == 3:
                            # Return early empty 200 OK response HEADERS WITH END_STREAM while
                            # request DATA(3) is parked on zero connection window.
                            conn.sendall(
                                h2_frame(
                                    FRAME_HEADERS,
                                    FLAG_END_HEADERS | FLAG_END_STREAM,
                                    3,
                                    hpack_encode([(":status", "200")]),
                                )
                            )
                        elif sid == 5:
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 5, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 5, b"after-early-empty-close-ok"))
                    elif ftype == FRAME_DATA:
                        if sid == 1:
                            drain_bytes += len(payload)
                            if flags & FLAG_END_STREAM:
                                assert drain_bytes == 65535, f"expected 65535 drain bytes, got {drain_bytes}"
                                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, hpack_encode([(":status", "200")])))
                                conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"drained"))
                        elif sid == 3:
                            seen_data_s3.append(len(payload))
                    elif ftype == FRAME_RST_STREAM:
                        seen_rst.append(sid)
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(
            binary,
            ["h2-client-early-empty-response-close-zero-window", f"https://127.0.0.1:{port}", cert_path],
            timeout=15.0,
        )
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert seen_headers == [1, 3, 5], f"expected HEADERS [1, 3, 5], got {seen_headers}"
    assert 3 in seen_rst, f"expected RST_STREAM for early-empty response-closed stream 3, got {seen_rst}"
    assert not seen_data_s3, f"expected zero DATA frames on early-empty response-closed stream 3, got {seen_data_s3}"


def fixture_h2_start(conn: ssl.SSLSocket, settings: bytes = b"") -> None:
    conn.settimeout(7)
    assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
    conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, settings))
    kind, flags, sid, _ = recv_h2_frame(conn)
    assert (kind, flags, sid) == (FRAME_SETTINGS, 0, 0)
    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))


def fixture_h2_status(conn: ssl.SSLSocket, sid: int, body: bytes | None = None) -> None:
    conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
    if body is not None:
        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, body))


def run_h2_application_close(binary: str, cert_path: str, key_path: str, push: bool) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    mode = "h2-client-push-cancel" if push else "h2-client-connect-close"
    resets = []
    errors = []
    completed = []
    with socket.create_server(("127.0.0.1", 0)) as server:
        server.settimeout(7)
        address = f"https://127.0.0.1:{server.getsockname()[1]}"

        def worker() -> None:
            try:
                raw, _ = server.accept()
                with ctx.wrap_socket(raw, server_side=True) as conn:
                    fixture_h2_start(conn, struct.pack("!HIHI", 4, 131072, 8, 1) if not push else b"")
                    sent = 0
                    while True:
                        kind, flags, sid, data = recv_h2_frame(conn)
                        if kind == FRAME_HEADERS and sid == 1 and push:
                            fields = hpack_encode([(":method", "GET"), (":scheme", "https"),
                                                   (":authority", address.removeprefix("https://")),
                                                   (":path", "/promised")])
                            conn.sendall(h2_frame(FRAME_PUSH_PROMISE, FLAG_END_HEADERS, 1,
                                                  struct.pack("!I", 2) + fields))
                            fixture_h2_status(conn, 2)
                            fixture_h2_status(conn, 1, b"parent")
                        elif kind == FRAME_DATA and sid == 1 and not push:
                            sent += len(data)
                            if flags & FLAG_END_STREAM:
                                assert sent == 65529, f"CONNECT drain: {sent}"
                                fixture_h2_status(conn, 1, b"drained")
                        elif kind == FRAME_HEADERS and sid == 3 and not push:
                            fixture_h2_status(conn, 3)
                        elif kind == FRAME_DATA and sid == 3 and not push:
                            assert data == b"before", f"unexpected tunnel DATA: {data!r}"
                            conn.sendall(h2_frame(FRAME_DATA, 0, 3, b"y"))
                        elif kind == FRAME_RST_STREAM:
                            resets.append((sid, struct.unpack("!I", data)[0]))
                        elif kind == FRAME_HEADERS and sid == (3 if push else 5):
                            fixture_h2_status(conn, sid, b"next")
                            completed.append(sid)
                        elif kind == FRAME_GOAWAY:
                            break
            except EOFError:
                pass
            except Exception as e:
                errors.append(e)

        thread = threading.Thread(target=worker, daemon=True)
        thread.start()
        try:
            run_consumer(binary, [mode, address, cert_path], timeout=12)
        finally:
            thread.join(timeout=8)
        if errors:
            raise errors[0]
        other = 3 if push else 5
        stream = 2 if push else 3
        assert completed == [other], f"same-connection following stream: {completed}"
        assert resets == [(stream, 8)], f"expected exactly one CANCEL({stream}), got {resets}"
        print(f"CONTROL {mode} resets={resets} following={completed}", flush=True)


def run_h2_pool_lifecycle(binary: str, cert_path: str, key_path: str) -> None:
    mode = "h2-client-pool-lifecycle"
    ctx = make_h2_server_ctx(cert_path, key_path)

    def run_scenario(scenario: str) -> None:
        with socket.create_server(("127.0.0.1", 0)) as server, ExitStack() as peers:
            server.settimeout(7)
            address = f"https://127.0.0.1:{server.getsockname()[1]}"

            def accept() -> ssl.SSLSocket:
                raw, _ = server.accept()
                raw.settimeout(7)
                return peers.enter_context(ctx.wrap_socket(raw, server_side=True))

            def request() -> ssl.SSLSocket:
                conn = accept()
                fixture_h2_start(conn)
                while True:
                    kind, _, sid, _ = recv_h2_frame(conn)
                    if kind == FRAME_HEADERS:
                        assert sid == 1, f"first stream on fresh connection: {sid}"
                        return conn

            def retire(conn: ssl.SSLSocket, prefix: bytes) -> None:
                fixture_h2_status(conn, 1)
                conn.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 1, 0))
                             + h2_frame(FRAME_DATA, 0, 1, prefix))

            with subprocess.Popen([binary, mode, address, cert_path, scenario], stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) as proc:
                late_headers = False
                try:
                    if scenario == "connector-close":
                        conn = accept()
                        assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                        kind, flags, sid, _ = recv_h2_frame(conn)
                        assert (kind, flags, sid) == (FRAME_SETTINGS, 0, 0)
                        conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0) + h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                        while True:
                            try:
                                kind, _, sid, _ = recv_h2_frame(conn)
                            except EOFError:
                                break
                            if kind == FRAME_HEADERS:
                                late_headers = True
                                fixture_h2_status(conn, sid, b"late")
                                break
                    else:
                        first = request()
                        retire(first, b"k")
                        second = request()
                        if scenario == "drain":
                            fixture_h2_status(second, 1, b"next")
                            first.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"ept"))
                        else:
                            retire(second, b"s")
                            fixture_h2_status(request(), 1, b"next")
                    out, err = proc.communicate(timeout=13)
                    assert proc.returncode == 0 and f"PASS {mode}\n" in out and not late_headers, (
                        f"{scenario}: consumer rc={proc.returncode}; late_headers={late_headers}; {out}{err}"
                    )
                finally:
                    if proc.poll() is None:
                        proc.kill()

    failures = []
    for scenario in ("drain", "close-many", "connector-close"):
        try:
            run_scenario(scenario)
            print(f"CONTROL {mode} {scenario}=pass", flush=True)
        except Exception as e:
            failures.append(str(e))
    assert not failures, "\n".join(failures)


def run_h2_pool_shutdown_boundaries(binary: str, cert_path: str, key_path: str) -> None:
    mode = "h2-client-pool-shutdown-boundaries"
    h2_ctx = make_h2_server_ctx(cert_path, key_path)
    h1_ctx = make_h2_server_ctx(cert_path, key_path)
    h1_ctx.set_alpn_protocols(["http/1.1"])

    def run_scenario(scenario: str) -> None:
        with socket.create_server(("127.0.0.1", 0)) as server, \
                socket.create_server(("127.0.0.1", 0)) as plain, ExitStack() as peers:
            server.settimeout(8)
            plain.settimeout(8)
            address = f"https://127.0.0.1:{server.getsockname()[1]}"
            plain_address = f"http://127.0.0.1:{plain.getsockname()[1]}"

            def accept(listener, ctx=None):
                raw, _ = listener.accept()
                peers.enter_context(raw)
                raw.settimeout(8)
                if ctx is not None:
                    return peers.enter_context(ctx.wrap_socket(raw, server_side=True))
                return raw

            def request() -> tuple[ssl.SSLSocket, int]:
                conn = accept(server, h2_ctx)
                fixture_h2_start(conn)
                while True:
                    kind, flags, sid, _ = recv_h2_frame(conn)
                    if kind == FRAME_HEADERS:
                        assert sid == 1
                        return conn, flags

            def http1_response(conn: socket.socket, path: bytes) -> None:
                headers = b""
                while b"\r\n\r\n" not in headers:
                    chunk = conn.recv(4096)
                    assert chunk, f"missing HTTP/1.1 request for {path!r}"
                    headers += chunk
                assert headers.startswith(b"GET " + path + b" HTTP/1.1\r\n"), headers
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")

            with subprocess.Popen([binary, mode, address, cert_path, scenario, plain_address], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
                final_seen = fallback_seen = False
                try:
                    if scenario == "write":
                        conn, flags = request()
                        assert not flags & FLAG_END_STREAM
                        conn.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 1, 0)))
                        fixture_h2_status(conn, 1, b"kept")
                        ping = bytes(8)
                        conn.sendall(h2_frame(FRAME_PING, 0, 0, ping))
                        while recv_h2_frame(conn) != (FRAME_PING, FLAG_ACK, 0, ping):
                            pass
                        proc.stdin.write("release\n")
                        proc.stdin.flush()
                        while True:
                            try:
                                kind, flags, sid, _ = recv_h2_frame(conn)
                            except EOFError:
                                break
                            if kind == FRAME_HEADERS and sid == 1 and flags & FLAG_END_STREAM:
                                final_seen = True
                    elif scenario == "alpn":
                        first = accept(server, h1_ctx)
                        assert first.selected_alpn_protocol() == "http/1.1"
                        assert first.recv(1) == b"", "HTTP leaked on the negotiating connection"
                        deadline = time.monotonic() + 8
                        while time.monotonic() < deadline:
                            if select.select([server], [], [], 0.1)[0]:
                                http1_response(accept(server, h1_ctx), b"/late")
                                fallback_seen = True
                                break
                            if proc.poll() is not None:
                                break
                    elif scenario == "direct-h1":
                        assert accept(plain).recv(1) == b"", "request leaked after direct H1 connector closed Client"
                    elif scenario == "reentrant":
                        fixture_h2_status(request()[0], 1, b"inner")
                        fixture_h2_status(request()[0], 1, b"outer")
                    elif scenario == "mixed":
                        http1_response(accept(plain), b"/idle")
                        fixture_h2_status(request()[0], 1, b"mixed")
                    out, err = proc.communicate(timeout=14)
                    detail = f"wire_end={final_seen} fallback_request={fallback_seen}"
                    assert proc.returncode == 0 and f"PASS {mode}\n" in out, (
                        f"{scenario}: consumer rc={proc.returncode}; {detail}; {out}{err}"
                    )
                    assert scenario != "write" or final_seen, "peer never saw the final END_STREAM"
                    assert not fallback_seen, "HTTP/1.1 fallback reached wire after Client.close()"
                    print(f"CONTROL {mode} {scenario}=pass {detail}", flush=True)
                finally:
                    if proc.poll() is None:
                        proc.kill()

    failures = []
    for scenario in ("write", "alpn", "direct-h1", "reentrant", "mixed"):
        try:
            run_scenario(scenario)
        except Exception as e:
            failures.append(f"{scenario}: {e!r}" if not str(e) else str(e))
    assert not failures, "\n".join(failures)


def run_h2_goaway_refused_write_and_h2_init(binary: str, cert_path: str, key_path: str) -> None:
    mode = "h2-client-goaway-refused-write-and-h2-init"
    h2_ctx = make_h2_server_ctx(cert_path, key_path)

    def run_scenario(scenario: str) -> None:
        with socket.create_server(("127.0.0.1", 0)) as server, ExitStack() as peers:
            server.settimeout(8)
            address = f"https://127.0.0.1:{server.getsockname()[1]}"
            if scenario == "refused-write":
                with subprocess.Popen([binary, mode, address, cert_path, scenario],
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
                    data_entered = threading.Event()
                    output: list[str] = []

                    def read_output() -> None:
                        for line in proc.stdout:
                            output.append(line)
                            if line.strip() == "REFUSED_DATA_WRITE_ENTERED":
                                data_entered.set()

                    reader = threading.Thread(target=read_output, daemon=True)
                    reader.start()
                    peer_closed = False
                    fresh_served = False
                    try:
                        raw1, _ = server.accept()
                        peers.enter_context(raw1)
                        raw1.settimeout(8)
                        conn1 = peers.enter_context(h2_ctx.wrap_socket(raw1, server_side=True))
                        fixture_h2_start(conn1)
                        while True:
                            kind, flags, sid, _ = recv_h2_frame(conn1)
                            if kind == FRAME_HEADERS:
                                assert sid == 1 and not (flags & FLAG_END_STREAM), (sid, flags)
                                break
                        assert data_entered.wait(6), "refused DATA write never entered transport"
                        conn1.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 0, 0)))
                        conn1.settimeout(3)
                        try:
                            while True:
                                chunk = conn1.recv(4096)
                                if not chunk:
                                    peer_closed = True
                                    break
                        except (EOFError, OSError, ssl.SSLError, socket.timeout):
                            peer_closed = True
                        try:
                            conn1.close()
                        except OSError:
                            pass
                        deadline = time.monotonic() + 5
                        while time.monotonic() < deadline and proc.poll() is None:
                            if select.select([server], [], [], 0.05)[0]:
                                raw2, _ = server.accept()
                                peers.enter_context(raw2)
                                raw2.settimeout(5)
                                conn2 = peers.enter_context(h2_ctx.wrap_socket(raw2, server_side=True))
                                fixture_h2_start(conn2)
                                while True:
                                    kind, _, sid, _ = recv_h2_frame(conn2)
                                    if kind == FRAME_HEADERS:
                                        assert sid == 1, f"unexpected fresh stream: {sid}"
                                        fixture_h2_status(conn2, 1, b"fresh")
                                        fresh_served = True
                                        break
                                break
                        proc.wait(timeout=10)
                        reader.join(timeout=3)
                        err = proc.stderr.read()
                        detail = f"peer_closed={peer_closed} fresh_served={fresh_served}"
                        assert proc.returncode == 0 and f"PASS {mode}\n" in output, (
                            f"{scenario}: consumer rc={proc.returncode}; {detail}; {''.join(output)}{err}"
                        )
                        assert peer_closed and fresh_served, f"{scenario}: {detail}"
                        print(f"CONTROL {mode} {scenario}=pass {detail}", flush=True)
                    finally:
                        if proc.poll() is None:
                            proc.kill()
                            proc.wait(timeout=3)
                        reader.join(timeout=3)
            elif scenario == "init-close-no-deadlock":
                with subprocess.Popen([binary, mode, address, cert_path, scenario],
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
                    try:
                        out, err = proc.communicate(timeout=10)
                        assert proc.returncode == 0 and f"PASS {mode}\n" in out, (
                            f"{scenario}: consumer rc={proc.returncode}; {out}{err}"
                        )
                        print(f"CONTROL {mode} {scenario}=pass", flush=True)
                    finally:
                        if proc.poll() is None:
                            proc.kill()
                            proc.wait(timeout=3)
            else:
                stop_evt = threading.Event()
                lock = threading.Lock()
                accepted_conns = 0
                req_idx = 0
                streams_per_conn: list[list[int]] = []
                workers: list[threading.Thread] = []

                def serve_conn(raw_sock: socket.socket) -> None:
                    nonlocal req_idx
                    sids: list[int] = []
                    with lock:
                        streams_per_conn.append(sids)
                    try:
                        raw_sock.settimeout(6)
                        with raw_sock, h2_ctx.wrap_socket(raw_sock, server_side=True) as conn:
                            fixture_h2_start(conn)
                            while not stop_evt.is_set():
                                try:
                                    kind, _, sid, _ = recv_h2_frame(conn)
                                except (EOFError, OSError, ssl.SSLError, socket.timeout):
                                    break
                                if kind == FRAME_HEADERS:
                                    sids.append(sid)
                                    with lock:
                                        idx = req_idx
                                        req_idx += 1
                                    payload = b"inner" if idx == 0 else b"outer"
                                    fixture_h2_status(conn, sid, payload)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        pass

                def accept_loop() -> None:
                    nonlocal accepted_conns
                    server.settimeout(0.1)
                    while not stop_evt.is_set():
                        try:
                            raw_sock, _ = server.accept()
                        except socket.timeout:
                            continue
                        except OSError:
                            break
                        with lock:
                            accepted_conns += 1
                        t = threading.Thread(target=serve_conn, args=(raw_sock,), daemon=True)
                        workers.append(t)
                        t.start()

                acceptor = threading.Thread(target=accept_loop, daemon=True)
                acceptor.start()
                with subprocess.Popen([binary, mode, address, cert_path, scenario],
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
                    try:
                        out, err = proc.communicate(timeout=10)
                        stop_evt.set()
                        acceptor.join(timeout=2)
                        for w in workers:
                            w.join(timeout=2)
                        detail = f"accepted_conns={accepted_conns} streams={streams_per_conn}"
                        assert proc.returncode == 0 and f"PASS {mode}\n" in out, (
                            f"{scenario}: consumer rc={proc.returncode}; {detail}; {out}{err}"
                        )
                        assert accepted_conns == 1, f"{scenario}: expected 1 reused connection, got {detail}"
                        print(f"CONTROL {mode} {scenario}=pass {detail}", flush=True)
                    finally:
                        stop_evt.set()
                        if proc.poll() is None:
                            proc.kill()
                            proc.wait(timeout=3)
                        acceptor.join(timeout=2)
                        for w in workers:
                            w.join(timeout=2)

    failures = []
    for scenario in ("refused-write", "init-close-no-deadlock", "init-reentrant"):
        try:
            run_scenario(scenario)
        except Exception as e:
            failures.append(f"{scenario}: {e!r}" if not str(e) else str(e))
    assert not failures, "\n".join(failures)


def run_h2_goaway_cancelled_in_bound_write_shutdown(binary: str, cert_path: str, key_path: str) -> None:
    mode = "h2-goaway-cancelled-in-bound-write-shutdown"
    h2_ctx = make_h2_server_ctx(cert_path, key_path)
    with socket.create_server(("127.0.0.1", 0)) as server, ExitStack() as peers:
        server.settimeout(8)
        address = f"https://127.0.0.1:{server.getsockname()[1]}"
        with subprocess.Popen([binary, mode, address, cert_path], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
            rst_entered = threading.Event()
            output: list[str] = []

            def read_output() -> None:
                for line in proc.stdout:
                    output.append(line)
                    if line.strip() == "CANCELLED_RST_WRITE_ENTERED":
                        rst_entered.set()

            reader = threading.Thread(target=read_output, daemon=True)
            reader.start()
            peer_closed = False
            fresh_served = False
            try:
                raw1, _ = server.accept()
                peers.enter_context(raw1)
                raw1.settimeout(8)
                conn1 = peers.enter_context(h2_ctx.wrap_socket(raw1, server_side=True))
                fixture_h2_start(conn1)
                while True:
                    kind, flags, sid, _ = recv_h2_frame(conn1)
                    if kind == FRAME_HEADERS:
                        assert sid == 1 and not (flags & FLAG_END_STREAM), (sid, flags)
                        break
                proc.stdin.write("cancel\n")
                proc.stdin.flush()
                assert rst_entered.wait(6), "cancelled RST_STREAM write never entered transport"
                conn1.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 1, 0)))
                conn1.settimeout(2)
                try:
                    while True:
                        chunk = conn1.recv(4096)
                        if not chunk:
                            peer_closed = True
                            break
                except socket.timeout:
                    peer_closed = False
                except (EOFError, OSError, ssl.SSLError):
                    peer_closed = True
                try:
                    conn1.close()
                except OSError:
                    pass
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline and proc.poll() is None:
                    if select.select([server], [], [], 0.05)[0]:
                        raw2, _ = server.accept()
                        peers.enter_context(raw2)
                        raw2.settimeout(5)
                        conn2 = peers.enter_context(h2_ctx.wrap_socket(raw2, server_side=True))
                        fixture_h2_start(conn2)
                        while True:
                            kind, _, sid, _ = recv_h2_frame(conn2)
                            if kind == FRAME_HEADERS:
                                assert sid == 1, f"unexpected fresh stream: {sid}"
                                fixture_h2_status(conn2, 1, b"fresh")
                                fresh_served = True
                                break
                        break
                proc.wait(timeout=10)
                reader.join(timeout=3)
                err = proc.stderr.read()
                detail = f"peer_closed={peer_closed} fresh_served={fresh_served}"
                assert proc.returncode == 0 and f"PASS {mode}\n" in output, (
                    f"{mode}: consumer rc={proc.returncode}; {detail}; {''.join(output)}{err}"
                )
                assert peer_closed and fresh_served, f"{mode}: {detail}"
                print(f"CONTROL {mode}=pass {detail}", flush=True)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=3)
                reader.join(timeout=3)


def run_h2_goaway_pool_rotation(binary: str, cert_path: str, key_path: str) -> None:
    mode = "h2-client-goaway-pool-rotation"
    ctx = make_h2_server_ctx(cert_path, key_path)
    with socket.create_server(("127.0.0.1", 0)) as server, ExitStack() as peers:
        server.settimeout(7)
        address = f"https://127.0.0.1:{server.getsockname()[1]}"

        def first_request() -> ssl.SSLSocket:
            raw, _ = server.accept()
            raw.settimeout(7)
            conn = peers.enter_context(ctx.wrap_socket(raw, server_side=True))
            fixture_h2_start(conn)
            while True:
                kind, _, sid, _ = recv_h2_frame(conn)
                if kind == FRAME_HEADERS:
                    assert sid == 1, f"first stream on fresh connection: {sid}"
                    return conn

        def retire(conn: ssl.SSLSocket, prefix: bytes) -> None:
            fixture_h2_status(conn, 1)
            # Reading this body byte proves that the preceding GOAWAY was received.
            conn.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 1, 0))
                         + h2_frame(FRAME_DATA, 0, 1, prefix))

        with subprocess.Popen([binary, mode, address, cert_path], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as proc:
            try:
                first = first_request()
                retire(first, b"k")
                second = first_request()
                retire(second, b"s")
                fixture_h2_status(first_request(), 1, b"next")
                # Finish the two old streams only after the third connection takes a request.
                for conn, tail in ((first, b"ept"), (second, b"econd")):
                    try:
                        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, tail))
                    except OSError:
                        pass  # Let the consumer's body assertion report a premature close.
                print(f"CONTROL {mode} accepted_connections=3 retirement_markers=2", flush=True)
                out, err = proc.communicate(timeout=12)
                assert proc.returncode == 0 and f"PASS {mode}\n" in out, (
                    f"consumer rc={proc.returncode}; stdout={out}; stderr={err}"
                )
            finally:
                if proc.poll() is None:
                    proc.kill()


def run_h2_goaway_initial(binary: str, cert_path: str, key_path: str, error: int, transport: bool = False) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    mode = "h2-client-goaway-initial-" + ("transport" if transport else "error" if error else "no-error")
    barrier = "INITIAL_TRANSPORT_PAUSED" if transport else "INITIAL_ENCODING_PAUSED"
    with socket.create_server(("127.0.0.1", 0)) as server:
        server.settimeout(8)
        address = f"https://127.0.0.1:{server.getsockname()[1]}"
        with subprocess.Popen([binary, mode, address, cert_path], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
            encoded = threading.Event()
            output = []

            def read_output() -> None:
                for line in proc.stdout:
                    output.append(line)
                    if line.strip() == barrier:
                        encoded.set()

            reader = threading.Thread(target=read_output, daemon=True)
            reader.start()
            try:
                raw, _ = server.accept()
                with ctx.wrap_socket(raw, server_side=True) as conn:
                    fixture_h2_start(conn)
                    while True:
                        kind, _, sid, _ = recv_h2_frame(conn)
                        if kind == FRAME_HEADERS:
                            assert sid == 1, f"unexpected first stream: {sid}"
                            break
                    fixture_h2_status(conn, 1)
                    assert encoded.wait(6), "first HEADERS did not reach the encoding barrier"
                    conn.sendall(h2_frame(FRAME_PING, 0, 0, b"barrier!"))
                    conn.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 99, error)))
                    if not error:
                        conn.sendall(h2_frame(FRAME_DATA, 0, 1, b"k"))
                    # The write loop sees the PING ACK after the suspended
                    # header block. No newly opened stream may precede it.
                    was_admitted = False
                    saw_ack = False
                    needs_trailer = not error and not transport
                    saw_trailer = False
                    while not saw_ack or (needs_trailer and not saw_trailer):
                        kind, flags, sid, data = recv_h2_frame(conn)
                        if kind == FRAME_HEADERS and sid == 3:
                            assert transport, "uncommitted HEADERS appeared after GOAWAY"
                            assert not was_admitted, "already admitted HEADERS sent twice"
                            was_admitted = True
                            fixture_h2_status(conn, 3, b"admitted")
                        if kind == FRAME_PING and flags & FLAG_ACK:
                            saw_ack = True
                        if kind == FRAME_HEADERS and sid == 1:
                            assert flags == (FLAG_END_HEADERS | FLAG_END_STREAM), f"trailer flags: {flags}"
                            # The field was not in any committed block. Its name
                            # must be a literal, not an entry in the dynamic table.
                            assert data[0] == 0x40, f"HPACK trailer used uncommitted context: {data.hex()}"
                            saw_trailer = True
                    assert was_admitted == transport, "HEADERS submission before GOAWAY was lost"
                    if not error:
                        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"ept"))
                    proc.stdin.write("finish\n")
                    proc.stdin.flush()
                    raw2, _ = server.accept()
                    with ctx.wrap_socket(raw2, server_side=True) as conn2:
                        fixture_h2_start(conn2)
                        while True:
                            kind, _, sid, _ = recv_h2_frame(conn2)
                            if kind == FRAME_HEADERS:
                                assert sid == 1, f"first stream on fresh connection: {sid}"
                                fixture_h2_status(conn2, 1, b"next")
                                break
                        proc.wait(timeout=8)
                reader.join(timeout=3)
                assert proc.returncode == 0 and f"PASS {mode}\n" in output, (
                    f"consumer rc={proc.returncode}; stdout={output}; stderr={proc.stderr.read()}"
                )
                print(f"CONTROL {mode} error={error} PING_ACK=seen trailer={saw_trailer} new_connection=1", flush=True)
            except Exception as e:
                if proc.poll() is None:
                    proc.kill()
                proc.wait(timeout=3)
                reader.join(timeout=3)
                raise AssertionError(f"{e}; rc={proc.returncode}; stdout={output}; stderr={proc.stderr.read()}") from e


def run_h2_ws_close_frame_before_rst(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)

    srv_err: list[Exception] = []
    seen_headers: list[int] = []
    seen_rst: list[int] = []
    ws_data_before_rst = bytearray()
    ws_close_called = threading.Event()
    ws_rst_seen = threading.Event()

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            send_lock = threading.Lock()

            def safe_send(data: bytes) -> None:
                with send_lock:
                    conn.sendall(data)

            def release_window():
                if not ws_close_called.wait(timeout=5.0):
                    return
                try:
                    # Wait briefly so any premature CONTROL_PRIORITY RST would already be queued/sent,
                    # then grant connection window so FIFO Close DATA + MESSAGE_PRIORITY RST drain.
                    time.sleep(0.04)
                    safe_send(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 65536)))
                except OSError:
                    pass

            rel_thread = threading.Thread(target=release_window, daemon=True)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                # Per-stream window 131072 and SETTINGS_ENABLE_CONNECT_PROTOCOL = 1 (RFC 8441).
                safe_send(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HIHI", 0x4, 131072, 0x8, 1)))
                drain_bytes = 0
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        safe_send(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        safe_send(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        seen_headers.append(sid)
                        if sid == 3:
                            safe_send(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 3, hpack_encode([(":status", "200")])))
                            rel_thread.start()
                    elif ftype == FRAME_DATA:
                        if sid == 1:
                            drain_bytes += len(payload)
                            if flags & FLAG_END_STREAM:
                                assert drain_bytes == 65535, f"expected 65535 drain bytes, got {drain_bytes}"
                                safe_send(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, hpack_encode([(":status", "200")])))
                                safe_send(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"drained"))
                        elif sid == 3 and 3 not in seen_rst:
                            ws_data_before_rst.extend(payload)
                    elif ftype == FRAME_RST_STREAM:
                        seen_rst.append(sid)
                        if sid == 3:
                            ws_rst_seen.set()
                            break
            finally:
                ws_rst_seen.set()
                rel_thread.join(timeout=2)
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            ws_rst_seen.set()
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    proc = subprocess.Popen(
        [binary, "h2-ws-close-frame-before-rst", f"https://127.0.0.1:{port}", cert_path],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    out_lines: list[str] = []

    def read_stdout():
        assert proc.stdout is not None
        for line in proc.stdout:
            out_lines.append(line)
            if line.strip() == "WS_CLOSE_CALLED":
                ws_close_called.set()

    rt = threading.Thread(target=read_stdout, daemon=True)
    rt.start()
    try:
        assert ws_close_called.wait(timeout=8.0), f"consumer never printed WS_CLOSE_CALLED: {''.join(out_lines)}"
        ws_rst_seen.wait(timeout=6.0)
        assert proc.stdin is not None
        try:
            proc.stdin.write("done\n")
            proc.stdin.flush()
            proc.stdin.close()
        except OSError:
            pass
        proc.wait(timeout=10.0)
        rt.join(timeout=3.0)
        err = proc.stderr.read() if proc.stderr is not None else ""
        out = "".join(out_lines)
        if proc.returncode != 0 or "PASS h2-ws-close-frame-before-rst" not in out:
            raise AssertionError(f"consumer h2-ws-close-frame-before-rst failed (rc={proc.returncode}): {out} {err}")
    finally:
        ws_close_called.set()
        if proc.poll() is None:
            proc.kill()
        rt.join(timeout=2)
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert seen_headers == [1, 3], f"expected HEADERS [1, 3], got {seen_headers}"
    assert 3 in seen_rst, f"expected RST_STREAM(3), got {seen_rst}"
    raw = bytes(ws_data_before_rst)
    assert len(raw) >= 6, f"expected WebSocket Close frame DATA before RST_STREAM(3), got {raw!r}"
    fin = bool(raw[0] & 0x80)
    opcode = raw[0] & 0x0F
    masked = bool(raw[1] & 0x80)
    plen = raw[1] & 0x7F
    assert fin and opcode == 8 and masked, f"expected masked FIN Close frame, got b0=0x{raw[0]:02x} b1=0x{raw[1]:02x}"
    assert len(raw) >= 6 + plen, f"truncated Close frame DATA before RST_STREAM(3): {raw!r}"
    mask = raw[2:6]
    payload = bytes(raw[6 + i] ^ mask[i % 4] for i in range(plen))
    expected_payload = struct.pack("!H", 1000) + b"bye"
    assert payload == expected_payload, f"expected Close payload {expected_payload!r}, got {payload!r}"


def run_h2_client_half_close_concurrent(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(15.0)

    srv_err: list[Exception] = []
    race_count = [0]
    hold_sids: list[int] = []

    def worker(progress):
        ended_streams = set()
        try:
            raw_conn, _ = srv.accept()
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(10.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                # Strict MAX_CONCURRENT_STREAMS = 4 and generous flow control window.
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HIHI", 0x3, 4, 0x4, 1048576)))
                conn.sendall(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 10 * 1024 * 1024)))
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_DATA and flags & FLAG_END_STREAM:
                        assert sid not in ended_streams, f"duplicate END_STREAM for {sid}"
                        ended_streams.add(sid)
                        if len(ended_streams) % 3 == 0:
                            print(f"closed-{len(ended_streams) // 3 - 1}", file=progress, flush=True)
                    elif ftype == FRAME_HEADERS:
                        if not (flags & FLAG_END_STREAM):
                            # POST /race-* stream: reply IMMEDIATELY with END_STREAM while client
                            # write thread is concurrently closing its local half via DATA(END_STREAM).
                            race_count[0] += 1
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"early"))
                        else:
                            # Final 4 simultaneous /hold-* GET streams: hold until all 4 are active.
                            hold_sids.append(sid)
                            if len(hold_sids) == 4:
                                for hsid in hold_sids:
                                    conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, hsid, hpack_encode([(":status", "200")])))
                                    conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, hsid, b"held"))
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    read_fd, write_fd = os.pipe()
    with os.fdopen(read_fd) as progress_in, os.fdopen(write_fd, "w") as progress_out:
        t = threading.Thread(target=worker, args=(progress_out,), daemon=True)
        t.start()
        try:
            run_consumer(binary, ["h2-client-half-close-concurrent", f"https://127.0.0.1:{port}", cert_path],
                         timeout=25.0, stdin=progress_in)
        finally:
            t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert race_count[0] == 180, f"expected 180 race streams, got {race_count[0]}"
    assert len(hold_sids) == 4, f"expected 4 simultaneous hold streams, got {hold_sids}"


def run_h2_client_logger_throw_no_hole(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)

    srv_err: list[Exception] = []
    conns = [0]
    seen_headers: list[int] = []
    seen_rst: list[int] = []

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conns[0] += 1
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                # MAX_CONCURRENT_STREAMS = 1 so any leaked activeClientStreamNum fails stream 3 immediately.
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HI", 0x3, 1)))
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        seen_headers.append(sid)
                        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, f"ok-{sid}".encode("ascii")))
                    elif ftype == FRAME_RST_STREAM:
                        seen_rst.append(sid)
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, ["h2-client-logger-throw-no-hole", f"https://127.0.0.1:{port}", cert_path], timeout=15.0)
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert conns[0] == 1, f"expected 1 connection, got {conns[0]}"
    assert seen_headers == [3, 7], f"expected HEADERS only for [3, 7] (1 & 5 skipped), got {seen_headers}"
    assert not seen_rst, f"expected no wire RST_STREAM for never-opened streams 1 & 5, got {seen_rst}"


def run_h2_client_logger_double_throw(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)

    srv_err: list[Exception] = []
    conns = [0]
    seen_headers: list[int] = []
    seen_rst: list[int] = []

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conns[0] += 1
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HI", 0x3, 1)))
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        seen_headers.append(sid)
                        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, f"ok-{sid}".encode("ascii")))
                    elif ftype == FRAME_RST_STREAM:
                        seen_rst.append(sid)
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, ["h2-client-logger-double-throw", f"https://127.0.0.1:{port}", cert_path], timeout=15.0)
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert conns[0] == 1, f"expected 1 connection, got {conns[0]}"
    assert seen_headers == [3, 7], f"expected HEADERS only for [3, 7] (1 & 5 skipped despite purge throw), got {seen_headers}"
    assert not seen_rst, f"expected no wire RST_STREAM for never-opened streams 1 & 5, got {seen_rst}"


def run_h2_client_goaway_boundary(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)

    # Server A: tests GOAWAY(NO_ERROR, lastStreamId=99 > lastStreamId.load()=1).
    srv_high = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv_high.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv_high.bind(("127.0.0.1", 0))
    port_high = srv_high.getsockname()[1]
    srv_high.listen(4)
    srv_high.settimeout(10.0)

    # Server B: tests GOAWAY(NO_ERROR, lastStreamId=3) refusing out-of-bound Stream 5
    # while allowing in-bound Stream 3 to complete and routing new requests to Conn 2.
    srv_low = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv_low.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv_low.bind(("127.0.0.1", 0))
    port_low = srv_low.getsockname()[1]
    srv_low.listen(4)
    srv_low.settimeout(10.0)

    errs: list[Exception] = []
    high_conn1_sids: list[int] = []
    high_conn2_sids: list[int] = []
    low_conn1_sids: list[int] = []
    low_conn2_sids: list[int] = []
    high_conn2_done = threading.Event()

    def serve_high():
        def handle_conn1(raw_conn):
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0))
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        high_conn1_sids.append(sid)
                        if sid == 1:
                            # Send NO_ERROR GOAWAY with lastStreamId=99 (> current 1) while stream 1 is open.
                            conn.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 99, 0)))
                            # Wait for conn2 to serve the new request before completing stream 1 on conn1.
                            assert high_conn2_done.wait(timeout=4.0), "conn2 was not opened after high-watermark GOAWAY"
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"conn1-high-ok"))
                        else:
                            raise AssertionError(f"conn1 received unexpected new stream {sid} after GOAWAY")
            except Exception as e:
                errs.append(e)
            finally:
                conn.close()

        def handle_conn2(raw_conn):
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0))
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        high_conn2_sids.append(sid)
                        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"conn2-high-ok"))
                        high_conn2_done.set()
                        return
            except Exception as e:
                errs.append(e)
            finally:
                conn.close()

        try:
            r1, _ = srv_high.accept()
            t1 = threading.Thread(target=handle_conn1, args=(r1,), daemon=True)
            t1.start()
            r2, _ = srv_high.accept()
            t2 = threading.Thread(target=handle_conn2, args=(r2,), daemon=True)
            t2.start()
            t1.join(timeout=8)
            t2.join(timeout=8)
        except Exception as e:
            errs.append(e)
        finally:
            srv_high.close()

    def serve_low():
        def handle_conn1(raw_conn):
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HI", 0x4, 131072)))
                drain_bytes = 0
                sent_goaway = False
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_DATA and sid == 1:
                        drain_bytes += len(payload)
                        if flags & FLAG_END_STREAM:
                            assert drain_bytes == 65535
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"drained"))
                    elif ftype == FRAME_HEADERS:
                        low_conn1_sids.append(sid)
                        if sid == 5 and not sent_goaway:
                            sent_goaway = True
                            # Accept in-bound stream 3, refuse out-of-bound stream 5, NO WINDOW_UPDATE!
                            conn.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 3, 0)))
                            time.sleep(0.08)
                            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 3, hpack_encode([(":status", "200")])))
                            conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 3, b"inbound-3-ok"))
            except Exception as e:
                errs.append(e)
            finally:
                conn.close()

        def handle_conn2(raw_conn):
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(6.0)
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0))
                while True:
                    try:
                        ftype, flags, sid, payload = recv_h2_frame(conn)
                    except (EOFError, OSError, ssl.SSLError, socket.timeout):
                        break
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                    elif ftype == FRAME_HEADERS:
                        low_conn2_sids.append(sid)
                        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"conn2-low-ok"))
                        return
            except Exception as e:
                errs.append(e)
            finally:
                conn.close()

        try:
            r1, _ = srv_low.accept()
            t1 = threading.Thread(target=handle_conn1, args=(r1,), daemon=True)
            t1.start()
            r2, _ = srv_low.accept()
            t2 = threading.Thread(target=handle_conn2, args=(r2,), daemon=True)
            t2.start()
            t1.join(timeout=8)
            t2.join(timeout=8)
        except Exception as e:
            errs.append(e)
        finally:
            srv_low.close()

    th = threading.Thread(target=serve_high, daemon=True)
    tl = threading.Thread(target=serve_low, daemon=True)
    th.start()
    tl.start()
    try:
        run_consumer(
            binary,
            [
                "h2-client-goaway-boundary",
                f"https://127.0.0.1:{port_high}",
                f"https://127.0.0.1:{port_low}",
                cert_path,
            ],
            timeout=20.0,
        )
    finally:
        th.join(timeout=5)
        tl.join(timeout=5)
    if errs:
        raise errs[0]
    assert high_conn1_sids == [1], f"high-GOAWAY conn1 should only open [1], got {high_conn1_sids}"
    assert high_conn2_sids == [1], f"high-GOAWAY conn2 should open [1], got {high_conn2_sids}"
    assert low_conn1_sids == [1, 3, 5], f"low-GOAWAY conn1 expected [1, 3, 5], got {low_conn1_sids}"
    assert low_conn2_sids == [1], f"low-GOAWAY conn2 should open [1], got {low_conn2_sids}"


def run_h2_client_goaway_idle_no_open(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(8.0)

    errs: list[Exception] = []
    conn1_headers: list[int] = []
    conn2_headers: list[int] = []
    conn1_data_s3 = [0]
    idle5_queued = threading.Event()
    stop_accept = threading.Event()

    def handle_conn1(raw_conn):
        conn = ctx.wrap_socket(raw_conn, server_side=True)
        conn.settimeout(6.0)
        send_lock = threading.Lock()

        def safe_send(data: bytes) -> None:
            with send_lock:
                conn.sendall(data)

        def goaway_trigger():
            if not idle5_queued.wait(timeout=5.0):
                return
            try:
                # High-watermark GOAWAY(lastStreamId=99, NO_ERROR) while Stream 5 is registered/Idle
                # and Stream 3 is already Open with DATA(3) parked on zero connection window.
                safe_send(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 99, 0)))
                time.sleep(0.08)
                # Unblock connection window so write thread finishes DATA(3) and processes FieldsFrame(5).
                safe_send(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 65536)))
            except OSError:
                pass

        trigger_thread = threading.Thread(target=goaway_trigger, daemon=True)
        try:
            assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
            safe_send(h2_frame(FRAME_SETTINGS, 0, 0, struct.pack("!HI", 0x4, 131072)))
            drain_bytes = 0
            trigger_started = False
            while True:
                try:
                    ftype, flags, sid, payload = recv_h2_frame(conn)
                except (EOFError, OSError, ssl.SSLError, socket.timeout):
                    break
                if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    safe_send(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                    safe_send(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                elif ftype == FRAME_HEADERS:
                    conn1_headers.append(sid)
                    if sid == 3:
                        # Early response HEADERS without END_STREAM keeps Stream 3 Open while DATA(3) parks.
                        safe_send(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 3, hpack_encode([(":status", "200")])))
                        if not trigger_started:
                            trigger_started = True
                            trigger_thread.start()
                    elif sid == 5:
                        # Unexpected first wire open after GOAWAY: reply quickly so test fails fast.
                        safe_send(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 5, hpack_encode([(":status", "200")])))
                        safe_send(h2_frame(FRAME_DATA, FLAG_END_STREAM, 5, b"unexpected-idle-5-opened"))
                elif ftype == FRAME_DATA:
                    if sid == 1:
                        drain_bytes += len(payload)
                        if flags & FLAG_END_STREAM:
                            assert drain_bytes == 65535, f"expected 65535 drain bytes, got {drain_bytes}"
                            safe_send(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, hpack_encode([(":status", "200")])))
                            safe_send(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"drained"))
                    elif sid == 3:
                        conn1_data_s3[0] += len(payload)
                        if flags & FLAG_END_STREAM:
                            safe_send(h2_frame(FRAME_DATA, FLAG_END_STREAM, 3, b"inbound-3-body-ok"))
        except Exception as e:
            errs.append(e)
        finally:
            trigger_thread.join(timeout=2)
            conn.close()

    def handle_conn2(raw_conn):
        conn = ctx.wrap_socket(raw_conn, server_side=True)
        conn.settimeout(6.0)
        try:
            assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
            conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0))
            while True:
                try:
                    ftype, flags, sid, payload = recv_h2_frame(conn)
                except (EOFError, OSError, ssl.SSLError, socket.timeout):
                    break
                if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                elif ftype == FRAME_HEADERS:
                    conn2_headers.append(sid)
                    conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                    conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"conn2-idle-ok"))
                    return
        except Exception as e:
            errs.append(e)
        finally:
            conn.close()

    def accept_worker():
        threads: list[threading.Thread] = []
        try:
            r1, _ = srv.accept()
            t1 = threading.Thread(target=handle_conn1, args=(r1,), daemon=True)
            t1.start()
            threads.append(t1)
            srv.settimeout(0.5)
            deadline = time.monotonic() + 8.0
            while not stop_accept.is_set() and time.monotonic() < deadline:
                try:
                    r2, _ = srv.accept()
                except socket.timeout:
                    continue
                t2 = threading.Thread(target=handle_conn2, args=(r2,), daemon=True)
                t2.start()
                threads.append(t2)
                break
            for th in threads:
                th.join(timeout=6)
        except Exception as e:
            errs.append(e)
        finally:
            srv.close()

    ta = threading.Thread(target=accept_worker, daemon=True)
    ta.start()
    proc = subprocess.Popen(
        [binary, "h2-client-goaway-idle-no-open", f"https://127.0.0.1:{port}", cert_path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    out_lines: list[str] = []
    try:
        assert proc.stdout is not None
        for line in proc.stdout:
            out_lines.append(line)
            if line.strip() == "IDLE5_QUEUED":
                idle5_queued.set()
        _, err = proc.communicate(timeout=15)
        stop_accept.set()
        out = "".join(out_lines)
        if proc.returncode != 0 or "PASS h2-client-goaway-idle-no-open" not in out:
            raise AssertionError(f"consumer h2-client-goaway-idle-no-open failed (rc={proc.returncode}): {out} {err}")
    finally:
        idle5_queued.set()
        stop_accept.set()
        if proc.poll() is None:
            proc.kill()
        ta.join(timeout=5)
    if errs:
        raise errs[0]
    assert conn1_headers == [1, 3], f"conn1 must not open Idle stream 5 after GOAWAY; got HEADERS {conn1_headers}"
    assert conn1_data_s3[0] == 16384, f"expected 16384B DATA on in-bound stream 3 after GOAWAY, got {conn1_data_s3[0]}"
    assert conn2_headers == [1], f"conn2 expected HEADERS [1], got {conn2_headers}"


def run_h2_client_goaway_throwing_level_logger(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(8.0)

    errs: list[Exception] = []
    conn1_headers: list[int] = []
    conn2_headers: list[int] = []
    stop_accept = threading.Event()

    def handle_conn1(raw_conn):
        conn = ctx.wrap_socket(raw_conn, server_side=True)
        conn.settimeout(6.0)
        try:
            assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
            conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0))
            sent_goaway = False
            while True:
                try:
                    ftype, flags, sid, payload = recv_h2_frame(conn)
                except (EOFError, OSError, ssl.SSLError, socket.timeout):
                    break
                if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                elif ftype == FRAME_HEADERS:
                    conn1_headers.append(sid)
                    if sid == 3 and not sent_goaway:
                        sent_goaway = True
                        # Refuse out-of-bound Stream 3 while keeping in-bound Stream 1 alive.
                        conn.sendall(h2_frame(FRAME_GOAWAY, 0, 0, struct.pack("!II", 1, 0)))
                        time.sleep(0.10)
                        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, hpack_encode([(":status", "200")])))
                        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, 1, b"inbound-1-level-ok"))
        except Exception as e:
            errs.append(e)
        finally:
            conn.close()

    def handle_conn2(raw_conn):
        conn = ctx.wrap_socket(raw_conn, server_side=True)
        conn.settimeout(6.0)
        try:
            assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
            conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0))
            while True:
                try:
                    ftype, flags, sid, payload = recv_h2_frame(conn)
                except (EOFError, OSError, ssl.SSLError, socket.timeout):
                    break
                if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                elif ftype == FRAME_PING and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_PING, FLAG_ACK, 0, payload))
                elif ftype == FRAME_HEADERS:
                    conn2_headers.append(sid)
                    conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                    conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, b"conn2-level-ok"))
                    return
        except Exception as e:
            errs.append(e)
        finally:
            conn.close()

    def accept_worker():
        threads: list[threading.Thread] = []
        try:
            r1, _ = srv.accept()
            t1 = threading.Thread(target=handle_conn1, args=(r1,), daemon=True)
            t1.start()
            threads.append(t1)
            srv.settimeout(0.5)
            deadline = time.monotonic() + 8.0
            while not stop_accept.is_set() and time.monotonic() < deadline:
                try:
                    r2, _ = srv.accept()
                except socket.timeout:
                    continue
                t2 = threading.Thread(target=handle_conn2, args=(r2,), daemon=True)
                t2.start()
                threads.append(t2)
                break
            for th in threads:
                th.join(timeout=6)
        except Exception as e:
            errs.append(e)
        finally:
            srv.close()

    ta = threading.Thread(target=accept_worker, daemon=True)
    ta.start()
    try:
        run_consumer(
            binary,
            ["h2-client-goaway-throwing-level-logger", f"https://127.0.0.1:{port}", cert_path],
            timeout=15.0,
        )
    finally:
        stop_accept.set()
        ta.join(timeout=5)
    if errs:
        raise errs[0]
    assert conn1_headers == [1, 3], f"conn1 expected HEADERS [1, 3], got {conn1_headers}"
    assert conn2_headers == [1], f"conn2 expected HEADERS [1], got {conn2_headers}"


def run_h2_reconnect(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)

    first_closed = threading.Event()
    conns = [0]
    srv_err: list[Exception] = []

    def serve_one(resp_body: bytes, send_unsolicited_ack: bool):
        raw_conn, _ = srv.accept()
        conns[0] += 1
        conn = ctx.wrap_socket(raw_conn, server_side=True)
        conn.settimeout(5.0)
        try:
            assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
            conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0))
            while True:
                ftype, flags, sid, payload = recv_h2_frame(conn)
                if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                elif ftype == FRAME_HEADERS and (flags & FLAG_END_STREAM):
                    conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                    conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, resp_body))
                    if send_unsolicited_ack:
                        # Extra unsolicited SETTINGS ACK exercises non-blocking ACK dequeue (#09)
                        # and causes receive loop to close the engine cleanly before connection close.
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    return
        finally:
            conn.close()

    def worker():
        try:
            serve_one(b"first", send_unsolicited_ack=True)
            first_closed.set()
            serve_one(b"second", send_unsolicited_ack=False)
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    proc = subprocess.Popen(
        [binary, "h2-client-reconnect", f"https://127.0.0.1:{port}", cert_path],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )
    try:
        got_first = False
        while True:
            line = proc.stdout.readline()
            if not line:
                break
            if line.strip() == "FIRST":
                got_first = True
                break
        assert got_first, "did not receive FIRST from h2-client-reconnect"
        assert first_closed.wait(timeout=5.0), "first connection did not close"
        # Give client receive loop a brief moment to observe EOF and close engine
        time.sleep(0.1)
        proc.stdin.write("retry\n")
        proc.stdin.flush()
        out, err = proc.communicate(timeout=10)
        if proc.returncode != 0 or "PASS h2-client-reconnect" not in out:
            raise AssertionError(f"h2-client-reconnect failed (rc={proc.returncode}): {out} {err}")
    finally:
        if proc.poll() is None:
            proc.kill()
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert conns[0] == 2, f"expected 2 H2 connections, got {conns[0]}"


def run_h2_reuse_control(binary: str, cert_path: str, key_path: str) -> None:
    ctx = make_h2_server_ctx(cert_path, key_path)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    port = srv.getsockname()[1]
    srv.listen(4)
    srv.settimeout(10.0)
    conns = [0]
    srv_err: list[Exception] = []

    def worker():
        try:
            raw_conn, _ = srv.accept()
            conns[0] += 1
            conn = ctx.wrap_socket(raw_conn, server_side=True)
            conn.settimeout(5.0)
            bodies = [b"first", b"second"]
            idx = 0
            try:
                assert recv_exact(conn, len(H2_PREFACE)) == H2_PREFACE
                conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0))
                while idx < 2:
                    ftype, flags, sid, payload = recv_h2_frame(conn)
                    if ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                        conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                    elif ftype == FRAME_HEADERS and (flags & FLAG_END_STREAM):
                        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, sid, hpack_encode([(":status", "200")])))
                        conn.sendall(h2_frame(FRAME_DATA, FLAG_END_STREAM, sid, bodies[idx]))
                        idx += 1
            finally:
                conn.close()
        except Exception as e:
            srv_err.append(e)
        finally:
            srv.close()

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    try:
        run_consumer(binary, ["h2-client-reuse-control", f"https://127.0.0.1:{port}", cert_path])
    finally:
        t.join(timeout=5)
    if srv_err:
        raise srv_err[0]
    assert conns[0] == 1, f"expected 1 reused connection, got {conns[0]}"


def h2_connect_stdx_server(port: int, cert_path: str, initial_settings: bytes = b"") -> ssl.SSLSocket:
    ctx = make_h2_client_ctx(cert_path)
    raw = socket.create_connection(("127.0.0.1", port), timeout=5.0)
    conn = ctx.wrap_socket(raw, server_hostname="127.0.0.1")
    conn.settimeout(5.0)
    assert conn.selected_alpn_protocol() == "h2", "ALPN did not negotiate h2"
    conn.sendall(H2_PREFACE)
    conn.sendall(h2_frame(FRAME_SETTINGS, 0, 0, initial_settings))
    # Drain server initial SETTINGS and ACK
    got_server_settings = False
    got_ack = False
    deadline = time.monotonic() + 5.0
    while not (got_server_settings and got_ack) and time.monotonic() < deadline:
        ftype, flags, sid, payload = recv_h2_frame(conn)
        if ftype == FRAME_SETTINGS:
            if flags & FLAG_ACK:
                got_ack = True
            else:
                got_server_settings = True
                conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
    assert got_server_settings and got_ack, "H2 handshake did not complete"
    return conn


def test_h2_header_sync(port: int, cert_path: str) -> None:
    conn = h2_connect_stdx_server(port, cert_path)
    try:
        # Stream 1: malformed pseudo-headers (missing :method), NOT END_STREAM,
        # followed immediately by a trailing HEADERS frame (END_STREAM) so the
        # connection read thread enters readTrailers -> headerSyncCounter.waitUntilZero().
        bad_head = hpack_encode([
            (":scheme", "https"),
            (":path", "/plain"),
            (":authority", f"127.0.0.1:{port}"),
        ])
        trailer = hpack_encode([("x-check", "1")])
        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS, 1, bad_head))
        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, trailer))

        # Stream 3: valid request on the same connection; must NOT wedge.
        good_head = hpack_encode([
            (":method", "GET"),
            (":scheme", "https"),
            (":path", "/plain"),
            (":authority", f"127.0.0.1:{port}"),
        ])
        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 3, good_head))

        got_rst_1 = False
        s3_body = bytearray()
        s3_done = False
        deadline = time.monotonic() + 5.0
        while not s3_done and time.monotonic() < deadline:
            ftype, flags, sid, payload = recv_h2_frame(conn)
            if ftype == FRAME_RST_STREAM and sid == 1:
                got_rst_1 = True
            elif ftype == FRAME_DATA and sid == 3:
                s3_body.extend(payload)
                if flags & FLAG_END_STREAM:
                    s3_done = True
            elif ftype == FRAME_HEADERS and sid == 3 and (flags & FLAG_END_STREAM):
                s3_done = True
            elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
        assert s3_done and bytes(s3_body) == b"ok", f"stream 3 failed: done={s3_done} body={s3_body!r} rst1={got_rst_1}"
        assert got_rst_1, "expected RST_STREAM for malformed stream 1"
    finally:
        conn.close()


def test_h2_priority_urgency(port: int, cert_path: str) -> None:
    conn = h2_connect_stdx_server(port, cert_path)
    try:
        cases = [(1, "u=99"), (3, "u=-5"), (5, "u=0"), (7, "u=7")]
        for sid, prio in cases:
            hdrs = hpack_encode([
                (":method", "GET"),
                (":scheme", "https"),
                (":path", "/plain"),
                (":authority", f"127.0.0.1:{port}"),
                ("priority", prio),
            ])
            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, sid, hdrs))
        bodies = {sid: bytearray() for sid, _ in cases}
        done = set()
        deadline = time.monotonic() + 5.0
        while len(done) < len(cases) and time.monotonic() < deadline:
            ftype, flags, sid, payload = recv_h2_frame(conn)
            if ftype == FRAME_DATA and sid in bodies:
                bodies[sid].extend(payload)
                if flags & FLAG_END_STREAM:
                    done.add(sid)
            elif ftype == FRAME_HEADERS and sid in bodies and (flags & FLAG_END_STREAM):
                done.add(sid)
            elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
        for sid, prio in cases:
            assert sid in done and bytes(bodies[sid]) == b"ok", f"priority {prio} failed: done={sid in done} body={bodies[sid]!r}"
    finally:
        conn.close()


def test_h2_conn_window(port: int, cert_path: str) -> None:
    # Raise per-stream initial window to 131072 while keeping connection window at RFC default 65535.
    conn = h2_connect_stdx_server(port, cert_path, struct.pack("!HI", 0x4, 131072))
    try:
        def req_headers(path: str) -> bytes:
            return hpack_encode([
                (":method", "GET"),
                (":scheme", "https"),
                (":path", path),
                (":authority", f"127.0.0.1:{port}"),
            ])

        # Step 1: Stream 1 consumes the entire 65535-byte connection window deterministically.
        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, req_headers("/bulk")))

        data = {1: bytearray(), 3: bytearray(), 5: bytearray()}
        headers_seen = set()
        done = set()
        sent_stream3 = False
        sent_stream5 = False
        sent_conn_wu = False

        deadline = time.monotonic() + 8.0
        while not ({1, 3, 5}.issubset(done)) and time.monotonic() < deadline:
            if (1 in done) and not sent_stream3:
                # Connection send window is now deterministically 0.
                # Stream 3 (/bulk) will send HEADERS and queue its DATA frames behind the 0 window.
                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 3, req_headers("/bulk")))
                sent_stream3 = True
            if sent_stream3 and (3 in headers_seen) and not sent_stream5:
                # Stream 5 (/plain) HEADERS must bypass stream 3's flow-control blocked DATA.
                conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 5, req_headers("/plain")))
                sent_stream5 = True
            if sent_stream5 and (5 in headers_seen) and not sent_conn_wu:
                # Release connection window for stream 3 (65535) + stream 5 (2).
                conn.sendall(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 65535 + 1024)))
                sent_conn_wu = True

            ftype, flags, sid, payload = recv_h2_frame(conn)
            if ftype == FRAME_HEADERS and sid in data:
                headers_seen.add(sid)
                if flags & FLAG_END_STREAM:
                    done.add(sid)
            elif ftype == FRAME_DATA and sid in data:
                data[sid].extend(payload)
                if flags & FLAG_END_STREAM:
                    done.add(sid)
            elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            elif ftype == FRAME_RST_STREAM:
                raise AssertionError(f"unexpected RST_STREAM on stream {sid}")

        assert sent_stream3 and sent_stream5, f"did not reach blocked phase (done={done}, hdrs={headers_seen})"
        assert 5 in headers_seen, "stream 5 HEADERS was blocked by zero connection window"
        assert sent_conn_wu, "did not reach WINDOW_UPDATE phase"
        assert len(data[1]) == 65535 and data[1] == b"a" * 65535, f"stream 1 bad len {len(data[1])}"
        assert len(data[3]) == 65535 and data[3] == b"a" * 65535, f"stream 3 bad len {len(data[3])}"
        assert bytes(data[5]) == b"ok", f"stream 5 bad body {data[5]!r}"
    finally:
        conn.close()


def test_h2_cancel_cleanup_inbound(stdx_h2: StdxServer, cert_path: str) -> None:
    # Use 32768-byte max frame size (> 16384 ArrayPool bucket) and 20 MiB per-stream window,
    # keeping connection window at RFC default 65535 so /bulk-16m DATA frames stay in toWriteFrames.
    init_settings = struct.pack("!HIHI", 0x4, 20 * 1024 * 1024, 0x5, 32768)
    conn = h2_connect_stdx_server(stdx_h2.port, cert_path, init_settings)
    try:
        def req_headers(path: str) -> bytes:
            return hpack_encode([
                (":method", "GET"),
                (":scheme", "https"),
                (":path", path),
                (":authority", f"127.0.0.1:{stdx_h2.port}"),
            ])

        base_mem = stdx_h2.query_mem()

        # Step 1: Stream 1 consumes the entire 65535-byte connection window.
        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, req_headers("/bulk")))
        s1_len = 0
        s1_done = False
        deadline = time.monotonic() + 5.0
        while not s1_done and time.monotonic() < deadline:
            ftype, flags, sid, payload = recv_h2_frame(conn)
            if ftype == FRAME_DATA and sid == 1:
                s1_len += len(payload)
                if flags & FLAG_END_STREAM:
                    s1_done = True
            elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
        assert s1_done and s1_len == 65535, f"stream 1 did not drain conn window: done={s1_done} len={s1_len}"

        # Step 2: Stream 3 (/bulk-16m) queues 16 MiB of DATA behind zero connection window,
        # and active Stream 5 (/plain) also queues its DATA behind zero window.
        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 3, req_headers("/bulk-16m")))
        conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 5, req_headers("/plain")))
        headers_seen: set[int] = set()
        deadline = time.monotonic() + 5.0
        while not {3, 5}.issubset(headers_seen) and time.monotonic() < deadline:
            ftype, flags, sid, payload = recv_h2_frame(conn)
            if ftype == FRAME_HEADERS and sid in (3, 5):
                headers_seen.add(sid)
            elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            elif ftype == FRAME_DATA:
                raise AssertionError(f"unexpected DATA on stream {sid} with zero conn window")
        assert {3, 5}.issubset(headers_seen), f"missing headers: {headers_seen}"

        # Positive control: confirm 16 MiB is actually pinned in toWriteFrames before cancel.
        peak_mem = base_mem
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            peak_mem = stdx_h2.query_mem()
            if peak_mem - base_mem >= 12 * 1024 * 1024:
                break
            time.sleep(0.05)
        assert peak_mem - base_mem >= 12 * 1024 * 1024, (
            f"positive control failed: 16 MiB not observed pinned (base={base_mem}, peak={peak_mem})"
        )

        # Step 3: Cancel Stream 3 via inbound RST_STREAM; do NOT send WINDOW_UPDATE or new streams.
        conn.sendall(h2_frame(FRAME_RST_STREAM, 0, 3, struct.pack("!I", 0x8)))

        after_mem = peak_mem
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            after_mem = stdx_h2.query_mem()
            if peak_mem - after_mem >= 10 * 1024 * 1024:
                break
            time.sleep(0.05)
        assert peak_mem - after_mem >= 10 * 1024 * 1024, (
            f"inbound cancel did not release queued DATA (base={base_mem}, peak={peak_mem}, after={after_mem})"
        )

        # Step 4: Now open connection window slightly; active Stream 5 must complete cleanly
        # and zero DATA may be emitted for cancelled Stream 3.
        conn.sendall(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 1024)))
        s5_body = bytearray()
        s5_done = False
        deadline = time.monotonic() + 5.0
        while not s5_done and time.monotonic() < deadline:
            ftype, flags, sid, payload = recv_h2_frame(conn)
            if ftype == FRAME_DATA and sid == 3:
                raise AssertionError("received DATA for cancelled stream 3")
            elif ftype == FRAME_DATA and sid == 5:
                s5_body.extend(payload)
                if flags & FLAG_END_STREAM:
                    s5_done = True
            elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
        assert s5_done and bytes(s5_body) == b"ok", f"active stream 5 failed: done={s5_done} body={s5_body!r}"
    finally:
        conn.close()


def test_h2_cancel_cleanup_outbound(binary: str, cert_path: str, key_path: str) -> None:
    # Dedicated H2 server with short writeTimeout (1200ms) so server emits outbound RST_STREAM
    # when Stream 3 stays blocked on zero connection window.
    with StdxServer(binary, "server-h2-timeout", [cert_path, key_path]) as srv:
        init_settings = struct.pack("!HIHI", 0x4, 20 * 1024 * 1024, 0x5, 32768)
        conn = h2_connect_stdx_server(srv.port, cert_path, init_settings)
        try:
            def req_headers(path: str) -> bytes:
                return hpack_encode([
                    (":method", "GET"),
                    (":scheme", "https"),
                    (":path", path),
                    (":authority", f"127.0.0.1:{srv.port}"),
                ])

            base_mem = srv.query_mem()

            # Step 1: Drain 65535-byte connection window with Stream 1.
            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, req_headers("/bulk")))
            s1_len = 0
            s1_done = False
            deadline = time.monotonic() + 5.0
            while not s1_done and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn)
                if ftype == FRAME_DATA and sid == 1:
                    s1_len += len(payload)
                    if flags & FLAG_END_STREAM:
                        s1_done = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert s1_done and s1_len == 65535, f"stream 1 did not drain conn window: done={s1_done} len={s1_len}"

            # Step 2: Queue 16 MiB on Stream 3 behind zero connection window.
            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 3, req_headers("/bulk-16m")))
            got_h3 = False
            deadline = time.monotonic() + 5.0
            while not got_h3 and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn)
                if ftype == FRAME_HEADERS and sid == 3:
                    got_h3 = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert got_h3, "did not receive HEADERS for stream 3"

            peak_mem = base_mem
            deadline = time.monotonic() + 1.0
            while time.monotonic() < deadline:
                peak_mem = srv.query_mem()
                if peak_mem - base_mem >= 12 * 1024 * 1024:
                    break
                time.sleep(0.03)
            assert peak_mem - base_mem >= 12 * 1024 * 1024, (
                f"positive control failed: 16 MiB not observed pinned (base={base_mem}, peak={peak_mem})"
            )

            # Step 3: Wait for server's local writeTimeout outbound RST_STREAM(3); send NO WINDOW_UPDATE or new streams.
            got_rst3 = False
            deadline = time.monotonic() + 5.0
            while not got_rst3 and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn)
                if ftype == FRAME_RST_STREAM and sid == 3:
                    got_rst3 = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert got_rst3, "did not receive outbound writeTimeout RST_STREAM for stream 3"

            after_mem = peak_mem
            deadline = time.monotonic() + 3.0
            while time.monotonic() < deadline:
                after_mem = srv.query_mem()
                if peak_mem - after_mem >= 10 * 1024 * 1024:
                    break
                time.sleep(0.05)
            assert peak_mem - after_mem >= 10 * 1024 * 1024, (
                f"outbound RST_STREAM did not release queued DATA (base={base_mem}, peak={peak_mem}, after={after_mem})"
            )

            # Step 4: Verify subsequent active Stream 5 succeeds cleanly on the same connection.
            conn.sendall(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 1024)))
            conn.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 5, req_headers("/plain")))
            s5_body = bytearray()
            s5_done = False
            deadline = time.monotonic() + 5.0
            while not s5_done and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn)
                if ftype == FRAME_DATA and sid == 3:
                    raise AssertionError("received DATA for timed-out stream 3")
                elif ftype == FRAME_DATA and sid == 5:
                    s5_body.extend(payload)
                    if flags & FLAG_END_STREAM:
                        s5_done = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert s5_done and bytes(s5_body) == b"ok", f"stream 5 failed after outbound RST: done={s5_done} body={s5_body!r}"
        finally:
            conn.close()


def test_h2_pool_single_ownership(binary: str, cert_path: str, key_path: str) -> None:
    # Server uses a custom DEBUG ServerBuilder.logger that throws once right after writing
    # a pooled 4096-byte DATA frame (in the 4096B ArrayPool bucket <= 16384B).
    with StdxServer(binary, "server-h2-throw-logger", [cert_path, key_path]) as srv:
        def req_headers(path: str) -> bytes:
            return hpack_encode([
                (":method", "GET"),
                (":scheme", "https"),
                (":path", path),
                (":authority", f"127.0.0.1:{srv.port}"),
            ])

        # Connection 1: write one pooled 4096B DATA frame -> custom logger throws once ->
        # writeFrames exits and runs exit cleanup over toWriteFrames.
        conn1 = h2_connect_stdx_server(srv.port, cert_path)
        try:
            conn1.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, req_headers("/pool-4k-a")))
            s1_body = bytearray()
            s1_done = False
            deadline = time.monotonic() + 5.0
            while not s1_done and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn1)
                if ftype == FRAME_DATA and sid == 1:
                    s1_body.extend(payload)
                    if flags & FLAG_END_STREAM:
                        s1_done = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn1.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert s1_done and bytes(s1_body) == b"A" * 4096, f"conn1 /pool-4k-a failed: done={s1_done} len={len(s1_body)}"
            # The writer logs after the bytes become visible to the peer. Keep the
            # transport open until the injected callback actually runs.
            deadline = time.monotonic() + 1.5
            fired = srv.query_fired()
            while fired == 0 and time.monotonic() < deadline:
                time.sleep(0.01)
                fired = srv.query_fired()
            assert fired == 1, f"positive control failed: expected ThrowOnceDataLogger fired=1, got {fired}"
        finally:
            conn1.close()

        # Connection 2 (shares server.arrayPool): drain connection window to 0 with /bulk
        # (uses 16384B bucket only, leaving array_4096 untouched), then queue two concurrent
        # 4096B DATA frames (/pool-4k-x and /pool-4k-y) behind zero connection window.
        # If conn1 double-returned its 4096B ArrayWrapper into array_4096, stream 3 and
        # stream 5 alias the same buffer and stream 5 overwrites stream 3's 'X' payload with 'Y'.
        init_settings = struct.pack("!HI", 0x4, 131072)
        conn2 = h2_connect_stdx_server(srv.port, cert_path, init_settings)
        try:
            conn2.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, req_headers("/bulk")))
            b_len = 0
            b_done = False
            deadline = time.monotonic() + 5.0
            while not b_done and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_DATA and sid == 1:
                    b_len += len(payload)
                    if flags & FLAG_END_STREAM:
                        b_done = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert b_done and b_len == 65535, f"conn2 /bulk drain failed: done={b_done} len={b_len}"

            # Queue stream 3 (/pool-4k-x) and wait until HEADERS(3) is sent and DATA(3) is queued.
            conn2.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 3, req_headers("/pool-4k-x")))
            got_h3 = False
            deadline = time.monotonic() + 5.0
            while not got_h3 and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_HEADERS and sid == 3:
                    got_h3 = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                elif ftype == FRAME_DATA:
                    raise AssertionError(f"unexpected DATA on stream {sid} with zero conn window")
            assert got_h3, "missing HEADERS for stream 3"
            time.sleep(0.08)

            # Queue stream 5 (/pool-4k-y) while stream 3's 4096B DataFrame is still held in toWriteFrames.
            conn2.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 5, req_headers("/pool-4k-y")))
            got_h5 = False
            deadline = time.monotonic() + 5.0
            while not got_h5 and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_HEADERS and sid == 5:
                    got_h5 = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
                elif ftype == FRAME_DATA:
                    raise AssertionError(f"unexpected DATA on stream {sid} with zero conn window")
            assert got_h5, "missing HEADERS for stream 5"
            time.sleep(0.08)

            # Release connection window so both streams flush their queued 4096B DATA frames.
            conn2.sendall(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 16384)))
            bodies = {3: bytearray(), 5: bytearray()}
            done: set[int] = set()
            deadline = time.monotonic() + 5.0
            while not {3, 5}.issubset(done) and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_DATA and sid in bodies:
                    bodies[sid].extend(payload)
                    if flags & FLAG_END_STREAM:
                        done.add(sid)
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert {3, 5}.issubset(done), f"did not receive both streams: done={done}"
            assert bytes(bodies[3]) == b"X" * 4096, (
                f"stream 3 pooled 4096B payload corrupted (double-returned ArrayWrapper): "
                f"first16={bytes(bodies[3][:16])!r} len={len(bodies[3])}"
            )
            assert bytes(bodies[5]) == b"Y" * 4096, (
                f"stream 5 pooled 4096B payload mismatch: first16={bytes(bodies[5][:16])!r} len={len(bodies[5])}"
            )
        finally:
            conn2.close()


def test_h2_pool_close_and_enqueue_fail(binary: str, cert_path: str, key_path: str) -> None:
    # Fresh server with PauseOnPingWriteLogger: pauses the write thread on Ping ACK so a
    # pooled 16384B DataFrame ('Q'*16384) sits strictly inside responseQueue (not yet popped
    # into toWriteFrames) when connection shutdown closes responseQueue.
    with StdxServer(binary, "server-h2-pause-pool", [cert_path, key_path]) as srv:
        def req_headers(path: str) -> bytes:
            return hpack_encode([
                (":method", "GET"),
                (":scheme", "https"),
                (":path", path),
                (":authority", f"127.0.0.1:{srv.port}"),
            ])

        conn1 = h2_connect_stdx_server(srv.port, cert_path)
        try:
            # Trigger write thread pause on Ping ACK.
            conn1.sendall(h2_frame(FRAME_PING, 0, 0, b"12345678"))
            deadline = time.monotonic() + 3.0
            paused = 0
            while time.monotonic() < deadline:
                paused = srv.query_paused()
                if paused >= 1:
                    break
                time.sleep(0.02)
            assert paused == 1, f"positive control failed: expected write thread paused=1, got {paused}"

            # Enqueue a pooled 16384B DataFrame ('Q'*16384) into responseQueue while write thread is paused.
            conn1.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, req_headers("/pool-16k-q")))
            time.sleep(0.1)

            # Trigger immediate read-thread connection error -> close() -> shutdown() -> responseQueue.close(onDrop)
            # while write thread is still paused (so the 16384B DataFrame is drained by responseQueue.close, not toWriteFrames).
            conn1.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0, b"\x00"))
            time.sleep(0.1)
        finally:
            conn1.close()
            srv.release()

        # Connection 2 (shares server.arrayPool): ProbePoolInputStream reads the first byte of the
        # 16384B buffer obtained from array_16384.get() before filling the response.
        # If responseQueue.close recycled the queued 'Q'*16384 DataFrame, FIRST_BYTE==81 (ord('Q'));
        # if it leaked/dropped without recycling, array_16384 allocates fresh zeros -> FIRST_BYTE==0.
        init_settings = struct.pack("!HI", 0x4, 131072)
        conn2 = h2_connect_stdx_server(srv.port, cert_path, init_settings)
        try:
            conn2.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 1, req_headers("/probe-16k-pool")))
            probe_body = bytearray()
            probe_done = False
            deadline = time.monotonic() + 5.0
            while not probe_done and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_DATA and sid == 1:
                    probe_body.extend(payload)
                    if flags & FLAG_END_STREAM:
                        probe_done = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert probe_done, "probe-16k-pool did not finish"
            assert bytes(probe_body) == b"FIRST_BYTE=81", (
                f"queued pooled 16384B DataFrame was not returned to array_16384 on responseQueue.close(): "
                f"got {bytes(probe_body)!r}, expected b'FIRST_BYTE=81'"
            )

            # Also verify no double-return / cross-stream aliasing on concurrent 16384B streams
            # behind zero connection window.
            conn2.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 3, req_headers("/bulk")))
            # Re-open connection window for /bulk (65535 - len(probe_body) remaining), so top up exact probe_body len
            conn2.sendall(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", len(probe_body))))
            b_len = 0
            b_done = False
            deadline = time.monotonic() + 5.0
            while not b_done and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_DATA and sid == 3:
                    b_len += len(payload)
                    if flags & FLAG_END_STREAM:
                        b_done = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert b_done and b_len == 65535, f"/bulk drain failed: done={b_done} len={b_len}"

            conn2.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 5, req_headers("/pool-16k-x")))
            got_h5 = False
            deadline = time.monotonic() + 5.0
            while not got_h5 and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_HEADERS and sid == 5:
                    got_h5 = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert got_h5, "missing HEADERS for stream 5"
            time.sleep(0.06)

            conn2.sendall(h2_frame(FRAME_HEADERS, FLAG_END_HEADERS | FLAG_END_STREAM, 7, req_headers("/pool-16k-y")))
            got_h7 = False
            deadline = time.monotonic() + 5.0
            while not got_h7 and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_HEADERS and sid == 7:
                    got_h7 = True
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert got_h7, "missing HEADERS for stream 7"
            time.sleep(0.06)

            conn2.sendall(h2_frame(FRAME_WINDOW_UPDATE, 0, 0, struct.pack("!I", 65536)))
            bodies = {5: bytearray(), 7: bytearray()}
            done: set[int] = set()
            deadline = time.monotonic() + 5.0
            while not {5, 7}.issubset(done) and time.monotonic() < deadline:
                ftype, flags, sid, payload = recv_h2_frame(conn2)
                if ftype == FRAME_DATA and sid in bodies:
                    bodies[sid].extend(payload)
                    if flags & FLAG_END_STREAM:
                        done.add(sid)
                elif ftype == FRAME_SETTINGS and not (flags & FLAG_ACK):
                    conn2.sendall(h2_frame(FRAME_SETTINGS, FLAG_ACK, 0))
            assert {5, 7}.issubset(done), f"did not receive streams 5 & 7: done={done}"
            assert bytes(bodies[5]) == b"X" * 16384, (
                f"stream 5 16384B payload corrupted: first16={bytes(bodies[5][:16])!r} len={len(bodies[5])}"
            )
            assert bytes(bodies[7]) == b"Y" * 16384, (
                f"stream 7 16384B payload mismatch: first16={bytes(bodies[7][:16])!r} len={len(bodies[7])}"
            )
        finally:
            conn2.close()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", required=True, help="Path to compiled consumer binary")
    ap.add_argument("--only", default="", help="Comma-separated subset of test case names")
    args = ap.parse_args()

    only = {x.strip() for x in args.only.split(",") if x.strip()}

    with tempfile.TemporaryDirectory(prefix="stdx-http-test-") as tmpdir:
        cert_path, key_path = generate_self_signed_cert(tmpdir)

        with MockH1Server() as mock_h1_cross, \
             MockH1Server(cross_port=mock_h1_cross.port) as mock_h1, \
             StdxServer(args.bin, "server-h1") as stdx_h1, \
             StdxServer(args.bin, "server-h2", [cert_path, key_path]) as stdx_h2:

            h1_mock_base = f"http://127.0.0.1:{mock_h1.port}"
            h1_auth_base = f"http://fixture:only@127.0.0.1:{mock_h1.port}"
            h1_stdx_base = f"http://127.0.0.1:{stdx_h1.port}"
            h2_stdx_base = f"https://127.0.0.1:{stdx_h2.port}"

            cases: list[tuple[str, callable]] = [
                # #07 & #12 Cookie
                ("cookie-ip-domain", lambda: run_consumer(args.bin, ["cookie-ip-domain"])),
                ("cookie-domain-control", lambda: run_consumer(args.bin, ["cookie-domain-control"])),
                ("cookie-max-age", lambda: run_consumer(args.bin, ["cookie-max-age"])),
                ("cookie-expires-control", lambda: run_consumer(args.bin, ["cookie-expires-control"])),

                # #01 & #03 Redirect
                ("redirect-userinfo", lambda: run_consumer(args.bin, ["redirect-userinfo", h1_mock_base])),
                ("redirect-direct-control", lambda: run_consumer(args.bin, ["redirect-direct-control", h1_auth_base])),
                ("redirect-no-location", lambda: run_consumer(args.bin, ["redirect-no-location", h1_mock_base])),
                ("redirect-normal-control", lambda: run_consumer(args.bin, ["redirect-normal-control", h1_mock_base])),
                ("redirect-multi-location-control", lambda: run_consumer(args.bin, ["redirect-multi-location-control", h1_mock_base])),

                # #02 H1 CRLF strictness + LF response compatibility control
                ("h1-crlf-control", lambda: _assert_contains(
                    send_raw_h1(stdx_h1.port, [b"GET /plain HT", b"TP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"]),
                    b"HTTP/1.1 200", b"\r\n\r\nok")),
                ("h1-lf-request-line", lambda: _assert_contains(
                    send_raw_h1(stdx_h1.port, [b"GET /plain HTTP/1.1\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"]),
                    b"HTTP/1.1 400")),
                ("h1-lf-header-line", lambda: _assert_contains(
                    send_raw_h1(stdx_h1.port, [b"GET /plain HTTP/1.1\r\nHost: 127.0.0.1\nConnection: close\r\n\r\n"]),
                    b"HTTP/1.1 400")),
                ("h1-lf-chunk-size", lambda: _assert_contains(
                    send_raw_h1(stdx_h1.port, [
                        b"POST /trailers HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                        b"1\nx\r\n0\r\n\r\n"
                    ]),
                    b"HTTP/1.1 400")),
                ("h1-lf-chunk-trailer", lambda: _assert_contains(
                    send_raw_h1(stdx_h1.port, [
                        b"POST /trailers HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                        b"1\r\nx\r\n0\r\nX-Check: yes\n\r\n"
                    ]),
                    b"HTTP/1.1 400")),
                ("h1-lf-response-control", lambda: run_consumer(args.bin, ["h1-lf-response-control", h1_mock_base])),

                # #05 Request trailers H1 & H2
                ("h1-trailers-send", lambda: run_consumer(args.bin, ["h1-trailers-send", h1_stdx_base])),
                ("h1-trailers-raw-filter", lambda: _assert_contains(
                    send_raw_h1(stdx_h1.port, [
                        b"POST /trailers HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                        b"1\r\nx\r\n0\r\nX-Check: raw\r\nAuthorization: secret\r\n\r\n"
                    ]),
                    b"HTTP/1.1 200", b"x|raw|filtered")),
                ("h1-trailers-reject", lambda: run_consumer(args.bin, ["h1-trailers-reject", h1_stdx_base])),
                ("h1-trailers-redirect-same", lambda: run_consumer(args.bin, ["h1-trailers-redirect-same", h1_mock_base])),
                ("h1-trailers-redirect-get", lambda: run_consumer(args.bin, ["h1-trailers-redirect-get", h1_mock_base])),
                ("h1-trailers-redirect-get-307", lambda: run_consumer(args.bin, ["h1-trailers-redirect-get-307", h1_mock_base])),
                ("h1-trailers-redirect-get-308", lambda: run_consumer(args.bin, ["h1-trailers-redirect-get-308", h1_mock_base])),
                ("h1-trailers-redirect-get-body-307-308", lambda: run_consumer(args.bin, ["h1-trailers-redirect-get-body-307-308", h1_mock_base])),
                ("h1-trailers-redirect-cross-origin", lambda: run_consumer(args.bin, ["h1-trailers-redirect-cross-origin", h1_mock_base])),
                ("h1-trailers-redirect-post-303", lambda: run_consumer(args.bin, ["h1-trailers-redirect-post-303", h1_mock_base])),
                ("h1-trailers-response-control", lambda: run_consumer(args.bin, ["h1-trailers-response-control", h1_mock_base])),
                ("h2-trailers-send", lambda: run_consumer(args.bin, ["h2-trailers-send", h2_stdx_base, cert_path])),
                ("h2-trailers-response-filter", lambda: run_consumer(args.bin, ["h2-trailers-response-filter", h2_stdx_base, cert_path])),
                ("h2-trailers-reject", lambda: run_consumer(args.bin, ["h2-trailers-reject", h2_stdx_base, cert_path])),

                ("h2-preface-retry", lambda: run_consumer(args.bin, ["h2-preface-retry", h2_stdx_base, cert_path])),
                ("h2-preface-write-cleanup", lambda: run_consumer(args.bin, ["h2-preface-write-cleanup"])),
                ("h1-batch-close", lambda: run_consumer(args.bin, ["h1-batch-close"])),

                # #17 H1 pool wait/release/close
                ("h1-pool-wait", lambda: run_consumer(args.bin, ["h1-pool-wait", h1_mock_base])),
                ("h1-pool-close", lambda: run_consumer(args.bin, ["h1-pool-close", h1_mock_base])),

                # #04, #10, #13 WebSocket
                ("ws-read-utf8", lambda: run_ws_case(args.bin, "ws-read-utf8", [ws_frame(1, b"\xff", True)])),
                ("ws-read-utf8-truncated", lambda: run_ws_case(args.bin, "ws-read-utf8-truncated", [
                    ws_frame(1, b"\xe2", False), ws_frame(0, b"\x82", True)
                ])),
                ("ws-read-sequence", lambda: run_ws_case(args.bin, "ws-read-sequence", [ws_frame(0, b"x", True)])),
                ("ws-read-interleaved-data", lambda: run_ws_case(args.bin, "ws-read-interleaved-data", [
                    ws_frame(1, b"a", False), ws_frame(1, b"b", True)
                ])),
                ("ws-read-close-len1", lambda: run_ws_case(args.bin, "ws-read-close-len1", [ws_frame(8, b"\x03", True)])),
                ("ws-read-close-status", lambda: run_ws_case(args.bin, "ws-read-close-status", [
                    ws_frame(8, struct.pack("!H", 1005), True)
                ])),
                ("ws-read-close-utf8", lambda: run_ws_case(args.bin, "ws-read-close-utf8", [
                    ws_frame(8, struct.pack("!H", 1000) + b"\xff", True)
                ])),
                ("ws-read-control", lambda: run_ws_case(args.bin, "ws-read-control", [
                    ws_frame(1, b"\xe2", False),
                    ws_frame(9, b"p", True),
                    ws_frame(0, b"\x82\xac", True),
                    ws_frame(2, b"\xff", True),
                    ws_frame(8, struct.pack("!H", 1000), True),
                ])),
                ("ws-write-utf8", lambda: run_ws_case(
                    args.bin, "ws-write-utf8",
                    expect_client_frames=lambda frames: _assert_eq(
                        [(op, fin, pay) for op, fin, pay in frames if op in (1, 2)],
                        [(2, True, b"\xff")],
                        "ws-write-utf8 wire frames",
                    ),
                )),
                ("ws-after-close", lambda: run_ws_case(
                    args.bin, "ws-after-close",
                    expect_client_frames=_assert_ws_after_close,
                )),
                ("ws-after-close-concurrent", lambda: run_ws_case(
                    args.bin, "ws-after-close-concurrent",
                    expect_client_frames=_assert_ws_after_close,
                )),

                # #09 & #11 H2 Client
                ("h2-peer-header-limit", lambda: run_h2_peer_limit(args.bin, cert_path, key_path)),
                ("h2-peer-header-limit-concurrent", lambda: run_h2_peer_limit_concurrent(args.bin, cert_path, key_path)),
                ("h2-peer-rst-cursor", lambda: run_h2_peer_rst_cursor(args.bin, cert_path, key_path)),
                ("h2-client-local-cancel-zero-window", lambda: run_h2_client_local_cancel_zero_window(args.bin, cert_path, key_path)),
                ("h2-client-response-close-zero-window", lambda: run_h2_client_response_close_zero_window(args.bin, cert_path, key_path)),
                ("h2-client-early-empty-response-close-zero-window", lambda: run_h2_client_early_empty_response_close_zero_window(args.bin, cert_path, key_path)),
                ("h2-client-push-cancel", lambda: run_h2_application_close(args.bin, cert_path, key_path, True)),
                ("h2-client-connect-close", lambda: run_h2_application_close(args.bin, cert_path, key_path, False)),
                ("h2-client-goaway-initial-no-error", lambda: run_h2_goaway_initial(args.bin, cert_path, key_path, 0)),
                ("h2-client-goaway-initial-error", lambda: run_h2_goaway_initial(args.bin, cert_path, key_path, 2)),
                ("h2-client-goaway-initial-transport", lambda: run_h2_goaway_initial(args.bin, cert_path, key_path, 0, True)),
                ("h2-client-goaway-pool-rotation", lambda: run_h2_goaway_pool_rotation(args.bin, cert_path, key_path)),
                ("h2-client-pool-lifecycle", lambda: run_h2_pool_lifecycle(args.bin, cert_path, key_path)),
                ("h2-client-pool-shutdown-boundaries",
                 lambda: run_h2_pool_shutdown_boundaries(args.bin, cert_path, key_path)),
                ("h2-client-goaway-refused-write-and-h2-init",
                 lambda: run_h2_goaway_refused_write_and_h2_init(args.bin, cert_path, key_path)),
                ("h2-goaway-peer-reset-drain", lambda: run_consumer(args.bin, ["h2-goaway-peer-reset-drain"])),
                ("h2-goaway-purged-peer-reset-drain", lambda: run_h2_goaway_purged_peer_reset_drain(args.bin)),
                ("h2-goaway-cancelled-in-bound-write-shutdown",
                 lambda: run_h2_goaway_cancelled_in_bound_write_shutdown(args.bin, cert_path, key_path)),
                ("h2-ws-close-frame-before-rst", lambda: run_h2_ws_close_frame_before_rst(args.bin, cert_path, key_path)),
                ("h2-client-half-close-concurrent", lambda: run_h2_client_half_close_concurrent(args.bin, cert_path, key_path)),
                ("h2-client-logger-throw-no-hole", lambda: run_h2_client_logger_throw_no_hole(args.bin, cert_path, key_path)),
                ("h2-client-logger-double-throw", lambda: run_h2_client_logger_double_throw(args.bin, cert_path, key_path)),
                ("h2-client-goaway-boundary", lambda: run_h2_client_goaway_boundary(args.bin, cert_path, key_path)),
                ("h2-client-goaway-idle-no-open", lambda: run_h2_client_goaway_idle_no_open(args.bin, cert_path, key_path)),
                ("h2-client-goaway-throwing-level-logger", lambda: run_h2_client_goaway_throwing_level_logger(args.bin, cert_path, key_path)),
                ("h2-client-reconnect", lambda: run_h2_reconnect(args.bin, cert_path, key_path)),
                ("h2-client-reuse-control", lambda: run_h2_reuse_control(args.bin, cert_path, key_path)),

                # #14 & #18 H2 Server
                ("h2-header-sync", lambda: test_h2_header_sync(stdx_h2.port, cert_path)),
                ("h2-priority-urgency", lambda: test_h2_priority_urgency(stdx_h2.port, cert_path)),
                ("h2-conn-window", lambda: test_h2_conn_window(stdx_h2.port, cert_path)),
                ("h2-cancel-cleanup-inbound", lambda: test_h2_cancel_cleanup_inbound(stdx_h2, cert_path)),
                ("h2-cancel-cleanup-outbound", lambda: test_h2_cancel_cleanup_outbound(args.bin, cert_path, key_path)),
                ("h2-pool-single-ownership", lambda: test_h2_pool_single_ownership(args.bin, cert_path, key_path)),
                ("h2-pool-close-and-enqueue-fail", lambda: test_h2_pool_close_and_enqueue_fail(args.bin, cert_path, key_path)),
            ]

            selected = [(name, fn) for name, fn in cases if (not only or name in only)]
            if only:
                missing = only - {name for name, _ in selected}
                if missing:
                    print(f"ERROR: unknown test case(s): {sorted(missing)}", file=sys.stderr)
                    return 2

            passed = 0
            failed = 0
            for name, fn in selected:
                try:
                    fn()
                    print(f"PASS {name}", flush=True)
                    passed += 1
                except Exception as e:
                    print(f"FAIL {name}: {e}", flush=True)
                    failed += 1
            print(f"SUMMARY passed={passed} failed={failed} total={passed + failed}", flush=True)
            return 0 if failed == 0 else 1


def run_h2_goaway_purged_peer_reset_drain(binary: str) -> None:
    out = run_consumer(binary, ["h2-goaway-purged-peer-reset-drain"])
    for line in out.splitlines():
        if line.startswith("CONTROL "):
            print(line, flush=True)


def _assert_contains(data: bytes, *needles: bytes) -> None:
    for needle in needles:
        if needle not in data:
            raise AssertionError(f"expected {needle!r} in {data!r}")


def _assert_eq(actual, expected, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def _assert_ws_after_close(frames: list[tuple[int, bool, bytes]]) -> None:
    opcodes = [op for op, _, _ in frames]
    assert 1 in opcodes and 8 in opcodes, f"expected text+close, got {frames!r}"
    close_idx = opcodes.index(8)
    data_after = [fr for fr in frames[close_idx + 1:] if fr[0] in (0, 1, 2)]
    assert not data_after, f"data frame sent after Close: {data_after!r}"


if __name__ == "__main__":
    sys.exit(main())
