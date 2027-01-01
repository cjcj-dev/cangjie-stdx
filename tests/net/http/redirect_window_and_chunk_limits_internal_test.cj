/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
package stdx.net.http

import std.io.{ByteBuffer, StringReader}
import std.net.*
import std.sync.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.getGlobalLogger

private class RedirectSocket <: StreamingSocket {
    private let input = ByteBuffer()
    private let closed = AtomicBool(false)
    private let done = SyncCounter(1)
    private let keepOpen: Bool

    init(response: Array<Byte>, keepOpen!: Bool = false) {
        input.write(response)
        this.keepOpen = keepOpen
    }

    public prop localAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 1) }
    }
    public prop remoteAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 80) }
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
        let n = input.read(buf)
        if (n == 0 && keepOpen) {
            done.waitUntilZero()
        }
        return n
    }
    public func write(buf: Array<Byte>): Unit {}
    public func isClosed(): Bool { closed.load() }
    public func close(): Unit {
        if (!closed.swap(true)) {
            done.dec()
        }
    }
    public func toString(): String { "RedirectSocket" }
}

@Test
func testTenRedirectsExcludeInitialRequest() {
    for (hops in [10, 11]) {
        let requests = AtomicInt64(0)
        let client = ClientBuilder().noProxy().connector({ _ =>
            let status = if (requests.fetchAdd(1) < hops) { "302 Found\r\nLocation: /next" } else { "200 OK" }
            RedirectSocket("HTTP/1.1 ${status}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".toArray())
        }).build()
        try {
            let response = client.get("http://127.0.0.1/")
            @Expect(hops, 10)
            @Expect(response.status, 200u16)
        } catch (e: HttpException) {
            @Expect(hops, 11)
            @Expect(e.message, "Redirect loop exceeded 10 times.")
        } finally {
            client.close()
        }
        @Expect(requests.load(), 11)
    }
}

@Test
func testExhaustedEngineReleasesStreamReservation() {
    // Both callers selected this engine before the first one took the final ID.
    let peer = RedirectSocket([0, 0, 0, 4, 0, 0, 0, 0, 0], keepOpen: true)
    let engine = HttpClientEngine2(peer, initializeSettings(), getGlobalLogger([]), Duration.second,
        Duration.second, false)
    try {
        engine.lastStreamId.store(MAX_STREAM_ID)
        engine.activeClientStreamNum.store(1)
        let req = HttpRequestBuilder().url("https://127.0.0.1/").version(HTTP2_0).get().build()
        @Expect(engine.request(req).isNone())
        @Expect(engine.lastStreamId.load(), MAX_STREAM_ID)
        @Expect(engine.activeClientStreamNum.load(), 1u32)
        @Expect(engine.hasNoStreams())
    } finally {
        engine.shutdown()
    }
}

@Test
func testClientInitialWindowBounds() {
    for (size in [0u32, MAX_WINDOW]) {
        let client = ClientBuilder().initialWindowSize(size).build()
        @Expect(client.initialWindowSize, size)
        client.close()
    }
    try {
        ClientBuilder().initialWindowSize(MAX_WINDOW + 1).build()
        @Fail("Accepted initial window above the HTTP/2 maximum")
    } catch (_: IllegalArgumentException) {}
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

@Test
func testChunkSizeLeadingZeros() {
    let zeros = "0" * 17
    let response = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" +
        zeros + "2;ext=1\r\nok\r\n" + zeros + "\r\n\r\n"
    let client = ClientBuilder().noProxy().connector({ _ => RedirectSocket(response.toArray()) }).build()
    try {
        @Expect(StringReader(client.get("http://127.0.0.1/").body).readToEnd(), "ok")
    } finally {
        client.close()
    }
    @Expect(Int64.fromHexStr(Str(zeros + "7fffffffffffffff")), Int64.Max)
    for (raw in ["", zeros + "g", zeros + "8000000000000000", "10000000000000000"]) {
        try {
            Int64.fromHexStr(Str(raw))
            @Fail("Accepted invalid chunk size")
        } catch (_: IllegalArgumentException) {}
    }
}
