/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
package stdx.net.http

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

func bytesFrom(first: Int64, size: Int64): Array<Byte> {
    Array<Byte>(size, {i => UInt8((first + i) % 251)})
}

func readBytes(stream: BytesIOStream, size: Int64): Array<Byte> {
    let buffer = Array<Byte>(size, repeat: 0)
    let count = stream.read(buffer)
    buffer[..count]
}

/* Returns a 32-byte stream that holds bytes 28 and 29 at the end of its buffer. */
func nearEndStream(): BytesIOStream {
    let stream = BytesIOStream()
    stream.write(bytesFrom(0, 30))
    readBytes(stream, 28)
    stream
}

@Test
class ByteStreamWrapGrowthInternalTest {
    @TestCase
    func writeSplitsAtBufferEnd(): Unit {
        let stream = nearEndStream()
        stream.write(bytesFrom(30, 10))
        @Expect(stream.remainLength, 12)
        @Expect(readBytes(stream, 12), bytesFrom(28, 12))
        @Expect(stream.remainLength, 0)
    }

    @TestCase
    func readSplitsAtBufferEnd(): Unit {
        let stream = nearEndStream()
        stream.write(bytesFrom(30, 4))
        @Expect(readBytes(stream, 6), bytesFrom(28, 6))
    }

    @TestCase
    func writeAfterWrappedData(): Unit {
        let stream = nearEndStream()
        stream.write(bytesFrom(30, 4))
        stream.write(bytesFrom(34, 3))
        @Expect(readBytes(stream, 9), bytesFrom(28, 9))
    }

    @TestCase
    func readIndexWraps(): Unit {
        let stream = nearEndStream()
        stream.write(bytesFrom(30, 10))
        @Expect(readBytes(stream, 4), bytesFrom(28, 4))
        @Expect(readBytes(stream, 3), bytesFrom(32, 3))
        stream.write(bytesFrom(40, 5))
        @Expect(readBytes(stream, 100), bytesFrom(35, 10))
    }

    @TestCase
    func growKeepsUnreadData(): Unit {
        let stream = BytesIOStream()
        stream.write(bytesFrom(0, 30))
        stream.write(bytesFrom(30, 20))
        @Expect(stream.remainLength, 50)
        @Expect(readBytes(stream, 50), bytesFrom(0, 50))
    }

    @TestCase
    func growUnwrapsData(): Unit {
        let stream = nearEndStream()
        stream.write(bytesFrom(30, 10))
        stream.write(bytesFrom(40, 60))
        @Expect(readBytes(stream, 72), bytesFrom(28, 72))
    }

    @TestCase
    func behavesLikeQueue(): Unit {
        let stream = BytesIOStream()
        var written = 0
        var consumed = 0
        var seed = 1
        for (_ in 0..5000) {
            seed = (seed * 1103515245 + 12345) % 2147483648
            let size = (seed >> 8) % 40
            if ((seed >> 20) % 2 == 0) {
                stream.write(bytesFrom(written, size))
                written += size
            } else {
                let expected = if (size < written - consumed) { size } else { written - consumed }
                @Assert(readBytes(stream, size), bytesFrom(consumed, expected))
                consumed += expected
            }
            @Assert(stream.remainLength, written - consumed)
        }
    }
}
