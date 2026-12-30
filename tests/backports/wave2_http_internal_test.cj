/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj on Linux.
// Covers Wave-2 internal HTTP fixes: #2, #3, #6, #8, #12, #13, #17.
package stdx.net.http

import std.collection.ArrayList
import std.net.*
import std.sync.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.encoding.url.URL
import stdx.log.*

private class W2CaptureSocket <: StreamingSocket {
    let written = ArrayList<Byte>()
    private var _closed = false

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
    public func read(_: Array<Byte>): Int64 { 0 }
    public func write(payload: Array<Byte>): Unit {
        written.add(all: payload)
    }
    public func close(): Unit { _closed = true }
    public func isClosed(): Bool { _closed }
    public func toString(): String { "W2CaptureSocket" }
}

private func w2EncodeBlock(encoder: Encoder, fields: ArrayList<(String, String)>): Array<Byte> {
    let sock = W2CaptureSocket()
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

private func w2EncodeNeverIndexed(name: String, value: String): Array<Byte> {
    let out = ArrayList<Byte>()
    out.add(0x10u8)
    let nb = name.toArray()
    out.add(UInt8(nb.size))
    out.add(all: nb)
    let vb = value.toArray()
    out.add(UInt8(vb.size))
    out.add(all: vb)
    return out.toArray()
}

// #3: HttpRequest.reset() must clear cached _form and formRead.
@Test
func testW2HttpRequestResetClearsForm() {
    let req = HttpRequest()
    req._method = "GET"
    req._url = URL.parse("/search?key=secret_first")
    @Assert(req.form.get("key") ?? "", "secret_first")

    req.reset()
    req._method = "GET"
    req._url = URL.parse("/search?key=second_val")
    @Assert(req.form.get("key") ?? "", "second_val")

    // Also test POST form body -> reset -> POST with different body
    req.reset()
    req._method = "POST"
    req._url = URL.parse("/submit")
    req.headers.add("content-type", "application/x-www-form-urlencoded")
    req._body = HttpRawBody("user=alice".toArray())
    @Assert(req.form.get("user") ?? "", "alice")

    req.reset()
    req._method = "POST"
    req._url = URL.parse("/submit")
    req.headers.add("content-type", "application/x-www-form-urlencoded")
    req._body = HttpRawBody("user=bob".toArray())
    @Assert(req.form.get("user") ?? "", "bob")
}

// #6: Padded DataFrame must expose unpadded slice after Pad Length byte while keeping payloadLen.
@Test
func testW2PaddedDataFrameSliceAndLength() {
    // padLen=3, appData="abc", padding=[0,0,0] -> total wire payloadLen=7
    let raw: Array<Byte> = [3u8, b'a', b'b', b'c', 0u8, 0u8, 0u8]
    let df = DataFrame(1u32, PADDED | STREAM_END, ArrayWrapper(raw), raw.size)
    @Assert(df.payloadLen, 7u32)
    @Assert(df.size, 3)
    @Assert(df.data.size, 3)
    @Assert(String.fromUtf8(df.data), "abc")

    // Padding-only DataFrame: padLen=4, appData="", padding=[0,0,0,0] -> wire payloadLen=5
    let padOnly: Array<Byte> = [4u8, 0u8, 0u8, 0u8, 0u8]
    let dfEmpty = DataFrame(1u32, PADDED, ArrayWrapper(padOnly), padOnly.size)
    @Assert(dfEmpty.payloadLen, 5u32)
    @Assert(dfEmpty.size, 0)
    @Assert(dfEmpty.data.size, 0)
}

// #2: ClosableBlockingQueue enqueue + closeAndDrain accounts for every item exactly once.
@Test
func testW2ClosableBlockingQueueExactCredit() {
    for (_ in 0..200) {
        let q = ClosableBlockingQueue<Int64>(Int64.Max)
        let accounted = AtomicInt64(0)
        let n: Int64 = 64
        let fut = spawn {
            for (i in 0..n) {
                if (!q.enqueue(i)) {
                    accounted.fetchAdd(1)
                }
            }
        }
        // Interleave closeAndDrain concurrently with enqueues.
        q.closeAndDrain { _ => accounted.fetchAdd(1) }
        fut.get()
        // Drain again (idempotent) to verify nothing leaked after close.
        q.closeAndDrain { _ => accounted.fetchAdd(1) }
        @Assert(accounted.load(), n)
    }
}

// #8: Exhausting sensitiveFields budget must enter conservative never-indexing mode.
@Test
func testW2HpackSensitiveOverflowNeverIndexes() {
    let enc = Encoder(name: "ovf", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let dec = Decoder(enc, name: "ovf", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    for (i in 0..1030) {
        let _ = dec.decode(w2EncodeNeverIndexed("x-s-${i}", "v"))
    }
    @Assert(enc.isSensitiveOverflow(), true)

    // Encoding an untracked header after overflow MUST use 0x10 (never-indexed), NOT 0x40/0x80.
    let block1 = w2EncodeBlock(enc, ArrayList<(String, String)>([("x-s-1029", "top-secret")]))
    @Assert((block1[0] & 0xF0u8), 0x10u8)

    // Re-encoding the exact same field must STILL use 0x10 (never inserted into dynamic table).
    let block2 = w2EncodeBlock(enc, ArrayList<(String, String)>([("x-s-1029", "top-secret")]))
    @Assert((block2[0] & 0xF0u8), 0x10u8)
}

// #12: Encoder must cap initial table size at min(localLimit, 4096) until peer SETTINGS arrives.
@Test
func testW2HpackInitialTableSizeCappedAt4096() {
    let enc = Encoder(name: "initcap", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    // Local limit > 4096, peer omitted SETTINGS_HEADER_TABLE_SIZE (stays at 4096 default).
    enc.setHeaderTableSizeLimit(8192)

    let peerDec = Decoder(Encoder(name: "peer", _logger: mutexLogger()), name: "peer", _logger: mutexLogger())
    peerDec.logger.level = LogLevel.OFF
    // Peer retains default 4096 table limit.

    // Insert > 6000 bytes of headers across blocks and re-encode earlier ones.
    let val = "v" * 200
    for (i in 0..40) {
        let fields = ArrayList<(String, String)>([("x-k-${i}", val), ("x-k-0", val)])
        let wire = w2EncodeBlock(enc, fields)
        let decoded = peerDec.decode(wire)
        @Assert(decoded.size, 2)
        @Assert(decoded[0][0], "x-k-${i}")
        @Assert(decoded[1][0], "x-k-0")
    }
}

// #13: SettingsFrame preserves duplicate entries in wire order.
@Test
func testW2SettingsOrderedDuplicatePreservation() {
    // Two SETTINGS_HEADER_TABLE_SIZE entries: 0 then 4096.
    let payload: Array<Byte> = [
        0x00u8, 0x01u8, 0x00u8, 0x00u8, 0x00u8, 0x00u8,
        0x00u8, 0x01u8, 0x00u8, 0x00u8, 0x10u8, 0x00u8
    ]
    let sf = SettingsFrame(0u32, 0u8, ArrayWrapper(payload), payload.size)
    @Assert(sf.orderedSettings.size, 2)
    @Assert(sf.orderedSettings[0][0], 1u16)
    @Assert(sf.orderedSettings[0][1], 0u32)
    @Assert(sf.orderedSettings[1][0], 1u16)
    @Assert(sf.orderedSettings[1][1], 4096u32)

    // Feeding orderedSettings into Encoder must record minSize=0 and targetSize=4096.
    let enc = Encoder(name: "dup", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    for ((k, v) in sf.orderedSettings) {
        if (k == SettingsHeaderTableSize.code) {
            enc.receiveSettingsHeaderTableSize(Int64(v))
        }
    }
    let wire = w2EncodeBlock(enc, ArrayList<(String, String)>([("x-a", "b")]))
    // Must begin with Dynamic Table Size Update to 0 (0x20) followed by 4096 (0x3F...).
    @Assert(wire[0], 0x20u8)
    @Assert(wire[1], 0x3Fu8)
}
