#!/usr/bin/env python3
"""Wire-level HTTP/2 regression tests for Wave-2 fixes:
  - #3: Pooled HttpRequest.reset() clears cached form
  - #6: Padded DATA frames deliver exact unpadded body & content-length
  - #10 / F5: Reject short body (< Content-Length) when END_STREAM received
  - #11: Empty non-final DATA frame does not trigger false EOF
  - F1: RST counter settles when handler finishes normally (no REFUSED_STREAM lockup)

Usage: wave2_http2_wire_test.py <wave2_http2_server binary> <cert.pem> <key.pem>
"""
import collections
import socket
import ssl
import struct
import subprocess
import sys
import time

DATA, HEADERS, RST, SETTINGS, PING, GOAWAY, WINDOW = 0, 1, 3, 4, 6, 7, 8
FLAG_END_STREAM = 0x1
FLAG_END_HEADERS = 0x4
FLAG_PADDED = 0x8


def frame(kind, flags, stream, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload


def encode_literal(name, value):
    # Literal Header Field without Indexing, new name (0x00)
    return bytes([0x00, len(name)]) + name + bytes([len(value)]) + value


def headers_frame(stream, method, path, extra_headers=(), end_stream=True):
    # :method GET (0x82) or POST (0x83), :scheme https (0x87)
    m_byte = b"\x82" if method == b"GET" else b"\x83"
    block = m_byte + b"\x87"
    for index, value in ((4, path), (1, b"localhost")):
        block += bytes([index, len(value)]) + value
    for k, v in extra_headers:
        block += encode_literal(k, v)
    flags = FLAG_END_HEADERS | (FLAG_END_STREAM if end_stream else 0)
    return frame(HEADERS, flags, stream, block)


class H2Conn:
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
        self.sock.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(SETTINGS, 0, 0))
        self.pump(0.03)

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
            if kind in (HEADERS, DATA) and (flags & FLAG_END_STREAM):
                self.ended[stream] += 1

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass


def test_pooled_form_reset(port):
    conn = H2Conn(port)
    try:
        conn.sock.sendall(headers_frame(1, b"GET", b"/form?k=first"))
        conn.pump(1.0, stop_when=lambda: conn.ended[1] >= 1)
        assert bytes(conn.bodies[1]) == b"k=first", f"stream1={conn.bodies[1]!r}"

        # Stream 3 reuses pooled Stream/HttpRequest; must NOT see k=first!
        conn.sock.sendall(headers_frame(3, b"GET", b"/form?k=second"))
        conn.pump(1.0, stop_when=lambda: conn.ended[3] >= 1)
        assert bytes(conn.bodies[3]) == b"k=second", f"stream3={conn.bodies[3]!r}"
        assert not conn.goaways
    finally:
        conn.close()
    print("PASS #3 pooled_form_reset", flush=True)


def test_padded_data_frame(port):
    conn = H2Conn(port)
    try:
        conn.sock.sendall(
            headers_frame(1, b"POST", b"/echo", [(b"content-length", b"5")], end_stream=False)
        )
        # Padded DATA: padLen=4, data=b"hello", 4 zero padding bytes -> wire len = 10
        padded_payload = bytes([4]) + b"hello" + (b"\x00" * 4)
        conn.sock.sendall(frame(DATA, FLAG_PADDED | FLAG_END_STREAM, 1, padded_payload))
        conn.pump(1.0, stop_when=lambda: conn.ended[1] >= 1 or bool(conn.rsts))
        assert not conn.rsts and not conn.goaways, f"rsts={conn.rsts} goaways={conn.goaways}"
        assert bytes(conn.bodies[1]) == b"hello", f"got={conn.bodies[1]!r}"
    finally:
        conn.close()
    print("PASS #6 padded_data_frame", flush=True)


def test_short_body_rejected(port):
    conn = H2Conn(port)
    try:
        # Case A: HEADERS with content-length: 5 AND END_STREAM (0 bytes received)
        conn.sock.sendall(
            headers_frame(1, b"POST", b"/echo", [(b"content-length", b"5")], end_stream=True)
        )
        conn.pump(1.5, stop_when=lambda: any(s == 1 for s, _ in conn.rsts) or conn.ended[1] >= 1)
        rst1 = [c for s, c in conn.rsts if s == 1]
        assert rst1 == [0x1], f"expected PROTOCOL_ERROR(1) on stream 1, got rsts={conn.rsts} body={conn.bodies[1]!r}"

        # Case B: HEADERS with content-length: 5, then 2-byte DATA + END_STREAM
        # (server may delay RST_STREAM by 5s via slow-rate-limit after recent stream error)
        conn.sock.sendall(
            headers_frame(3, b"POST", b"/echo", [(b"content-length", b"5")], end_stream=False)
        )
        conn.sock.sendall(frame(DATA, FLAG_END_STREAM, 3, b"ab"))
        conn.pump(6.5, stop_when=lambda: any(s == 3 for s, _ in conn.rsts) or conn.ended[3] >= 1)
        rst3 = [c for s, c in conn.rsts if s == 3]
        assert rst3 == [0x1], f"expected PROTOCOL_ERROR(1) on stream 3, got rsts={conn.rsts} body={conn.bodies[3]!r}"
    finally:
        conn.close()
    print("PASS #10/F5 short_body_rejected", flush=True)


def test_empty_nonfinal_data_frame(port):
    conn = H2Conn(port)
    try:
        conn.sock.sendall(
            headers_frame(1, b"POST", b"/echo", [(b"content-length", b"5")], end_stream=False)
        )
        # Empty non-final DATA frame followed by actual payload
        conn.sock.sendall(frame(DATA, 0, 1, b""))
        # Padding-only non-final DATA frame
        conn.sock.sendall(frame(DATA, FLAG_PADDED, 1, bytes([3]) + b"\x00\x00\x00"))
        conn.sock.sendall(frame(DATA, FLAG_END_STREAM, 1, b"world"))
        conn.pump(1.0, stop_when=lambda: conn.ended[1] >= 1 or bool(conn.rsts))
        assert not conn.rsts and not conn.goaways, f"rsts={conn.rsts} goaways={conn.goaways}"
        assert bytes(conn.bodies[1]) == b"world", f"got={conn.bodies[1]!r}"
    finally:
        conn.close()
    print("PASS #11 empty_nonfinal_data_frame", flush=True)


def test_rst_counter_settling(port):
    # Server configured with maxConcurrentStreams=2; if RST counter leaks,
    # after >4 RSTs (rst >> 1 > 2) all further streams would fail with REFUSED_STREAM.
    conn = H2Conn(port)
    try:
        sid = 1
        for _ in range(8):
            conn.sock.sendall(headers_frame(sid, b"GET", b"/rst_ok"))
            conn.pump(0.01)
            conn.sock.sendall(frame(RST, 0, sid, struct.pack(">I", 0x8)))
            conn.pump(0.06)
            sid += 2
        # Now send a normal request on stream `sid`; must succeed (not REFUSED_STREAM).
        conn.sock.sendall(headers_frame(sid, b"GET", b"/form?k=alive"))
        conn.pump(1.0, stop_when=lambda: conn.ended[sid] >= 1 or any(s == sid for s, _ in conn.rsts))
        rst_last = [c for s, c in conn.rsts if s == sid]
        assert not rst_last and not conn.goaways, f"rst_last={rst_last} goaways={conn.goaways}"
        assert bytes(conn.bodies[sid]) == b"k=alive", f"got={conn.bodies[sid]!r}"
    finally:
        conn.close()
    print("PASS F1 rst_counter_settling", flush=True)


def main():
    server = subprocess.Popen(sys.argv[1:4], stdout=subprocess.PIPE, text=True)
    try:
        port = None
        while True:
            line = server.stdout.readline()
            if not line:
                break
            if line.startswith("PORT="):
                port = int(line.split("=", 1)[1].strip())
                break
        assert port is not None, "server did not report PORT"
        test_pooled_form_reset(port)
        test_padded_data_frame(port)
        test_short_body_rejected(port)
        test_empty_nonfinal_data_frame(port)
        test_rst_counter_settling(port)
        assert server.poll() is None, "server exited unexpectedly"
        print("ALL WAVE2 HTTP2 WIRE TESTS PASSED", flush=True)
        return 0
    finally:
        server.kill()


if __name__ == "__main__":
    sys.exit(main())
