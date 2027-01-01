/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private func encodeHeaderBlock(encoder: Encoder, fields: ArrayList<(String, String)>): Array<Byte> {
    let sock = FrameSocket()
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

private func encodeNeverIndexed(name: String, value: String): Array<Byte> {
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

// Exhausting sensitiveFields budget must enter conservative never-indexing mode.
@Test
func malformedHeaderBlocksSignalCompressionError() {
    let blocks: Array<Array<Byte>> = [
        [0x80], [0x40, 5, b'a', b'b'], [0x82, 0x20], [0x40, 0x81, 0xff],
        [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f]
    ]
    for (block in blocks) {
        let encoder = Encoder(name: "peer", _logger: mutexLogger())
        let decoder = Decoder(encoder, name: "receiver", _logger: mutexLogger())
        let err = @ExpectThrows[HttpConnectionException](decodeFields(decoder, block))
        @Expect(err.getOrThrow().h2Error.code, H2Error.CompressionError.code)
    }
}

@Test
func testHpackSensitiveOverflowNeverIndexes() {
    let enc = Encoder(name: "ovf", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let dec = Decoder(enc, name: "ovf", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    for (i in 0..1030) {
        let _ = dec.decode(encodeNeverIndexed("x-s-${i}", "v"))
    }
    @Assert(enc.isSensitiveOverflow(), true)

    // Encoding an untracked header after overflow MUST use 0x10 (never-indexed), NOT 0x40/0x80.
    let block1 = encodeHeaderBlock(enc, ArrayList<(String, String)>([("x-s-1029", "top-secret")]))
    @Assert((block1[0] & 0xF0u8), 0x10u8)

    // Re-encoding the exact same field must STILL use 0x10 (never inserted into dynamic table).
    let block2 = encodeHeaderBlock(enc, ArrayList<(String, String)>([("x-s-1029", "top-secret")]))
    @Assert((block2[0] & 0xF0u8), 0x10u8)
}

// Encoder must cap initial table size at min(localLimit, 4096) until peer SETTINGS arrives.
@Test
func testHpackInitialTableSizeCappedAt4096() {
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
        let wire = encodeHeaderBlock(enc, fields)
        let decoded = peerDec.decode(wire)
        @Assert(decoded.size, 2)
        @Assert(decoded[0][0], "x-k-${i}")
        @Assert(decoded[1][0], "x-k-0")
    }
}

// SettingsFrame preserves duplicate entries in wire order.
@Test
func testSettingsOrderedDuplicatePreservation() {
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
    let wire = encodeHeaderBlock(enc, ArrayList<(String, String)>([("x-a", "b")]))
    // Must begin with Dynamic Table Size Update to 0 (0x20) followed by 4096 (0x3F...).
    @Assert(wire[0], 0x20u8)
    @Assert(wire[1], 0x3Fu8)
}

// pending SETTINGS_HEADER_TABLE_SIZE waits for ACK, and after
// ACKed reduction the next block must begin with a Dynamic Table Size Update.
@Test
func testHpackPendingLimitAndAckedReduction() {
    let peerEnc = Encoder(name: "peer", _logger: mutexLogger())
    peerEnc.logger.level = LogLevel.OFF
    let dec = Decoder(Encoder(name: "srv", _logger: mutexLogger()), name: "srv", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    // Local server advertises SETTINGS_HEADER_TABLE_SIZE = 0, not yet ACKed by client.
    dec.setPendingHeaderTableSizeLimit(0)

    // Client sends two blocks using default 4096 dynamic table before ACKing SETTINGS.
    let b1 = encodeHeaderBlock(peerEnc, ArrayList<(String, String)>([("x-a", "1")]))
    let b2 = encodeHeaderBlock(peerEnc, ArrayList<(String, String)>([("x-a", "1")]))
    let d1 = dec.decode(b1)
    let d2 = dec.decode(b2)
    @Assert(d1.size, 1)
    @Assert(d1[0][0], "x-a")
    @Assert(d2.size, 1)
    @Assert(d2[0][1], "1")

    // Peer ACKs SETTINGS (limit=0 < current 4096).
    dec.ackHeaderTableSizeLimit()

    // block without leading size update MUST throw HpackException.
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

// Encoder.encodeTo throwing on maxHeaderListSize must not mutate dynamic table.
@Test
func testHpackEncodeOverflowDoesNotDesyncTable() {
    let enc = Encoder(name: "enc3", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let peerDec = Decoder(Encoder(name: "dec3", _logger: mutexLogger()), name: "dec3", _logger: mutexLogger())
    peerDec.logger.level = LogLevel.OFF

    // Seed table with ("x", "1")
    let seedWire = encodeHeaderBlock(enc, ArrayList<(String, String)>([("x", "1")]))
    let seedDec = peerDec.decode(seedWire)
    @Assert(seedDec[0][0], "x")

    // Enforce maxHeaderListSize = 100 and attempt oversized list: [("y", "2"), ("z", "3"*60)]
    enc.maxHeaderListSize = 100
    var threw = false
    try {
        let _ = encodeHeaderBlock(enc, ArrayList<(String, String)>([("y", "2"), ("z", "3" * 60)]))
    } catch (_: HpackException) {
        threw = true
    }
    @Assert(threw, true)

    // Subsequent encode of ("y", "2") must still decode on peer as ("y", "2"), not ("x", "1")!
    let nextWire = encodeHeaderBlock(enc, ArrayList<(String, String)>([("y", "2")]))
    let nextDec = peerDec.decode(nextWire)
    @Assert(nextDec.size, 1)
    @Assert(nextDec[0][0], "y")
    @Assert(nextDec[0][1], "2")
}

// Non-UTF-8 obs-text octets in HPACK string literals must not raise HpackException.
@Test
func testHpackOpaqueObsTextDecoded() {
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
