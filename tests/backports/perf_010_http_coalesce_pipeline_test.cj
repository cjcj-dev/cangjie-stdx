/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test -O2 alongside src/stdx/net/http/*.cj on Linux.
// Covers Opt-4: zero-alloc coalesced HTTP/1.1 response writeout (small, medium,
// chunked+trailers) and pipelined keep-alive request draining & batch writeout.
package stdx.net.http

import std.collection.ArrayList
import std.net.*
import std.sync.{AtomicBool, AtomicInt64}
import std.time.*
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
public class Perf010HttpCoalescePipelineTest {
    @TestCase
    public func testCoalescedSmallAndMediumResponsesSingleWrite(): Unit {
        // Small response (24B body): 1 single write call (status + headers + body).
        let reqClose = "GET /test HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".toArray()
        let sockSmall = CountingPipeSocket([reqClose])
        runMockServer(sockSmall, { ctx =>
            ctx.responseBuilder.header("X-Mode", "small").body("small-coalesced-payload!")
        })
        @Expect(sockSmall.writeCalls.load(), 1)
        let outSmall = sockSmall.writtenString()
        @Expect(outSmall.startsWith("HTTP/1.1 200 OK\r\n"), true)
        @Expect(outSmall.contains("x-mode: small\r\n"), true)
        @Expect(outSmall.endsWith("\r\n\r\nsmall-coalesced-payload!"), true)

        // Medium response (8 KiB body, > WRITE_CHUNK_SIZE=4096): STILL 1 single coalesced write!
        let mediumPayload = "M" * 8192
        let sockMed = CountingPipeSocket([reqClose])
        runMockServer(sockMed, { ctx =>
            ctx.responseBuilder.body(mediumPayload)
        })
        @Expect(sockMed.writeCalls.load(), 1)
        let outMed = sockMed.writtenString()
        @Expect(outMed.contains("content-length: 8192\r\n"), true)
        @Expect(outMed.endsWith("\r\n\r\n" + mediumPayload), true)
    }

    @TestCase
    public func testCoalescedChunkedWithTrailersSingleWrite(): Unit {
        let reqClose = "GET /test HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".toArray()
        let sock = CountingPipeSocket([reqClose])
        runMockServer(sock, { ctx =>
            ctx.responseBuilder
                .header("Transfer-Encoding", "chunked")
                .header("Trailer", "X-Checksum")
                .trailer("X-Checksum", "deadbeef")
                .body("hello-chunked-coalesced")
        })
        // Status + headers + chunk-size + chunk-data + 0\r\n + trailers in ONE write!
        @Expect(sock.writeCalls.load(), 1)
        let wire = sock.writtenString()
        @Expect(wire.startsWith("HTTP/1.1 200 OK\r\n"), true)
        @Expect(wire.contains("transfer-encoding: chunked\r\n"), true)
        @Expect(wire.contains("\r\n\r\n17\r\nhello-chunked-coalesced\r\n0\r\nx-checksum: deadbeef\r\n\r\n"), true)
    }

    @TestCase
    public func testPipelinedKeepAliveDrainSingleReadAndSingleWrite(): Unit {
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
        // 1 read for all 8 pipelined requests + 1 EOF read; ZERO redundant reads!
        @Expect(sock.readCalls.load(), 2)
        // ALL 8 pipelined responses coalesced into 1 single write call!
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
    public func testPartialPipelinedRequestFlushesFirstResponseWithoutDeadlock(): Unit {
        // Chunk 1 carries complete request #1 + only a partial request #2.
        // Server MUST flush response #1 BEFORE calling read() for chunk 2!
        let chunk1 = ("GET /test HTTP/1.1\r\nHost: localhost\r\nX-Seq: 1\r\n\r\n" +
            "GET /test HTTP/1.1\r\nHo").toArray()
        let chunk2 = "st: localhost\r\nX-Seq: 2\r\nConnection: close\r\n\r\n".toArray()
        let sock = CountingPipeSocket([chunk1, chunk2])
        runMockServer(sock, { ctx =>
            let seq = ctx.request.headers.getFirst("X-Seq") ?? "0"
            ctx.responseBuilder.body("part-${seq}")
        })
        // Response #1 was flushed BEFORE the second read() blocked!
        @Expect(sock.writesBeforeSecondRead, 1)
        @Expect(sock.writeCalls.load(), 2)
        let wire = sock.writtenString()
        @Expect(wire.contains("part-1"), true)
        @Expect(wire.contains("part-2"), true)
    }

    @TestCase
    public func testPipelinedConnectionCloseStopsBatchCleanly(): Unit {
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
        // Both response #1 (deferred) and response #2 (Connection: close) flushed in ONE write!
        @Expect(sock.writeCalls.load(), 1)
        let wire = sock.writtenString()
        @Expect(wire.contains("close-seq-1"), true)
        @Expect(wire.contains("close-seq-2"), true)
        @Expect(wire.contains("close-seq-3"), false)
        @Expect(sock.isClosed(), true)
    }

    @TestCase
    public func testLiveTcpCoalescedMediumLargeChunkedAndPipelinedBatch(): Unit {
        let ready = AtomicBool(false)
        let server = ServerBuilder().addr("127.0.0.1").port(0).build()
        server.logger.level = LogLevel.OFF
        server.afterBind({ => ready.store(true) })
        let medBody = ("B" * 8192).toArray()
        let largeBody = ("L" * 24576).toArray()
        server.distributor.register("/small", { ctx =>
            let seq = ctx.request.headers.getFirst("X-Seq") ?? "0"
            ctx.responseBuilder.body("ok-${seq};")
        })
        server.distributor.register("/medium", { ctx =>
            ctx.responseBuilder.body(medBody)
        })
        server.distributor.register("/large", { ctx =>
            ctx.responseBuilder.body(largeBody)
        })
        server.distributor.register("/chunked", { ctx =>
            ctx.responseBuilder
                .header("Transfer-Encoding", "chunked")
                .header("Trailer", "X-Tag")
                .trailer("X-Tag", "t1")
                .body("chunked-live-body")
        })
        server.distributor.register("/echo", { ctx =>
            let buf = Array<Byte>(64, repeat: 0)
            let n = ctx.request.body.read(buf)
            ctx.responseBuilder.body(buf[..n])
        })
        let srvLoop = spawn { server.serve() }
        try {
            for (_ in 0..1000 where !ready.load()) { sleep(Duration.millisecond * 2) }
            try (sock = TcpSocket("127.0.0.1", server.port)) {
                sock.connect()
                sock.readTimeout = Duration.second * 5
                // 1. 16 pipelined small GET requests on one keep-alive TCP connection
                let pipeSb = StringBuilder(1024)
                for (i in 0..16) {
                    pipeSb.append("GET /small HTTP/1.1\r\nHost: localhost\r\nX-Seq: ${i}\r\n\r\n")
                }
                sock.write(pipeSb.toString().toArray())
                let allSmall = ArrayList<Byte>()
                let tmp = Array<Byte>(4096, repeat: 0)
                while (true) {
                    let n = sock.read(tmp)
                    @Expect(n > 0, true)
                    allSmall.add(all: tmp[..n])
                    let s = String.fromUtf8(allSmall.toArray())
                    if (s.contains("ok-15;")) { break }
                }
                let smallText = String.fromUtf8(allSmall.toArray())
                var idx = 0
                for (i in 0..16) {
                    let found = smallText.indexOf("ok-${i};", idx)
                    @Expect(found.isSome(), true)
                    idx = found.getOrThrow() + 4
                }

                // 2. Pipelined POST with bodies + medium 8 KiB + chunked + large 24 KiB + close
                let mixed = ("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nALPHA" +
                    "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\nBETA" +
                    "GET /medium HTTP/1.1\r\nHost: localhost\r\n\r\n" +
                    "GET /chunked HTTP/1.1\r\nHost: localhost\r\n\r\n" +
                    "GET /large HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n").toArray()
                sock.write(mixed)
                let rest = ArrayList<Byte>()
                while (true) {
                    let n = sock.read(tmp)
                    if (n <= 0) { break }
                    rest.add(all: tmp[..n])
                }
                let restStr = String.fromUtf8(rest.toArray())
                @Expect(restStr.contains("\r\n\r\nALPHA"), true)
                @Expect(restStr.contains("\r\n\r\nBETA"), true)
                @Expect(restStr.contains("content-length: 8192\r\n"), true)
                @Expect(restStr.contains("11\r\nchunked-live-body\r\n0\r\nx-tag: t1\r\n\r\n"), true)
                @Expect(restStr.contains("content-length: 24576\r\n"), true)
                @Expect(restStr.endsWith("L" * 24576), true)
            }
        } finally {
            server.close()
            srvLoop.get()
        }
    }
}
