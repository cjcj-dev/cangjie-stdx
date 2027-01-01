/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.ArrayList
import std.net.*
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private class CountingPipeSocket <: StreamingSocket {
    private let chunks: Array<Array<Byte>>
    private var chunkIdx = 0
    private var chunkOff = 0
    let readCalls = AtomicInt64(0)
    let writeCalls = AtomicInt64(0)
    let written = ArrayList<Byte>()
    var writesBeforeSecondRead: Int64 = -1
    private var _closed = false

    init(chunks: Array<Array<Byte>>) {
        this.chunks = chunks
    }

    public prop localAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 0) }
    }
    public prop remoteAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 0) }
    }
    public mut prop readTimeout: ?Duration {
        get() { None }
        set(_) {}
    }
    public mut prop writeTimeout: ?Duration {
        get() { None }
        set(_) {}
    }

    public func read(buf: Array<Byte>): Int64 {
        let call = readCalls.fetchAdd(1) + 1
        if (call == 2 && writesBeforeSecondRead < 0) {
            writesBeforeSecondRead = writeCalls.load()
        }
        while (chunkIdx < chunks.size) {
            let cur = chunks[chunkIdx]
            let rem = cur.size - chunkOff
            if (rem == 0) {
                chunkIdx++
                chunkOff = 0
                continue
            }
            let n = min(buf.size, rem)
            cur.copyTo(buf, chunkOff, 0, n)
            chunkOff += n
            return n
        }
        return 0
    }

    public func write(payload: Array<Byte>): Unit {
        writeCalls.fetchAdd(1)
        written.add(all: payload)
    }

    public func close(): Unit { _closed = true }
    public func isClosed(): Bool { _closed }
    public func toString(): String { "CountingPipeSocket" }

    func writtenString(): String {
        String.fromUtf8(written.toArray())
    }
}

private func runMockServer(sock: CountingPipeSocket, handler: (HttpContext) -> Unit): Unit {
    let srv = ServerBuilder().addr("127.0.0.1").port(0).build()
    srv.logger.level = LogLevel.OFF
    let svc = HttpServer1(sock)
    svc.server = srv
    srv.distributor.register("/test", handler)
    svc.serve()
}

@Test
class ResponseCoalescingPipelineTest {
    @TestCase
    func testCoalescedChunkedWithTrailersSingleWrite(): Unit {
        let reqClose = "GET /test HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".toArray()
        let sock = CountingPipeSocket([reqClose])
        runMockServer(sock, { ctx =>
            ctx.responseBuilder
                .header("Transfer-Encoding", "chunked")
                .header("Trailer", "X-Checksum")
                .trailer("X-Checksum", "deadbeef")
                .body("hello-chunked-coalesced")
        })

        @Expect(sock.writeCalls.load(), 1)
        let wire = sock.writtenString()
        @Expect(wire.startsWith("HTTP/1.1 200 OK\r\n"), true)
        @Expect(wire.contains("transfer-encoding: chunked\r\n"), true)
        @Expect(wire.contains("\r\n\r\n17\r\nhello-chunked-coalesced\r\n0\r\nx-checksum: deadbeef\r\n\r\n"), true)
    }

    @TestCase
    func testPipelinedKeepAliveDrainSingleReadAndSingleWrite(): Unit {
        let count = 8
        let sb = StringBuilder(1024)
        for (i in 0..count) {
            sb.append("GET /test HTTP/1.1\r\nHost: localhost\r\nX-Seq: ")
            sb.append(i)
            sb.append("\r\n\r\n")
        }
        let sock = CountingPipeSocket([sb.toString().toArray()])
        let seen = AtomicInt64(0)
        runMockServer(sock, { ctx =>
            let seq = ctx.request.headers.getFirst("X-Seq") ?? "missing"
            seen.fetchAdd(1)
            ctx.responseBuilder.body("resp-${seq}!")
        })
        @Expect(seen.load(), count)

        @Expect(sock.readCalls.load(), 2)

        @Expect(sock.writeCalls.load(), 1)
        let wire = sock.writtenString()
        var pos = 0
        for (i in 0..count) {
            let tag = "resp-${i}!"
            let found = wire.indexOf(tag, pos)
            @Expect(found.isSome(), true)
            pos = found.getOrThrow() + tag.size
        }
    }

    @TestCase
    func testPartialPipelinedRequestFlushesFirstResponseWithoutDeadlock(): Unit {
        // Chunk 1 carries complete request #1 + only a partial request #2.

        let chunk1 = ("GET /test HTTP/1.1\r\nHost: localhost\r\nX-Seq: 1\r\n\r\n" +
            "GET /test HTTP/1.1\r\nHo").toArray()
        let chunk2 = "st: localhost\r\nX-Seq: 2\r\nConnection: close\r\n\r\n".toArray()
        let sock = CountingPipeSocket([chunk1, chunk2])
        runMockServer(sock, { ctx =>
            let seq = ctx.request.headers.getFirst("X-Seq") ?? "0"
            ctx.responseBuilder.body("part-${seq}")
        })

        @Expect(sock.writesBeforeSecondRead, 1)
        @Expect(sock.writeCalls.load(), 2)
        let wire = sock.writtenString()
        @Expect(wire.contains("part-1"), true)
        @Expect(wire.contains("part-2"), true)
    }

    @TestCase
    func testPipelinedConnectionCloseStopsBatchCleanly(): Unit {
        let reqs = ("GET /test HTTP/1.1\r\nHost: localhost\r\nX-Seq: 1\r\n\r\n" +
            "GET /test HTTP/1.1\r\nHost: localhost\r\nX-Seq: 2\r\nConnection: close\r\n\r\n" +
            "GET /test HTTP/1.1\r\nHost: localhost\r\nX-Seq: 3\r\n\r\n").toArray()
        let sock = CountingPipeSocket([reqs])
        let handled = AtomicInt64(0)
        runMockServer(sock, { ctx =>
            handled.fetchAdd(1)
            let seq = ctx.request.headers.getFirst("X-Seq") ?? "0"
            ctx.responseBuilder.body("close-seq-${seq}")
        })
        @Expect(handled.load(), 2)

        @Expect(sock.writeCalls.load(), 1)
        let wire = sock.writtenString()
        @Expect(wire.contains("close-seq-1"), true)
        @Expect(wire.contains("close-seq-2"), true)
        @Expect(wire.contains("close-seq-3"), false)
        @Expect(sock.isClosed(), true)
    }

    @TestCase
    func malformedHeadAfterDeferredResponse(): Unit {
        for (invalid in ["Host: a\r\nHost: b", "Host: a\r\nContent-Length: invalid", "X-No-Host: yes"]) {
            let sock = CountingPipeSocket([("GET /test HTTP/1.1\r\nHost: first\r\nCookie: private\r\n\r\n" +
                "POST /test HTTP/1.1\r\n${invalid}\r\n\r\n" +
                "GET /test HTTP/1.1\r\nHost: third\r\n\r\n").toArray()])
            let saved = ArrayList<HttpContext>()
            runMockServer(sock, { ctx =>
                saved.add(ctx)
                ctx.responseBuilder.body("first")
            })
            @Assert(saved.size, 1)
            @Expect(saved[0].request.headers.getFirst("cookie"), Some("private"))
            @Expect(sock.writtenString().contains("\r\n\r\nfirstHTTP/1.1 400 Bad Request\r\n"), true)
            @Expect(sock.isClosed(), true)
        }
    }
}
