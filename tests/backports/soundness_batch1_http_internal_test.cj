/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj on Linux.
// Covers Bugs #2 (native window release), #5, #6, #7, #8, #9.
package stdx.net.http

import std.collection.ArrayList
import std.net.*
import std.sync.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private class CaptureSocket <: StreamingSocket {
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
    public func toString(): String { "CaptureSocket" }
}

private func encodeBlock(encoder: Encoder, fields: ArrayList<(String, String)>): Array<Byte> {
    let sock = CaptureSocket()
    let bw = BufferedWriter(sock)
    let fw = FieldsWriter(bw)
    fw.blockSize = 16384
    fw.buffer = Array<Byte>(16384, repeat: 0u8)
    fw.streamId = 1u32
    fw.streamEnd = true
    encoder.encodeTo(fields, fw)
    bw.flush()
    let raw = sock.written.toArray()
    // Extract concatenated HPACK payload from H2 HEADERS / CONTINUATION frames (9-byte header each)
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

// Bug #6: 4096 -> 0 -> 4096 between header blocks must emit minTableSize (0) first per RFC 7541 §4.2.
@Test
func bug6HpackMinTableSizeUpdate() {
    let enc = Encoder(name: "test6", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let dec = Decoder(Encoder(name: "peer6", _logger: mutexLogger()), name: "peer6", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    // Block 1: insert ("x-custom", "alpha") into both dynamic tables (index 62)
    let f1 = ArrayList<(String, String)>([("x-custom", "alpha")])
    let b1 = encodeBlock(enc, f1)
    let d1 = dec.decode(b1)
    @Assert(d1.size, 1)
    @Assert(d1[0][0], "x-custom")
    @Assert(d1[0][1], "alpha")

    // Between blocks: 4096 -> 0 -> 4096
    enc.receiveSettingsHeaderTableSize(0)
    enc.receiveSettingsHeaderTableSize(4096)

    // Block 2: encode another header; must emit size update 0 THEN size update 4096!
    let f2 = ArrayList<(String, String)>([("x-next", "beta")])
    let b2 = encodeBlock(enc, f2)
    // First byte MUST be 0x20 (Dynamic Table Size Update to 0)!
    @Assert(b2.size >= 4)
    @Assert(b2[0], 0x20u8)
    // Followed by Dynamic Table Size Update to 4096: 0x3f, 0xe1, 0x1f
    @Assert(b2[1], 0x3Fu8)
    @Assert(b2[2], 0xE1u8)
    @Assert(b2[3], 0x1Fu8)

    let d2 = dec.decode(b2)
    @Assert(d2.size, 1)
    @Assert(d2[0][0], "x-next")
    @Assert(d2[0][1], "beta")

    // Verify peer decoder actually evicted ("x-custom", "alpha"): index 62 is now ("x-next", "beta")
    // and index 63 must be invalid (HpackException)!
    var threw = false
    try {
        // 0x80 | 63 = 0xBF -> Indexed Header Field 63
        let _ = dec.decode([0xBFu8])
    } catch (_: HpackException) {
        threw = true
    }
    @Assert(threw)
}

// Bug #5: Concurrent HPACK SETTINGS table size updates and encodeTo must not race or drop notifications.
@Test
func bug5HpackSettingsRace() {
    let enc = Encoder(name: "test5", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let dec = Decoder(Encoder(name: "peer5", _logger: mutexLogger()), name: "peer5", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    let stop = AtomicBool(false)
    let readerErr = Box<String>("")

    let reader = spawn {
        try {
            let sizes: Array<Int64> = [4096, 0, 512, 4096, 128, 0, 2048, 64, 4096]
            var i = 0
            while (!stop.load()) {
                enc.receiveSettingsHeaderTableSize(sizes[i % sizes.size])
                i += 1
            }
            // Final deterministic size: 0
            enc.receiveSettingsHeaderTableSize(0)
        } catch (e: Exception) {
            readerErr.value = e.toString()
        }
    }

    let blocks = ArrayList<Array<Byte>>()
    for (i in 0..800) {
        let fields = ArrayList<(String, String)>([
            ("x-iter", "val-${i}"),
            ("x-dup", "same-${i % 17}"),
            ("content-type", "text/plain")
        ])
        blocks.add(encodeBlock(enc, fields))
    }
    stop.store(true)
    reader.get()
    @Assert(readerErr.value, "")

    // Emit one final block after reader settled on size=0; MUST contain size update 0!
    let finalFields = ArrayList<(String, String)>([("x-final", "ok")])
    let finalBlock = encodeBlock(enc, finalFields)
    blocks.add(finalBlock)

    // Every single block must decode cleanly in order against one peer Decoder!
    for (idx in 0..blocks.size) {
        let decoded = dec.decode(blocks[idx])
        @Assert(decoded.size >= 1)
    }

    // After final size=0, dynamic table must be empty (index 62 must throw HpackException)
    var index62Invalid = false
    try {
        let _ = dec.decode([0xBEu8]) // 0x80 | 62
    } catch (_: HpackException) {
        index62Invalid = true
    }
    @Assert(index62Invalid)
}

private func huffmanEncode(s: String): Array<Byte> {
    let raw = s.toArray()
    let codes = QuickHuffman.CODES
    let out = ArrayList<Byte>()
    var acc: UInt64 = 0
    var accBits: Int64 = 0
    for (b in raw) {
        let entry = codes[Int64(b)]
        let bitsLen = Int64(entry & 0xFFFF_FFFFu64)
        let codeLsb = entry >> UInt64(64 - bitsLen)
        acc = (acc << UInt64(bitsLen)) | codeLsb
        accBits += bitsLen
        while (accBits >= 8) {
            accBits -= 8
            out.add(UInt8((acc >> UInt64(accBits)) & 0xFFu64))
        }
    }
    if (accBits > 0) {
        let pad = 8 - accBits
        out.add(UInt8(((acc << UInt64(pad)) | ((1u64 << UInt64(pad)) - 1u64)) & 0xFFu64))
    }
    return out.toArray()
}

// Bug #7: HPACK decoder must check maxHeaderListSize on decoded length, not Huffman encoded byte length.
@Test
func bug7HpackHuffmanDecodedLimit() {
    let enc = Encoder(name: "test7", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let dec = Decoder(enc, name: "test7", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF
    dec.maxHeaderListSize = 100

    // Build literal without indexing (0x00), raw name "x" (len=1), Huffman-encoded 64 tildes ('~', 13 bits each -> 104 bytes).
    // Decoded field size = 1 + 64 + 32 = 97 <= 100, even though Huffman length is 104 > 100!
    let tildes64 = String(Array<Rune>(64, repeat: r'~'))
    let huffVal = huffmanEncode(tildes64)
    @Assert(huffVal.size, 104)

    let block = ArrayList<Byte>()
    block.add(0x00u8) // literal without indexing, new name
    block.add(0x01u8) // raw name len 1
    block.add(b'x')
    block.add(0x80u8 | UInt8(huffVal.size)) // Huffman flag + len 104 (< 127)
    block.add(all: huffVal)

    let decoded = dec.decode(block.toArray())
    @Assert(decoded.size, 1)
    @Assert(decoded[0][0], "x")
    @Assert(decoded[0][1], tildes64)

    // Control: 70 tildes -> decoded size = 1 + 70 + 32 = 103 > 100 -> MUST throw HpackException!
    let tildes70 = String(Array<Rune>(70, repeat: r'~'))
    let huff70 = huffmanEncode(tildes70)
    let overBlock = ArrayList<Byte>()
    overBlock.add(0x00u8)
    overBlock.add(0x01u8)
    overBlock.add(b'x')
    overBlock.add(0x80u8 | UInt8(huff70.size))
    overBlock.add(all: huff70)

    var threwOver = false
    try {
        let _ = dec.decode(overBlock.toArray())
    } catch (_: HpackException) {
        threwOver = true
    }
    @Assert(threwOver)
}

// Bug #8: Malformed HPACK integer overflow must throw HpackException (CompressionError), not OverflowException!
@Test
func bug8HpackIntegerOverflowErrorPath() {
    let enc = Encoder(name: "test8", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let dec = Decoder(enc, name: "test8", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    // Indexed integer: 0xff + nine 0xff bytes + 0x7f -> overflows Int64!
    let malformed: Array<Byte> = [
        0xFFu8,
        0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8,
        0x7Fu8
    ]

    var caughtHpack = false
    try {
        let _ = dec.decode(malformed)
    } catch (_: HpackException) {
        caughtHpack = true
    }
    @Assert(caughtHpack)

    // Also verify decodeFields maps it to HttpConnectionException(CompressionError)
    var caughtCompressionErr = false
    try {
        let _ = decodeFields(dec, malformed)
    } catch (e: HttpConnectionException) {
        caughtCompressionErr = (e.h2Error.code == CompressionError.code)
    }
    @Assert(caughtCompressionErr)

    // Also test 8x 0xff + 0x7f (9th continuation byte adding 127<<56 to value > 2^56)
    let malformed9: Array<Byte> = [
        0xFFu8,
        0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8,
        0x7Fu8
    ]
    var caughtHpack9 = false
    try {
        let _ = dec.decode(malformed9)
    } catch (_: HpackException) {
        caughtHpack9 = true
    }
    @Assert(caughtHpack9)
}

// Bug #9: Stale HTTP Date on CAS loser after idle period.
@Test
func bug9StaleHttpDateOnCasLoser() {
    let stale = currentHttpDate()
    let target = stale.expires + Duration.millisecond * 100
    let nThreads: Int64 = 12
    let staleHits = AtomicInt64(0)

    let workers = Array<Future<Unit>>(nThreads, { _ =>
        spawn {
            let now = MonoTime.now()
            if (target > now + Duration.millisecond * 5) {
                sleep(target - now - Duration.millisecond * 5)
            }
            while (MonoTime.now() < target) {}
            let d = currentHttpDate()
            if (d.epochSecond <= stale.epochSecond) {
                staleHits.fetchAdd(1)
            }
        }
    })
    for (w in workers) {
        w.get()
    }
    @Assert(staleHits.load(), 0)
}
