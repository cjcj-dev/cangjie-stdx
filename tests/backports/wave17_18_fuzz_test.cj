/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

import stdx.fuzz.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class Wave17FuzzDataProviderTest {
    @TestCase
    func consumeStringEnforcesCodePointLimit(): Unit {
        let dp = FuzzDataProvider.withCangjieData("abc".toArray())
        @Expect(dp.consumeString(1), "a")
        @Expect(dp.remainingBytes, 2)
        @Expect(dp.consumeString(1), "b")
        @Expect(dp.remainingBytes, 1)
        @Expect(dp.consumeString(1), "c")
        @Expect(dp.remainingBytes, 0)
        @Expect(dp.consumeString(1), "")
    }

    @TestCase
    func consumeStringConsumesFourByteRuneWithoutStall(): Unit {
        let emoji = "😀"
        @Expect(emoji.size, 4)
        let dp = FuzzDataProvider.withCangjieData(emoji.toArray())
        let s = dp.consumeString(1)
        @Expect(s, emoji)
        @Expect(dp.remainingBytes, 0)
        @Expect(dp.offset, 4)
    }

    @TestCase
    func consumeStringMixedCodePointsAndMaxLengthOverflowGuard(): Unit {
        let mixed = "a😀b"
        let dp = FuzzDataProvider.withCangjieData(mixed.toArray())
        @Expect(dp.consumeString(2), "a😀")
        @Expect(dp.remainingBytes, 1)
        // Int64.Max must not overflow maxLength * 4 before clamping to remainingBytes.
        @Expect(dp.consumeString(Int64.Max), "b")
        @Expect(dp.remainingBytes, 0)
        @Expect(dp.consumeString(0), "")
    }

    @TestCase
    func withNativeDataCopiesBytes(): Unit {
        let src = "hello".toArray()
        unsafe {
            let handle = acquireArrayRawData(src)
            let dp = FuzzDataProvider.withNativeData(handle.pointer, src.size)
            releaseArrayRawData(handle)
            @Expect(dp.consumeAllAsAscii(), "hello")
        }
    }
}
