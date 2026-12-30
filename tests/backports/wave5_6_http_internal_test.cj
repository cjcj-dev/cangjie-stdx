/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj on Linux.
// Covers Wave 5/6 HPACK (HPACK-1..4) and WebSocket (WS-1..4) fixes.
package stdx.net.http

import std.collection.ArrayList
import std.net.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private class W56MockSocket <: StreamingSocket {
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
    public func toString(): String { "W56MockSocket" }
}

private func w56EncodeBlock(encoder: Encoder, fields: ArrayList<(String, String)>): Array<Byte> {
    let sock = W56MockSocket()
    let bw = BufferedWriter(sock)
    let fw = FieldsWriter(bw)
    fw.ensureBlockSize(16384)
    fw.streamId = 1u32
    fw.streamEnd = true
    encoder.encodeTo(fields, fw)
    bw.flush()
    let raw = sock.written.toArray()
    let hpack = ArrayList<Byte>()
    var pos = 0
    while (pos + 9 <= raw.size) {
        let flen = (Int64(raw[pos]) << 16) | (Int64(raw[pos + 1]) << 8) | Int64(raw[pos + 2])
        pos += 9
        if (pos + flen <= raw.size) {
            hpack.add(all: raw[pos..pos + flen])
        }
        pos += flen
    }
    return hpack.toArray()
}

// HPACK-1 & HPACK-2: pending SETTINGS_HEADER_TABLE_SIZE waits for ACK, and after
// ACKed reduction the next block must begin with a Dynamic Table Size Update.
@Test
func testHpack1And2PendingLimitAndAckedReduction() {
    let peerEnc = Encoder(name: "peer", _logger: mutexLogger())
    peerEnc.logger.level = LogLevel.OFF
    let dec = Decoder(Encoder(name: "srv", _logger: mutexLogger()), name: "srv", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    // Local server advertises SETTINGS_HEADER_TABLE_SIZE = 0, not yet ACKed by client.
    dec.setPendingHeaderTableSizeLimit(0)

    // Client sends two blocks using default 4096 dynamic table before ACKing SETTINGS.
    let b1 = w56EncodeBlock(peerEnc, ArrayList<(String, String)>([("x-a", "1")]))
    let b2 = w56EncodeBlock(peerEnc, ArrayList<(String, String)>([("x-a", "1")]))
    let d1 = dec.decode(b1)
    let d2 = dec.decode(b2)
    @Assert(d1.size, 1)
    @Assert(d1[0][0], "x-a")
    @Assert(d2.size, 1)
    @Assert(d2[0][1], "1")

    // Peer ACKs SETTINGS (limit=0 < current 4096).
    dec.ackHeaderTableSizeLimit()

    // HPACK-2: block without leading size update MUST throw HpackException.
    var threwMissing = false
    try {
        let _ = dec.decode([0x82u8]) // :method GET without leading 0x20 size update
    } catch (_: HpackException) {
        threwMissing = true
    }
    @Assert(threwMissing, true)

    // Block with leading size update to 0 followed by :method GET succeeds.
    let d3 = dec.decode([0x20u8, 0x82u8])
    @Assert(d3.size, 1)
    @Assert(d3[0][0], ":method")
    @Assert(d3[0][1], "GET")
}

// HPACK-3: Encoder.encodeTo throwing on maxHeaderListSize must not mutate dynamic table.
@Test
func testHpack3EncodeOverflowDoesNotDesyncTable() {
    let enc = Encoder(name: "enc3", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let peerDec = Decoder(Encoder(name: "dec3", _logger: mutexLogger()), name: "dec3", _logger: mutexLogger())
    peerDec.logger.level = LogLevel.OFF

    // Seed table with ("x", "1")
    let seedWire = w56EncodeBlock(enc, ArrayList<(String, String)>([("x", "1")]))
    let seedDec = peerDec.decode(seedWire)
    @Assert(seedDec[0][0], "x")

    // Enforce maxHeaderListSize = 100 and attempt oversized list: [("y", "2"), ("z", "3"*60)]
    enc.maxHeaderListSize = 100
    var threw = false
    try {
        let _ = w56EncodeBlock(enc, ArrayList<(String, String)>([("y", "2"), ("z", "3" * 60)]))
    } catch (_: HpackException) {
        threw = true
    }
    @Assert(threw, true)

    // Subsequent encode of ("y", "2") must still decode on peer as ("y", "2"), not ("x", "1")!
    let nextWire = w56EncodeBlock(enc, ArrayList<(String, String)>([("y", "2")]))
    let nextDec = peerDec.decode(nextWire)
    @Assert(nextDec.size, 1)
    @Assert(nextDec[0][0], "y")
    @Assert(nextDec[0][1], "2")
}

// HPACK-4: Non-UTF-8 obs-text octets in HPACK string literals must not raise HpackException.
@Test
func testHpack4OpaqueObsTextDecoded() {
    let dec = Decoder(Encoder(name: "dec4", _logger: mutexLogger()), name: "dec4", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF
    let block: Array<Byte> = [0x00u8, 0x01u8, 0x61u8, 0x01u8, 0xFFu8]
    let fields = dec.decode(block)
    @Assert(fields.size, 1)
    @Assert(fields[0][0], "a")
    let rawVal = unsafe { fields[0][1].rawData() }
    @Assert(rawVal.size, 1)
    @Assert(rawVal[0], 0xFFu8)
}

private func w56MakeWs(sock: StreamingSocket, isClient: Bool): WebSocket {
    let bc = BufferedConn(sock)
    bc.logger = mutexLogger()
    bc.logger.level = LogLevel.OFF
    return WebSocket(WebSocketConn1(bc), "", isClient)
}

// WS-1: Non-minimal 16-bit and 64-bit payload lengths must be rejected.
@Test
func testWs1RejectNonMinimalPayloadLength() {
    // Client-to-server PING with 16-bit length encoding of 0: 0x89, 0xFE, 0x00, 0x00, mask[4]
    let sock16 = W56MockSocket(readData: [0x89u8, 0xFEu8, 0x00u8, 0x00u8, 0u8, 0u8, 0u8, 0u8])
    let ws16 = w56MakeWs(sock16, false)
    var threw16 = false
    try {
        let _ = ws16.read()
    } catch (_: WebSocketException) {
        threw16 = true
    }
    @Assert(threw16, true)

    // Client-to-server PING with 64-bit length encoding of 126: 0x89, 0xFF, 0..0, 0x7E, mask[4]
    let sock64 = W56MockSocket(readData: [0x89u8, 0xFFu8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 126u8, 0u8, 0u8, 0u8, 0u8])
    let ws64 = w56MakeWs(sock64, false)
    var threw64 = false
    try {
        let _ = ws64.read()
    } catch (_: WebSocketException) {
        threw64 = true
    }
    @Assert(threw64, true)
}

// WS-2: No frames delivered after receiving peer Close frame.
@Test
func testWs2StopReadAfterClose() {
    // Server-to-client unmasked Close(1000) followed by unmasked Text("hi")
    let data: Array<Byte> = [
        0x88u8, 0x02u8, 0x03u8, 0xE8u8,
        0x81u8, 0x02u8, b'h', b'i'
    ]
    let sock = W56MockSocket(readData: data)
    let ws = w56MakeWs(sock, true)
    let closeFrame = ws.read()
    @Assert(closeFrame.frameType == CloseWebFrame, true)
    var threwAfterClose = false
    try {
        let _ = ws.read()
    } catch (_: WebSocketException) {
        threwAfterClose = true
    }
    @Assert(threwAfterClose, true)
}

// WS-3: Reserved close codes (1004, 1016-2999) and invalid UTF-8 reason rejected on send.
@Test
func testWs3ValidateSentClose() {
    let sock = W56MockSocket()
    let ws = w56MakeWs(sock, false)
    for (badCode in [1004u16, 1016u16, 2000u16, 2999u16]) {
        var threw1 = false
        try {
            ws.writeCloseFrame(status: badCode)
        } catch (_: WebSocketException) {
            threw1 = true
        }
        @Assert(threw1, true)

        var threw2 = false
        try {
            ws.write(CloseWebFrame, [UInt8(badCode >> 8), UInt8(badCode & 0xFFu16)])
        } catch (_: WebSocketException) {
            threw2 = true
        }
        @Assert(threw2, true)
    }
    // Invalid UTF-8 in write(CloseWebFrame, bytes)
    var threwUtf8 = false
    try {
        ws.write(CloseWebFrame, [0x03u8, 0xE8u8, 0xFFu8])
    } catch (_: WebSocketException) {
        threwUtf8 = true
    }
    @Assert(threwUtf8, true)
    @Assert(sock.written.size, 0)
}

// WS-4: At most one Close frame sent even if read() fails after application sent Close.
@Test
func testWs4SingleCloseFrameSent() {
    // Client sends masked malformed frame with RSV1=1 after server already sent Close(1000)
    let sock = W56MockSocket(readData: [0xC1u8, 0x80u8, 0u8, 0u8, 0u8, 0u8])
    let ws = w56MakeWs(sock, false)
    ws.writeCloseFrame(status: 1000u16)
    let bytesAfterFirstClose = sock.written.size
    @Assert(bytesAfterFirstClose > 0, true)

    var threw = false
    try {
        let _ = ws.read()
    } catch (_: WebSocketException) {
        threw = true
    }
    @Assert(threw, true)
    // No second Close frame written!
    @Assert(sock.written.size, bytesAfterFirstClose)
}
