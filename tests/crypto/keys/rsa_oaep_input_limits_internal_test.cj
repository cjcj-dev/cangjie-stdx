/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/crypto/keys/*.cj.
package stdx.crypto.keys

import std.io.ByteBuffer
import std.unittest.*
import std.unittest.testmacro.*
import stdx.crypto.common.*
import stdx.crypto.digest.SHA256

@Test
class RsaOaepTest {
    private func encrypt(bits: Int32, data: String): ByteBuffer {
        let output = ByteBuffer()
        let option = OAEPOption(SHA256(), SHA256())
        RSAPublicKey(RSAPrivateKey(bits)).encrypt(ByteBuffer(data.toArray()), output, padType: OAEP(option))
        output
    }

    // RFC 8017 section 7.1.1: 2 * 32 + 2 bytes are overhead, so a 528-bit key has no room for data.
    @TestCase
    func keyWithoutRoomForDataIsRejected(): Unit {
        @ExpectThrows[CryptoException](encrypt(520, "a"))
        @ExpectThrows[CryptoException](encrypt(528, "a"))
        @Expect(encrypt(536, "a").length, 67)
    }
}
