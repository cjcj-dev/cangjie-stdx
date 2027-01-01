/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
package stdx.net.http

import std.collection.ArrayList
import std.io.*
import std.net.*
import std.sync.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.net.tls.TlsClientConfig
import stdx.encoding.url.URL

private let HTTP1_OK_RESPONSE = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"

/* A stream of unknown origin: its bytes are gone once they have been read. */
private class UploadBody <: InputStream {
    var left: Int64
    var largestRead = 0

    UploadBody(size: Int64) {
        left = size
    }

    public func read(buffer: Array<Byte>): Int64 {
        largestRead = max(largestRead, buffer.size)
        let n = min(left, buffer.size)
        for (i in 0..n) {
            buffer[i] = b'x'
        }
        left -= n
        return n
    }
}

/* Reads until the text ends with `end`; an empty text means that the peer closed the connection. */
private func uploadProxyRead(socket: TcpSocket, end: String): String {
    let text = ArrayList<Byte>()
    let one = Array<Byte>(1, repeat: 0)
    socket.readTimeout = Duration.second * 5
    while (!String.fromUtf8(text.toArray()).endsWith(end)) {
        if (socket.read(one) <= 0) {
            break
        }
        text.add(one[0])
    }
    return String.fromUtf8(text.toArray())
}

private func uploadProxyServe<T>(action: (TcpServerSocket, UInt16) -> T): T {
    let listener = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", 0))
    try {
        listener.bind()
        return action(listener, (listener.localAddress as IPSocketAddress).getOrThrow().port)
    } finally {
        listener.close()
    }
}

private func uploadProxyAccept<T>(listener: TcpServerSocket, action: (TcpSocket) -> T): T {
    let socket = listener.accept(timeout: Duration.second * 2)
    try {
        return action(socket)
    } finally {
        socket.close()
    }
}

/* Sends one HTTP/1.0 request with the Keep-Alive value, then tells whether the connection serves another one. */
private func uploadProxyKeepsAlive(value: String): Bool {
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.distributor.register("/", {context: HttpContext => context.responseBuilder.body("ok")})
    let ready = SyncCounter(1)
    server.afterBind({=> ready.dec()})
    let serving = spawn {server.serve()}
    ready.waitUntilZero()
    let socket = TcpSocket("127.0.0.1", server.port)
    try {
        socket.connect()
        socket.write("GET / HTTP/1.0\r\nConnection: keep-alive\r\nKeep-Alive: ${value}\r\n\r\n".toArray())
        if (!uploadProxyRead(socket, "\r\n\r\nok").endsWith("ok")) {
            return false
        }
        // Lets the server finish the first exchange before the next request arrives.
        sleep(Duration.millisecond * 100)
        socket.write("GET / HTTP/1.0\r\n\r\n".toArray())
        return uploadProxyRead(socket, "\r\n\r\nok").endsWith("ok")
    } catch (_: SocketException) {
        return false
    } finally {
        socket.close()
        server.close()
        serving.get()
    }
}

// Returns the head of the request that a proxy gets for the URL. The proxy refuses the request.
private func uploadProxyProxyHead(url: String): Array<String> {
    uploadProxyServe<Array<String>> {
        listener, port =>
        let server = spawn {
            uploadProxyAccept<Array<String>>(listener) {
                socket =>
                let head = uploadProxyRead(socket, "\r\n\r\n")
                socket.write("HTTP/1.1 502 Bad Gateway\r\ncontent-length: 0\r\n\r\n".toArray())
                head.split("\r\n")
            }
        }
        let proxy = "http://127.0.0.1:${port}"
        let client = ClientBuilder().httpProxy(proxy).httpsProxy(proxy).tlsConfig(TlsClientConfig()).build()
        try {
            client.get(url)
        } catch (_: HttpException) {
            // A refused tunnel is reported as an exception.
        } finally {
            client.close()
        }
        server.get()
    }
}

@Test
class UploadProxyKeepaliveInternalTest {
    // The Content-Length of an upload must not decide how much memory the client allocates.
    @TestCase
    func uploadIsReadInBoundedChunks(): Unit {
        let size = 1024 * 1024
        let body = UploadBody(size)
        let received = uploadProxyServe<Int64> {
            listener, port =>
            let server = spawn {
                uploadProxyAccept<Int64>(listener) {
                    socket =>
                    uploadProxyRead(socket, "\r\n\r\n")
                    let buffer = Array<Byte>(65536, repeat: 0)
                    var total = 0
                    while (total < size) {
                        let n = socket.read(buffer)
                        if (n <= 0) {
                            break
                        }
                        total += n
                    }
                    socket.write(HTTP1_OK_RESPONSE.toArray())
                    total
                }
            }
            let client = ClientBuilder().noProxy().build()
            try {
                client.send(
                    HttpRequestBuilder().post().url("http://127.0.0.1:${port}/").header("content-length", "${size}").
                        body(body).build())
                server.get()
            } finally {
                client.close()
            }
        }
        @Expect(received, size)
        @Expect(body.largestRead <= 65536)
    }

    // RFC 9110 section 7.8: a server may ignore Upgrade, and the connection stays an ordinary HTTP connection.
    @TestCase
    func connectionIsReusableAfterDeclinedUpgrade(): Unit {
        let answered = AtomicInt64(0)
        uploadProxyServe<Unit> {
            listener, port =>
            let server = spawn {
                uploadProxyAccept<Unit>(listener) {
                    socket => while (uploadProxyRead(socket, "\r\n\r\n").endsWith("\r\n\r\n")) {
                        socket.write(HTTP1_OK_RESPONSE.toArray())
                    }
                }
            }
            let url = "http://127.0.0.1:${port}/"
            let client = ClientBuilder().noProxy().poolSize(1).build()
            let requests = spawn {
                client.upgrade(
                    HttpRequestBuilder().get().url(url).header("upgrade", "h2c").header("connection", "upgrade").build())
                for (_ in 0..2) {
                    client.send(HttpRequestBuilder().get().url(url).build())
                    answered.fetchAdd(1)
                }
            }
            try {
                requests.get(Duration.second * 3)
            } catch (_: TimeoutException) {} finally {
                client.close()
            }
            server.get()
        }
        @Expect(answered.load(), 2)
    }

    // RFC 9110 section 7.1: the target URI excludes the fragment.
    @TestCase
    func proxyTargetHasNoFragment(): Unit {
        let head = uploadProxyProxyHead("http://example.test/a?x=1#part")
        @Expect(head[0], "GET http://example.test/a?x=1 HTTP/1.1")
    }

    // RFC 3986 section 3.2.2: the brackets tell the colons of the address from the one before the port.
    @TestCase
    func ipv6HostIsSentInBrackets(): Unit {
        let plain = uploadProxyProxyHead("http://[2001:db8::1]:8080/a")
        @Expect(plain[0], "GET http://[2001:db8::1]:8080/a HTTP/1.1")
        @Expect(plain[1], "host: [2001:db8::1]:8080")
        let tunnel = uploadProxyProxyHead("https://[2001:db8::1]/a")
        @Expect(tunnel[0], "CONNECT [2001:db8::1]:443 HTTP/1.1")
        @Expect(tunnel[1], "host: [2001:db8::1]:443")
    }

    // The client picks the Keep-Alive value, so it must not be able to break the connection loop.
    @TestCase
    func hugeKeepAliveTimeoutKeepsConnection(): Unit {
        @Expect(uploadProxyKeepsAlive("timeout=9223372036854775807"))
    }

    // Parameters come in any order: "max" is a request count, not a timeout.
    @TestCase
    func keepAliveTimeoutIsFoundByName(): Unit {
        @Expect(uploadProxyKeepsAlive("max=0, timeout=5"))
        @Expect(!uploadProxyKeepsAlive("max=5, timeout=0"))
    }
}
