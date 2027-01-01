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
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

class FrameSocket <: StreamingSocket {
    let written = ArrayList<Byte>()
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
            return 0
        }
        let n = min(buf.size, readData.size - readPos)
        readData.copyTo(buf, readPos, 0, n)
        readPos += n
        return n
    }
    public func write(payload: Array<Byte>): Unit {
        written.add(all: payload)
    }
    public func close(): Unit { _closed = true }
    public func isClosed(): Bool { _closed }
    public func toString(): String { "FrameSocket" }
}

private func makeFrameSocket(sock: StreamingSocket, isClient: Bool): WebSocket {
    let bc = BufferedConn(sock)
    bc.logger = mutexLogger()
    bc.logger.level = LogLevel.OFF
    return WebSocket(WebSocketConn1(bc), "", isClient)
}

// Non-minimal 16-bit and 64-bit payload lengths must be rejected.
@Test
func testWebSocketRejectNonMinimalPayloadLength() {
    // Client-to-server PING with 16-bit length encoding of 0: 0x89, 0xFE, 0x00, 0x00, mask[4]
    let sock16 = FrameSocket(readData: [0x89u8, 0xFEu8, 0x00u8, 0x00u8, 0u8, 0u8, 0u8, 0u8])
    let ws16 = makeFrameSocket(sock16, false)
    @AssertThrows[WebSocketException](ws16.read())

    // Client-to-server PING with 64-bit length encoding of 126: 0x89, 0xFF, 0..0, 0x7E, mask[4]
    let sock64 = FrameSocket(readData: [0x89u8, 0xFFu8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 126u8, 0u8, 0u8, 0u8, 0u8])
    let ws64 = makeFrameSocket(sock64, false)
    @AssertThrows[WebSocketException](ws64.read())
}

// No frames delivered after receiving peer Close frame.
@Test
func testWebSocketStopReadAfterClose() {
    // Server-to-client unmasked Close(1000) followed by unmasked Text("hi")
    let data: Array<Byte> = [
        0x88u8, 0x02u8, 0x03u8, 0xE8u8,
        0x81u8, 0x02u8, b'h', b'i'
    ]
    let sock = FrameSocket(readData: data)
    let ws = makeFrameSocket(sock, true)
    let closeFrame = ws.read()
    @Assert(closeFrame.frameType == CloseWebFrame, true)
    @AssertThrows[WebSocketException](ws.read())
}

// Reserved close codes (1004, 1016-2999) and invalid UTF-8 reason rejected on send.
@Test
func testWebSocketValidateSentClose() {
    let sock = FrameSocket()
    let ws = makeFrameSocket(sock, false)
    for (badCode in [1004u16, 1016u16, 2000u16, 2999u16]) {
        @AssertThrows[WebSocketException](ws.writeCloseFrame(status: badCode))

        @AssertThrows[WebSocketException](ws.write(CloseWebFrame, [UInt8(badCode >> 8), UInt8(badCode & 0xFFu16)]))
    }
    // Invalid UTF-8 in write(CloseWebFrame, bytes)
    @AssertThrows[WebSocketException](ws.write(CloseWebFrame, [0x03u8, 0xE8u8, 0xFFu8]))
    @Assert(sock.written.size, 0)
}

// At most one Close frame sent even if read() fails after application sent Close.
@Test
func testWebSocketSingleCloseFrameSent() {
    // Client sends masked malformed frame with RSV1=1 after server already sent Close(1000)
    let sock = FrameSocket(readData: [0xC1u8, 0x80u8, 0u8, 0u8, 0u8, 0u8])
    let ws = makeFrameSocket(sock, false)
    ws.writeCloseFrame(status: 1000u16)
    let bytesAfterFirstClose = sock.written.size
    @Assert(bytesAfterFirstClose > 0, true)

    @AssertThrows[WebSocketException](ws.read())
    // No second Close frame written!
    @Assert(sock.written.size, bytesAfterFirstClose)
}
