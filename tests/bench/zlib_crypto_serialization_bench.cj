/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Paired A/B CPU microbenchmarks for stdx.compress.zlib, stdx.crypto.*,
// and stdx.serialization. Compile once against baseline and alternate
// library directories via LD_LIBRARY_PATH.
import std.io.*
import stdx.compress.zlib.*
import stdx.crypto.crypto.*
import stdx.crypto.digest.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.serialization.serialization.*

foreign func clock(): Int64

class Sink <: OutputStream {
    var bytes: Int64 = 0
    public func write(buf: Array<Byte>): Unit {
        bytes += buf.size
    }
    public func flush(): Unit {}
}

class SliceInput <: InputStream {
    let data: Array<Byte>
    var pos: Int64 = 0
    init(data: Array<Byte>) {
        this.data = data
    }
    func reset(): Unit {
        pos = 0
    }
    public func read(buf: Array<Byte>): Int64 {
        let rem = data.size - pos
        if (rem <= 0) {
            return 0
        }
        let n = if (rem < buf.size) { rem } else { buf.size }
        data.copyTo(buf, pos, 0, n)
        pos += n
        return n
    }
}

func makePayload(size: Int64): Array<Byte> {
    let buf = Array<Byte>(size, repeat: 0)
    var state: UInt64 = 0x9E3779B97F4A7C15
    for (i in 0..size) {
        if ((i & 31) < 22) {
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

func bench(name: String, n: Int64, f: () -> Int64): Unit {
    var sum: Int64 = 0
    let warm = if (n / 8 > 0) { n / 8 } else { 1 }
    for (_ in 0..warm) {
        sum += f()
    }
    let batch = n / 5
    for (_ in 0..5) {
        let start = unsafe { clock() }
        for (_ in 0..batch) {
            sum += f()
        }
        let ns = (unsafe { clock() } - start) * 1000
        println("${name} ${ns} ${batch} ${sum}")
    }
}

func benchZlib(): Unit {
    let payload = makePayload(65536)
    let sink = Sink()
    let readBuf = Array<Byte>(16384, repeat: 0)
    let sliceIn = SliceInput(payload)

    // Pre-compress payload for inflate benchmarks
    let compBuf = ByteBuffer()
    let coInit = CompressOutputStream(compBuf, wrap: GzipFormat)
    coInit.write(payload)
    coInit.close()
    let compressed = readToEnd(compBuf)
    let compIn = SliceInput(compressed)

    bench("zlibDeflOut64K", 250) { =>
        sink.bytes = 0
        let cs = CompressOutputStream(sink, wrap: GzipFormat)
        cs.write(payload)
        cs.close()
        sink.bytes
    }

    bench("zlibDeflIn64K", 250) { =>
        sliceIn.reset()
        let cs = CompressInputStream(sliceIn, wrap: GzipFormat)
        var total: Int64 = 0
        while (true) {
            let n = cs.read(readBuf)
            if (n <= 0) { break }
            total += n
        }
        cs.close()
        total
    }

    bench("zlibInflIn64K", 1200) { =>
        compIn.reset()
        let ds = DecompressInputStream(compIn, wrap: GzipFormat)
        var total: Int64 = 0
        while (true) {
            let n = ds.read(readBuf)
            if (n <= 0) { break }
            total += n
        }
        ds.close()
        total
    }

    bench("zlibInflOut64K", 1200) { =>
        sink.bytes = 0
        let ds = DecompressOutputStream(sink, wrap: GzipFormat)
        ds.write(compressed)
        ds.close()
        sink.bytes
    }

    // Fixed bufLen=512 to isolate FFI fusion + zero-slice gain
    bench("zlibInfl512B", 1000) { =>
        sink.bytes = 0
        let ds = DecompressOutputStream(sink, wrap: GzipFormat, bufLen: 512)
        ds.write(compressed)
        ds.close()
        sink.bytes
    }
}

func benchCrypto(): Unit {
    let msg64 = makePayload(64)
    let msg256 = makePayload(256)
    let msg1K = makePayload(1024)
    let msg16K = makePayload(16384)
    let out32 = Array<Byte>(32, repeat: 0)

    let sha = SHA256()
    bench("sha256Reset64", 200000) { =>
        sha.reset()
        sha.write(msg64)
        sha.finish(to: out32)
        Int64(out32[0])
    }

    bench("sha256Multi64", 40000) { =>
        sha.reset()
        for (_ in 0..16) {
            sha.write(msg64)
        }
        sha.finish(to: out32)
        Int64(out32[0])
    }

    let hmacKey = "super-secret-hmac-key-0123456789".toArray()
    let hmac = HMAC(hmacKey, HashType.SHA256)
    bench("hmacReset64", 150000) { =>
        hmac.reset()
        hmac.write(msg64)
        hmac.finish(to: out32)
        Int64(out32[0])
    }

    bench("hmacNew64", 40000) { =>
        let h = HMAC(hmacKey, HashType.SHA256)
        h.write(msg64)
        h.finish(to: out32)
        Int64(out32[0])
    }

    let key = Array<Byte>(16, {i => UInt8(i + 1)})
    let iv16 = Array<Byte>(16, {i => UInt8(i + 17)})
    let iv12 = Array<Byte>(12, {i => UInt8(i + 33)})
    let aad = "header-aad-123456".toArray()

    let sm4Cbc = SM4(OperationMode.CBC, key, iv: iv16)
    let cbcDst = Array<Byte>(512, repeat: 0)
    let cbcCt = sm4Cbc.encrypt(msg256)
    bench("sm4CbcEnc256", 50000) { =>
        sm4Cbc.encrypt(msg256, to: cbcDst)
    }
    bench("sm4CbcDec256", 50000) { =>
        sm4Cbc.decrypt(cbcCt, to: cbcDst)
    }

    let sm4Gcm = SM4(OperationMode.GCM, key, iv: iv12, aad: aad)
    let gcmDst = Array<Byte>(2048, repeat: 0)
    let gcmCt = sm4Gcm.encrypt(msg1K)
    bench("sm4GcmEnc1K", 30000) { =>
        sm4Gcm.encrypt(msg1K, to: gcmDst)
    }
    bench("sm4GcmDec1K", 30000) { =>
        sm4Gcm.decrypt(gcmCt, to: gcmDst)
    }

    let sm4Src = SliceInput(msg16K)
    let sink = Sink()
    bench("sm4Stream16K", 6000) { =>
        sm4Src.reset()
        sink.bytes = 0
        sm4Cbc.encrypt(sm4Src, sink)
        sink.bytes
    }

    let rng = SecureRandom()
    let rndBuf = Array<Byte>(32, repeat: 0)
    bench("secRand32", 150000) { =>
        rng.nextBytes(rndBuf)
        Int64(rndBuf[0])
    }

    // Keys + X509
    let ecPri = ECDSAPrivateKey(Curve.P256)
    let ecPub = ECDSAPublicKey(ecPri)
    sha.reset()
    sha.write(msg64)
    let digest = sha.finish()
    let sig = ecPri.sign(digest)
    bench("ecdsaVerify", 3000) { =>
        if (ecPub.verify(digest, sig)) { 1 } else { 0 }
    }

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
    var vOpt = VerifyOption()
    vOpt.roots = [caCert]
    let verifyOpt = vOpt
    bench("x509Verify", 2500) { =>
        if (caCert.verify(verifyOpt)) { 1 } else { 0 }
    }
}

func benchSerial(): Unit {
    let keys6 = Array<String>(6, {i => "field_key_${i}"})
    let keys32 = Array<String>(32, {i => "field_key_${i}"})
    let keys128 = Array<String>(128, {i => "field_key_${i}"})
    let keys256 = Array<String>(256, {i => "field_key_${i}"})

    bench("dmsAddGet6", 150000) { =>
        let dms = DataModelStruct()
        for (i in 0..6) {
            dms.add(Field(keys6[i], DataModelInt(i)))
        }
        var s: Int64 = 0
        for (i in 0..6) {
            if (let Some(v) <- (dms.get(keys6[i]) as DataModelInt)) {
                s += v.getValue()
            }
        }
        s
    }

    bench("dmsAddGet32", 25000) { =>
        let dms = DataModelStruct()
        for (i in 0..32) {
            dms.add(Field(keys32[i], DataModelInt(i)))
        }
        var s: Int64 = 0
        for (i in 0..32) {
            if (let Some(v) <- (dms.get(keys32[i]) as DataModelInt)) {
                s += v.getValue()
            }
        }
        s
    }

    bench("dmsAddGet128", 3000) { =>
        let dms = DataModelStruct()
        for (i in 0..128) {
            dms.add(Field(keys128[i], DataModelInt(i)))
        }
        var s: Int64 = 0
        for (i in 0..128) {
            if (let Some(v) <- (dms.get(keys128[i]) as DataModelInt)) {
                s += v.getValue()
            }
        }
        s
    }

    bench("dmsAddGet256", 1000) { =>
        let dms = DataModelStruct()
        for (i in 0..256) {
            dms.add(Field(keys256[i], DataModelInt(i)))
        }
        var s: Int64 = 0
        for (i in 0..256) {
            if (let Some(v) <- (dms.get(keys256[i]) as DataModelInt)) {
                s += v.getValue()
            }
        }
        s
    }
}

main(args: Array<String>) {
    let group = if (args.isEmpty()) { "all" } else { args[0] }
    if (group == "all" || group == "zlib") { benchZlib() }
    if (group == "all" || group == "crypto") { benchCrypto() }
    if (group == "all" || group == "serial") { benchSerial() }
}
