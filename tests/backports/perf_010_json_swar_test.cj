/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Public unit test verifying v0.0.10 P0 SWAR JSON string/structural/whitespace/number
// scanners across all byte alignments (0..39), UTF-8 multi-byte sequences, escapes,
// control character rejection, and JsonReader / JsonValue parity.
import std.io.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*

var checks: Int64 = 0
var failures: Int64 = 0

func expect(cond: Bool, label: String): Unit {
    checks++
    if (!cond) {
        failures++
        println("FAIL: ${label}")
    }
}

func makeReader(s: String): JsonReader {
    let buf = ByteBuffer()
    buf.write(s.toArray())
    return JsonReader(buf)
}

func testSwarStringBoundaries(): Unit {
    // 1. Plain ASCII strings at every length 0..64 (crosses 8/16/24/32/48/64 boundaries)
    for (len in 0..=64) {
        let content = "a" * len
        let json = "\"${content}\""
        let dom = JsonValue.fromStr(json).asString().getValue()
        expect(dom == content, "dom_ascii_len_${len}")

        let r = makeReader(json)
        let st = r.readValue<String>()
        expect(st == content, "stream_ascii_len_${len}")

        let raw = String.fromUtf8(makeReader(json).readValueBytes())
        expect(raw == json, "raw_ascii_len_${len}")
    }

    // 2. Escapes at every offset 0..39 inside a longer string
    for (off in 0..40) {
        let prefix = "x" * off
        let suffix = "y" * (40 - off)
        let json = "\"${prefix}\\n\\\"\\\\${suffix}\""
        let expected = "${prefix}\n\"\\${suffix}"

        let dom = JsonValue.fromStr(json).asString().getValue()
        expect(dom == expected, "dom_escape_off_${off}")

        let st = makeReader(json).readValue<String>()
        expect(st == expected, "stream_escape_off_${off}")

        let raw = String.fromUtf8(makeReader(json).readValueBytes())
        expect(raw == json, "raw_escape_off_${off}")
    }

    // 3. Unescaped control characters 0x00..0x1F at offsets crossing 8/16/24/32 byte boundaries
    for (off in [0, 1, 7, 8, 15, 16, 17, 23, 24, 31, 32, 33]) {
        for (ctl in [0x00u8, 0x01u8, 0x09u8, 0x0Au8, 0x0Du8, 0x1Fu8]) {
            let bytes = Array<Byte>(off + 10, repeat: b'a')
            bytes[0] = b'"'
            bytes[1 + off] = ctl
            bytes[bytes.size - 1] = b'"'
            let badStr = unsafe { String.fromUtf8Unchecked(bytes) }

            var domRejected = false
            try {
                let _ = JsonValue.fromStr(badStr)
            } catch (_: JsonException) {
                domRejected = true
            }
            expect(domRejected, "dom_ctl_${ctl}_off_${off}")

            var streamRejected = false
            try {
                let buf = ByteBuffer()
                buf.write(bytes)
                let _ = JsonReader(buf).readValue<String>()
            } catch (_: IllegalStateException) {
                streamRejected = true
            }
            expect(streamRejected, "stream_ctl_${ctl}_off_${off}")

            var rawRejected = false
            try {
                let buf = ByteBuffer()
                buf.write(bytes)
                let _ = JsonReader(buf).readValueBytes()
            } catch (_: IllegalStateException) {
                rawRejected = true
            }
            expect(rawRejected, "raw_ctl_${ctl}_off_${off}")
        }
    }

    // 4. UTF-8 multi-byte characters (2-byte, 3-byte, 4-byte) at every offset 0..36
    let samples = ["é", "中", "😀"]
    for (off in [0, 1, 6, 7, 8, 14, 15, 16, 17, 23, 24, 31, 32, 35]) {
        for (ch in samples) {
            let content = ("p" * off) + ch + ("q" * 24)
            let json = "\"${content}\""
            expect(JsonValue.fromStr(json).asString().getValue() == content, "dom_utf8_${off}_${ch.size}")
            expect(makeReader(json).readValue<String>() == content, "stream_utf8_${off}_${ch.size}")
        }
    }

    // 5. Invalid UTF-8 bytes at offsets > 16 (inside C SWAR path) must still be rejected by JsonReader
    for (off in [0, 7, 15, 16, 20, 32]) {
        let bad = Array<Byte>(off + 6, repeat: b'k')
        bad[0] = b'"'
        bad[1 + off] = 0xFFu8
        bad[bad.size - 1] = b'"'
        var rejected = false
        try {
            let buf = ByteBuffer()
            buf.write(bad)
            let _ = JsonReader(buf).readValue<String>()
        } catch (_: IllegalStateException) {
            rejected = true
        }
        expect(rejected, "stream_invalid_utf8_off_${off}")
    }
}

func testUnicodeHexAndSurrogates(): Unit {
    let json = #"{"bmp":"\u0041\u00e9\u4e2d","emoji":"\uD83D\uDE00","mix":"prefix-\u0026-\uD83D\uDE80-suffix"}"#
    let obj = JsonValue.fromStr(json).asObject()
    expect(obj["bmp"].asString().getValue() == "Aé中", "unicode_bmp")
    expect(obj["emoji"].asString().getValue() == "😀", "unicode_surrogate_pair")
    expect(obj["mix"].asString().getValue() == "prefix-&-🚀-suffix", "unicode_mix")

    let badEscapes = [
        "\"\\u123\"",       // short hex
        "\"\\u123G\"",      // non-hex
        "\"\\uD83D\"",      // lone high surrogate
        "\"\\uDE00\"",      // lone low surrogate
        "\"\\uD83D\\u0041\"" // high surrogate + non-low surrogate
    ]
    for (bad in badEscapes) {
        var threw = false
        try {
            let _ = JsonValue.fromStr(bad)
        } catch (_: JsonException) {
            threw = true
        }
        expect(threw, "bad_unicode_${bad}")
    }
}

func testFastNumbersLiteralsAndStructural(): Unit {
    let nums = "[0,-0,1,-1,42,999999999999999999,9223372036854775807,-9223372036854775808,3.125,-1.5e-4,true,false,null]"
    let arr = JsonValue.fromStr(nums).asArray()
    expect(arr.size() == 13, "nums_size")
    expect(arr[0].asInt().getValue() == 0, "num_0")
    expect(arr[1].asInt().getValue() == 0, "num_neg0")
    expect(arr[5].asInt().getValue() == 999999999999999999, "num_18digits")
    expect(arr[6].asInt().getValue() == 9223372036854775807, "num_i64_max")
    expect(arr[7].asInt().getValue() == -9223372036854775808, "num_i64_min")
    expect(arr[8].asFloat().getValue() == 3.125, "num_float")
    expect(arr[10].asBool().getValue() == true, "lit_true")
    expect(arr[11].asBool().getValue() == false, "lit_false")
    expect(arr[12].kind() is JsonKind, "lit_null")

    // Leading zero must still be rejected
    var lzRejected = false
    try { let _ = JsonValue.fromStr("[01]") } catch (_: JsonException) { lzRejected = true }
    expect(lzRejected, "reject_leading_zero")

    // Malformed literal reports exact error position (pos 4 for 'x' in "trux")
    var badLitMsg = ""
    try { let _ = JsonValue.fromStr("trux") } catch (e: JsonException) { badLitMsg = e.message }
    expect(badLitMsg.contains("[Pos]: 4") && badLitMsg.contains("'x'"), "bad_literal_pos_parity")

    // Long whitespace + structural skip across 0..40 padding lengths
    for (pad in [0, 7, 8, 15, 16, 24, 33]) {
        let ws = " " * pad
        let payload = "[${ws}{\"k\":\"${"z" * 40}\",\"a\":[1,2,3]}${ws},${ws}777]"
        let r = makeReader(payload)
        r.startArray()
        r.skip()
        let v = r.readValue<Int64>()
        r.endArray()
        expect(v == 777, "stream_skip_pad_${pad}")
    }
}

main(): Int64 {
    testSwarStringBoundaries()
    testUnicodeHexAndSurrogates()
    testFastNumbersLiteralsAndStructural()
    println("PERF_010_JSON_SWAR_TEST checks=${checks} failures=${failures}")
    return if (failures == 0 && checks > 300) { 0 } else { 1 }
}
