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
}
