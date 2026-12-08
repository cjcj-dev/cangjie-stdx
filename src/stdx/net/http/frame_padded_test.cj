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
import std.unittest.*
import std.unittest.testmacro.*

class CaptureSocket <: StreamingSocket {
    let written = ArrayList<Byte>()
    var closed = false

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

    public func read(_: Array<Byte>): Int64 { 0 }

    public func write(byteArray: Array<UInt8>): Unit {
        for (b in byteArray) {
            written.add(b)
        }
    }

    public func isClosed(): Bool { closed }
    public func close(): Unit { closed = true }
    public func toString(): String { "CaptureSocket" }
}

@Test
class Http2PaddedFrameTest {
    @TestCase
    func dataFrameStripsPadLengthAndTrailingPadding(): Unit {
        let paddedPayload: Array<Byte> = [0x02u8, b'h', b'i', 0x00u8, 0x00u8]
        let padded = DataFrame(1u32, PADDED, ArrayWrapper(paddedPayload), paddedPayload.size)
        @Assert(padded.payloadLen, 5u32)
        @Assert(padded.size, 2)
        @Assert(padded.data, [b'h', b'i'])

        let zeroPadPayload: Array<Byte> = [0x00u8, b'h', b'i']
        let zeroPad = DataFrame(1u32, PADDED, ArrayWrapper(zeroPadPayload), zeroPadPayload.size)
        @Assert(zeroPad.payloadLen, 3u32)
        @Assert(zeroPad.size, 2)
        @Assert(zeroPad.data, [b'h', b'i'])

        let emptyBodyPayload: Array<Byte> = [0x02u8, 0x00u8, 0x00u8]
        let emptyBody = DataFrame(1u32, PADDED, ArrayWrapper(emptyBodyPayload), emptyBodyPayload.size)
        @Assert(emptyBody.payloadLen, 3u32)
        @Assert(emptyBody.size, 0)
        @Assert(emptyBody.data.size, 0)

        let plainPayload: Array<Byte> = [b'h', b'i']
        let plain = DataFrame(1u32, 0u8, ArrayWrapper(plainPayload), plainPayload.size)
        @Assert(plain.payloadLen, 2u32)
        @Assert(plain.size, 2)
        @Assert(plain.data, [b'h', b'i'])
    }

    @TestCase
    func dataFrameWriteToRoundTripAndRejectsInvalidPadding(): Unit {
        // Read-built padded frame round-trip
        let readRaw: Array<Byte> = [0x02u8, b'o', b'k', 0x00u8, 0x00u8]
        let fromRead = DataFrame(3u32, PADDED, ArrayWrapper(readRaw), readRaw.size)
        let sock1 = CaptureSocket()
        fromRead.writeTo(BufferedWriter(sock1))
        let wire1 = sock1.written.toArray()
        @Assert(wire1.size, 9 + 5)
        @Assert(wire1[9..], readRaw)

        // Write-built padded frame data accessor + round-trip
        let fromWrite = DataFrame(3u32, [b'o', b'k'], 2, padLen: 2u8, last: false)
        @Assert(fromWrite.payloadLen, 5u32)
        @Assert(fromWrite.size, 2)
        @Assert(fromWrite.data, [b'o', b'k'])
        let sock2 = CaptureSocket()
        fromWrite.writeTo(BufferedWriter(sock2))
        let wire2 = sock2.written.toArray()
        @Assert(wire2.size, 9 + 5)
        @Assert(wire2[9..], readRaw)

        // padLen >= payloadLen rejected
        var threwOverflow = false
        try {
            let badPad: Array<Byte> = [0x03u8, 0x00u8, 0x00u8]
            let _ = DataFrame(3u32, PADDED, ArrayWrapper(badPad), badPad.size)
        } catch (_: HttpConnectionException) {
            threwOverflow = true
        }
        @Assert(threwOverflow)

        // non-zero padding byte rejected
        var threwNonZero = false
        try {
            let nonZeroPad: Array<Byte> = [0x02u8, b'a', 0x00u8, 0x01u8]
            let _ = DataFrame(3u32, PADDED, ArrayWrapper(nonZeroPad), nonZeroPad.size)
        } catch (_: HttpConnectionException) {
            threwNonZero = true
        }
        @Assert(threwNonZero)
    }

    @TestCase
    func pushPromiseFrameOffsetsPromisedIdAndRejectsShortPadded(): Unit {
        let payload: Array<Byte> = [0x01u8, 0x00u8, 0x00u8, 0x00u8, 0x02u8, 0xAAu8, 0x00u8]
        let frame = PushFrame(1u32, PADDED, ArrayWrapper(payload), payload.size)
        @Assert(frame.promisedId, 2u32)
        @Assert(frame.fieldBlock, [0xAAu8])

        // Exact boundary: padLen == payloadLen - 5 (empty fieldBlock) is valid
        let exactBoundary: Array<Byte> = [0x01u8, 0x00u8, 0x00u8, 0x00u8, 0x04u8, 0x00u8]
        let emptyBlockFrame = PushFrame(1u32, PADDED, ArrayWrapper(exactBoundary), exactBoundary.size)
        @Assert(emptyBlockFrame.promisedId, 4u32)
        @Assert(emptyBlockFrame.fieldBlock.size, 0)

        var threwProtocolError = false
        try {
            let shortPayload: Array<Byte> = [0x00u8, 0x00u8, 0x00u8, 0x02u8]
            let _ = PushFrame(1u32, PADDED, ArrayWrapper(shortPayload), shortPayload.size)
        } catch (_: HttpConnectionException) {
            threwProtocolError = true
        }
        @Assert(threwProtocolError)

        var threwPadTooLarge = false
        try {
            let badPad: Array<Byte> = [0x02u8, 0x00u8, 0x00u8, 0x00u8, 0x04u8, 0x00u8]
            let _ = PushFrame(1u32, PADDED, ArrayWrapper(badPad), badPad.size)
        } catch (_: HttpConnectionException) {
            threwPadTooLarge = true
        }
        @Assert(threwPadTooLarge)
    }

    @TestCase
    func headersFramePaddedPriorityReadsFullDependencyAndRejectsShort(): Unit {
        let payload: Array<Byte> = [0x01u8, 0x00u8, 0x00u8, 0x00u8, 0x05u8, 0x10u8, 0xBBu8, 0x00u8]
        let frame = HeadersFrame(1u32, PADDED | HAS_PRIORITY, ArrayWrapper(payload), payload.size)
        @Assert(frame.streamDependency, Some(5u32))
        @Assert(frame.weight, Some(0x10u8))
        @Assert(frame.fieldBlock, [0xBBu8])

        // Exact boundary: padLen == payloadLen - 6 (empty fieldBlock) is valid
        let exactBoundary: Array<Byte> = [0x01u8, 0x00u8, 0x00u8, 0x00u8, 0x07u8, 0x20u8, 0x00u8]
        let emptyBlockFrame = HeadersFrame(1u32, PADDED | HAS_PRIORITY, ArrayWrapper(exactBoundary), exactBoundary.size)
        @Assert(emptyBlockFrame.streamDependency, Some(7u32))
        @Assert(emptyBlockFrame.weight, Some(0x20u8))
        @Assert(emptyBlockFrame.fieldBlock.size, 0)

        var threwProtocolError = false
        try {
            let shortPayload: Array<Byte> = [0x00u8, 0x00u8, 0x00u8, 0x00u8, 0x05u8]
            let _ = HeadersFrame(1u32, PADDED | HAS_PRIORITY, ArrayWrapper(shortPayload), shortPayload.size)
        } catch (_: HttpConnectionException) {
            threwProtocolError = true
        }
        @Assert(threwProtocolError)

        var threwPadTooLarge = false
        try {
            let badPad: Array<Byte> = [0x02u8, 0x00u8, 0x00u8, 0x00u8, 0x07u8, 0x20u8, 0x00u8]
            let _ = HeadersFrame(1u32, PADDED | HAS_PRIORITY, ArrayWrapper(badPad), badPad.size)
        } catch (_: HttpConnectionException) {
            threwPadTooLarge = true
        }
        @Assert(threwPadTooLarge)
    }

    @TestCase
    func canonicalPathResolvesTrailingDotSegments(): Unit {
        @Assert(canonicalPath("/foo/.."), "/")
        @Assert(canonicalPath("/foo/."), "/foo/")
        @Assert(canonicalPath("/.."), "/")
        @Assert(canonicalPath("/."), "/")
        @Assert(canonicalPath("/foo/bar/.."), "/foo/")
        @Assert(canonicalPath("/a/b/c"), "/a/b/c")
    }
}
