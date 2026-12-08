/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.ArrayList
import std.net.{IPSocketAddress, SocketAddress, StreamingSocket}
import std.sync.{AtomicBool, AtomicInt64, Condition, Mutex}
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*
import stdx.encoding.url.URL
import stdx.log.LogLevel

private class MockH2Socket <: StreamingSocket {
    private let readMtx = Mutex()
    private let readCond: Condition
    private let readBuf = ArrayList<Byte>()
    private var readPos: Int64 = 0
    private var readEof: Bool = false

    private let writeMtx = Mutex()
    private let writeCond: Condition
    private let written = ArrayList<Byte>()

    private var closed: Bool = false

    init() {
        this.readCond = synchronized(this.readMtx) { this.readMtx.condition() }
        this.writeCond = synchronized(this.writeMtx) { this.writeMtx.condition() }
    }

    func feed(bytes: Array<Byte>): Unit {
        synchronized(readMtx) {
            for (b in bytes) {
                readBuf.add(b)
            }
            readCond.notifyAll()
        }
    }

    func waitWrittenAtLeast(minBytes: Int64, timeout!: Duration = Duration.second * 5): Array<Byte> {
        let deadline = MonoTime.now() + timeout
        synchronized(writeMtx) {
            while (written.size < minBytes) {
                let remaining = deadline - MonoTime.now()
                if (remaining <= Duration.Zero) {
                    break
                }
                writeCond.wait(timeout: remaining)
            }
            return written.toArray()
        }
    }

    public prop localAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 0u16) }
    }

    public prop remoteAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 0u16) }
    }

    public mut prop readTimeout: ?Duration {
        get() { None }
        set(_) {}
    }

    public mut prop writeTimeout: ?Duration {
        get() { None }
        set(_) {}
    }

    public func read(buffer: Array<Byte>): Int64 {
        synchronized(readMtx) {
            while (readPos >= readBuf.size && !readEof && !closed) {
                readCond.wait()
            }
            if (readPos >= readBuf.size) {
                return 0
            }
            let avail = readBuf.size - readPos
            let n = if (buffer.size < avail) { buffer.size } else { avail }
            for (i in 0..n) {
                buffer[i] = readBuf[readPos + i]
            }
            readPos += n
            return n
        }
    }

    public func write(byteArray: Array<UInt8>): Unit {
        synchronized(writeMtx) {
            for (b in byteArray) {
                written.add(b)
            }
            writeCond.notifyAll()
        }
    }

    public func isClosed(): Bool {
        synchronized(readMtx) {
            return closed
        }
    }

    public func close(): Unit {
        synchronized(readMtx) {
            closed = true
            readEof = true
            readCond.notifyAll()
        }
        synchronized(writeMtx) {
            writeCond.notifyAll()
        }
    }

    public func toString(): String { "MockH2Socket" }
}

private func buildRawH2Frame(frameType: UInt8, flags: UInt8, streamId: UInt32, payload: Array<Byte>): Array<Byte> {
    let n = payload.size
    let out = Array<Byte>(9 + n, repeat: 0u8)
    out[0] = UInt8((n >> 16) & 0xFF)
    out[1] = UInt8((n >> 8) & 0xFF)
    out[2] = UInt8(n & 0xFF)
    out[3] = frameType
    out[4] = flags
    out[5] = UInt8((streamId >> 24) & 0x7F)
    out[6] = UInt8((streamId >> 16) & 0xFF)
    out[7] = UInt8((streamId >> 8) & 0xFF)
    out[8] = UInt8(streamId & 0xFF)
    for (i in 0..n) {
        out[9 + i] = payload[i]
    }
    return out
}

private func buildSettingsPayload(entries: Array<(UInt16, UInt32)>): Array<Byte> {
    let out = Array<Byte>(entries.size * 6, repeat: 0u8)
    for (i in 0..entries.size) {
        let (k, v) = entries[i]
        let off = i * 6
        out[off] = UInt8((k >> 8) & 0xFF)
        out[off + 1] = UInt8(k & 0xFF)
        out[off + 2] = UInt8((v >> 24) & 0xFF)
        out[off + 3] = UInt8((v >> 16) & 0xFF)
        out[off + 4] = UInt8((v >> 8) & 0xFF)
        out[off + 5] = UInt8(v & 0xFF)
    }
    return out
}

private func findWrittenFrame(wire: Array<Byte>, frameType: UInt8, flags: UInt8): ?Array<Byte> {
    // Skip the 24-byte HTTP/2 client connection preface ("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n").
    var pos: Int64 = 24
    while (pos + 9 <= wire.size) {
        let len = (Int64(wire[pos]) << 16) | (Int64(wire[pos + 1]) << 8) | Int64(wire[pos + 2])
        let ftype = wire[pos + 3]
        let fflags = wire[pos + 4]
        if (pos + 9 + len > wire.size) {
            return None
        }
        if (ftype == frameType && fflags == flags) {
            return Some(wire[(pos + 9)..(pos + 9 + len)])
        }
        pos += 9 + len
    }
    return None
}

private func findWrittenFrameOnStream(wire: Array<Byte>, frameType: UInt8, streamId: UInt32): ?Array<Byte> {
    var pos: Int64 = 24
    while (pos + 9 <= wire.size) {
        let len = (Int64(wire[pos]) << 16) | (Int64(wire[pos + 1]) << 8) | Int64(wire[pos + 2])
        let ftype = wire[pos + 3]
        let sid = (UInt32(wire[pos + 5] & 0x7Fu8) << 24) | (UInt32(wire[pos + 6]) << 16) |
            (UInt32(wire[pos + 7]) << 8) | UInt32(wire[pos + 8])
        if (pos + 9 + len > wire.size) {
            return None
        }
        if (ftype == frameType && sid == streamId) {
            return Some(wire[(pos + 9)..(pos + 9 + len)])
        }
        pos += 9 + len
    }
    return None
}

private func waitForFrameOnStream(sock: MockH2Socket, frameType: UInt8, streamId: UInt32,
    timeout!: Duration = Duration.second * 3): ?Array<Byte> {
    let deadline = MonoTime.now() + timeout
    while (MonoTime.now() < deadline) {
        let wire = sock.waitWrittenAtLeast(0, timeout: Duration.millisecond * 10)
        if (let Some(payload) <- findWrittenFrameOnStream(wire, frameType, streamId)) {
            return Some(payload)
        }
        sleep(Duration.millisecond * 5)
    }
    let wire = sock.waitWrittenAtLeast(0, timeout: Duration.millisecond * 10)
    return findWrittenFrameOnStream(wire, frameType, streamId)
}

@Test
class Http2ClientRfc9113Test {
    @TestCase
    func unknownSettingsIgnoredDuringHandshakeAndValidation(): Unit {
        // RFC 9113 Section 6.5.2: unknown setting identifiers MUST be ignored.
        validSetting(0x0042u16, 0x12345678u32)
        validSetting(0xFFFFu16, 0u32)
        validSetting(UnknownSettings, 99u32)

        // Known invalid values must still throw HttpConnectionException.
        var rejectedPush = false
        try {
            validSetting(SettingsEnablePush.code, 2u32)
        } catch (_: HttpConnectionException) {
            rejectedPush = true
        }
        @Assert(rejectedPush)

        var rejectedMaxFrame = false
        try {
            validSetting(SettingsMaxFrameSize.code, 100u32)
        } catch (_: HttpConnectionException) {
            rejectedMaxFrame = true
        }
        @Assert(rejectedMaxFrame)

        // Handshake with an unknown setting ID must succeed without inserting the unknown key.
        let sock = MockH2Socket()
        let logger = mutexLogger()
        logger.level = LogLevel.OFF
        sock.feed(buildRawH2Frame(
            0x04u8,
            0x00u8,
            0u32,
            buildSettingsPayload([(0x0042u16, 999u32), (SettingsMaxConcurrentStreams.code, 42u32)])
        ))
        let engine = HttpClientEngine2(
            sock,
            initializeSettings(),
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )
        @Assert(engine.remoteSettings.contains(0x0042u16), false)
        @Assert(engine.remoteSettings[SettingsMaxConcurrentStreams.code], 42u32)
        engine.close()
        sock.close()
    }

    @TestCase
    func clientEnginePreservesMaxConcurrentStreamsAcrossLaterSettings(): Unit {
        let sock = MockH2Socket()
        let logger = mutexLogger()
        logger.level = LogLevel.OFF

        // Initial SETTINGS advertises MAX_CONCURRENT_STREAMS = 42.
        sock.feed(buildRawH2Frame(
            0x04u8,
            0x00u8,
            0u32,
            buildSettingsPayload([(SettingsMaxConcurrentStreams.code, 42u32)])
        ))
        let engine = HttpClientEngine2(
            sock,
            initializeSettings(),
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )
        @Assert(engine.remoteSettings[SettingsMaxConcurrentStreams.code], 42u32)

        // Later SETTINGS updates INITIAL_WINDOW_SIZE only; must NOT clobber MAX_CONCURRENT_STREAMS back to 1000.
        sock.feed(buildRawH2Frame(
            0x04u8,
            0x00u8,
            0u32,
            buildSettingsPayload([(SettingsInitialWindowSize.code, 32768u32)])
        ))
        // Wait for preface(24) + client SETTINGS(57) + initial ACK(9) + second ACK(9) = 99 bytes.
        let _ = sock.waitWrittenAtLeast(24 + 9 + 48 + 9 + 9)
        @Assert(engine.remoteSettings[SettingsInitialWindowSize.code], 32768u32)
        @Assert(engine.remoteSettings[SettingsMaxConcurrentStreams.code], 42u32)

        engine.close()
        sock.close()
    }

    @TestCase
    func clientEngineEchoesPingPayloadVerbatimInAck(): Unit {
        let sock = MockH2Socket()
        let logger = mutexLogger()
        logger.level = LogLevel.OFF

        sock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let engine = HttpClientEngine2(
            sock,
            initializeSettings(),
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )

        // RFC 9113 Section 6.7: PING ACK must carry the identical 8-byte opaque payload.
        let pingPayload: Array<Byte> = [0x11u8, 0x22u8, 0x33u8, 0x44u8, 0x55u8, 0x66u8, 0x77u8, 0x88u8]
        sock.feed(buildRawH2Frame(0x06u8, 0x00u8, 0u32, pingPayload))

        // Wait for preface(24) + client SETTINGS(57) + initial ACK(9) + PING ACK(17) = 107 bytes.
        let wire = sock.waitWrittenAtLeast(24 + 9 + 48 + 9 + 17)
        match (findWrittenFrame(wire, 0x06u8, ACK)) {
            case Some(ackPayload) => @Assert(ackPayload, pingPayload)
            case None => @Fail("Expected client to write a PING ACK frame echoing the peer payload")
        }

        engine.close()
        sock.close()
    }

    @TestCase
    func clientEngineDefaultsMaxStreamsWhenInitialSettingsOmitsIt(): Unit {
        let sock = MockH2Socket()
        let logger = mutexLogger()
        logger.level = LogLevel.OFF

        sock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let engine = HttpClientEngine2(
            sock,
            initializeSettings(),
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )

        @Assert(engine.remoteSettings[SettingsMaxConcurrentStreams.code], DEFAULT_MAX_CONCURRENT_STREAMS)
        engine.close()
        sock.close()
    }

    @TestCase
    func clientEngineRejectsDataExceedingConnectionWindowWithFlowControlError(): Unit {
        let sock = MockH2Socket()
        let logger = mutexLogger()
        logger.level = LogLevel.OFF

        let local = initializeSettings()
        // Keep stream window above the 65535 connection window so only the connection window trips.
        local.add(SettingsInitialWindowSize.code, 131072u32)

        sock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let engine = HttpClientEngine2(
            sock,
            local,
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )

        let stream = ClientStream(1u32, engine)
        @Assert(stream.prepareFieldsWrite(FieldsFrame(1u32, FieldsList(), last: false)))
        stream.markOpenedOnWire()
        synchronized(engine.streamsLock) {
            engine.streams.add(1u32, stream)
            engine.lastStreamId.store(1u32)
        }

        // Default connection window is 65535. Three 16384-byte DATA frames leave 16383;
        // the 4th 16384-byte DATA frame exceeds the connection window and must trigger GOAWAY(FLOW_CONTROL_ERROR).
        let chunk = Array<Byte>(16384, repeat: b'a')
        for (_ in 0..4) {
            sock.feed(buildRawH2Frame(0x00u8, 0x00u8, 1u32, chunk))
        }

        // Frame type 0x07 = GOAWAY on stream 0; payload bytes [4..8] are the error code (FlowControlError = 3).
        match (waitForFrameOnStream(sock, 0x07u8, 0u32, timeout: Duration.second * 2)) {
            case Some(payload) =>
                @Assert(payload.size >= 8)
                @Assert(readUInt32(payload[4..8]), FlowControlError.code)
            case None => @Fail("Expected GOAWAY(FLOW_CONTROL_ERROR) when inbound DATA exceeds connection window")
        }
        // Connection window must not wrap around below 0.
        @Assert(engine.localWindow.load(), 16383u32)

        engine.close()
        sock.close()
    }

    @TestCase
    func clientStreamRejectsDataExceedingStreamWindowWithRstStreamAndRecreditsConn(): Unit {
        let sock = MockH2Socket()
        let logger = mutexLogger()
        logger.level = LogLevel.OFF

        let local = initializeSettings()
        local.add(SettingsInitialWindowSize.code, 100u32)

        sock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let engine = HttpClientEngine2(
            sock,
            local,
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )

        let stream = ClientStream(1u32, engine)
        @Assert(stream.prepareFieldsWrite(FieldsFrame(1u32, FieldsList(), last: true)))
        stream.markOpenedOnWire()
        synchronized(engine.streamsLock) {
            engine.streams.add(1u32, stream)
            engine.lastStreamId.store(1u32)
        }

        // Send 101-byte DATA with END_STREAM=1 on stream 1 (exceeds stream window 100, fits connection window 65535).
        // Must NOT transition stream to Closed before checking window, must emit RST_STREAM(FLOW_CONTROL_ERROR),
        // must NOT wrap stream.localWindow, and must re-credit the connection window with WINDOW_UPDATE(101).
        sock.feed(buildRawH2Frame(0x00u8, STREAM_END, 1u32, Array<Byte>(101, repeat: b'b')))

        // Frame type 0x03 = RST_STREAM on stream 1; 4-byte payload is error code (FlowControlError = 3).
        match (waitForFrameOnStream(sock, 0x03u8, 1u32, timeout: Duration.second * 2)) {
            case Some(payload) =>
                @Assert(payload.size, 4)
                @Assert(readUInt32(payload[0..4]), FlowControlError.code)
            case None => @Fail("Expected RST_STREAM(FLOW_CONTROL_ERROR) when inbound DATA exceeds stream window")
        }
        // Frame type 0x08 = WINDOW_UPDATE on stream 0 re-crediting the rejected 101-byte frame.
        match (waitForFrameOnStream(sock, 0x08u8, 0u32, timeout: Duration.second * 2)) {
            case Some(payload) =>
                @Assert(payload.size, 4)
                @Assert(readUInt32(payload[0..4]), 101u32)
            case None => @Fail("Expected connection WINDOW_UPDATE(101) after stream-level flow-control rejection")
        }
        @Assert(stream.localWindow.load(), 100u32)
        @Assert(engine.localWindow.load(), DEFAULT_WINDOW_SIZE)

        engine.close()
        sock.close()
    }

    @TestCase
    func clientAcceptsDataWithinConnectionAndStreamWindows(): Unit {
        let sock = MockH2Socket()
        let logger = mutexLogger()
        logger.level = LogLevel.OFF

        let local = initializeSettings()
        local.add(SettingsInitialWindowSize.code, 100u32)

        sock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let engine = HttpClientEngine2(
            sock,
            local,
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )

        let stream = ClientStream(1u32, engine)
        @Assert(stream.prepareFieldsWrite(FieldsFrame(1u32, FieldsList(), last: false)))
        stream.markOpenedOnWire()
        synchronized(engine.streamsLock) {
            engine.streams.add(1u32, stream)
            engine.lastStreamId.store(1u32)
        }

        // 60 + 40 = 100 bytes fits both stream window (100) and connection window (65535); followed by PING to sync.
        sock.feed(buildRawH2Frame(0x00u8, 0x00u8, 1u32, Array<Byte>(60, repeat: b'c')))
        sock.feed(buildRawH2Frame(0x00u8, STREAM_END, 1u32, Array<Byte>(40, repeat: b'd')))
        let pingPayload: Array<Byte> = [1u8, 2u8, 3u8, 4u8, 5u8, 6u8, 7u8, 8u8]
        sock.feed(buildRawH2Frame(0x06u8, 0x00u8, 0u32, pingPayload))

        let wire = sock.waitWrittenAtLeast(24 + 9 + 48 + 9 + 17)
        @Assert(stream.localWindow.load(), 0u32)
        @Assert(engine.localWindow.load(), DEFAULT_WINDOW_SIZE - 100u32)
        @Assert(findWrittenFrameOnStream(wire, 0x07u8, 0u32).isNone(), true)
        @Assert(findWrittenFrameOnStream(wire, 0x03u8, 1u32).isNone(), true)

        engine.close()
        sock.close()
    }

    @TestCase
    func serverConnectionWindowUpdateHandlesSmallInitialWindowAndExactCredit(): Unit {
        let sock = MockH2Socket()
        let srv = HttpServer2(sock)
        // Legal non-default SETTINGS_INITIAL_WINDOW_SIZE <= DEFAULT_WINDOW_SIZE / 2 (32767).
        srv.localSettings.add(SettingsInitialWindowSize.code, 16384u32)

        // Witness 1: two 16384-byte DATA frames reduce connection window 65535 -> 32767.
        // Consuming one 16384-byte frame must credit 16384 (32767 -> 49151) without UInt32 underflow.
        srv.localWindow.fetchSub(16384u32)
        srv.localWindow.fetchSub(16384u32)
        @Assert(srv.localWindow.load(), 32767u32)

        srv.windowUpdateOnDataConsumed(16384u32)
        @Assert(srv.localWindow.load(), 49151u32)
        match (srv.responseQueue.receive()) {
            case Some(wu: WindowUpdateFrame) =>
                @Assert(wu.streamId, 0u32)
                @Assert(wu.increment, 16384u32)
            case _ => @Fail("Expected connection WindowUpdateFrame(16384) after consuming 16384 bytes")
        }

        // Witness 2: remain == initial == 16384 must credit consumed bytes rather than building increment 0.
        srv.localWindow.store(16384u32)
        srv.windowUpdateOnDataConsumed(16384u32)
        @Assert(srv.localWindow.load(), 32768u32)
        match (srv.responseQueue.receive()) {
            case Some(wu: WindowUpdateFrame) =>
                @Assert(wu.streamId, 0u32)
                @Assert(wu.increment, 16384u32)
            case _ => @Fail("Expected connection WindowUpdateFrame(16384) when remain == initialWindowSize")
        }

        // Witness 3: consuming 100 bytes while another stream holds 40000 unconsumed bytes
        // must credit only the 100 consumed bytes, not restore the whole 65535 window.
        srv.localSettings.add(SettingsInitialWindowSize.code, DEFAULT_WINDOW_SIZE)
        srv.localWindow.store(DEFAULT_WINDOW_SIZE - 40000u32)
        srv.windowUpdateOnDataConsumed(100u32)
        @Assert(srv.localWindow.load(), DEFAULT_WINDOW_SIZE - 39900u32)
        match (srv.responseQueue.receive()) {
            case Some(wu: WindowUpdateFrame) =>
                @Assert(wu.streamId, 0u32)
                @Assert(wu.increment, 100u32)
            case _ => @Fail("Expected exact WindowUpdateFrame(100) without crediting unconsumed data")
        }

        sock.close()
    }

    @TestCase
    func serverStreamDataEndShortContentLengthCreditsConnectionWindowExactlyOnce(): Unit {
        let httpServer = ServerBuilder().addr("127.0.0.1").port(0).build()
        httpServer.logger.level = LogLevel.OFF

        // Subcase A: dataBBQ open when END_STREAM DATA is shorter than content-length.
        // Frame is enqueued, dataEnd() throws ProtocolError -> preProcessStreamFrame must NOT double-credit or recycle!
        let sockOpen = MockH2Socket()
        let srvOpen = HttpServer2(sockOpen)
        srvOpen.server = httpServer
        srvOpen.localSettings.add(SettingsInitialWindowSize.code, 16384u32)
        let sOpen = Stream(srvOpen, 1u32)
        sOpen.status = Open
        sOpen.reqContentLength = 100

        let payloadA: Array<Byte> = [b'h', b'e', b'l', b'l', b'o']
        let dfA = DataFrame(1u32, STREAM_END, ArrayWrapper(payloadA), payloadA.size)
        srvOpen.localWindow.fetchSub(dfA.payloadLen)
        srvOpen.preProcessStreamFrame(dfA, sOpen)

        // stream.close() triggered by dataEnd() ProtocolError drains dataBBQ and credits once.
        // Calling cleanDataQueue() again later must NOT double-credit (remains DEFAULT_WINDOW_SIZE, not +5).
        @Assert(srvOpen.localWindow.load(), DEFAULT_WINDOW_SIZE)
        sOpen.cleanDataQueue()
        @Assert(srvOpen.localWindow.load(), DEFAULT_WINDOW_SIZE)
        sockOpen.close()

        // Subcase B: dataBBQ already closed when END_STREAM DATA is shorter than content-length.
        // !enqueue and dataEnd() throw must credit connection window EXACTLY ONCE (not twice!).
        let sockClosed = MockH2Socket()
        let srvClosed = HttpServer2(sockClosed)
        srvClosed.server = httpServer
        srvClosed.localSettings.add(SettingsInitialWindowSize.code, 16384u32)
        let sClosed = Stream(srvClosed, 3u32)
        sClosed.status = Open
        sClosed.reqContentLength = 100
        sClosed.dataBBQ.close()

        let payloadB: Array<Byte> = [b'w', b'o', b'r', b'l', b'd', b'!']
        let dfB = DataFrame(3u32, STREAM_END, ArrayWrapper(payloadB), payloadB.size)
        srvClosed.localWindow.fetchSub(dfB.payloadLen)
        srvClosed.preProcessStreamFrame(dfB, sClosed)

        @Assert(srvClosed.localWindow.load(), DEFAULT_WINDOW_SIZE)
        sockClosed.close()

        // Subcase C: pre-enqueue stream FlowControlError must credit connection window exactly once.
        let sockFc = MockH2Socket()
        let srvFc = HttpServer2(sockFc)
        srvFc.server = httpServer
        srvFc.localSettings.add(SettingsInitialWindowSize.code, 4u32)
        let sFc = Stream(srvFc, 5u32)
        sFc.status = Open

        let payloadC: Array<Byte> = [b'1', b'2', b'3', b'4', b'5', b'6']
        let dfC = DataFrame(5u32, 0u8, ArrayWrapper(payloadC), payloadC.size)
        srvFc.localWindow.fetchSub(dfC.payloadLen)
        srvFc.preProcessStreamFrame(dfC, sFc)

        @Assert(srvFc.localWindow.load(), DEFAULT_WINDOW_SIZE)
        sockFc.close()
    }

    @TestCase
    func serverStreamResetAndRstDrainUnreadDataAndCreditConnectionWindow(): Unit {
        let httpServer = ServerBuilder().addr("127.0.0.1").port(0).build()
        httpServer.logger.level = LogLevel.OFF

        // Subcase A: stream has unread DATA buffered in dataBBQ, then is reset/reused for another connection.
        // Stream.reset() must drain & credit the previous owner connection BEFORE reassigning _server or clearing dataBBQ.
        let sock1 = MockH2Socket()
        let srv1 = HttpServer2(sock1)
        srv1.server = httpServer
        srv1.localSettings.add(SettingsInitialWindowSize.code, 16384u32)
        let sock2 = MockH2Socket()
        let srv2 = HttpServer2(sock2)
        srv2.server = httpServer
        srv2.localSettings.add(SettingsInitialWindowSize.code, 16384u32)

        let st = Stream(srv1, 1u32)
        st.status = Open
        let chunk1 = Array<Byte>(1024, repeat: b'x')
        let df1 = DataFrame(1u32, 0u8, ArrayWrapper(chunk1), chunk1.size)
        srv1.localWindow.fetchSub(df1.payloadLen)
        srv1.preProcessStreamFrame(df1, st)
        @Assert(srv1.localWindow.load(), DEFAULT_WINDOW_SIZE - 1024u32)

        // Reuse stream on srv2 without handler having read chunk1.
        st.reset(srv2, 3u32)
        @Assert(srv1.localWindow.load(), DEFAULT_WINDOW_SIZE)
        @Assert(srv2.localWindow.load(), DEFAULT_WINDOW_SIZE)
        // responseQueue holds stream-level WU(1, 1024) from onDataRead plus connection-level WU(0, 1024) from reset().
        var foundConnWu = false
        for (_ in 0..2) {
            if (let Some(wu: WindowUpdateFrame) <- srv1.responseQueue.receive()) {
                if (wu.streamId == 0u32 && wu.increment == 1024u32) {
                    foundConnWu = true
                }
            }
        }
        @Assert(foundConnWu)

        // Subcase B: client sends RST_STREAM while unread DATA is queued in dataBBQ.
        // onRSTRead must immediately drain & credit connection window without waiting for reuse.
        let st2 = Stream(srv2, 5u32)
        st2.status = Open
        let chunk2 = Array<Byte>(2048, repeat: b'y')
        let df2 = DataFrame(5u32, 0u8, ArrayWrapper(chunk2), chunk2.size)
        srv2.localWindow.fetchSub(df2.payloadLen)
        srv2.preProcessStreamFrame(df2, st2)
        @Assert(srv2.localWindow.load(), DEFAULT_WINDOW_SIZE - 2048u32)

        srv2.preProcessStreamFrame(RstStreamFrame(5u32, Cancel.code), st2)
        @Assert(srv2.localWindow.load(), DEFAULT_WINDOW_SIZE)

        sock1.close()
        sock2.close()
    }

    private static func initTestServer(srv: HttpServer2, httpServer: Server): Unit {
        srv.server = httpServer
        srv.localSettings.add(SettingsInitialWindowSize.code, DEFAULT_WINDOW_SIZE)
        srv.remoteSettings.add(SettingsMaxFrameSize.code, 16384u32)
    }

    private static func attachTestEngine(st: Stream, srv: HttpServer2): HttpEngineConn2 {
        let engine = HttpEngineConn2(st)
        engine.readTimeout = srv.readTimeout
        engine.writeTimeout = srv.writeTimeout
        engine.readHeaderTimeout = srv.readHeaderTimeout
        engine.maxRequestHeaderSize = srv.maxRequestHeaderSize
        engine.maxRequestBodySize = srv.maxRequestBodySize
        engine.request = st.ctx.request
        st.engineConn = engine
        st.ctx.httpConn = engine
        return engine
    }

    private static func findResponseStatus(srv: HttpServer2, streamId: UInt32): String {
        for (_ in 0..16) {
            let f = srv.responseQueue.receive() ?? break
            match (f) {
                case ff: FieldsFrame where ff.streamId == streamId =>
                    for ((k, v) in ff.fields) {
                        if (k == ":status") {
                            return v
                        }
                    }
                case _ => ()
            }
        }
        return ""
    }

    @TestCase
    func serverRejectsDeclaredContentLengthExceedingMaxRequestBodySize(): Unit {
        let handlerCalled = AtomicBool(false)
        let httpServer = ServerBuilder().addr("127.0.0.1").port(0).maxRequestBodySize(100).build()
        httpServer.logger.level = LogLevel.OFF
        httpServer.distributor.register("/upload", { ctx =>
            handlerCalled.store(true)
            ctx.responseBuilder.status(200).body("ok")
        })

        let sock = MockH2Socket()
        let srv = HttpServer2(sock)
        initTestServer(srv, httpServer)
        let st = Stream(srv, 1u32)
        st.status = Open

        let fields = FieldsList([
            (":method", "POST"),
            (":scheme", "https"),
            (":authority", "example.com"),
            (":path", "/upload"),
            ("content-length", "101")
        ])
        let _ = attachTestEngine(st, srv)
        st.requestFields = fields

        // Also buffer an early DATA frame to verify 413 rejection drains & credits connection window.
        let early = Array<Byte>(40, repeat: b'a')
        let df = DataFrame(1u32, 0u8, ArrayWrapper(early), early.size)
        srv.localWindow.fetchSub(df.payloadLen)
        srv.preProcessStreamFrame(df, st)
        @Assert(srv.localWindow.load(), DEFAULT_WINDOW_SIZE - 40u32)

        st.handle()

        @Assert(!handlerCalled.load())
        @Assert(findResponseStatus(srv, 1u32), "413")
        @Assert(srv.localWindow.load(), DEFAULT_WINDOW_SIZE)
        sock.close()
    }

    @TestCase
    func serverRejectsStreamingBodyExceedingMaxRequestBodySize(): Unit {
        // Subcase A: no Content-Length; handler reads body in small 16-byte chunks while two 60B frames arrive.
        let readBytesBeforeError = AtomicInt64(0)
        let httpServer = ServerBuilder().addr("127.0.0.1").port(0).maxRequestBodySize(100).build()
        httpServer.logger.level = LogLevel.OFF
        httpServer.distributor.register("/stream", { ctx =>
            let buf = Array<Byte>(16, repeat: 0)
            while (true) {
                let n = ctx.request.body.read(buf)
                if (n <= 0) {
                    break
                }
                readBytesBeforeError.fetchAdd(n)
            }
            ctx.responseBuilder.status(200).body("ok")
        })

        let sock = MockH2Socket()
        let srv = HttpServer2(sock)
        initTestServer(srv, httpServer)
        let st = Stream(srv, 1u32)
        st.status = Open
        let engine = attachTestEngine(st, srv)
        st.requestFields = FieldsList([
            (":method", "POST"),
            (":scheme", "https"),
            (":authority", "example.com"),
            (":path", "/stream")
        ])

        // Queue Frame 1 (60B) before handle(); queue Frame 2 (60B, END_STREAM) right after Frame 1
        // is already within limit (60 <= 100), so constructRequest succeeds and handler reads Frame 1
        // in 16B slices before hitting Frame 2.
        let part1 = Array<Byte>(60, repeat: b'a')
        let df1 = DataFrame(1u32, 0u8, ArrayWrapper(part1), part1.size)
        srv.localWindow.fetchSub(df1.payloadLen)
        srv.preProcessStreamFrame(df1, st)

        // Enqueue Frame 2 directly into dataBBQ (simulating arrival while handler reads Frame 1).
        let part2 = Array<Byte>(60, repeat: b'b')
        let df2 = DataFrame(1u32, STREAM_END, ArrayWrapper(part2), part2.size)
        srv.localWindow.fetchSub(df2.payloadLen)
        st.dataBBQ.enqueue(df2)
        st.dataBBQ.close()

        st.handle()

        // Frame 1 (60B) was read cleanly across 4 calls without double-counting; Frame 2 triggered 413.
        @Assert(readBytesBeforeError.load(), 60)
        @Assert(findResponseStatus(srv, 1u32), "413")
        @Assert(srv.localWindow.load(), DEFAULT_WINDOW_SIZE)

        // Subsequent read() after limit exceeded must stay fail-closed with 413.
        var secondReadStatus: UInt16 = 0
        try {
            let _ = engine.read(Array<Byte>(8, repeat: 0))
        } catch (e: HttpStatusException) {
            secondReadStatus = e.statusCode
        }
        @Assert(secondReadStatus, HttpStatusCode.STATUS_REQUEST_CONTENT_TOO_LARGE)

        // Subcase B: pre-arrival burst > limit (no Content-Length) rejects with 413 before handler runs.
        let burstHandlerCalled = AtomicBool(false)
        httpServer.distributor.register("/burst", { ctx =>
            burstHandlerCalled.store(true)
            ctx.responseBuilder.status(200).body("ok")
        })
        let stBurst = Stream(srv, 3u32)
        stBurst.status = Open
        let _ = attachTestEngine(stBurst, srv)
        stBurst.requestFields = FieldsList([
            (":method", "POST"),
            (":scheme", "https"),
            (":authority", "example.com"),
            (":path", "/burst")
        ])
        let burstData = Array<Byte>(120, repeat: b'z')
        let dfBurst = DataFrame(3u32, STREAM_END, ArrayWrapper(burstData), burstData.size)
        srv.localWindow.fetchSub(dfBurst.payloadLen)
        srv.preProcessStreamFrame(dfBurst, stBurst)

        stBurst.handle()

        @Assert(!burstHandlerCalled.load())
        @Assert(findResponseStatus(srv, 3u32), "413")
        @Assert(srv.localWindow.load(), DEFAULT_WINDOW_SIZE)
        sock.close()
    }

    @TestCase
    func serverAllowsMaxRequestBodySizeExactBoundaryUnlimitedAndConnect(): Unit {
        // Subcase A: exact boundary (100 == 100) is accepted and read cleanly.
        let exactBytes = AtomicInt64(0)
        let boundedServer = ServerBuilder().addr("127.0.0.1").port(0).maxRequestBodySize(100).build()
        boundedServer.logger.level = LogLevel.OFF
        boundedServer.distributor.register("/exact", { ctx =>
            let buf = Array<Byte>(32, repeat: 0)
            while (true) {
                let n = ctx.request.body.read(buf)
                if (n <= 0) {
                    break
                }
                exactBytes.fetchAdd(n)
            }
            ctx.responseBuilder.status(200).body("exact")
        })

        let sockA = MockH2Socket()
        let srvA = HttpServer2(sockA)
        initTestServer(srvA, boundedServer)
        let stA = Stream(srvA, 1u32)
        stA.status = Open
        let _ = attachTestEngine(stA, srvA)
        stA.requestFields = FieldsList([
            (":method", "POST"),
            (":scheme", "https"),
            (":authority", "example.com"),
            (":path", "/exact"),
            ("content-length", "100")
        ])
        let exactBody = Array<Byte>(100, repeat: b'e')
        let dfA = DataFrame(1u32, STREAM_END, ArrayWrapper(exactBody), exactBody.size)
        srvA.localWindow.fetchSub(dfA.payloadLen)
        srvA.preProcessStreamFrame(dfA, stA)

        stA.handle()
        @Assert(exactBytes.load(), 100)
        @Assert(findResponseStatus(srvA, 1u32), "200")
        @Assert(srvA.localWindow.load(), DEFAULT_WINDOW_SIZE)

        // Subcase B: maxRequestBodySize(0) is unlimited.
        let unlimitedBytes = AtomicInt64(0)
        let unlimitedServer = ServerBuilder().addr("127.0.0.1").port(0).maxRequestBodySize(0).build()
        unlimitedServer.logger.level = LogLevel.OFF
        unlimitedServer.distributor.register("/unlim", { ctx =>
            let buf = Array<Byte>(128, repeat: 0)
            while (true) {
                let n = ctx.request.body.read(buf)
                if (n <= 0) {
                    break
                }
                unlimitedBytes.fetchAdd(n)
            }
            ctx.responseBuilder.status(200).body("unlim")
        })

        let sockB = MockH2Socket()
        let srvB = HttpServer2(sockB)
        initTestServer(srvB, unlimitedServer)
        let stB = Stream(srvB, 1u32)
        stB.status = Open
        let _ = attachTestEngine(stB, srvB)
        stB.requestFields = FieldsList([
            (":method", "POST"),
            (":scheme", "https"),
            (":authority", "example.com"),
            (":path", "/unlim"),
            ("content-length", "500")
        ])
        let unlimBody = Array<Byte>(500, repeat: b'u')
        let dfB = DataFrame(1u32, STREAM_END, ArrayWrapper(unlimBody), unlimBody.size)
        srvB.localWindow.fetchSub(dfB.payloadLen)
        srvB.preProcessStreamFrame(dfB, stB)

        stB.handle()
        @Assert(unlimitedBytes.load(), 500)
        @Assert(findResponseStatus(srvB, 1u32), "200")
        @Assert(srvB.localWindow.load(), DEFAULT_WINDOW_SIZE)

        // Subcase C: CONNECT tunnel (e.g. WebSocket over HTTP/2) is not capped by maxRequestBodySize.
        let stC = Stream(srvA, 3u32)
        stC.status = Open
        let engC = attachTestEngine(stC, srvA)
        engC.constructRequest(FieldsList([
            (":method", "CONNECT"),
            (":authority", "tunnel.example.com:443")
        ]))
        let tunnelData = Array<Byte>(250, repeat: b't')
        let dfC = DataFrame(3u32, STREAM_END, ArrayWrapper(tunnelData), tunnelData.size)
        srvA.localWindow.fetchSub(dfC.payloadLen)
        srvA.preProcessStreamFrame(dfC, stC)

        var tunnelRead = 0
        let tbuf = Array<Byte>(128, repeat: 0)
        while (true) {
            let n = engC.read(tbuf)
            if (n <= 0) {
                break
            }
            tunnelRead += n
        }
        @Assert(tunnelRead, 250)
        @Assert(srvA.localWindow.load(), DEFAULT_WINDOW_SIZE)

        sockA.close()
        sockB.close()
    }

    @TestCase
    func cookieJarCanonicalizesEncodedDotSegmentsInPath(): Unit {
        let jar = CookieJar.createDefaultCookieJar(ArrayList<String>(["com"]), true)
        let storeUrl = URL.parse("http://example.com/foo/")
        let cookies = ArrayList<Cookie>([Cookie("sid", "secret", path: "/foo/")])
        jar.storeCookies(storeUrl, cookies)

        // Encoded dot-segments resolve to /bar on the server; cookie for /foo/ must NOT match.
        let traversalUrl = URL.parse("http://example.com/foo/%2e%2e/bar")
        let leaked = jar.getCookies(traversalUrl)
        @Assert(leaked.isEmpty())

        // Positive control: genuine child under /foo/ still receives the cookie.
        let normalUrl = URL.parse("http://example.com/foo/baz")
        let matched = jar.getCookies(normalUrl)
        @Assert(matched.size, 1)
        @Assert(matched[0].cookieName, "sid")

        // Default-path computation also canonicalizes encoded dot-segments.
        @Assert(computeDefaultPath(URL.parse("http://example.com/foo/%2e%2e/bar/baz")), "/bar")
    }

    @TestCase
    func http1ConnectRequiresStrictAuthorityForm(): Unit {
        let sock = MockH2Socket()
        let conn = HttpEngineConn1(sock)
        let logger = mutexLogger()
        logger.level = LogLevel.OFF
        conn.logger = logger

        // Valid authority-form targets succeed.
        let okHost = conn.parseUrl("example.com:443", "CONNECT")
        @Assert(okHost.hostName, "example.com")
        @Assert(okHost.port, "443")
        @Assert(okHost.path, "")

        let okIpv6 = conn.parseUrl("[::1]:8443", "CONNECT")
        @Assert(okIpv6.hostName, "::1")
        @Assert(okIpv6.port, "8443")
        @Assert(okIpv6.path, "")

        // Non-authority targets (path, trailing slash, userinfo, bare @, percent-encoded @ or /, query, fragment) must fail with 400.
        let badTargets = [
            "example.com:443/admin",
            "example.com:443/",
            "user:pass@example.com:443",
            "@example.com:443",
            "user%40example.com:443",
            "example.com%2Fadmin:443",
            "example.com:443?q=1",
            "example.com:443#frag"
        ]
        for (target in badTargets) {
            var rejected = false
            try {
                let _ = conn.parseUrl(target, "CONNECT")
            } catch (e: HttpStatusException) {
                @Assert(e.statusCode, HttpStatusCode.STATUS_BAD_REQUEST)
                rejected = true
            }
            @Assert(rejected, true)
        }
        sock.close()
    }

    @TestCase
    func http2PlainConnectRejectsSchemePathAndMissingAuthority(): Unit {
        let srvCfg = ServerBuilder().addr("127.0.0.1").port(0).build()
        let sock = MockH2Socket()
        let srv = HttpServer2(sock)
        initTestServer(srv, srvCfg)

        // Plain CONNECT with only :method and valid authority-form :authority succeeds AND populates request.url.
        let stOk = Stream(srv, 1u32)
        stOk.status = Open
        let engOk = attachTestEngine(stOk, srv)
        engOk.constructRequest(FieldsList([
            (":method", "CONNECT"),
            (":authority", "example.com:443")
        ]))
        @Assert(stOk.ctx.request.url.hostName, "example.com")
        @Assert(stOk.ctx.request.url.port, "443")
        @Assert(stOk.ctx.request.url.path, "")

        // Plain CONNECT with :path, :scheme, missing/invalid :authority, or GET with :protocol must throw ProtocolError.
        let badHeaders: Array<Array<(String, String)>> = [
            [(":method", "CONNECT"), (":authority", "example.com:443"), (":path", "/admin")],
            [(":method", "CONNECT"), (":authority", "example.com:443"), (":scheme", "https")],
            [(":method", "CONNECT")],
            [(":method", "CONNECT"), (":authority", "example.com")],
            [(":method", "CONNECT"), (":authority", "user:pass@example.com:443")],
            [(":method", "CONNECT"), (":authority", "example.com:443/admin")],
            [(":method", "CONNECT"), (":authority", "user%40example.com:443")],
            [(":method", "CONNECT"), (":authority", "not a host")],
            [(":method", "GET"), (":scheme", "https"), (":path", "/"), (":authority", "example.com"), (":protocol", "WebSocket")]
        ]
        var sid: UInt32 = 3u32
        for (hdrs in badHeaders) {
            let st = Stream(srv, sid)
            st.status = Open
            let eng = attachTestEngine(st, srv)
            var rejected = false
            try {
                eng.constructRequest(FieldsList(hdrs))
            } catch (e: HttpStreamException) {
                @Assert(e.h2Error.code, ProtocolError.code)
                rejected = true
            }
            @Assert(rejected, true)
            sid += 2u32
        }
        // When extended CONNECT is enabled: reject GET+:protocol, duplicate :protocol, and extended CONNECT without :authority.
        srv.localSettings.add(SettingsEnableConnectProtocol.code, 1u32)
        let badExtHeaders: Array<Array<(String, String)>> = [
            [(":method", "GET"), (":scheme", "https"), (":path", "/"), (":authority", "example.com"), (":protocol", "WebSocket")],
            [(":method", "CONNECT"), (":protocol", "websocket"), (":protocol", "h2c"), (":scheme", "https"), (":path", "/ws"), (":authority", "example.com:443")],
            [(":method", "CONNECT"), (":protocol", "websocket"), (":scheme", "https"), (":path", "/ws")]
        ]
        for (hdrs in badExtHeaders) {
            let stExtBad = Stream(srv, sid)
            stExtBad.status = Open
            let engExtBad = attachTestEngine(stExtBad, srv)
            var extBadRejected = false
            try {
                engExtBad.constructRequest(FieldsList(hdrs))
            } catch (e: HttpStreamException) {
                @Assert(e.h2Error.code, ProtocolError.code)
                extBadRejected = true
            }
            @Assert(extBadRejected, true)
            sid += 2u32
        }
        sock.close()
    }

    @TestCase
    func http2HandleStreamResetsMalformedConnectWithProtocolError(): Unit {
        let srvCfg = ServerBuilder().addr("127.0.0.1").port(0).build()
        let sock = MockH2Socket()
        let srv = HttpServer2(sock)
        initTestServer(srv, srvCfg)

        let st = Stream(srv, 1u32)
        st.status = Open
        let _ = attachTestEngine(st, srv)
        st.requestFields = FieldsList([
            (":method", "CONNECT"),
            (":authority", "example.com:443"),
            (":path", "/admin")
        ])
        srv.handleStream(st)

        // Stream must enqueue RST_STREAM with ProtocolError (1), NOT InternalError (2).
        match (srv.responseQueue.receive()) {
            case Some(rst: RstStreamFrame) =>
                @Assert(rst.streamId, 1u32)
                @Assert(rst.errorCode, ProtocolError.code)
            case _ => @Fail("Expected RstStreamFrame(ProtocolError) from handleStream on malformed CONNECT")
        }
        sock.close()
    }

    @TestCase
    func http2ClientPlainAndExtendedConnectWiring(): Unit {
        let sock = MockH2Socket()
        let logger = mutexLogger()
        logger.level = LogLevel.OFF
        let local = initializeSettings()

        // Peer SETTINGS has SettingsEnableConnectProtocol = 0 (default).
        sock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let engine = HttpClientEngine2(
            sock,
            local,
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )

        // Extended CONNECT (:protocol present) must be rejected when remote SettingsEnableConnectProtocol == 0.
        let extReqBlocked = HttpRequestBuilder()
            .version(HTTP2_0)
            .method("CONNECT")
            .url("https://example.com:443/udp")
            .header("host", "example.com:443")
            .build()
        extReqBlocked.headers.map.add(Str(":protocol"), HeaderValue("connect-udp"))
        var blocked = false
        try {
            let _ = engine.request(extReqBlocked)
        } catch (e: HttpException) {
            blocked = e.message.contains("CONNECT")
        }
        @Assert(blocked, true)
        engine.close()
        sock.close()

        // Plain CONNECT (no :protocol) must NOT be blocked by request() when remote SettingsEnableConnectProtocol == 0.
        let plainReq = HttpRequestBuilder()
            .version(HTTP2_0)
            .method("CONNECT")
            .url("https://example.com:443")
            .header("host", "example.com:443")
            .build()
        let plainSock = MockH2Socket()
        plainSock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let plainEngine = HttpClientEngine2(
            plainSock,
            initializeSettings(),
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )
        let sawPlainHeaders = AtomicBool(false)
        let plainWaiter = spawn {
            match (waitForFrameOnStream(plainSock, 0x01u8, 1u32, timeout: Duration.second * 2)) {
                case Some(payload) =>
                    let decoder = Decoder(Encoder())
                    let decoded = decoder.decode(payload)
                    var hasMethod = false
                    var hasAuthority = false
                    var hasSchemeOrPath = false
                    for ((k, v) in decoded) {
                        if (k == ":method" && v == "CONNECT") { hasMethod = true }
                        if (k == ":authority" && v == "example.com:443") { hasAuthority = true }
                        if (k == ":scheme" || k == ":path") { hasSchemeOrPath = true }
                    }
                    if (hasMethod && hasAuthority && !hasSchemeOrPath) {
                        sawPlainHeaders.store(true)
                    }
                case None => ()
            }
            plainEngine.close()
            plainSock.close()
        }
        var blockedPlain = false
        try {
            let _ = plainEngine.request(plainReq)
        } catch (e: HttpException) {
            if (e.message.contains("doesn't allow CONNECT")) {
                blockedPlain = true
            }
        } catch (_: Exception) {
            ()
        }
        plainWaiter.get()
        @Assert(blockedPlain, false)
        @Assert(sawPlainHeaders.load(), true)

        // Extended CONNECT with non-'websocket' :protocol ('connect-udp') must emit :protocol, :authority, :method, :scheme, :path.
        let extSock = MockH2Socket()
        extSock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let extEngine = HttpClientEngine2(
            extSock,
            initializeSettings(),
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )
        extEngine.remoteSettings.add(SettingsEnableConnectProtocol.code, 1u32)
        let extReqOk = HttpRequestBuilder()
            .version(HTTP2_0)
            .method("CONNECT")
            .url("https://example.com:443/udp")
            .header("host", "example.com:443")
            .build()
        extReqOk.headers.map.add(Str(":protocol"), HeaderValue("connect-udp"))
        let sawExtHeaders = AtomicBool(false)
        let extWaiter = spawn {
            match (waitForFrameOnStream(extSock, 0x01u8, 1u32, timeout: Duration.second * 2)) {
                case Some(payload) =>
                    let decoder = Decoder(Encoder())
                    let decoded = decoder.decode(payload)
                    var hasProtocol = false
                    var hasScheme = false
                    var hasPath = false
                    var hasAuthority = false
                    for ((k, v) in decoded) {
                        if (k == ":protocol" && v == "connect-udp") { hasProtocol = true }
                        if (k == ":scheme" && v == "https") { hasScheme = true }
                        if (k == ":path" && v == "/udp") { hasPath = true }
                        if (k == ":authority" && v == "example.com:443") { hasAuthority = true }
                    }
                    if (hasProtocol && hasScheme && hasPath && hasAuthority) {
                        sawExtHeaders.store(true)
                    }
                case None => ()
            }
            extEngine.close()
            extSock.close()
        }
        try {
            let _ = extEngine.request(extReqOk)
        } catch (_: Exception) {
            ()
        }
        extWaiter.get()
        @Assert(sawExtHeaders.load(), true)

        // IPv6 extended CONNECT: formatH2Authority brackets IPv6 (matching Host) and :path stays origin-form '/udp'
        // even if caller supplies an unbracketed Host header.
        @Assert(formatH2Authority(URL.parse("https://[::1]/udp")), "[::1]:443")
        @Assert(formatH2Authority(URL.parse("https://[::1]:8443/udp")), "[::1]:8443")
        let ipv6Sock = MockH2Socket()
        ipv6Sock.feed(buildRawH2Frame(0x04u8, 0x00u8, 0u32, Array<Byte>(0, repeat: 0u8)))
        let ipv6Engine = HttpClientEngine2(
            ipv6Sock,
            initializeSettings(),
            logger,
            Duration.second * 5,
            Duration.second * 5,
            {_ => ()},
            false
        )
        ipv6Engine.remoteSettings.add(SettingsEnableConnectProtocol.code, 1u32)
        let ipv6Req = HttpRequestBuilder()
            .version(HTTP2_0)
            .method("CONNECT")
            .url("https://[::1]:443/udp")
            .header("host", "::1:443")
            .build()
        ipv6Req.headers.map.add(Str(":protocol"), HeaderValue("connect-udp"))
        let sawIpv6OriginPath = AtomicBool(false)
        let ipv6Waiter = spawn {
            match (waitForFrameOnStream(ipv6Sock, 0x01u8, 1u32, timeout: Duration.second * 2)) {
                case Some(payload) =>
                    let decoder = Decoder(Encoder())
                    let decoded = decoder.decode(payload)
                    var hasAuth = false
                    var hasPath = false
                    for ((k, v) in decoded) {
                        if (k == ":authority" && v == "[::1]:443") { hasAuth = true }
                        if (k == ":path" && v == "/udp") { hasPath = true }
                    }
                    if (hasAuth && hasPath) {
                        sawIpv6OriginPath.store(true)
                    }
                case None => ()
            }
            ipv6Engine.close()
            ipv6Sock.close()
        }
        try {
            let _ = ipv6Engine.request(ipv6Req)
        } catch (_: Exception) {
            ()
        }
        ipv6Waiter.get()
        @Assert(sawIpv6OriginPath.load(), true)
    }
}
