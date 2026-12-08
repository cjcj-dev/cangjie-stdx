/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package sm4_gcm_r9_test

import std.io.{ByteBuffer, InputStream, readToEnd}
import std.unittest.*
import std.unittest.testmacro.*
import stdx.crypto.common.CryptoException
import stdx.crypto.crypto.{OperationMode, SM4}

private class ChunkedInputStream <: InputStream {
    private let data: Array<UInt8>
    private let chunks: Array<Int64>
    private var pos: Int64 = 0
    private var chunkIdx: Int64 = 0

    init(data: Array<UInt8>, chunks: Array<Int64>) {
        this.data = data
        this.chunks = chunks
    }

    public func read(buf: Array<UInt8>): Int64 {
        if (pos >= data.size || buf.isEmpty()) {
            return 0
        }
        let maxStep = if (chunks.isEmpty()) {
            buf.size
        } else {
            let s = chunks[chunkIdx % chunks.size]
            chunkIdx += 1
            s
        }
        let rem = data.size - pos
        var n = if (rem < buf.size) { rem } else { buf.size }
        if (maxStep < n) {
            n = maxStep
        }
        data.copyTo(buf, pos, 0, n)
        pos += n
        return n
    }
}

@Test
class Sm4GcmR9RegressionTest {
    @TestCase
    func gcmStreamDecryptHandlesShortReadsAndTruncatedCiphertext(): Unit {
        let key = Array<UInt8>(16, { i => UInt8(i + 1) })
        let iv = Array<UInt8>(12, { i => UInt8(i + 16) })
        let aad = "sm4-gcm-aad".toArray()
        let sm4 = SM4(OperationMode.GCM, key, iv: iv, aad: aad, tagSize: 16)

        // Encrypt a 137-byte plaintext.
        let plain = Array<UInt8>(137, { i => UInt8((i * 13 + 7) & 0xFF) })
        let encOut = ByteBuffer()
        sm4.encrypt(ByteBuffer(plain), encOut)
        let cipher = readToEnd(encOut)
        @Assert(cipher.size, plain.size + 16)

        // 1-byte-per-read streaming decrypt must recover exact plaintext.
        let out1 = ByteBuffer()
        sm4.decrypt(ChunkedInputStream(cipher, [1]), out1)
        @Assert(readToEnd(out1), plain)

        // Irregular short reads (< tagSize and > tagSize mixed) must recover exact plaintext.
        let outMixed = ByteBuffer()
        sm4.decrypt(ChunkedInputStream(cipher, [3, 7, 1, 5, 2, 40, 4]), outMixed)
        @Assert(readToEnd(outMixed), plain)

        // Empty plaintext (tag-only 16-byte ciphertext) delivered 1 byte at a time.
        let emptyEnc = ByteBuffer()
        sm4.encrypt(ByteBuffer([]), emptyEnc)
        let emptyCipher = readToEnd(emptyEnc)
        @Assert(emptyCipher.size, 16)
        let emptyOut = ByteBuffer()
        sm4.decrypt(ChunkedInputStream(emptyCipher, [1]), emptyOut)
        @Assert(readToEnd(emptyOut).size, 0)

        // Ciphertext shorter than tagSize must throw CryptoException (not IndexOutOfBoundsException).
        for (shortLen in [0, 5, 15]) {
            var threwCrypto = false
            try {
                let shortOut = ByteBuffer()
                sm4.decrypt(ChunkedInputStream(cipher[..shortLen], [2]), shortOut)
            } catch (_: CryptoException) {
                threwCrypto = true
            }
            @Assert(threwCrypto)
        }

        // Tampered tag with 1-byte reads must fail closed with CryptoException and write 0 bytes.
        let badCipher = cipher.clone()
        badCipher[badCipher.size - 1] ^= 0xFFu8
        let badOut = ByteBuffer()
        var threwTamper = false
        try {
            sm4.decrypt(ChunkedInputStream(badCipher, [1]), badOut)
        } catch (_: CryptoException) {
            threwTamper = true
        }
        @Assert(threwTamper)
        @Assert(readToEnd(badOut).size, 0)
    }
}
