/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

import std.collection.*
import std.crypto.digest.Digest
import std.io.*
import std.time.DateTime
import stdx.compress.zlib.*
import stdx.crypto.common.*
import stdx.crypto.crypto.*
import stdx.crypto.digest.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.encoding.hex.toHexString
import stdx.serialization.serialization.*

var passedTests: Int64 = 0

func expect(cond: Bool, label: String): Unit {
    if (!cond) {
        throw Exception("ASSERT FAILED: ${label}")
    }
}

func runTest(name: String, f: () -> Unit): Unit {
    f()
    passedTests++
    println("PASS ${name}")
}

func makePayload(size: Int64): Array<Byte> {
    let buf = Array<Byte>(size, repeat: 0)
    var state: UInt64 = 0x9E3779B97F4A7C15
    for (i in 0..size) {
        if ((i & 31) < 20) {
            buf[i] = UInt8(b'a' + UInt8(i % 26))
        } else {
            state = state ^ (state << 13)
            state = state ^ (state >> 7)
            state = state ^ (state << 17)
            buf[i] = UInt8(state & 0xFF)
        }
    }
    return buf
}

func readAll(input: InputStream, chunkSize: Int64): Array<Byte> {
    let out = ArrayList<Byte>()
    let buf = Array<Byte>(chunkSize, repeat: 0)
    while (true) {
        let n = input.read(buf)
        if (n <= 0) {
            break
        }
        out.add(all: buf[0..n])
    }
    return out.toArray()
}

func compressViaOut(data: Array<Byte>, wrap: WrapType, level: CompressLevel, bufLen: Int64, writeChunk: Int64): Array<Byte> {
    let out = ByteBuffer()
    let cs = CompressOutputStream(out, wrap: wrap, compressLevel: level, bufLen: bufLen)
    var off = 0
    while (off < data.size) {
        let n = if (data.size - off > writeChunk) { writeChunk } else { data.size - off }
        cs.write(data[off..(off + n)])
        off += n
    }
    cs.flush()
    cs.close()
    cs.close() // idempotent close
    return readToEnd(out)
}

func compressViaIn(data: Array<Byte>, wrap: WrapType, level: CompressLevel, bufLen: Int64, readChunk: Int64): Array<Byte> {
    let src = ByteBuffer()
    src.write(data)
    let cs = CompressInputStream(src, wrap: wrap, compressLevel: level, bufLen: bufLen)
    let res = readAll(cs, readChunk)
    cs.close()
    cs.close()
    return res
}

func decompressViaIn(compressed: Array<Byte>, wrap: WrapType, bufLen: Int64, readChunk: Int64): Array<Byte> {
    let src = ByteBuffer()
    src.write(compressed)
    let ds = DecompressInputStream(src, wrap: wrap, bufLen: bufLen)
    let res = readAll(ds, readChunk)
    ds.close()
    ds.close()
    return res
}

func decompressViaOut(compressed: Array<Byte>, wrap: WrapType, bufLen: Int64, writeChunk: Int64): Array<Byte> {
    let out = ByteBuffer()
    let ds = DecompressOutputStream(out, wrap: wrap, bufLen: bufLen)
    var off = 0
    while (off < compressed.size) {
        let n = if (compressed.size - off > writeChunk) { writeChunk } else { compressed.size - off }
        ds.write(compressed[off..(off + n)])
        off += n
    }
    ds.flush()
    ds.close()
    ds.close()
    return readToEnd(out)
}

func testZlib(): Unit {
    runTest("zlib_reused_input_mixed_writes") {
        let out = ByteBuffer()
        let original = ByteBuffer()
        let cs = CompressOutputStream(out, wrap: GzipFormat, bufLen: 31)
        let input = makePayload(513)
        for (i in 0..256) {
            input[0] = Byte(i)
            let n = if (i == 125) { 513 } else { 1 + i % 256 }
            original.write(input[..n])
            cs.write(input[..n])
            if (i == 175) { cs.flush() }
        }
        input.fill(0)
        cs.close()
        let decoded = decompressViaIn(out.bytes(), GzipFormat, 127, 4096)
        expect(decoded == original.bytes(), "buffer ownership and flush/close order")
    }
    runTest("zlib_empty_inputs") {
        for (wrap in [DeflateFormat, GzipFormat]) {
            let empty = Array<Byte>()
            let c1 = compressViaIn(empty, wrap, DefaultCompression, 16384, 64)
            expect(!c1.isEmpty(), "CompressInputStream empty emits valid member")
            expect(decompressViaIn(c1, wrap, 16384, 64).isEmpty(), "CompressInputStream empty roundtrip via in")
            expect(decompressViaOut(c1, wrap, 16384, 64).isEmpty(), "CompressInputStream empty roundtrip via out")
            let c2 = compressViaOut(empty, wrap, DefaultCompression, 16384, 64)
            expect(!c2.isEmpty(), "CompressOutputStream empty emits valid member")
            expect(decompressViaIn(c2, wrap, 16384, 64).isEmpty(), "CompressOutputStream empty roundtrip via in")
            expect(decompressViaOut(c2, wrap, 16384, 64).isEmpty(), "CompressOutputStream empty roundtrip via out")
            let d1 = decompressViaIn(empty, wrap, 16384, 64)
            expect(d1.isEmpty(), "DecompressInputStream empty")
            var threw = false
            try {
                let out = ByteBuffer()
                let ds = DecompressOutputStream(out, wrap: wrap)
                ds.close()
            } catch (_: ZlibException) {
                threw = true
            }
            expect(threw, "DecompressOutputStream empty close throws")
        }
    }

    runTest("zlib_sizes_and_defaults") {
        let sizes = [1, 13, 511, 512, 513, 4096, 16383, 16384, 16385, 32768, 65537, 131072]
        for (sz in sizes) {
            let payload = makePayload(sz)
            for (wrap in [DeflateFormat, GzipFormat]) {
                // Default bufLen paths (all 4 stream combinations)
                let src1 = ByteBuffer()
                src1.write(payload)
                let ci = CompressInputStream(src1, wrap: wrap)
                let comp1 = readAll(ci, 4096)
                ci.close()

                let dst1 = ByteBuffer()
                let co = CompressOutputStream(dst1, wrap: wrap)
                co.write(payload)
                co.close()
                let comp2 = readToEnd(dst1)

                let dSrc1 = ByteBuffer()
                dSrc1.write(comp1)
                let di = DecompressInputStream(dSrc1, wrap: wrap)
                let dec1 = readAll(di, 4096)
                di.close()
                expect(dec1 == payload, "in->in size=${sz}")

                let dDst2 = ByteBuffer()
                let do2 = DecompressOutputStream(dDst2, wrap: wrap)
                do2.write(comp2)
                do2.close()
                let dec2 = readToEnd(dDst2)
                expect(dec2 == payload, "out->out size=${sz}")

                let dSrcCross = ByteBuffer()
                dSrcCross.write(comp2)
                let diCross = DecompressInputStream(dSrcCross, wrap: wrap)
                let decCross = readAll(diCross, 1024)
                diCross.close()
                expect(decCross == payload, "out->in size=${sz}")

                let dDstCross = ByteBuffer()
                let doCross = DecompressOutputStream(dDstCross, wrap: wrap)
                doCross.write(comp1)
                doCross.close()
                let decCross2 = readToEnd(dDstCross)
                expect(decCross2 == payload, "in->out size=${sz}")
            }
        }
    }

    runTest("zlib_levels_and_small_odd_buffers") {
        let payload = makePayload(45000)
        for (level in [BestSpeed, DefaultCompression, BestCompression]) {
            for (wrap in [DeflateFormat, GzipFormat]) {
                let comp = compressViaOut(payload, wrap, level, 7, 19)
                let dec1 = decompressViaIn(comp, wrap, 11, 23)
                expect(dec1 == payload, "small odd buf out->in")
                let comp2 = compressViaIn(payload, wrap, level, 13, 29)
                let dec2 = decompressViaOut(comp2, wrap, 5, 17)
                expect(dec2 == payload, "small odd buf in->out")
            }
        }
        // bufLen = 1 boundary
        let small = makePayload(2000)
        let c1 = compressViaOut(small, GzipFormat, DefaultCompression, 1, 1)
        let d1 = decompressViaIn(c1, GzipFormat, 1, 1)
        expect(d1 == small, "bufLen=1 roundtrip")
    }

    runTest("zlib_errors_and_safety_ratio") {
        // Invalid bufLen <= 0
        var caught = 0
        try { let _ = CompressInputStream(ByteBuffer(), bufLen: 0) } catch (_: ZlibException) { caught++ }
        try { let _ = CompressOutputStream(ByteBuffer(), bufLen: -1) } catch (_: ZlibException) { caught++ }
        try { let _ = DecompressInputStream(ByteBuffer(), bufLen: 0) } catch (_: ZlibException) { caught++ }
        try { let _ = DecompressOutputStream(ByteBuffer(), bufLen: -5) } catch (_: ZlibException) { caught++ }
        expect(caught == 4, "bufLen<=0 throws")

        // Empty outBuf in read
        var emptyReadThrew = false
        try {
            let src = ByteBuffer()
            src.write("hello".toArray())
            let ci = CompressInputStream(src)
            let _ = ci.read(Array<Byte>())
            ci.close()
        } catch (_: ZlibException) {
            emptyReadThrew = true
        }
        expect(emptyReadThrew, "empty outBuf throws")

        // Write after close
        var closedWriteThrew = false
        try {
            let co = CompressOutputStream(ByteBuffer())
            co.close()
            co.write("abc".toArray())
        } catch (_: ZlibException) {
            closedWriteThrew = true
        }
        expect(closedWriteThrew, "write after close throws")

        let sink = ByteBuffer()
        let encoder = CompressOutputStream(sink, wrap: GzipFormat, bufLen: 1)
        encoder.write("hello".toArray())
        encoder.close()
        let output = ByteBuffer()
        let decoder = DecompressOutputStream(output, wrap: GzipFormat, bufLen: 1)
        decoder.write(sink.bytes())
        decoder.close()
        expect(String.fromUtf8(output.bytes()) == "hello", "close drains both streams")
        var rejected = 0
        try { encoder.flush() } catch (_: ZlibException) { rejected++ }
        try { decoder.flush() } catch (_: ZlibException) { rejected++ }
        expect(rejected == 2, "flush after close throws")

        // Truncated compressed data
        let full = compressViaOut(makePayload(4096), GzipFormat, DefaultCompression, 16384, 4096)
        let truncated = full[0..(full.size / 2)]
        var truncInThrew = false
        try {
            let _ = decompressViaIn(truncated, GzipFormat, 16384, 4096)
        } catch (_: ZlibException) {
            truncInThrew = true
        }
        expect(truncInThrew, "truncated gzip input stream throws")

        var truncOutThrew = false
        try {
            let _ = decompressViaOut(truncated, GzipFormat, 16384, 4096)
        } catch (_: ZlibException) {
            truncOutThrew = true
        }
        expect(truncOutThrew, "truncated gzip output stream throws")

        // Safety ratio check (> 8 MiB zeros compressed to ~9 KiB => ratio > 1000:1)
        let zeros = Array<Byte>(10 * 1024 * 1024, repeat: 0)
        let bomb = compressViaOut(zeros, DeflateFormat, BestCompression, 16384, 65536)
        var ratioThrew = false
        try {
            let _ = decompressViaIn(bomb, DeflateFormat, 16384, 65536)
        } catch (_: ZlibException) {
            ratioThrew = true
        }
        expect(ratioThrew, "decompression bomb ratio check throws")
    }
}

func digestHex(d: Digest, data: Array<Byte>): String {
    d.write(data)
    return toHexString(d.finish())
}

func testDigestAndHmac(): Unit {
    runTest("digest_known_vectors") {
        let abc = "abc".toArray()
        let empty = Array<Byte>()
        expect(digestHex(MD5(), empty) == "d41d8cd98f00b204e9800998ecf8427e", "md5 empty")
        expect(digestHex(MD5(), abc) == "900150983cd24fb0d6963f7d28e17f72", "md5 abc")
        expect(digestHex(SHA1(), abc) == "a9993e364706816aba3e25717850c26c9cd0d89d", "sha1 abc")
        expect(digestHex(SHA224(), abc) == "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7", "sha224 abc")
        expect(digestHex(SHA256(), empty) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "sha256 empty")
        expect(digestHex(SHA256(), abc) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256 abc")
        expect(digestHex(SHA384(), abc) == "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7", "sha384 abc")
        expect(digestHex(SHA512(), abc) == "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f", "sha512 abc")
        expect(digestHex(SM3(), abc) == "66c7f0f462eeedd9d1f2d46bdc10e4e24167c4875cf2f7a2297da02b8f4ba8e0", "sm3 abc")
    }

    runTest("digest_reset_and_chunks") {
        let digests: Array<() -> Digest> = [
            {=> MD5()}, {=> SHA1()}, {=> SHA224()}, {=> SHA256()}, {=> SHA384()}, {=> SHA512()}, {=> SM3()}
        ]
        let payload = makePayload(10000)
        for (make in digests) {
            let d = make()
            // Mid-stream reset before finish
            d.write("junk data".toArray())
            d.reset()
            // Empty write no-op + chunked write
            d.write(Array<Byte>())
            d.write(payload[0..1234])
            d.write(Array<Byte>())
            d.write(payload[1234..payload.size])
            let h1 = Array<Byte>(d.size, repeat: 0)
            d.finish(to: h1)

            // Reset after finish
            d.reset()
            d.write(payload)
            let h2 = d.finish()
            expect(h1 == h2, "digest reset parity ${d.algorithm}")

            // Error after finish
            var writeAfterFinish = false
            try { d.write("x".toArray()) } catch (_: CryptoException) { writeAfterFinish = true }
            expect(writeAfterFinish, "write after finish throws ${d.algorithm}")

            var wrongLenThrew = false
            d.reset()
            try { d.finish(to: Array<Byte>(1, repeat: 0)) } catch (_: CryptoException) { wrongLenThrew = true }
            expect(wrongLenThrew, "wrong finish(to) size throws ${d.algorithm}")
        }
    }

    runTest("hmac_rfc4231_and_reset_reuse") {
        // RFC 4231 Test Case 2: key = "Jefe", data = "what do ya want for nothing?"
        let key = "Jefe".toArray()
        let data = "what do ya want for nothing?".toArray()
        let expected = "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"

        let h1 = HMAC(key, HashType.SHA256)
        expect(h1.size == 32 && h1.blockSize == 64 && h1.algorithm == "HMAC-SHA256", "hmac meta")
        h1.write(data)
        let mac1 = h1.finish()
        expect(toHexString(mac1) == expected, "rfc4231 tc2")

        // Reuse via reset() 10 times (both after finish and mid-stream)
        let outBuf = Array<Byte>(32, repeat: 0)
        for (i in 0..10) {
            h1.reset()
            if (i % 2 == 0) {
                // Mid-stream reset
                h1.write("unrelated prefix".toArray())
                h1.reset()
            }
            h1.write(Array<Byte>())
            h1.write(data[0..10])
            h1.write(data[10..data.size])
            h1.finish(to: outBuf)
            expect(HMAC.equal(mac1, outBuf), "hmac reset iteration ${i}")
        }

        // Closure constructor parity across all 7 algorithms + long key (> blockSize)
        let longKey = makePayload(200)
        let msg = makePayload(500)
        let pairs: Array<(HashType, () -> Digest)> = [
            (HashType.MD5, {=> MD5()}),
            (HashType.SHA1, {=> SHA1()}),
            (HashType.SHA224, {=> SHA224()}),
            (HashType.SHA256, {=> SHA256()}),
            (HashType.SHA384, {=> SHA384()}),
            (HashType.SHA512, {=> SHA512()}),
            (HashType.SM3, {=> SM3()})
        ]
        for ((ht, fn) in pairs) {
            let a = HMAC(longKey, ht)
            let b = HMAC(longKey, fn)
            expect(a.size == b.size && a.blockSize == b.blockSize && a.algorithm == b.algorithm, "hmac meta ${ht}")
            a.write(msg)
            b.write(msg)
            let ma = a.finish()
            let mb = b.finish()
            expect(HMAC.equal(ma, mb), "hmac parity ${ht}")
            a.reset()
            a.write(msg)
            let ma2 = a.finish()
            expect(HMAC.equal(ma, ma2), "hmac reset parity ${ht}")
        }

        expect(HMAC.equal(Array<Byte>(), Array<Byte>()), "hmac equal empty")
        expect(!HMAC.equal([1u8, 2u8], [1u8, 3u8]), "hmac unequal")
        expect(!HMAC.equal([1u8], [1u8, 2u8]), "hmac diff len")

        var emptyKeyThrew = false
        try { let _ = HMAC(Array<Byte>(), HashType.SHA256) } catch (_: CryptoException) { emptyKeyThrew = true }
        expect(emptyKeyThrew, "hmac empty key throws")
    }
}

func testSm4AndRandom(): Unit {
    let key = Array<Byte>(16, {i => UInt8(i * 11 + 3)})
    let iv16 = Array<Byte>(16, {i => UInt8(i * 7 + 5)})
    let iv12 = Array<Byte>(12, {i => UInt8(i * 5 + 1)})
    let iv8 = Array<Byte>(8, {i => UInt8(i * 3 + 9)})
    let aad = "associated-header-data-0123456789".toArray()

    runTest("sm4_all_modes_array_and_stream_cross_compat") {
        let sizes = [0, 1, 15, 16, 17, 64, 1024, 16384, 33000]
        let modes: Array<(OperationMode, Array<Byte>, PaddingMode)> = [
            (OperationMode.ECB, Array<Byte>(), PaddingMode.PKCS7Padding),
            (OperationMode.CBC, iv16, PaddingMode.PKCS7Padding),
            (OperationMode.CTR, iv16, PaddingMode.PKCS7Padding),
            (OperationMode.OFB, iv16, PaddingMode.PKCS7Padding),
            (OperationMode.CFB, iv16, PaddingMode.PKCS7Padding),
            (OperationMode.GCM, iv12, PaddingMode.PKCS7Padding)
        ]
        for ((mode, iv, pad) in modes) {
            let sm4 = if (mode == OperationMode.GCM) {
                SM4(mode, key, iv: iv, paddingMode: pad, aad: aad, tagSize: 16)
            } else {
                SM4(mode, key, iv: iv, paddingMode: pad)
            }
            for (sz in sizes) {
                let plain = makePayload(sz)
                let ctArr = sm4.encrypt(plain)
                let ptArr = sm4.decrypt(ctArr)
                expect(ptArr == plain, "sm4 ${mode} array roundtrip sz=${sz}")

                // Cross-check with InputStream/OutputStream
                let inBuf = ByteBuffer()
                inBuf.write(plain)
                let outBuf = ByteBuffer()
                sm4.encrypt(inBuf, outBuf)
                let ctStream = readToEnd(outBuf)
                expect(ctStream == ctArr, "sm4 ${mode} array==stream ct sz=${sz}")

                let decIn = ByteBuffer()
                decIn.write(ctArr)
                let decOut = ByteBuffer()
                sm4.decrypt(decIn, decOut)
                let ptStream = readToEnd(decOut)
                expect(ptStream == plain, "sm4 ${mode} stream decrypt sz=${sz}")
            }
        }
    }

    runTest("sm4_nopadding_and_gcm_variants") {
        // NoPadding with block-aligned sizes
        for (mode in [OperationMode.ECB, OperationMode.CBC]) {
            let iv = if (mode == OperationMode.ECB) { Array<Byte>() } else { iv16 }
            let sm4 = SM4(mode, key, iv: iv, paddingMode: PaddingMode.NoPadding)
            for (sz in [0, 16, 32, 256]) {
                let plain = makePayload(sz)
                let ct = sm4.encrypt(plain)
                expect(ct.size == sz, "nopad ct size")
                let pt = sm4.decrypt(ct)
                expect(pt == plain, "nopad roundtrip ${mode} sz=${sz}")
            }
        }

        // GCM with non-12-byte IVs, tagSize=12, empty AAD
        for (iv in [iv8, iv12, iv16]) {
            for (ts in [12, 16]) {
                for (a in [Array<Byte>(), aad]) {
                    let sm4 = SM4(OperationMode.GCM, key, iv: iv, aad: a, tagSize: ts)
                    let plain = makePayload(1234)
                    let ct = sm4.encrypt(plain)
                    expect(ct.size == plain.size + ts, "gcm ct size")
                    expect(sm4.decrypt(ct) == plain, "gcm roundtrip iv=${iv.size} ts=${ts} aad=${a.size}")

                    // Tamper tag -> must throw and leave no plaintext in destination buffer
                    let bad = ct.clone()
                    bad[bad.size - 1] ^= 0xFF
                    let out = Array<Byte>(plain.size, repeat: 0)
                    var threw = false
                    try {
                        let _ = sm4.decrypt(bad, to: out)
                    } catch (_: CryptoException) {
                        threw = true
                    }
                    expect(threw, "gcm tamper throws")
                    var allZero = true
                    for (b in out) {
                        if (b != 0) { allZero = false }
                    }
                    expect(allZero, "gcm tamper leaks no plaintext")
                }
            }
        }
    }

    runTest("sm4_to_buffer_edge_cases") {
        let sm4 = SM4(OperationMode.CBC, key, iv: iv16)
        let plain = makePayload(100)
        let fullCt = sm4.encrypt(plain)

        // Undersized `to` buffer (must truncate cleanly like ByteBuffer.read)
        let shortOut = Array<Byte>(10, repeat: 0)
        let nShort = sm4.encrypt(plain, to: shortOut)
        expect(nShort == 10 && shortOut == fullCt[0..10], "sm4 short to encrypt")

        let shortDec = Array<Byte>(10, repeat: 0)
        let nShortDec = sm4.decrypt(fullCt, to: shortDec)
        expect(nShortDec == 10 && shortDec == plain[0..10], "sm4 short to decrypt")

        // In-place / overlapping slice
        let shared = Array<Byte>(128, repeat: 0)
        plain.copyTo(shared, 0, 0, plain.size)
        let nAlias = sm4.encrypt(shared[0..100], to: shared)
        expect(nAlias == fullCt.size && shared[0..nAlias] == fullCt, "sm4 overlapping encrypt")
        let nAliasDec = sm4.decrypt(shared[0..nAlias], to: shared)
        expect(nAliasDec == plain.size && shared[0..nAliasDec] == plain, "sm4 overlapping decrypt")
    }

    runTest("secure_random") {
        let r1 = SecureRandom()
        let r2 = SecureRandom(priv: true)
        let a = r1.nextBytes(32)
        let b = r1.nextBytes(32)
        let c = r2.nextBytes(32)
        expect(a.size == 32 && b.size == 32 && c.size == 32, "rand sizes")
        expect(a != b && b != c, "rand distinct")
        let u = r1.nextUInt64()
        let v = r1.nextUInt64()
        expect(u != v, "rand uint64 distinct")
    }
}

func testKeysAndX509(): Unit {
    runTest("keys_ecdsa_rsa_sm2") {
        let msg = "crypto keys test message".toArray()
        let h = SHA256()
        h.write(msg)
        let digest = h.finish()

        // ECDSA P256
        let ecPri = ECDSAPrivateKey(Curve.P256)
        let ecPub = ECDSAPublicKey(ecPri)
        let ecSig = ecPri.sign(digest)
        expect(ecPub.verify(digest, ecSig), "ecdsa verify")
        let ecPri2 = ECDSAPrivateKey.decodeFromPem(ecPri.encodeToPem().encode())
        let ecPub2 = ECDSAPublicKey.decodeDer(ecPub.encodeToDer())
        expect(ecPub2.verify(digest, ecPri2.sign(digest)), "ecdsa pem/der roundtrip")

        // RSA 2048
        let rsaPri = RSAPrivateKey(2048)
        let rsaPub = RSAPublicKey(rsaPri)
        let rsaSig = rsaPri.sign(SHA256(), digest, padType: PadOption.PKCS1)
        expect(rsaPub.verify(SHA256(), digest, rsaSig, padType: PadOption.PKCS1), "rsa pkcs1 verify")
        let rsaPssSig = rsaPri.sign(SHA256(), digest, padType: PadOption.PSS(PSSOption(32)))
        expect(rsaPub.verify(SHA256(), digest, rsaPssSig, padType: PadOption.PSS(PSSOption(32))), "rsa pss verify")
        let encBuf = ByteBuffer()
        let plainBuf = ByteBuffer()
        plainBuf.write(msg)
        rsaPub.encrypt(plainBuf, encBuf, padType: PadOption.OAEP(OAEPOption(SHA256(), SHA256())))
        let decBuf = ByteBuffer()
        rsaPri.decrypt(encBuf, decBuf, padType: PadOption.OAEP(OAEPOption(SHA256(), SHA256())))
        expect(readToEnd(decBuf) == msg, "rsa oaep roundtrip")
        let rsaEncPem = rsaPri.encodeToPem(password: "secret123").encode()
        let rsaPri2 = RSAPrivateKey.decodeFromPem(rsaEncPem, password: "secret123")
        expect(rsaPub.verify(SHA256(), digest, rsaPri2.sign(SHA256(), digest, padType: PadOption.PKCS1), padType: PadOption.PKCS1), "rsa encrypted pem")

        // SM2
        let sm2Pri = SM2PrivateKey()
        let sm2Pub = SM2PublicKey(sm2Pri)
        let sm2Sig = sm2Pri.sign(msg)
        expect(sm2Pub.verify(msg, sm2Sig), "sm2 verify")
        let sm2Ct = sm2Pub.encrypt(msg)
        expect(sm2Pri.decrypt(sm2Ct) == msg, "sm2 encrypt/decrypt")
    }

    runTest("x509_cert_and_csr") {
        let caKeyPem = """
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIDvHP/xG/v9LvJmGstHphNhOpq43cP53yWPuCoqPvm4ooAoGCCqGSM49
AwEHoUQDQgAEZFoFHWFElFPnCmPWZPRtQbgJYnuj+2KPL6Jj+yVQK5mJGqsIQtD3
hLgCEIOoxD9V72xuWAiDw6hdWkYu30GCxQ==
-----END EC PRIVATE KEY-----
"""
        let caCertPem = """
-----BEGIN CERTIFICATE-----
MIIBuDCCAV+gAwIBAgIUeiHVjgHAtxtFk4Cpm9QPwkDqF40wCgYIKoZIzj0EAwIw
MTELMAkGA1UEBhMCQ04xDzANBgNVBAoMBlRlc3RDQTERMA8GA1UEAwwIVGVzdFJv
b3QwIBcNMjYxMjI5MDI0NDAzWhgPMjEyNjEyMDUwMjQ0MDNaMDExCzAJBgNVBAYT
AkNOMQ8wDQYDVQQKDAZUZXN0Q0ExETAPBgNVBAMMCFRlc3RSb290MFkwEwYHKoZI
zj0CAQYIKoZIzj0DAQcDQgAEZFoFHWFElFPnCmPWZPRtQbgJYnuj+2KPL6Jj+yVQ
K5mJGqsIQtD3hLgCEIOoxD9V72xuWAiDw6hdWkYu30GCxaNTMFEwHQYDVR0OBBYE
FCdUhyfhzpMQAQByVF6U651WykeXMB8GA1UdIwQYMBaAFCdUhyfhzpMQAQByVF6U
651WykeXMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDRwAwRAIgY4ERdqIA
hz0IUX6gXMyxsHzCcOiQJSD/eppwEGr9bG0CIFCJLwJ6sl3P8RXcMwK3yFzb7UWJ
4yLAytYexyeXzI73
-----END CERTIFICATE-----
"""
        let caCert = X509Certificate.decodeFromPem(caCertPem)[0]
        let caKey = ECDSAPrivateKey.decodeFromPem(caKeyPem)
        let leafKey = ECDSAPrivateKey(Curve.P256)
        let leafPub = ECDSAPublicKey(leafKey)
        let name = X509Name(
            countryName: "CN",
            organizationName: "TestOrg",
            commonName: "example.test"
        )
        let now = DateTime.nowUTC()
        let certInfo = X509CertificateInfo(
            serialNumber: SerialNumber(length: 8),
            notBefore: now.addDays(-1),
            notAfter: now.addDays(30),
            subject: name,
            dnsNames: ["example.test", "www.example.test"],
            emailAddresses: ["admin@example.test"],
            IPAddresses: [[127u8, 0u8, 0u8, 1u8]],
            keyUsage: KeyUsage(KeyUsage.DigitalSignature),
            extKeyUsage: ExtKeyUsage([ExtKeyUsage.ServerAuth])
        )
        let cert = X509Certificate(
            certInfo,
            parent: caCert,
            publicKey: leafPub,
            privateKey: caKey,
            signatureAlgorithm: SignatureAlgorithm.ECDSAWithSHA256
        )
        let pem = cert.encodeToPem().encode()
        let parsed = X509Certificate.decodeFromPem(pem)[0]
        expect(parsed.dnsNames.size == 2 && parsed.dnsNames[0] == "example.test", "x509 dnsNames")
        expect(parsed.emailAddresses.size == 1 && parsed.emailAddresses[0] == "admin@example.test", "x509 email")
        expect(parsed.IPAddresses.size == 1, "x509 ip")
        var vOpt = VerifyOption()
        vOpt.roots = [caCert]
        expect(parsed.verify(vOpt), "x509 ca verify")

        let csrInfo = X509CertificateRequestInfo(
            subject: name,
            dnsNames: ["csr.example.test"],
            emailAddresses: ["csr@example.test"],
            IPAddresses: [[10u8, 0u8, 0u8, 1u8]]
        )
        let csr = X509CertificateRequest(leafKey, certificateRequestInfo: csrInfo)
        let csrParsed = X509CertificateRequest.decodeFromPem(csr.encodeToPem().encode())[0]
        expect(csrParsed.dnsNames.size == 1 && csrParsed.dnsNames[0] == "csr.example.test", "csr dns")
    }
}

func testSerialization(): Unit {
    runTest("dms_small_and_threshold_transition") {
        let dms = DataModelStruct()
        for (i in 0..8) {
            dms.add(Field("k${i}", DataModelInt(i)))
        }
        // Overwrite below threshold
        dms.add(Field("k3", DataModelInt(300)))
        expect(dms.getFields().size == 8, "small size")
        expect((dms.get("k3") as DataModelInt).getOrThrow().getValue() == 300, "small overwrite")
        expect(dms.get("missing") is DataModelNull, "small missing")

        // Cross threshold 8 -> 200
        for (i in 8..200) {
            dms.add(Field("k${i}", DataModelInt(i)))
        }
        expect(dms.getFields().size == 200, "large size")
        // Verify insertion order + values
        let fs = dms.getFields()
        for (i in 0..200) {
            expect(fs[i].getName() == "k${i}", "order ${i}")
            let expected = if (i == 3) { 300 } else { i }
            expect((dms.get("k${i}") as DataModelInt).getOrThrow().getValue() == expected, "get ${i}")
        }
        // Overwrite first, middle, last after indexing
        dms.add(Field("k0", DataModelInt(1000)))
        dms.add(Field("k100", DataModelInt(2000)))
        dms.add(Field("k199", DataModelInt(3000)))
        dms.add(Field("", DataModelString("emptyKey")))
        expect(dms.getFields().size == 201, "size after overwrites + empty key")
        expect(dms.getFields()[0].getName() == "k0", "order preserved 0")
        expect(dms.getFields()[100].getName() == "k100", "order preserved 100")
        expect((dms.get("k0") as DataModelInt).getOrThrow().getValue() == 1000, "overwrite 0")
        expect((dms.get("k100") as DataModelInt).getOrThrow().getValue() == 2000, "overwrite 100")
        expect((dms.get("k199") as DataModelInt).getOrThrow().getValue() == 3000, "overwrite 199")
        expect((dms.get("") as DataModelString).getOrThrow().getValue() == "emptyKey", "empty key")
        expect(dms.get("nope") is DataModelNull, "large missing")
    }

    runTest("dms_preexisting_duplicates_and_external_mutation") {
        // Construct with pre-existing duplicate keys (> 8 fields)
        let list = ArrayList<Field>()
        for (i in 0..12) {
            list.add(Field("f${i}", DataModelInt(i)))
        }
        list.add(Field("f2", DataModelInt(999))) // duplicate of index 2
        let dms = DataModelStruct(list)
        // Must match linear scan: first occurrence wins
        expect((dms.get("f2") as DataModelInt).getOrThrow().getValue() == 2, "dup get returns first")
        dms.add(Field("f2", DataModelInt(222)))
        expect((dms.get("f2") as DataModelInt).getOrThrow().getValue() == 222, "dup add updates first")
        expect((dms.getFields()[2].getData() as DataModelInt).getOrThrow().getValue() == 222, "dup slot 2 updated")
        expect((dms.getFields()[12].getData() as DataModelInt).getOrThrow().getValue() == 999, "dup slot 12 untouched")

        // External mutation via getFields()
        let raw = dms.getFields()
        raw.add(Field("extAdded", DataModelInt(777)))
        expect((dms.get("extAdded") as DataModelInt).getOrThrow().getValue() == 777, "external add detected")
        raw.clear()
        expect(dms.get("f2") is DataModelNull, "external clear detected")
        dms.add(Field("afterClear", DataModelInt(42)))
        expect((dms.get("afterClear") as DataModelInt).getOrThrow().getValue() == 42, "add after external clear")
    }

    runTest("dms_hashmap_serializable_roundtrip") {
        for (n in [4, 9, 256]) {
            let m = HashMap<String, Int64>()
            for (i in 0..n) {
                m["key_${i}"] = i * 17
            }
            let dm = m.serialize()
            let m2 = HashMap<String, Int64>.deserialize(dm)
            expect(m2.size == n, "hashmap roundtrip size ${n}")
            for (i in 0..n) {
                expect(m2["key_${i}"] == i * 17, "hashmap roundtrip val ${i}")
            }
        }
    }
}

main(): Unit {
    testZlib()
    testDigestAndHmac()
    testSm4AndRandom()
    testKeysAndX509()
    testSerialization()
    println("ZLIB_CRYPTO_SERIALIZATION_TESTS_PASS count=${passedTests}")
}
