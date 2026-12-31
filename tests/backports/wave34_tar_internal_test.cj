/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/compress/tar/*.cj.
package stdx.compress.tar

import std.unittest.*
import std.unittest.testmacro.*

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
