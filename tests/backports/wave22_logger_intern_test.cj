/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

import std.collection.HashMap
import std.io.ByteBuffer
import std.time.DateTime
import stdx.log.*
import stdx.logger.*
import stdx.string_intern.*

func assertEq<T>(actual: T, expected: T, label: String): Unit where T <: Equatable<T> & ToString {
    if (actual != expected) {
        throw IllegalStateException("${label}: expected '${expected}', got '${actual}'")
    }
}

func assertTrue(cond: Bool, label: String): Unit {
    if (!cond) {
        throw IllegalStateException(label)
    }
}

struct PairsLogValue <: LogValue {
    let pairs: Array<(String, Int64)>
    init(pairs: Array<(String, Int64)>) {
        this.pairs = pairs
    }
    public func writeTo(w: LogWriter): Unit {
        w.startObject()
        for ((k, v) in pairs) {
            w.writeKey(k)
            w.writeInt(v)
        }
        w.endObject()
    }
}

func testStringInternUnconfiguredNoAliasing(): Unit {
    // Must run BEFORE String.configInternPool is ever called in this process.
    let buf: Array<Byte> = [65u8, 66u8, 67u8]
    let interned = String.intern(buf)
    assertEq(interned, "ABC", "unconfigured intern initial value")
    buf[0] = 90u8
    assertEq(interned, "ABC", "unconfigured intern must not alias caller byte array")

    // Configured pool path must also remain isolated from caller mutations.
    String.configInternPool(capacity: 16, strMaxLength: 4)
    let small: Array<Byte> = [68u8, 69u8]
    let s1 = String.intern(small)
    small[0] = 88u8
    assertEq(s1, "DE", "configured intern miss must not alias caller byte array")

    let oversized: Array<Byte> = [70u8, 71u8, 72u8, 73u8, 74u8]
    let s2 = String.intern(oversized)
    oversized[0] = 89u8
    assertEq(s2, "FGHIJ", "configured oversized intern must not alias caller byte array")
}

func testTextLoggerNestedKeyCollision(): Unit {
    let t = DateTime.parse("2025-01-02T03:04:05Z")

    let out1 = ByteBuffer()
    let l1 = TextLogger(out1)
    l1.log(LogRecord(t, LogLevel.INFO, "m", [("obj", PairsLogValue([("a:1,b", 2)]))]))
    let line1 = String.fromUtf8(out1.bytes())

    let out2 = ByteBuffer()
    let l2 = TextLogger(out2)
    l2.log(LogRecord(t, LogLevel.INFO, "m", [("obj", PairsLogValue([("a", 1), ("b", 2)]))]))
    let line2 = String.fromUtf8(out2.bytes())

    assertTrue(line1 != line2, "nested TextLogger keys collided: ${line1}")
    assertTrue(line1.contains("{\"a:1,b\":2}"), "expected quoted nested key in: ${line1}")
    assertTrue(line2.contains("{a:1,b:2}"), "expected unquoted plain nested keys in: ${line2}")
}

func testSimpleLoggerOneLineMessageFraming(): Unit {
    let t = DateTime.parse("2025-01-02T03:04:05Z")
    let out = ByteBuffer()
    let logger = SimpleLogger(out)
    logger.log(LogRecord(t, LogLevel.WARN, "a\nb\rc", [("k", "v")]))
    let line = String.fromUtf8(out.bytes())
    assertTrue(line.endsWith("\n"), "missing trailing newline")
    let body = line[..line.size - 1]
    assertTrue(!body.contains("\n") && !body.contains("\r"), "SimpleLogger split record across lines: ${line}")
    assertTrue(body.contains("a\\nb\\rc"), "expected escaped control chars in SimpleLogger message: ${line}")

    out.clear()
    logger.log(LogRecord(t, LogLevel.INFO, "plain", []))
    let plain = String.fromUtf8(out.bytes())
    assertEq(plain, "2025-01-02T03:04:05Z INFO plain \n", "SimpleLogger plain message format")
}

main(): Unit {
    testStringInternUnconfiguredNoAliasing()
    testTextLoggerNestedKeyCollision()
    testSimpleLoggerOneLineMessageFraming()
    println("ALL WAVE22 LOGGER AND STRING_INTERN TESTS PASSED")
}
