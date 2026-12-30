/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
// Verifies that HPACK Encoder.sensitiveFields is bounded in both entry count and bytes.
package stdx.net.http

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private func encodeNeverIndexedLiteral(name: String, value: String): Array<Byte> {
    let out = ArrayList<Byte>()
    // 0x10 = Literal Header Field Never Indexed, new name (index = 0)
    out.add(0x10u8)
    let nameBytes = name.toArray()
    appendPlainString(out, nameBytes)
    let valBytes = value.toArray()
    appendPlainString(out, valBytes)
    return out.toArray()
}

private func appendPlainString(out: ArrayList<Byte>, bytes: Array<Byte>): Unit {
    let len = bytes.size
    if (len < 127) {
        out.add(UInt8(len))
    } else {
        out.add(127u8)
        var rem = len - 127
        while (rem >= 128) {
            out.add(UInt8((rem & 0x7F) | 0x80))
            rem >>= 7
        }
        out.add(UInt8(rem))
    }
    out.add(all: bytes)
}

@Test
func testHpackSensitiveFieldsEntryCap() {
    let enc = Encoder(name: "cap-test", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let dec = Decoder(enc, name: "cap-test", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    // Feed 1500 unique never-indexed header names via the HPACK decoder.
    for (i in 0..1500) {
        let name = "x-sens-${i}"
        let block = encodeNeverIndexedLiteral(name, "v")
        let decoded = dec.decode(block)
        @Assert(decoded.size, 1)
        @Assert(decoded[0][0], name)
    }

    // First 1024 unique names are recorded as sensitive; beyond the cap they are ignored.
    var tracked = 0
    for (i in 0..1500) {
        if (enc.isSensitiveKey("x-sens-${i}")) {
            tracked += 1
        }
    }
    @Assert(tracked, 1024)
    @Assert(enc.isSensitiveKey("x-sens-0"), true)
    @Assert(enc.isSensitiveKey("x-sens-1023"), true)
    @Assert(enc.isSensitiveKey("x-sens-1024"), false)
    @Assert(enc.isSensitiveKey("x-sens-1499"), false)

    // Removing an entry frees capacity for a new sensitive header name.
    enc.setInsensitive(("x-sens-0", ""))
    @Assert(enc.isSensitiveKey("x-sens-0"), false)
    let afterRemove = dec.decode(encodeNeverIndexedLiteral("x-sens-replacement", "v"))
    @Assert(afterRemove.size, 1)
    @Assert(enc.isSensitiveKey("x-sens-replacement"), true)
    // Now back at cap (1024), so another new name is not added.
    let overCap = dec.decode(encodeNeverIndexedLiteral("x-sens-over-cap", "v"))
    @Assert(overCap.size, 1)
    @Assert(enc.isSensitiveKey("x-sens-over-cap"), false)
}

@Test
func testHpackSensitiveFieldsByteCap() {
    let enc = Encoder(name: "bytecap-test", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let dec = Decoder(enc, name: "bytecap-test", _logger: mutexLogger())
    dec.logger.level = LogLevel.OFF

    // Each header name is ~2010 bytes; 65536-byte cap should allow ~32 entries, not 100.
    let pad = StringBuilder()
    for (_ in 0..200) {
        pad.append("abcdefghij")
    }
    let prefix = pad.toString()

    for (i in 0..100) {
        let name = "${prefix}-${i}"
        let block = encodeNeverIndexedLiteral(name, "v")
        let decoded = dec.decode(block)
        @Assert(decoded.size, 1)
    }

    var tracked = 0
    for (i in 0..100) {
        if (enc.isSensitiveKey("${prefix}-${i}")) {
            tracked += 1
        }
    }
    @Assert(tracked > 0 && tracked <= 33, true)
    @Assert(enc.isSensitiveKey("${prefix}-0"), true)
    @Assert(enc.isSensitiveKey("${prefix}-99"), false)
}
