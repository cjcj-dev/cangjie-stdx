/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj on Linux.
// Covers Wave-3 HTTP/2 internal fixes: #1, #2, #3, #4.
package stdx.net.http

import std.collection.*
import std.net.*
import std.sync.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private class W3CaptureSocket <: StreamingSocket {
    let written = ArrayList<Byte>()
    let writeMtx = Mutex()
    private let readData: Array<Byte>
    private var readPos: Int64 = 0
    private var _closed = false

    init(readData!: Array<Byte> = []) {
        this.readData = readData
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
        if (readPos >= readData.size) {
            // Keep receive loop parked until closed
            while (!_closed) {
                sleep(Duration.millisecond * 5)
            }
            return 0
        }
        let rem = readData.size - readPos
        let n = if (rem < buf.size) { rem } else { buf.size }
        readData.copyTo(buf, readPos, 0, n)
        readPos += n
        return n
    }
    public func write(payload: Array<Byte>): Unit {
        synchronized(writeMtx) {
            written.add(all: payload)
        }
    }
    public func close(): Unit { _closed = true }
    public func isClosed(): Bool { _closed }
    public func toString(): String { "W3CaptureSocket" }
}

private func makeW3Server(): HttpServer2 {
    let srv = HttpServer2(W3CaptureSocket())
    srv._server = ServerBuilder().addr("127.0.0.1").port(0).build()
    srv.localSettings.add(SettingsInitialWindowSize.code, DEFAULT_WINDOW_SIZE)
    srv.remoteSettings.add(SettingsInitialWindowSize.code, DEFAULT_WINDOW_SIZE)
    srv.remoteSettings.add(SettingsMaxFrameSize.code, MIN_FRAME_SIZE)
    return srv
}

// Wave-3 #1: Client sendRequestFrames case None must only transmit RST_STREAM for
// server-pushed (even) streams, never for absent odd client streams.
@Test
func testW3ClientRstFallbackPushStreamsOnly() {
    // Empty server SETTINGS frame (9 bytes: len=0, type=4, flags=0, streamId=0)
    let serverSettings: Array<Byte> = [0u8, 0u8, 0u8, 4u8, 0u8, 0u8, 0u8, 0u8, 0u8]
    let sock = W3CaptureSocket(readData: serverSettings)
    let settings = HashMap<UInt16, UInt32>()
    settings.add(SettingsHeaderTableSize.code, 4096u32)
    settings.add(SettingsEnablePush.code, 1u32)
    settings.add(SettingsMaxConcurrentStreams.code, 100u32)
    settings.add(SettingsInitialWindowSize.code, DEFAULT_WINDOW_SIZE)
    settings.add(SettingsMaxFrameSize.code, MIN_FRAME_SIZE)
    settings.add(SettingsMaxHeaderListSize.code, 65536u32)

    let engine = HttpClientEngine2(sock, settings, getGlobalLogger([]), Duration.second * 5, Duration.second * 5, false)
    try {
        // Simulate stream 1 (odd client stream, allocated then aborted/discarded) and
        // stream 2 (even push stream, advertised then refused) both absent from `streams`
        engine.lastStreamId.store(1u32)
        engine.lastPPStreamId.store(2u32)
        // Enqueue RST_STREAM for absent odd client stream 1 (MUST be dropped)
        engine.outputQueue.send(RstStreamFrame(1u32, Cancel.code), CONTROL_PRIORITY)
        // Enqueue RST_STREAM for absent even push stream 2 (MUST be transmitted)
        engine.outputQueue.send(RstStreamFrame(2u32, RefusedStream.code), CONTROL_PRIORITY)
        sleep(Duration.millisecond * 80)

        let raw = synchronized(sock.writeMtx) { sock.written.toArray() }
        // Skip 24-byte HTTP/2 client preface
        var pos = 24
        var sawRstStream1 = false
        var sawRstStream2 = false
        while (pos + 9 <= raw.size) {
            let flen = (Int64(raw[pos]) << 16) | (Int64(raw[pos + 1]) << 8) | Int64(raw[pos + 2])
            let ftype = raw[pos + 3]
            let sid = ((UInt32(raw[pos + 5]) & 0x7Fu32) << 24) |
                (UInt32(raw[pos + 6]) << 16) | (UInt32(raw[pos + 7]) << 8) | UInt32(raw[pos + 8])
            if (ftype == 3u8) { // RST_STREAM
                if (sid == 1u32) { sawRstStream1 = true }
                if (sid == 2u32) { sawRstStream2 = true }
            }
            pos += 9 + flen
        }
        @Assert(sawRstStream1, false)
        @Assert(sawRstStream2, true)
    } finally {
        engine.quit.store(true)
        engine.outputQueue.close()
        sock.close()
    }
}

// Wave-3 #2: writePush failing before PUSH_PROMISE is sent must NOT enqueue RST_STREAM
// for an idle stream, and must still purge the push stream and release handlerActive.
@Test
func testW3WritePushInvalidTrailerNoIdleRst() {
    let srv = makeW3Server()
    let parent = Stream()
    parent.reset(srv, 1u32)
    let engine = HttpEngineConn2(parent)

    let badHeaders = HttpHeaders()
    // "host" is forbidden in Trailer per RFC 9110 -> checkTrailerInHeader throws HttpException
    badHeaders.add("trailer", "host")

    var threw = false
    try {
        engine.writePush("/pushed", "GET", badHeaders)
    } catch (_: HttpException) {
        threw = true
    }
    @Assert(threw, true)
    // Wait briefly so any erroneously spawned Stream.close() fiber would have enqueued RST_STREAM
    sleep(Duration.millisecond * 50)
    @Assert(srv.responseQueue.size.load(), 0)
}

// Wave-3 #3: closeStreamForTimeout must verify stream ownership in this.streams[id]
// so a delayed timer from srv1 cannot close a Stream recycled into srv2.
@Test
func testW3CloseStreamForTimeoutOwnershipCheck() {
    let srv1 = makeW3Server()
    let srv2 = makeW3Server()
    let stream = Stream()
    stream.reset(srv2, 1u32)
    let gen = stream.generation.load()
    // Stream is registered on srv2 (not srv1), e.g., after recycling across connections.
    // Even if srv1 fires with the exact same (stream, id, gen), srv1 must ignore it.
    srv1.closeStreamForTimeout(stream, 1u32, gen, ProtocolError, "stale timer from srv1")
    @Assert(stream.isClosed(), false)
    sleep(Duration.millisecond * 30)
    @Assert(srv1.responseQueue.size.load(), 0)
    @Assert(srv2.responseQueue.size.load(), 0)

    // Positive control: a stream legitimately registered in srv2's streams map IS closed by srv2.
    let realPush = srv2.createPushStream()
    let pushGen = realPush.generation.load()
    let pushId = realPush.streamId
    // Wrong server srv1 still cannot close realPush
    srv1.closeStreamForTimeout(realPush, pushId, pushGen, ProtocolError, "wrong server")
    @Assert(realPush.isClosed(), false)
    // Owning server srv2 with matching (realPush, pushId, pushGen) DOES close it
    srv2.closeStreamForTimeout(realPush, pushId, pushGen, ProtocolError, "owning server timeout")
    @Assert(realPush.isClosed(), true)
}

// Wave-3 #4: HttpEngineConn2.close() on a peer-RST'd upgraded CONNECT stream must
// settle isRstCounted/activeClientRstStreamNum and be idempotent on repeated close().
@Test
func testW3EngineConnCloseSettlesRstCounter() {
    let srv = makeW3Server()
    let stream = Stream()
    stream.reset(srv, 1u32)
    stream.handlerActive.store(true)

    let engine = HttpEngineConn2(stream)
    engine.connectUpgraded = true
    stream.engineConn = engine

    // Simulate peer RST_STREAM arriving while upgraded handler is still open
    stream.isRst.store(true)
    @Assert(stream.isRstCounted.load(), false)

    // Closing the upgraded HttpEngineConn2 must call releaseHandler -> settle RST counter
    engine.close()
    @Assert(stream.handlerActive.load(), false)
    @Assert(stream.isRstCounted.load(), true)

    // Second close() must be a no-op (idempotent via quit CAS)
    engine.close()
    @Assert(srv.responseQueue.size.load(), 1)
}
