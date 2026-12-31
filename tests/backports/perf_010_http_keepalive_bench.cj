/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Build with cjc -O2 against the HTTP library under test. Time complete TCP
// exchanges (including all responses in a pipeline) using a monotonic clock.
import std.net.*
import std.sync.AtomicBool
import std.time.MonoTime
import stdx.log.LogLevel
import stdx.net.http.*

private func measure(port: UInt16, depth: Int64, rounds: Int64): Unit {
    let common = "Host: api.example.org\r\nConnection: keep-alive\r\nUser-Agent: client/1.1\r\n" +
        "Accept: application/json\r\nAccept-Encoding: gzip, br\r\nCookie: theme=dark\r\n"
    let requests = Array<Array<Byte>>(4, { batch =>
        let packet = StringBuilder()
        for (i in 0..depth) {
            let seq = batch * depth + i
            let post = seq % 4 == 3
            packet.append(if (post) { "POST /items " } else { "GET /items " })
            packet.append("HTTP/1.1\r\n" + common + "X-Request-Id: ${seq}\r\n")
            packet.append(if (post) { "Content-Length: 4\r\n\r\ndata" } else { "\r\n" })
        }
        packet.toString().toArray()
    })
    let prefix = "HTTP/1.1 200 OK\r\nconnection: keep-alive\r\ncontent-length: 512\r\ncontent-type: text/plain\r\ndate: "
    let size = prefix.size + 29 + 4 + 512
    let reply = Array<Byte>(depth * size, repeat: 0)
    try (sock = TcpSocket("127.0.0.1", port)) {
        sock.connect()
        sock.readTimeout = Duration.second * 5
        for (sample in 0..6) {
            let batches = if (sample == 0) { rounds / 4 } else { rounds }
            let start = MonoTime.now()
            for (batch in 0..batches) {
                sock.write(requests[batch % 4])
                var used = 0
                while (used < reply.size) {
                    let n = sock.read(reply[used..])
                    if (n <= 0) { throw Exception("Incomplete response") }
                    used += n
                }
                for (i in 0..depth) {
                    let offset = i * size
                    if (reply[offset + 9] != b'2' || reply[offset + size - 1] != b'x') {
                        throw Exception("Unexpected response")
                    }
                }
            }
            let us = Float64((MonoTime.now() - start).toMicroseconds())
            if (sample > 0) {
                let rps = Float64(batches * depth) * 1_000_000.0 / us
                println("depth=${depth} sample=${sample} requests=${batches * depth} rps=${rps} batch_us=${us / Float64(batches)}")
            }
        }
    }
}

main(): Unit {
    let ready = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    let payload = ("x" * 512).toArray()
    server.distributor.register("/items", { ctx =>
        if (ctx.request.headers.getFirst("X-Request-Id").isNone()) { throw Exception("Missing ID") }
        ctx.responseBuilder.header("Content-Type", "text/plain").body(payload)
    })
    let serving = spawn { server.serve() }
    try {
        for (_ in 0..1000 where !ready.load()) { sleep(Duration.millisecond * 2) }
        measure(server.port, 1, 10000)
        measure(server.port, 16, 4000)
    } finally {
        server.close()
        serving.get()
    }
}
