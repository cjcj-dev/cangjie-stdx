/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Run against dynamic stdx. Exercise pipelined requests and reentrant logging
// on the same TCP connection, including the order of the generated fields.
import std.io.*
import std.net.*
import std.sync.*
import stdx.log.*
import stdx.net.http.*

private func check(ok: Bool, message: String): Unit {
    if (!ok) {
        throw Exception(message)
    }
}

private let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "CUSTOM"]

private func target(i: Int64): String {
    "/check?user=${i}&padding=" + (if (i == 2) { "a" * 4300 } else { "b" })
}

private func field(i: Int64): String {
    "é-${i}-" + (if (i == 4) { "x" * 5000 } else { "y" })
}

private class ResponseLogger <: Logger {
    var current: ?HttpContext = None
    var original = HttpHeaders()
    var bytes = "ok\r\n".toArray()
    var exchange = 0
    var stage = 0
    var threshold = LogLevel.ALL

    public mut prop level: LogLevel {
        get() { threshold }
        set(v) { threshold = v }
    }
    public func withAttrs(_: Array<Attr>): Logger { this }
    public func close(): Unit {}
    public func isClosed(): Bool { false }

    func handle(ctx: HttpContext): Unit {
        if (let Some(prev) <- current) {
            check(prev.request.headers.getFirst("x-request-id") == field(exchange), "retained field changed")
            check(prev.request.toString().startsWith("${methods[exchange - 1]} ${target(exchange)} HTTP/1.1\r\n"),
                "retained request line changed")
            check(stage == 5, "missing response log")
            check(!refEq(prev.request, ctx.request) && !refEq(prev.request.url, ctx.request.url) &&
                !refEq(prev.request.headers, ctx.request.headers) && !refEq(prev.responseBuilder, ctx.responseBuilder),
                "mutable exchange state was shared")
            check(original.getFirst("content-length") == "4", "retained headers lost length")
        }
        stage = 0
        exchange++
        check(ctx.request.method == methods[exchange - 1], "unexpected method")
        check(ctx.request.headers.getFirst("X-Request-Id") == field(exchange), "invalid extension")
        check(ctx.request.headers.getFirst("Cookie") == "a=${exchange}", "invalid cookie")
        current = ctx
        original = HttpHeaders()
        original.add("Content-Type", "application/item-${exchange}")
        bytes = "ok\r\n".toArray()
        ctx.responseBuilder.status(201).setHeaders(original).body(bytes)
    }

    public func log(record: LogRecord): Unit {
        let m = record.message
        if (!m.contains("#checkResponse]") && !m.contains("#writeResponse] response:")) {
            return
        }
        let ctx = current.getOrThrow()
        stage++
        check(record.attrs.isEmpty() && record.level == LogLevel.DEBUG, m)
        check(m.startsWith("[thread#${Thread.currentThread.id}][conn#"), m)
        match (stage) {
            case 1 =>
                check(m.endsWith("raw status line: HTTP/1.1 201 Created"), m)
                if (exchange == 3) {
                    original.add("X-Raw", "one")
                    ctx.responseBuilder.setHeaders(HttpHeaders()).status(404).body("replacement")
                }
            case 2 =>
                let extra = if (exchange == 3) { "x-raw: one\r\n" } else { "" }
                check(m.endsWith("raw response headers: content-type: application/item-${exchange}\r\n${extra}\r\n"), m)
            case 3 =>
                check(m.endsWith("] status line: HTTP/1.1 201 Created"), m)
                if (exchange == 4) {
                    original.set("Content-Length", "1")
                }
            case 4 =>
                check(m.contains("] response headers: connection: keep-alive\r\n"), m)
                check(m.contains("content-length: 1\r\n") == (exchange == 4), m)
            case 5 =>
                check(m.contains("response:\r\nHTTP/1.1 201 Created\r\nconnection: keep-alive\r\ncontent-length: 4\r\n"), m)
                check(m.endsWith("\r\n\r\nbody size: 4\r\n"), m)
                if (exchange == 5) {
                    original.add("Content-Type", "second")
                    original.add("X-Wide", "w" * 5000)
                    bytes[0] = b'O'
                }
            case _ => throw Exception("replayed record: ${m}")
        }
    }
}

private func checkTargetControls(port: UInt16): Unit {
    for (b in [0u8, 1u8, 9u8, 11u8, 31u8, 127u8]) {
        try (socket = TcpSocket("127.0.0.1", port)) {
            socket.connect()
            socket.readTimeout = Duration.second * 5
            let request = "GET /it!ems HTTP/1.1\r\nHost: localhost\r\n\r\n".toArray()
            request[7] = b
            socket.write(request)
            let reply = Array<Byte>(1024, repeat: 0)
            var used = 0
            while (used < reply.size) {
                let n = socket.read(reply[used..])
                if (n == 0) { break }
                used += n
                if (String.fromUtf8(reply[..used]).endsWith("\r\n\r\nInvalid request target.")) { break }
            }
            let wire = String.fromUtf8(reply[..used])
            check(wire.startsWith("HTTP/1.1 400 Bad Request\r\n") &&
                wire.endsWith("\r\n\r\nInvalid request target."), "wrong diagnostic for target byte ${b}")
        }
    }
}

// The internal native-window test also exercises raw codes that cannot
// be passed through the public builder.
private func checkStatusRange(): Unit {
    for (status in [100u16, 599u16]) {
        check(HttpResponseBuilder().status(status).build().status == status, "valid status rejected")
    }
    for (status in [0u16, 99u16, 600u16, 999u16, 1000u16, 65535u16]) {
        try {
            HttpResponseBuilder().status(status)
            throw Exception("accepted invalid status ${status}")
        } catch (_: HttpException) {}
    }
}

// A full body window plus the header has to grow. A HEAD immediately
// before it must leave the next status line intact.
private func checkFixedLength(): Unit {
    let ready = AtomicBool(false)
    let body = "q" * 4094
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    server.distributor.register("/items", { ctx =>
        ctx.responseBuilder.status(299).header("Set-Cookie", "a=1").header("set-cookie", "b=2")
            .header("X-Reply", ctx.request.method).body(body + "\r\n")
    })
    let loop = spawn { server.serve() }
    try {
        for (_ in 0..1000 where !ready.load()) { sleep(Duration.millisecond * 5) }
        check(ready.load(), "server did not bind")
        checkTargetControls(server.port)
        try (socket = TcpSocket("127.0.0.1", server.port)) {
            socket.connect()
            socket.readTimeout = Duration.second * 5
            let tail = " /items HTTP/1.1\r\nHost: localhost\r\n\r\n"
            socket.write(("HEAD" + tail + "GET" + tail).toArray())
            let reader = StringReader(socket)
            for (method in ["HEAD", "GET"]) {
                check(reader.readln() == "HTTP/1.1 299 ", "unexpected status or HEAD body")
                var cookies = ""
                var length = false
                var reply = false
                while (true) {
                    let line = reader.readln().getOrThrow()
                    if (line.isEmpty()) { break }
                    if (line.startsWith("set-cookie: ")) { cookies += line }
                    if (line == "content-length: 4096") { length = true }
                    if (line == "x-reply: " + method) { reply = true }
                }
                check(length && reply && cookies == "set-cookie: a=1set-cookie: b=2", "wrong response fields")
            }
            check(reader.readln() == body, "truncated body")
        }
    } finally {
        server.close()
        loop.get()
    }
}

main() {
    checkStatusRange()
    checkFixedLength()
    let ready = AtomicBool(false)
    let logger = ResponseLogger()
    let server = ServerBuilder().addr("127.0.0.1").port(0).logger(logger).build()
    server.afterBind({ => ready.store(true) })
    server.distributor.register("/check", FuncHandler(logger.handle))
    let loop = spawn { server.serve() }
    try {
        for (_ in 0..1000 where !ready.load()) { sleep(Duration.millisecond * 5) }
        check(ready.load(), "server did not bind")
        try (socket = TcpSocket("127.0.0.1", server.port)) {
            socket.connect()
            socket.readTimeout = Duration.second * 5
            let requests = StringBuilder()
            for (i in 1..7) {
                requests.append("${methods[i - 1]} ${target(i)} HTTP/1.1\r\nHost: localhost\r\n")
                requests.append("x-REQUEST-id:\t${field(i)} \t\r\nCookie: a=${i}\r\nContent-Length: 3\r\n\r\nabc")
            }
            socket.write(requests.toString().toArray())
            let reader = StringReader(socket)
            for (i in 1..7) {
                check(reader.readln() == "HTTP/1.1 201 Created", "wrong status")
                check(reader.readln() == "connection: keep-alive", "wrong connection")
                check(reader.readln() == "content-length: 4", "wrong length")
                let value = "application/item-${i}" + (if (i == 5) { ",second" } else { "" })
                check(reader.readln() == "content-type: ${value}", "wrong content type")
                check(reader.readln().getOrThrow().startsWith("date: "), "missing date")
                if (i == 3) { check(reader.readln() == "x-raw: one", "lost raw callback") }
                if (i == 5) { check(reader.readln() == "x-wide: " + "w" * 5000, "truncated header") }
                check(reader.readln() == "", "wrong end of headers")
                let body = if (i == 5) { "Ok" } else { "ok" }
                check(reader.readln() == body, "stale body")
            }
        }
    } finally {
        server.close()
        loop.get()
    }
    println("PASS HTTP/1.1 response callbacks and retained contexts")
}
