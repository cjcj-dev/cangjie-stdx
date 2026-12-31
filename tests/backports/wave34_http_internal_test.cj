/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
package stdx.net.http

import std.net.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.encoding.url.URL

/* Returns the request line that the client sends for the URL built from the server port. */
func requestLine(method: String, proxy: Bool, url: (UInt16) -> String): String {
    var sent = ""
    try (listener = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", 0))) {
        listener.bind()
        let port = (listener.localAddress as IPSocketAddress).getOrThrow().port
        let received = spawn {
            var line = ""
            try (socket = listener.accept(timeout: Duration.second * 10)) {
                let buffer = Array<UInt8>(4096, repeat: 0)
                var size = 0
                while (!String.fromUtf8(buffer[0..size]).contains("\r\n\r\n")) {
                    let n = socket.read(buffer[size..])
                    if (n <= 0) {
                        break
                    }
                    size += n
                }
                socket.write("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n".toArray())
                line = String.fromUtf8(buffer[0..size]).split("\r\n")[0]
            }
            line
        }
        let builder = ClientBuilder()
        let client = if (proxy) {
            builder.httpProxy("http://127.0.0.1:${port}").build()
        } else {
            builder.noProxy().build()
        }
        try {
            client.send(HttpRequestBuilder().method(method).url(URL.parse(url(port))).build())
        } finally {
            client.close()
        }
        sent = received.get()
    }
    return sent
}

@Test
func testOptionsOriginForm() {
    @Expect(requestLine("OPTIONS", false, {port => "http://127.0.0.1:${port}/a?x=1"}), "OPTIONS /a?x=1 HTTP/1.1")
    @Expect(requestLine("OPTIONS", false, {port => "http://127.0.0.1:${port}/a"}), "OPTIONS /a HTTP/1.1")
}

@Test
func testOptionsQueryWithoutPath() {
    @Expect(requestLine("OPTIONS", false, {port => "http://127.0.0.1:${port}?x=1"}), "OPTIONS /?x=1 HTTP/1.1")
}

@Test
func testOptionsProxyAbsoluteForm() {
    @Expect(requestLine("OPTIONS", true, {_ => "http://example.test/a?x=1"}),
        "OPTIONS http://example.test/a?x=1 HTTP/1.1")
}

@Test
func testOptionsAsteriskForm() {
    @Expect(requestLine("OPTIONS", false, {port => "http://127.0.0.1:${port}"}), "OPTIONS * HTTP/1.1")
    @Expect(requestLine("OPTIONS", true, {_ => "http://example.test"}), "OPTIONS * HTTP/1.1")
}

@Test
func testConnectionListsEveryHopByHopHeader() {
    let headers = HttpHeaders()
    headers.add("keep-alive", "timeout=5")
    headers.add("te", "trailers")
    headers.add("connection", "keep-alive")
    checkConnection(headers)
    @Expect(String.join(headers.get("connection").toArray(), delimiter: ","), "keep-alive,te")

    let listed = HttpHeaders()
    listed.add("te", "trailers")
    listed.add("connection", "te, close")
    checkConnection(listed)
    @Expect(String.join(listed.get("connection").toArray(), delimiter: ","), "te, close")
}

@Test
func testPreheatRange() {
    for (preheat in [0, 4]) {
        let config = ServicePoolConfig(capacity: 4, queueCapacity: 4, preheat: preheat)
        let server = ServerBuilder().addr("127.0.0.1").port(0).servicePoolConfig(config).build()
        @Expect(server.servicePoolConfig.preheat, preheat)
    }
}
