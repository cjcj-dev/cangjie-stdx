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
import std.sync.{Condition, Mutex}
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*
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
}
