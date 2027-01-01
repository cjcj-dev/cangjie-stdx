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

@Test
func testChunkPrefixAndFallback(): Unit {
    let sock = CountingPipeSocket(["aF\r\n0000\r\nF;ext=1\r\n".toArray(), "1\r".toArray(), "\n".toArray()])
    let conn = BufferedConn(sock)
    conn.logger = mutexLogger()
    conn.fill()
    let reader = conn.bufferedReader
    @Expect(reader.tryChunkSize(), Some(175i64))
    @Expect(reader.tryChunkSize(), Some(0i64))
    @Expect(reader.tryChunkSize().isNone(), true)
    @Expect(conn.readLine(strictCrlf: true).toString(), "F;ext=1")
    conn.fill()
    @Expect(reader.tryChunkSize().isNone(), true)
    @Expect(conn.readLine(strictCrlf: true).toString(), "1")
    let expected = StringBuilder()
    for (n in [0, 1, 15, 16, 255, 256, 4095, 4096, 65536]) {
        let payload = Array<Byte>(n, repeat: b'x')
        conn.writeChunk(payload)
        if (n > 0) {
            expected.append(n.toHexString())
            expected.append("\r\n")
            expected.append(String.fromUtf8(payload))
            expected.append("\r\n")
        }
    }
    @Expect(sock.writtenString(), expected.toString())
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

@Test
public class Http1ReuseTest {
    @TestCase
    public func retainedRequestsAcrossRefills(): Unit {
        // Some contexts are first accessed after close. Others exercise first
        // value lookup, expansion to full collections, mutation and draining.
        let batches = Array<Array<Byte>>(128, { i =>
            ("POST /test?i=${i} HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n" +
             "Content-Type: application/x-www-form-urlencoded\r\nX-Seq: ${i}\r\n\r\na=123" +
             "GET /test?i=${i} HTTP/1.1\r\nHost: b\r\nX-Seq: \t \r\nx-SEQ: ${i} \r\n" +
             "X-Seq: extra\r\nCookie: id=${i}\r\nAuthorization: own-${i}\r\n\r\n" +
             "PATCH /test HTTP/1.1\r\nHost: c\r\nTransfer-Encoding: chunked\r\nTrailer: X-End\r\n\r\n" +
             "2\r\nab\r\n1\r\nc\r\n0\r\nX-End: ${i}\r\n\r\n" +
             "GET /test HTTP/1.1\r\nHost: d\r\n\r\n").toArray()
        })
        let sock = CountingPipeSocket(batches)
        let contexts = ArrayList<HttpContext>()
        let seenValues = ArrayList<Collection<String>>()
        let read = Array<Byte>(16, repeat: 0)
        runMockServer(sock, { ctx =>
            let n = contexts.size
            contexts.add(ctx)
            let req = ctx.request
            if (n % 4 == 0 && n % 8 == 0) {
                if (req.form.get("a") != "123") { throw Exception("form body") }
            }
            if (n % 4 == 1) {
                let h = req.headers
                if (h.getFirst("X-SEQ") != (n / 4).toString()) { throw Exception("first value") }
                if (n % 8 == 1) {
                    seenValues.add(h.get("x-seq"))
                    h.set("X-Private", "retained")
                }
                if (contexts[n - 1].request.headers.getFirst("Host") != "a") {
                    throw Exception("previous request changed")
                }
            }
            if (n % 4 == 2 && n % 8 == 2) {
                if (req.body.read(read[..1]) != 1 || read[0] != b'a') { throw Exception("chunk") }
            }
            ctx.responseBuilder.header("Content-Type", "text/plain").body("ok")
        })
        @Assert(contexts.size, batches.size * 4)
        @Assert(seenValues.size, batches.size / 2)
        for (values in seenValues) {
            @Expect(values.size, 2)
        }
        for (i in 0..batches.size) {
            let post = contexts[4 * i].request
            let get = contexts[4 * i + 1].request
            let patch = contexts[4 * i + 2].request
            let empty = contexts[4 * i + 3].responseBuilder.build().request.getOrThrow()
            @Expect(post.method, "POST")
            @Expect(post.bodySize, Some(5i64))
            @Expect(post.body.read(read), 0)
            @Expect(post.headers.getFirst("X-Seq"), Some(i.toString()))
            @Expect(get.method, "GET")
            @Expect(get.url.path, "/test")
            @Expect(get.form.get("i"), Some(i.toString()))
            @Expect(get.headers.getFirst("cookie"), Some("id=${i}"))
            @Expect(get.headers.getFirst("Authorization"), Some("own-${i}"))
            @Expect(get.headers.getFirst("Content-Length").isNone(), true)
            @Expect(get.headers.getFirst("X-Private").isSome(), i % 2 == 0)
            @Expect(get.headers.get("X-Seq").size, 2)
            @Expect(get.toString().startsWith("GET /test?i=${i} HTTP/1.1\r\n"), true)
            @Expect(patch.method, "PATCH")
            @Expect(patch.bodySize, Some(3i64))
            @Expect(patch.body.read(read), 0)
            @Expect(patch.trailers.getFirst("X-End"), Some(i.toString()))
            @Expect(patch.headers.getFirst("Content-Length"), Some("3"))
            @Expect(empty.method, "GET")
            @Expect(empty.bodySize, Some(0i64))
            @Expect(empty.body.read(read), 0)
            @Expect(empty.form.get("i").isNone(), true)
            @Expect(empty.trailers.isEmpty(), true)
            @Expect(empty.headers.toString(), "host: d\r\n\r\n")
            @Expect(empty.headers.headerMask, HDR_MASK_HOST)
            @Expect(refEq(empty.headers, get.headers), false)
            @Expect(refEq(empty, get), false)
        }
    }

    @TestCase
    public func detachedIndexAndMutation(): Unit {
        let batch = ("GET /test HTTP/1.1\r\nX-One: 11\r\nHost: a\r\nConnection: keep-alive\r\n\r\n" +
            "GET /test HTTP/1.1\r\nX-Two: 22\r\nHost: b\r\nConnection: keep-alive\r\n\r\n" +
            "GET /test HTTP/1.1\r\nX-End: 33\r\nHost: c\r\nConnection: close\r\n\r\n").toArray()
        let sock = CountingPipeSocket([batch])
        let saved = ArrayList<HttpContext>()
        runMockServer(sock, { ctx =>
            saved.add(ctx)
            ctx.responseBuilder.body("ok")
        })
        @Assert(saved.size, 3)
        let a = saved[0].request
        let b = saved[1].request
        let c = saved[2].request
        @Assert(a.pendingFields.isSome())
        @Assert(b.pendingFields.isSome())
        @Expect(a.headers.getFirst("X-ONE"), Some("11"))
        @Expect(a.headers.getFirst("x-two").isNone(), true)
        @Expect(b.headers.getFirst("x-two"), Some("22"))
        @Expect(b.headers.getFirst("x-one").isNone(), true)
        @Expect(c.isPersistent, false)
        @Expect(c.headers.getFirst("host"), Some("c"))
        @Expect(c.isPersistent, false)
        a.headers.add("X-One", "more")
        b.headers.set("Connection", "close")
        c.headers.del("connection")
        @Expect(a.isPersistent, true)
        @Expect(b.isPersistent, false)
        @Expect(c.isPersistent, true)
        @Expect(a.headers.get("x-one").size, 2)
        @Expect(HttpRequestBuilder(b).build().headers.getFirst("Host"), Some("b"))
        @Expect(c.headers.getFirst("X-End"), Some("33"))
    }

    @TestCase
    public func generatedLengthViewsAndReset(): Unit {
        let h = HttpHeaders()
        h.setGeneratedLength(Int64.Max)
        @Expect(h.toString(), "content-length: 9223372036854775807\r\n\r\n")
        @Expect(h.clone().getFirst("content-length"), Some(Int64.Max.toString()))
        h.setGeneratedLength(123)
        h.del("Content-Length")
        @Expect(h.isEmpty(), true)
        @Expect(h.slot(HDR_CONTENT_LENGTH).isNone(), true)
        h.setGeneratedLength(9)
        h.set("content-length", "456")
        @Expect(h.getFirst("content-length"), Some("456"))
        h.setGeneratedLength(789)
        h.reset()
        @Expect(h.headerMask, 0u64)
        @Expect(h.slot(HDR_CONTENT_LENGTH).isNone(), true)
        @Expect(h.simpleResponse(), true)
    }

    @TestCase
    public func malformedHeadAfterDeferredResponse(): Unit {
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

    @TestCase
    public func statusAndLengthTemplates(): Unit {
        let codes: Array<UInt16> = [200, 204, 400, 404, 500, 201]
        for (len in [0, 9, 10, 99, 100, 256, 257, 999, 1000, 9999, 10000, 17000]) {
            let payload = "p" * len
            let sock = CountingPipeSocket([("GET /test HTTP/1.1\r\nHost: a\r\n\r\n" * codes.size).toArray()])
            let saved = ArrayList<HttpResponseBuilder>()
            runMockServer(sock, { ctx =>
                let code = codes[saved.size]
                saved.add(ctx.responseBuilder)
                ctx.responseBuilder.status(code).header("Content-Type", "text/plain").body(payload)
            })
            @Assert(saved.size, codes.size)
            let wire = sock.writtenString()
            var pos = 0
            for (i in 0..codes.size) {
                let code = codes[i]
                let status = "HTTP/1.1 ${code} " + STATUS_TEXT.get(code).getOrThrow() + "\r\n"
                let end = wire.indexOf("\r\n\r\n", pos).getOrThrow()
                let head = wire[pos..end + 4]
                @Expect(head.startsWith(status + "connection: keep-alive\r\n"), true)
                @Expect(head.contains("content-type: text/plain\r\n"), true)
                let headers = saved[i].build().headers
                pos = end + 4
                if (code == 204) {
                    @Expect(head.contains("content-length:"), false)
                    @Expect(headers.getFirst("Content-Length").isNone(), true)
                } else {
                    @Expect(head.contains("content-length: ${len}\r\n"), true)
                    @Expect(headers.getFirst("Content-Length"), Some(len.toString()))
                    @Expect(wire[pos..pos + len], payload)
                    pos += len
                }
            }
            @Expect(pos, wire.size)
        }
    }

    @TestCase
    public func retainedWriterAndUpgrade(): Unit {
        let sock = CountingPipeSocket([("GET /test HTTP/1.1\r\nHost: a\r\nX-Old: stream\r\n\r\n" +
            "GET /test HTTP/1.1\r\nHost: b\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\nNEXT").toArray()])
        let saved = ArrayList<HttpContext>()
        let handoff = ArrayList<StreamingSocket>()
        runMockServer(sock, { ctx =>
            saved.add(ctx)
            if (saved.size == 1) {
                ctx.responseBuilder.header("Content-Length", "3")
                let writer = HttpResponseWriter(ctx)
                writer.write("ab".toArray())
                writer.write("c".toArray())
            } else {
                HttpResponseWriter(saved[0]).write("stale".toArray())
                ctx.responseBuilder.header("Connection", "Upgrade").header("Upgrade", "websocket")
                handoff.add(upgrade(ctx))
            }
        })
        @Assert(saved.size, 2)
        @Expect(saved[0].request.headers.getFirst("X-Old"), Some("stream"))
        @Expect(saved[1].request.headers.getFirst("X-Old").isNone(), true)
        @Expect(sock.writtenString().contains("\r\n\r\nabcHTTP/1.1 101 Switching Protocols\r\n"), true)
        let next = Array<Byte>(4, repeat: 0)
        let peer = handoff[0]
        @Expect(peer.read(next), 4)
        @Expect(String.fromUtf8(next), "NEXT")
        peer.close()
    }
}
