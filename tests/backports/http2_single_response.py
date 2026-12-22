#!/usr/bin/env python3
"""Count the frames an stdx HTTP/2 server sends, without using the stdx client.

Usage: http2_single_response.py <http2_server binary> <certificate.pem> <key.pem>
Exits 0 only when every request gets exactly one response.
"""
import collections
import socket
import ssl
import struct
import subprocess
import sys
import time

DATA, HEADERS, RST, SETTINGS, PING, GOAWAY, WINDOW = 0, 1, 3, 4, 6, 7, 8
FRAME_LIMIT = 2000


def frame(kind, flags, stream, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload


def request(stream, path):
    # :method GET and :scheme https are static entries; path and authority are literals.
    block = b"\x82\x87"
    for index, value in ((4, path), (1, b"localhost")):
        block += bytes([index, len(value)]) + value
    return frame(HEADERS, 0x5, stream, block)


class Connection:
    def __init__(self, port, stream_window):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        context.set_alpn_protocols(["h2"])
        raw = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.sock = context.wrap_socket(raw)
        assert self.sock.selected_alpn_protocol() == "h2"
        self.buffer = b""
        self.headers = collections.Counter()
        self.data = collections.Counter()
        self.ended = collections.Counter()
        self.frames = 0
        self.errors = []
        settings = struct.pack(">HI", 4, stream_window)
        self.sock.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(SETTINGS, 0, 0, settings))

    def pump(self, seconds):
        """Read for the whole interval, so that repeated frames are seen too."""
        end = time.monotonic() + seconds
        while time.monotonic() < end and self.frames < FRAME_LIMIT:
            self.sock.settimeout(max(0.01, end - time.monotonic()))
            try:
                chunk = self.sock.recv(65536)
            except (socket.timeout, ssl.SSLWantReadError):
                break
            if not chunk:
                self.errors.append("connection closed")
                break
            self.buffer += chunk
            self.parse()

    def parse(self):
        while len(self.buffer) >= 9:
            size = int.from_bytes(self.buffer[:3], "big")
            if len(self.buffer) < 9 + size:
                return
            kind, flags = self.buffer[3], self.buffer[4]
            stream = int.from_bytes(self.buffer[5:9], "big") & 0x7FFFFFFF
            payload, self.buffer = self.buffer[9:9 + size], self.buffer[9 + size:]
            self.frames += 1
            if kind == HEADERS:
                self.headers[stream] += 1
            elif kind == DATA:
                self.data[stream] += size
            elif kind == SETTINGS and not flags & 1:
                self.sock.sendall(frame(SETTINGS, 1, 0))
            elif kind in (RST, GOAWAY):
                self.errors.append(f"kind={kind} stream={stream} payload={payload.hex()}")
            if kind in (HEADERS, DATA) and flags & 1:
                self.ended[stream] += 1


def report(name, ok, conn):
    print(f"{name}: {'PASS' if ok else 'FAIL'} frames={conn.frames} headers={dict(conn.headers)} "
          f"data={dict(conn.data)} ended={dict(conn.ended)} errors={conn.errors[:3]}", flush=True)
    return ok


def sequential(port):
    conn = Connection(port, 65535)
    streams = (1, 3, 5)
    for stream in streams:
        conn.sock.sendall(request(stream, b"/missing" if stream == 5 else b"/ok"))
        conn.pump(1)
    ok = not conn.errors and all(conn.headers[s] == 1 and conn.ended[s] == 1 for s in streams)
    return report("one response per request", ok and conn.data[1] == conn.data[3] == 2, conn)


def blocked(port):
    # The stream window is large, so only the 65535-byte connection window stops /big.
    conn = Connection(port, 1 << 20)
    conn.sock.sendall(request(1, b"/big"))
    conn.pump(1)
    stalled = conn.data[1]
    # HEADERS are not flow-controlled, so stream 3 must get past the blocked stream.
    conn.sock.sendall(request(3, b"/ok"))
    conn.pump(1)
    passed = conn.headers[3] == 1
    conn.sock.sendall(frame(WINDOW, 0, 0, struct.pack(">I", 1 << 20)))
    conn.pump(1)
    ok = (not conn.errors and stalled <= 65535 and passed and conn.data[1] == 100000 and conn.data[3] == 2
          and all(conn.headers[s] == 1 and conn.ended[s] == 1 for s in (1, 3)))
    print(f"  stalled at {stalled} bytes; HEADERS of stream 3 while stalled: {conn.headers[3]}")
    return report("connection window blocked then resumed", ok, conn)


def main():
    server = subprocess.Popen(sys.argv[1:4], stdout=subprocess.PIPE, text=True)
    try:
        port = int(server.stdout.readline().split("=")[1])
        results = [sequential(port), blocked(port)]
        alive = server.poll() is None
        print(f"server alive: {alive}")
        return 0 if alive and all(results) else 1
    finally:
        server.kill()


if __name__ == "__main__":
    sys.exit(main())
