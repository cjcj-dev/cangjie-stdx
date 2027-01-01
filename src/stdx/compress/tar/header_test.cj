/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.compress.tar

import std.unittest.*
import std.unittest.testmacro.*

@Test
class NumericFieldsAndRootLengthTest {
    @TestCase
    func int32Base256OutOfRange(): Unit {
        // 2^31, 2^32 and Int64.Max
        @ExpectThrows[TarException](Int32.parseNumeric([0x80, 0, 0, 0, 0x80, 0, 0, 0]))
        @ExpectThrows[TarException](Int32.parseNumeric([0x80, 0, 0, 1, 0, 0, 0, 0]))
        @ExpectThrows[TarException](Int32.parseNumeric([0x80, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
        // -2^31 - 1
        @ExpectThrows[TarException](Int32.parseNumeric([0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF]))
    }

    @TestCase
    func int32Base256InRange(): Unit {
        @Expect(Int32.parseNumeric([0x80, 0, 0, 0, 0x7F, 0xFF, 0xFF, 0xFF]), Int32.Max)
        @Expect(Int32.parseNumeric([0xFF, 0xFF, 0xFF, 0xFF, 0x80, 0, 0, 0]), Int32.Min)
        @Expect(Int32.parseNumeric([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]), -1)
        @Expect(Int32.parseNumeric([0x80, 0, 0, 0, 0, 0, 0, 0]), 0)
    }

    /* A value may fill the whole field. The writer needs this for sizes from 8 GiB and for late timestamps. */
    @TestCase
    func octalFillsField(): Unit {
        let size = Array<UInt8>(12, repeat: 0)
        0o777777777777.encodeOcatalTo(size)
        @Expect(size, "777777777777".toArray())
        @Expect(Int64.parseNumeric(size), 0o777777777777)
        @ExpectThrows[TarException](0o1000000000000.encodeOcatalTo(size))
        0o77777777777.encodeOcatalTo(size)
        @Expect(size, "77777777777\0".toArray())

        let device = Array<UInt8>(8, repeat: 0)
        0o77777777i32.encodeOcatalTo(device)
        @Expect(device, "77777777".toArray())
        @Expect(Int32.parseNumeric(device), 0o77777777i32)
    }

    @TestCase
    func emptyPathIsNotRoot(): Unit {
        @Expect(isRootPath(""), false)
    }
}

@When[os == "Windows"]
@Test
class TarRootLengthTest {
    @TestCase
    func rootLength(): Unit {
        @Expect(getRootLen(""), 0)
        @Expect(getRootLen("a"), 0)
        @Expect(getRootLen("\\"), 1)
        @Expect(getRootLen("c:"), 2)
        @Expect(getRootLen("c:\\a"), 3)
        @Expect(isRootPath("c:\\"), true)
        @Expect(isRootPath("c:\\a"), false)
    }
}

@Test
func paddedHeaderFieldsOverwriteOldBytes(): Unit {
    let field = Array<UInt8>(5, repeat: 0xff)
    9i32.encodeOcatalTo(field)
    @Expect(field, "0011\0".toArray())
    7i64.encodeOcatalTo(field)
    @Expect(field, "0007\0".toArray())
    "é".encodeTo(field)
    @Expect(field, "é\0\0\0".toArray())
    "abcde".encodeTo(field)
    @Expect(field, "abcde".toArray())
    @ExpectThrows[TarException]("abcdef".encodeTo(field))
}

func base256(payload: Array<UInt8>): Array<UInt8> {
    let buffer = Array<UInt8>(12, repeat: 0)
    buffer[0] = 0x80
    payload.copyTo(buffer, 0, buffer.size - payload.size, payload.size)
    return buffer
}

@Test
func testBase256PositiveOverflow() {
    // 2^64 + 5 must not be read as 5
    @ExpectThrows[TarException](Int64.parseNumeric(base256([1, 0, 0, 0, 0, 0, 0, 0, 5])))
    // 2^63 must not be read as a negative number
    @ExpectThrows[TarException](Int64.parseNumeric(base256([0x80, 0, 0, 0, 0, 0, 0, 0])))
    @ExpectThrows[TarException](Int64.parseNumeric(base256(Array<UInt8>(11, repeat: 0xFF))))
}

@Test
func testBase256PositiveRange() {
    let max = Array<UInt8>(8, repeat: 0xFF)
    max[0] = 0x7F
    @Expect(Int64.parseNumeric(base256(max)), Int64.Max)
    @Expect(Int64.parseNumeric(base256([2, 0, 0, 0, 0])), 1 << 33)
    @Expect(Int64.parseNumeric(base256([0])), 0)
}
