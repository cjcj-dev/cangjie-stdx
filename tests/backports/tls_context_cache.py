#!/usr/bin/env python3
"""Usage: tls_context_cache.py <tls_context_server binary> <cert.pem> <key.pem>."""
import socket
import ssl
import subprocess
import sys


def connect(ctx, port, session=None):
    raw = socket.create_connection(("127.0.0.1", port), timeout=10)
    sock = ctx.wrap_socket(raw, server_hostname="localhost", session=session)
    assert sock.recv(1) == b"\x01"  # consume post-handshake tickets
    return sock


def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.check_hostname = False  # use the supplied local fixture
    ctx.verify_mode = ssl.CERT_NONE
    ctx.set_alpn_protocols(["h2"] + [f"p{i}" for i in range(5, 32)])
    with subprocess.Popen(sys.argv[1:], stdout=subprocess.PIPE) as server:
        try:
            port = int(server.stdout.readline())
            with connect(ctx, port) as first:
                ticket = first.session
                assert ticket.has_ticket
                for i in range(1, 32):
                    # Same scope, distinct same-name scope, disabled twice, then
                    # in-place ALPN mutations that eventually evict the first context.
                    with connect(ctx, port, disabled if i == 4 else ticket) as sock:
                        # Same TlsServerSession (i == 1 and i >= 5) resumes even across SSL_CTX eviction.
                        assert sock.session_reused == (i == 1 or i >= 5), i
                        assert sock.selected_alpn_protocol() == ("h2" if i < 5 else f"p{i}")
                        if i == 3:
                            disabled = sock.session
                        sock.sendall(b"a")
                        sock.unwrap().close()
                with first.makefile("rb") as stream:
                    assert stream.read(100000) == b"*" * 100000
                first.sendall(b"a")
                first.unwrap().close()
            assert server.wait(timeout=10) == 0
        finally:
            if server.poll() is None:
                server.kill()


if __name__ == "__main__":
    main()
