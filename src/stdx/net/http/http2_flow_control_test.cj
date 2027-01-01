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
import std.io.InputStream
import std.sync.*
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.getGlobalLogger

const HTTP2_TEST_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

/* An HTTP/2 peer driven by the test: feed() is what the client reads, sent is what it wrote. */
class Http2Peer <: StreamingSocket {
    private let lock = Monitor()
    private let input = ArrayList<Byte>()
    private let sent = ArrayList<Byte>()
    private var closed = false

    public prop localAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 1) }
    }
    public prop remoteAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 443) }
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
        synchronized(lock) {
            while (input.isEmpty() && !closed) {
                lock.wait()
            }
            let n = min(buf.size, input.size)
            for (i in 0..n) {
                buf[i] = input[i]
            }
            input.remove(0..n)
            return n
        }
    }
    public func write(buf: Array<Byte>): Unit {
        synchronized(lock) {
            sent.add(all: buf)
            lock.notifyAll()
        }
    }
    public func isClosed(): Bool {
        synchronized(lock) { closed }
    }
    public func close(): Unit {
        synchronized(lock) {
            closed = true
            lock.notifyAll()
        }
    }
    public func toString(): String { "Http2Peer" }

    func feed(bytes: Array<Byte>): Unit {
        synchronized(lock) {
            input.add(all: bytes)
            lock.notifyAll()
        }
    }

    // Visit complete frames only: a socket write can end in the middle of a payload.
    private func frames(kind: Byte, visit: (Int64, Int64) -> Unit): Unit {
        synchronized(lock) {
            // only a client starts with the preface
            var at = if (sent.size > 0 && sent[0] == b'P') { HTTP2_TEST_PREFACE.size } else { 0 }
            while (at + 9 <= sent.size) {
                let len = (Int64(sent[at]) << 16) | (Int64(sent[at + 1]) << 8) | Int64(sent[at + 2])
                if (at + 9 + len > sent.size) { break }
                if (sent[at + 3] == kind) {
                    visit(at, len)
                }
                at += 9 + len
            }
        }
    }

    func streamIds(kind: Byte, flags: Byte): ArrayList<UInt32> {
        let ids = ArrayList<UInt32>()
        frames(kind, {at, _ =>
            if (sent[at + 4] == flags) {
                ids.add((UInt32(sent[at + 5] & 0x7f) << 24) | (UInt32(sent[at + 6]) << 16) |
                    (UInt32(sent[at + 7]) << 8) | UInt32(sent[at + 8]))
            }
        })
        return ids
    }

    func dataSizes(): ArrayList<Int64> {
        let sizes = ArrayList<Int64>()
        frames(0, {_, len => if (len > 0) { sizes.add(len) }})
        return sizes
    }

    func statusIndex(): Byte {
        let headers = ArrayList<Byte>()
        frames(1, {at, len => if (len > 0) { headers.add(sent[at + 9]) }})
        return if (headers.isEmpty()) { 0 } else { headers[0] }
    }

    func dataTotal(): Int64 {
        var total = 0
        for (size in dataSizes()) {
            total += size
        }
        return total
    }
}

private func flowControlFrame(kind: Byte, flags: Byte, stream: Byte, payload: Array<Byte>): Array<Byte> {
    let frame = ArrayList<Byte>([0, UInt8(payload.size >> 8), UInt8(payload.size & 0xff), kind, flags, 0, 0, 0, stream])
    frame.add(all: payload)
    return frame.toArray()
}

private func flowControlHeaders(flags: Byte, block: Array<Byte>): Array<Byte> {
    return flowControlFrame(1, flags, 1, block)
}

/* literal header field with a new name */
private func flowControlField(name: String, value: String): Array<Byte> {
    let field = ArrayList<Byte>([0, UInt8(name.size)])
    field.add(all: name.toArray())
    field.add(UInt8(value.size))
    field.add(all: value.toArray())
    return field.toArray()
}

private func flowControlStatus(status: String): Array<Byte> {
    let field = ArrayList<Byte>([8, UInt8(status.size)])
    field.add(all: status.toArray())
    return field.toArray()
}

/* initial window, a 1 MiB maximum frame size and the extended CONNECT protocol */
private func flowControlSettings(window: Int64): Array<Byte> {
    return flowControlFrame(4, 0, 0, [0, 4, 0, UInt8(window >> 16), UInt8((window >> 8) & 0xff), UInt8(window & 0xff), 0, 5,
        0, 0x10, 0, 0, 0, 8, 0, 0, 0, 1])
}

private func flowControlEngine(peer: Http2Peer, window: Int64): HttpClientEngine2 {
    peer.feed(flowControlSettings(window))
    let engine = HttpClientEngine2(peer, initializeSettings(), getGlobalLogger([]), Duration.second * 10,
        Duration.second * 10, false)
    @Assert(awaitHttp2Condition({=> engine.remoteSettings[SettingsInitialWindowSize.code] == UInt32(window)}))
    return engine
}

private func flowControlRequest(method: String): HttpRequest {
    return HttpRequestBuilder().url("https://127.0.0.1/").version(HTTP2_0).method(method).header("host",
        "127.0.0.1:443").build()
}

private func flowControlStream(): Stream {
    let server = HttpServer2(Http2Peer())
    server._server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.localSettings = initializeSettings()
    return Stream(server, 1)
}

func awaitHttp2Condition(condition: () -> Bool): Bool {
    let start = MonoTime.now()
    while (MonoTime.now() - start < Duration.second * 5) {
        if (condition()) {
            return true
        }
        sleep(Duration.millisecond * 10)
    }
    return condition()
}

@Test
class Http2FlowServerTest {
    /* Closing an upgraded stream while it has no window ends the writer with an HttpException. */
    @TestCase
    func bodyWriterStopsWhenClosedWithNegativeWindow(): Unit {
        let stream = flowControlStream()
        let engine = HttpEngineConn2(stream)
        stream.remoteWindow.store(-8)
        engine.quit.store(true)
        @AssertThrows[HttpException](engine.writeBody([1, 2, 3, 4], streamEnd: false))
        @Expect(stream.remoteWindow.load(), -8)
    }

    /* A lowered window must become positive before the pending write can consume credit. */
    @TestCase
    func bodyWriterWaitsForPositiveCredit(): Unit {
        let stream = flowControlStream()
        let engine = HttpEngineConn2(stream)
        stream.remoteWindow.store(-4)
        let writer = spawn {=>
            engine.writeBody([1, 2, 3, 4], streamEnd: false)
            true
        }
        @ExpectThrows[TimeoutException](writer.get(Duration.millisecond * 100))
        stream.remoteWindow.fetchAdd(4)
        @ExpectThrows[TimeoutException](writer.get(Duration.millisecond * 100))
        stream.remoteWindow.fetchAdd(4)
        @Assert(writer.get(Duration.second * 5))
        @Expect(stream.remoteWindow.load(), 0)
    }

    @TestCase
    func closedUpgradedSocketReportsClosed(): Unit {
        let socket = HttpEngineConn2(flowControlStream()).getSocket()
        @Expect(socket.isClosed(), false)
        socket.close()
        @Expect(socket.isClosed(), true)
    }

    /* A RST_STREAM that arrives after the response was settled must not be counted a second time. */
    @TestCase
    func lateResetKeepsStreamCounters(): Unit {
        let stream = flowControlStream()
        stream.status = Closed
        stream.isRstCounted.store(true)
        @Expect(stream.server.activeStreamNumIsZero(), true)
        stream.preProcess(RstStreamFrame(1, Cancel.code))
        @Expect(stream.server.activeStreamNumIsZero(), true)
    }

    /* A peer may allow large frames and stream windows but keep the connection window at 65535. */
    @TestCase
    func responseLargerThanConnectionWindowIsSplit(): Unit {
        let peer = Http2Peer()
        let server = HttpServer2(peer)
        let http = ServerBuilder().addr("127.0.0.1").port(0).build()
        http.distributor.register("/", {ctx => ctx.responseBuilder.body(Array<Byte>(80000, repeat: b'x'))})
        server._server = http
        let serving = spawn {=> server.serve()}
        try {
            peer.feed(HTTP2_TEST_PREFACE.toArray())
            peer.feed(flowControlSettings(100000))
            peer.feed(flowControlHeaders(5, [0x82, 0x87, 0x84, 1, 1, b'x']))
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 65535}), true)
            @Expect(peer.dataTotal(), 65535)
            peer.feed(flowControlFrame(8, 0, 0, [0, 0, 0xff, 0]))
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 80000}), true)
            @Expect(peer.dataTotal(), 80000)
        } finally {
            peer.close()
            serving.get(Duration.second * 5)
        }
    }

    /* RFC 9110 8.6: a 304 may announce the length of the representation it does not send. */
    @TestCase
    func notModifiedMayAnnounceLength(): Unit {
        let peer = Http2Peer()
        let server = HttpServer2(peer)
        let http = ServerBuilder().addr("127.0.0.1").port(0).build()
        http.distributor.register("/", {ctx => ctx.responseBuilder.status(304).header("content-length", "1234")})
        server._server = http
        let serving = spawn {=> server.serve()}
        try {
            peer.feed(HTTP2_TEST_PREFACE.toArray())
            peer.feed(flowControlSettings(100000))
            peer.feed(flowControlHeaders(5, [0x82, 0x87, 0x84, 1, 1, b'x']))
            @Expect(awaitHttp2Condition({=> peer.statusIndex() != 0}), true)
            @Expect(peer.statusIndex(), 0x8b) // static table entry 11, :status 304
        } finally {
            peer.close()
            serving.get(Duration.second * 5)
        }
        let response = HttpResponseBuilder().status(304).header("content-length", "1234")
        checkAndSetCl(response, false)
        @Expect(response.headers.getFirst("content-length"), Some("1234"))
        @ExpectThrows[HttpException](checkAndSetCl(HttpResponseBuilder().header("content-length", "1234"), false))
    }

    /* RFC 9113 4.2: a peer that lowers SETTINGS_MAX_FRAME_SIZE gets no larger frame, also on open streams. */
    @TestCase
    func loweredFrameSizeAppliesToOpenStreams(): Unit {
        let peer = Http2Peer()
        let server = HttpServer2(peer)
        let http = ServerBuilder().addr("127.0.0.1").port(0).build()
        let started = AtomicBool(false)
        let lowered = AtomicBool(false)
        http.distributor.register("/", {ctx =>
            started.store(true)
            awaitHttp2Condition({=> lowered.load()})
            ctx.responseBuilder.body(Array<Byte>(40000, repeat: b'x'))
        })
        server._server = http
        let serving = spawn {=> server.serve()}
        try {
            peer.feed(HTTP2_TEST_PREFACE.toArray())
            peer.feed(flowControlSettings(100000))
            peer.feed(flowControlHeaders(5, [0x82, 0x87, 0x84, 1, 1, b'x']))
            @Expect(awaitHttp2Condition({=> started.load()}), true)
            peer.feed(flowControlFrame(4, 0, 0, [0, 5, 0, 0, 0x40, 0]))
            // Wait for the second SETTINGS acknowledgement before releasing the writer.
            @Expect(awaitHttp2Condition({=> peer.streamIds(4, 1).size == 2}))
            lowered.store(true)
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 40000}), true)
            @Expect(peer.dataSizes(), ArrayList<Int64>([16384, 16384, 7232]))
        } finally {
            peer.close()
            serving.get(Duration.second * 5)
        }
    }
}

@Test
class Http2FlowClientTest {
    /* RFC 9110 15.2: any number of 1xx responses may come before the final one. */
    @TestCase
    func interimResponsesAreSkipped(): Unit {
        let peer = Http2Peer()
        let engine = flowControlEngine(peer, 100)
        try {
            let reply = spawn {=> engine.request(flowControlRequest("GET"))}
            @Assert(awaitHttp2Condition({=> engine.activeClientStreamNum.load() == 1}))
            peer.feed(flowControlHeaders(4, flowControlStatus("103")))
            peer.feed(flowControlHeaders(4, flowControlStatus("103")))
            peer.feed(flowControlHeaders(5, [0x88]))
            @Expect(reply.get(Duration.second * 5).getOrThrow().status, 200u16)
        } finally {
            engine.shutdown()
        }
    }

    /* RFC 9110 6.5.1: fields that frame or route the message are not allowed in trailers. */
    @TestCase
    func forbiddenTrailersAreDropped(): Unit {
        let peer = Http2Peer()
        let engine = flowControlEngine(peer, 100)
        try {
            let reply = spawn {=> engine.request(flowControlRequest("GET"))}
            @Assert(awaitHttp2Condition({=> engine.activeClientStreamNum.load() == 1}))
            peer.feed(flowControlHeaders(4, [0x88]))
            peer.feed(flowControlFrame(0, 0, 1, [b'h', b'i']))
            let trailers = ArrayList<Byte>(flowControlField("x-sum", "1"))
            trailers.add(all: flowControlField("content-length", "9"))
            peer.feed(flowControlHeaders(5, trailers.toArray()))
            let response = reply.get(Duration.second * 5).getOrThrow()
            let buf = Array<Byte>(8, repeat: 0)
            @Expect(response.body.read(buf), 2)
            @Expect(response.body.read(buf), 0)
            @Expect(response.trailers.getFirst("x-sum"), Some("1"))
            @Expect(response.trailers.getFirst("content-length"), None<String>)
        } finally {
            engine.shutdown()
        }
    }

    /* A malformed response resets its stream, so the slot can be used again. */
    @TestCase
    func malformedResponseReleasesStream(): Unit {
        let peer = Http2Peer()
        let engine = flowControlEngine(peer, 100)
        try {
            let reply = spawn {=>
                try {
                    engine.request(flowControlRequest("GET"))
                    false
                } catch (e: Exception) {
                    true
                }
            }
            @Assert(awaitHttp2Condition({=> engine.activeClientStreamNum.load() == 1}))
            peer.feed(flowControlHeaders(4, flowControlStatus("abc")))
            @Expect(reply.get(Duration.second * 5), true)
            @Expect(awaitHttp2Condition({=> engine.activeClientStreamNum.load() == 0}), true)
        } finally {
            engine.shutdown()
        }
    }

    /* RFC 9113 6.9: DATA of an upgraded stream is flow controlled like any other. */
    @TestCase
    func tunnelWriteRespectsWindow(): Unit {
        let peer = Http2Peer()
        let engine = flowControlEngine(peer, 4)
        try {
            let reply = spawn {=> engine.request(flowControlRequest("CONNECT"))}
            @Assert(awaitHttp2Condition({=> engine.activeClientStreamNum.load() == 1}))
            peer.feed(flowControlHeaders(4, [0x88]))
            let tunnel = (reply.get(Duration.second * 5).getOrThrow().body as Http2ClientEngineConn).getOrThrow()
            let data = Array<Byte>(10, repeat: b'x')
            let writer = spawn {=> tunnel.write(data)}
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 4}), true)
            @ExpectThrows[TimeoutException](writer.get(Duration.millisecond * 200))
            @Expect(peer.dataTotal(), 4)
            peer.feed(flowControlFrame(8, 0, 1, [0, 0, 0, 100]))
            writer.get(Duration.second * 5)
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 10}), true)
            @Expect(peer.dataTotal(), 10)
        } finally {
            engine.shutdown()
        }
    }

    @TestCase
    func requestLargerThanConnectionWindowIsSplit(): Unit {
        let peer = Http2Peer()
        let engine = flowControlEngine(peer, 100000)
        try {
            let req = HttpRequestBuilder().url("https://127.0.0.1/").version(HTTP2_0).method("POST").header("host",
                "127.0.0.1:443").body(Array<Byte>(80000, repeat: b'x')).build()
            let reply = spawn {=> engine.request(req)}
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 65535}), true)
            @Expect(peer.dataTotal(), 65535)
            peer.feed(flowControlFrame(8, 0, 0, [0, 0, 0xff, 0]))
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 80000}), true)
            @Expect(peer.dataTotal(), 80000)
            peer.feed(flowControlHeaders(5, [0x88]))
            @Expect(reply.get(Duration.second * 5).getOrThrow().status, 200u16)
        } finally {
            engine.shutdown()
        }
    }

    /* A frame that waits for the connection window is cut to the limit in force when it is written. */
    @TestCase
    func loweredFrameSizeAppliesToWaitingFrames(): Unit {
        let peer = Http2Peer()
        let engine = flowControlEngine(peer, 200000)
        try {
            let req = HttpRequestBuilder().url("https://127.0.0.1/").version(HTTP2_0).method("POST").header("host",
                "127.0.0.1:443").body(Array<Byte>(100000, repeat: b'x')).build()
            let reply = spawn {=> engine.request(req)}
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 65535}), true)
            peer.feed(flowControlFrame(4, 0, 0, [0, 5, 0, 0, 0x40, 0]))
            peer.feed(flowControlFrame(8, 0, 0, [0, 0, 0xff, 0]))
            @Expect(awaitHttp2Condition({=> peer.dataTotal() >= 100000}), true)
            @Expect(peer.dataSizes(), ArrayList<Int64>([65535, 16384, 16384, 1697]))
            peer.feed(flowControlHeaders(5, [0x88]))
            @Expect(reply.get(Duration.second * 5).getOrThrow().status, 200u16)
        } finally {
            engine.shutdown()
        }
    }
}

private func sendWindowSettings(window: Byte): Array<Byte> {
    return [0, 0, 6, 4, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0, window]
}

/* Gives four bytes per read; before the read number shrinkAt it waits until the window is lowered. */
private class WindowBody <: InputStream {
    private var reads = 0
    WindowBody(let shrinkAt: Int64, let total: Int64, let shrink: () -> Unit) {}
    public func read(buf: Array<Byte>): Int64 {
        reads++
        if (reads == shrinkAt) {
            shrink()
        }
        let n = min(min(4, buf.size), total - given)
        for (i in 0..n) {
            buf[i] = b'x'
        }
        given += n
        return n
    }
    private var given = 0
}

/* Returns the DATA bytes sent before and after the peer reopened a window that SETTINGS made negative. */
private func sendWindowUpload(shrinkAt: Int64): (Int64, Int64) {
    let peer = Http2Peer()
    peer.feed(sendWindowSettings(16))
    let engine = HttpClientEngine2(peer, initializeSettings(), getGlobalLogger([]), Duration.second * 10,
        Duration.second * 10, false)
    try {
        @Assert(awaitHttp2Condition({=> engine.remoteSettings[SettingsInitialWindowSize.code] == 16}))
        let body = WindowBody(shrinkAt, 12, {=>
            peer.feed(sendWindowSettings(0))
            awaitHttp2Condition({=> engine.remoteSettings[SettingsInitialWindowSize.code] == 0})
        })
        let req = HttpRequestBuilder().url("https://127.0.0.1/").version(HTTP2_0).method("POST").header("host",
            "127.0.0.1:443").body(body).build()
        let reply = spawn {=> engine.request(req)}
        @Assert(awaitHttp2Condition({=> engine.remoteSettings[SettingsInitialWindowSize.code] == 0}))
        // Observe a closed window before granting credit.
        @ExpectThrows[TimeoutException](reply.get(Duration.millisecond * 200))
        let before = peer.dataTotal()
        peer.feed([0, 0, 4, 8, 0, 0, 0, 0, 1, 0, 0, 0, 100])
        awaitHttp2Condition({=> peer.dataTotal() == 12 || reply.tryGet().isSome()})
        let after = peer.dataTotal()
        peer.feed([0, 0, 1, 1, 5, 0, 0, 0, 1, 0x88])
        let response = reply.get(Duration.second * 5)
        @Expect(response.getOrThrow().status, 200u16)
        return (before, after)
    } finally {
        engine.shutdown()
    }
}

@Test
class Http2NegativeSendWindowTest {
    /* RFC 9113 6.9.2: a lowered initial window can make a stream window negative; the sender has to wait. */
    @TestCase
    func streamedBodyWaitsWhenWindowTurnsNegative(): Unit {
        // the third read happens after eight bytes were sent, so the window drops to -8
        let (before, after) = sendWindowUpload(3)
        @Expect(before, 8)
        @Expect(after, 12)
    }

    @TestCase
    func firstChunkWaitsWhenWindowTurnsNegativeBeforeIt(): Unit {
        let (before, after) = sendWindowUpload(1)
        @Expect(before, 0)
        @Expect(after, 12)
    }
}

@Test
func testClientInitialWindowBounds() {
    for (size in [0u32, MAX_WINDOW]) {
        let client = ClientBuilder().initialWindowSize(size).build()
        @Expect(client.initialWindowSize, size)
        client.close()
    }
    @ExpectThrows[IllegalArgumentException](ClientBuilder().initialWindowSize(MAX_WINDOW + 1).build())
}

@Test
func testStreamWindowOverflowPreservesCredit() {
    let stream = Stream()
    stream.streamId = 1
    stream.status = Open
    stream.remoteWindow.store(-1)
    stream.preProcess(WindowUpdateFrame(1, MAX_WINDOW))
    stream.preProcess(WindowUpdateFrame(1, 1))
    @Expect(stream.remoteWindow.load(), Int64(MAX_WINDOW))
    try {
        stream.preProcess(WindowUpdateFrame(1, 1))
        @Fail("Accepted stream window overflow")
    } catch (e: HttpStreamException) {
        @Expect(e.h2Error.code, H2Error.FlowControlError.code)
    }
    @Expect(stream.remoteWindow.load(), Int64(MAX_WINDOW))
}
