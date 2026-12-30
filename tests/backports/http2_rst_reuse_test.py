#!/usr/bin/env python3
"""Regression test for HTTP/2 Stream reuse while a cancelled handler is still running.

Usage: http2_rst_reuse_test.py <http2_rst_reuse_server binary> <cert.pem> <key.pem>
"""
import collections
import socket
import ssl
import struct
import subprocess
import sys
import time

DATA, HEADERS, RST, SETTINGS, PING, GOAWAY, WINDOW = 0, 1, 3, 4, 6, 7, 8


def frame(kind, flags, stream, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload


def request(stream, path):
    # :method GET (0x82), :scheme https (0x87), literal :path (idx 4), literal :authority (idx 1)
    block = b"\x82\x87"
    for index, value in ((4, path), (1, b"localhost")):
        block += bytes([index, len(value)]) + value
    return frame(HEADERS, 0x5, stream, block)


class Connection:
    def __init__(self, port):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ctx.set_alpn_protocols(["h2"])
        raw = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.sock = ctx.wrap_socket(raw)
        assert self.sock.selected_alpn_protocol() == "h2"
        self.buf = b""
        self.headers = collections.Counter()
        self.bodies = collections.defaultdict(bytearray)
        self.ended = collections.Counter()
        self.rsts = []
        self.goaways = []
        self.closed = False
        self.sock.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(SETTINGS, 0, 0))

    def pump(self, seconds, stop_when=None):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if stop_when and stop_when():
                return
            self.sock.settimeout(max(0.01, min(0.05, end - time.monotonic())))
            try:
                chunk = self.sock.recv(65536)
            except (socket.timeout, ssl.SSLWantReadError):
                continue
            if not chunk:
                self.closed = True
                return
            self.buf += chunk
            self.parse()

    def parse(self):
        while len(self.buf) >= 9:
            size = int.from_bytes(self.buf[:3], "big")
            if len(self.buf) < 9 + size:
                return
            kind, flags = self.buf[3], self.buf[4]
            stream = int.from_bytes(self.buf[5:9], "big") & 0x7FFFFFFF
            payload, self.buf = self.buf[9:9 + size], self.buf[9 + size:]
            if kind == HEADERS:
                self.headers[stream] += 1
            elif kind == DATA:
                self.bodies[stream].extend(payload)
            elif kind == SETTINGS and not (flags & 1):
                self.sock.sendall(frame(SETTINGS, 1, 0))
            elif kind == RST:
                code = int.from_bytes(payload[:4], "big") if len(payload) >= 4 else -1
                self.rsts.append((stream, code))
            elif kind == GOAWAY:
                self.goaways.append(payload.hex())
            if kind in (HEADERS, DATA) and (flags & 1):
                self.ended[stream] += 1

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass


def run_case(port, name, slow_path, rounds):
    for r in range(rounds):
        conn = Connection(port)
        try:
            # Exchange initial SETTINGS before sending requests.
            conn.pump(0.03)
            # 1. Start stream 1 with slow handler.
            conn.sock.sendall(request(1, slow_path))
            conn.pump(0.03)
            # 2. Cancel stream 1 while its handler coroutine is still sleeping.
            conn.sock.sendall(frame(RST, 0, 1, struct.pack(">I", 0x8)))
            conn.pump(0.02)
            # 3. Open stream 3 on the same connection; if stream 1's Stream was
            #    prematurely pooled, stream 3 would reuse it and receive stream 1's
            #    response or error RST.
            conn.sock.sendall(request(3, b"/target"))
            conn.pump(1.0, stop_when=lambda: conn.ended[3] >= 1 or any(s == 3 for s, _ in conn.rsts))
            # Pump a tiny bit more to catch any late leaked frames on stream 3.
            conn.pump(0.05)

            body3 = bytes(conn.bodies[3])
            rst3 = [c for s, c in conn.rsts if s == 3]
            ok = (
                not conn.goaways
                and not rst3
                and conn.headers[3] == 1
                and conn.ended[3] == 1
                and body3 == b"BODY_FROM_TARGET"
            )
            if not ok:
                print(
                    f"FAIL {name} round={r}: headers3={conn.headers[3]} ended3={conn.ended[3]} "
                    f"body3={body3!r} rsts={conn.rsts} goaways={conn.goaways}",
                    flush=True,
                )
                return False
        finally:
            conn.close()
    print(f"PASS {name} ({rounds}/{rounds} rounds)", flush=True)
    return True


def main():
    server = subprocess.Popen(sys.argv[1:4], stdout=subprocess.PIPE, text=True)
    try:
        line = server.stdout.readline()
        port = int(line.split("=")[1])
        ok1 = run_case(port, "rst_during_slow_handler", b"/slow", 5)
        ok2 = run_case(port, "rst_during_throwing_handler", b"/slow_throw", 5)
        alive = server.poll() is None
        print(f"server alive: {alive}", flush=True)
        return 0 if (alive and ok1 and ok2) else 1
    finally:
        server.kill()


if __name__ == "__main__":
    sys.exit(main())
