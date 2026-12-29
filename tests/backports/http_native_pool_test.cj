/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj on Linux.
package stdx.net.http

import std.net.*
import std.sync.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private func drainNativeWindows(): Int64 {
    httpWindows.drain()
    httpBodies.drain()
    return NativeBuf.liveBytes.load()
}

// Allow the serving coroutine to unwind after EOF, including on busy CI.
private func waitForRelease(): Int64 {
    let deadline = MonoTime.now() + Duration.second * 3
    while (drainNativeWindows() != 0 && MonoTime.now() < deadline) {
        sleep(Duration.millisecond * 5)
    }
    return drainNativeWindows()
}

private func readPoolReply(socket: TcpSocket, body: String): Unit {
    let buf = Array<Byte>(body.size + 1024, repeat: 0)
    var used = 0
    while (used < buf.size) {
        let n = socket.read(buf[used..])
        if (n == 0) {
            break
        }
        used += n
        let reply = String.fromUtf8(buf[..used])
        if (reply.startsWith("HTTP/1.1 200 OK\r\n") && reply.endsWith("\r\n\r\n" + body)) {
            return
        }
    }
    throw Exception("Incomplete or corrupt HTTP response")
}

@Test
func httpNativeWindowLifetime() {
    let ready = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    let big = String.fromUtf8(Array<Byte>(16384, repeat: b'x'))
    server.distributor.register("/", { ctx => ctx.responseBuilder.body("ok") })
    server.distributor.register("/big", { ctx => ctx.responseBuilder.body(big) })
    let serving = spawn { server.serve() }
    try {
        for (_ in 0..1000 where !ready.load()) {
            sleep(Duration.millisecond * 5)
        }
        @Assert(ready.load())
        let get = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".toArray()
        let large = "GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n".toArray()
        try (socket = TcpSocket("127.0.0.1", server.port)) {
            socket.connect()
            socket.readTimeout = Duration.second * 5
            socket.write(large)
            readPoolReply(socket, big)
            // Drain only unowned storage. Each attached window would
            // still count here, even if a pool shard had room for it.
            sleep(Duration.millisecond * 80)
            @Assert(waitForRelease(), 0)
            socket.write(get[..1])
            sleep(Duration.millisecond * 70)
            socket.write(get[1..])
            readPoolReply(socket, "ok")
            socket.write(large)
            readPoolReply(socket, big)
        }
        @Assert(waitForRelease(), 0)

        let closeReq = "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".toArray()
        let workers = Array<Future<Unit>>(20, {_ =>
            spawn {
                for (i in 0..500) {
                    try (socket = TcpSocket("127.0.0.1", server.port)) {
                        socket.connect(timeout: Duration.second * 5)
                        socket.readTimeout = Duration.second * 5
                        // Mix EOF before a request, client disconnect and
                        // server-initiated close. Exercise both send sizes.
                        match (i % 10) {
                            case 0 => ()
                            case 1 =>
                                socket.write(large)
                                readPoolReply(socket, big)
                            case _ =>
                                socket.write(closeReq)
                                readPoolReply(socket, "ok")
                        }
                    }
                }
            }
        })
        for (worker in workers) {
            worker.get()
        }
    } finally {
        server.close()
        serving.get()
    }
    @Assert(waitForRelease(), 0)
}

@Test
func httpDateSnapshot() {
    let first = currentHttpDate()
    let original = first.headerStr.toArray()
    @Assert(first.headerBytes.size, 29)
    @Assert(String.fromUtf8(first.headerBytes), first.headerStr)
    sleep(Duration.millisecond * 1050)
    let second = currentHttpDate()
    @Assert(second.epochSecond > first.epochSecond)
    @Assert(second.headerStr != first.headerStr)
    @Assert(first.headerBytes, original)
    let scratch = "xxx, xx xxx xxxxxxxxxxxxxxxxxxxxxx xx:xx:xx GMT".toArray()
    let stamp = DateTime.ofEpoch(second: second.epochSecond, nanosecond: 0)
    @Assert(getRFC1123String(scratch, t: stamp).toString(), second.headerStr)
}

@Test
func httpWindowHandoff() {
    let ready = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0)
        .httpKeepAliveTimeout(Duration.millisecond * 250).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    server.distributor.register("/", { ctx =>
        ctx.responseBuilder.header("Content-Length", "2")
        HttpResponseWriter(ctx).write("ok".toArray())
    })
    server.distributor.register("/switch", { ctx =>
        try (socket = upgrade(ctx)) {
            socket.readTimeout = Duration.second * 3
            let echo = Array<Byte>(4, repeat: 0)
            var used = 0
            while (used < echo.size) {
                let n = socket.read(echo[used..])
                if (n == 0) {
                    break
                }
                used += n
            }
            socket.write(echo)
        }
    })
    let serving = spawn { server.serve() }
    try {
        for (_ in 0..1000 where !ready.load()) {
            sleep(Duration.millisecond * 5)
        }
        @Assert(ready.load())
        // The configured keep-alive deadline still applies after releasing
        // the native windows. The writer uses the default write timeout.
        try (socket = TcpSocket("127.0.0.1", server.port)) {
            socket.connect()
            socket.readTimeout = Duration.second * 3
            socket.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n".toArray())
            readPoolReply(socket, "ok")
            @Assert(socket.read(Array<Byte>(1, repeat: 0)), 0)
        }
        try (socket = TcpSocket("127.0.0.1", server.port)) {
            socket.connect()
            socket.readTimeout = Duration.second * 5
            let head = "GET /switch HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\n"
            socket.write((head + "ping").toArray())
            let buf = Array<Byte>(1024, repeat: 0)
            var used = 0
            while (used < buf.size) {
                let n = socket.read(buf[used..])
                if (n == 0) {
                    break
                }
                used += n
            }
            let wire = String.fromUtf8(buf[..used])
            @Assert(wire.startsWith("HTTP/1.1 101 "))
            @Assert(wire.endsWith("\r\n\r\nping"))
        }
    } finally {
        server.close()
        serving.get()
    }
    @Assert(waitForRelease(), 0)
}
