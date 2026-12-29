/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Lane S4 property-based boundary fuzzing and regression suite for stdx public APIs:
// - stdx.net.http.HttpHeaders 16-slot fast table (10,000 random ops differential vs HashMap)
// - stdx.net.http HTTP/1.1 edge cases (pipelining, >4KiB headers, chunked+trailers, 0-len, HTTP/1.0, malformed)
// - stdx.encoding.{base64, hex, url, json, json.stream} (non-zero-offset slices, float edge cases incl. 1e-7/1e-308/1e308/Max/NaN/Inf, deep nesting)
// - stdx.compress.zlib (Deflate/Gzip streaming vs one-shot, slices, error recovery)
// - stdx.crypto.digest.{SHA256, HMAC} (streaming vs one-shot, reset() reuse across key lengths 0/1/64/65/128/200)
import std.collection.*
import std.io.*
import std.net.*
import std.sync.*
import std.time.*
import stdx.compress.zlib.*
import stdx.crypto.digest.*
import stdx.encoding.base64.*
import stdx.encoding.hex.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*
import stdx.encoding.url.*
import stdx.log.LogLevel
import stdx.net.http.*

var failures: Int64 = 0
var checks: Int64 = 0

func check(cond: Bool, msg: String): Unit {
    checks += 1
    if (!cond) {
        println("FAIL: ${msg}")
        failures += 1
    }
}

class Rng {
    var state: UInt64
    init(seed: UInt64) {
        this.state = if (seed == 0u64) { 0x9E37_79B9_7F4A_7C15u64 } else { seed }
    }
    @OverflowWrapping
    func nextU64(): UInt64 {
        var x = state
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        state = x
        return x
    }
    func nextInt(bound: Int64): Int64 {
        return Int64(nextU64() % UInt64(bound))
    }
}

func makeSlicedBytes(arr: Array<UInt8>, padLeft: Int64, padRight: Int64): Array<UInt8> {
    let full = Array<UInt8>(padLeft + arr.size + padRight, repeat: 0xCCu8)
    for (i in 0..arr.size) { full[padLeft + i] = arr[i] }
    return full[padLeft..(padLeft + arr.size)]
}

func makeSlicedString(s: String, padLeft: Int64, padRight: Int64): String {
    let sb = StringBuilder()
    for (i in 0..padLeft) { sb.append(Rune(UInt32(b'!' + UInt8(i % 20)))) }
    sb.append(s)
    for (i in 0..padRight) { sb.append(Rune(UInt32(b'~' - UInt8(i % 20)))) }
    let full = sb.toString()
    return full[padLeft..(padLeft + s.size)]
}

func mixCase(s: String, rng: Rng): String {
    let arr = s.toArray()
    for (i in 0..arr.size) {
        let b = arr[i]
        if (b >= b'a' && b <= b'z' && (rng.nextU64() & 1u64) == 1u64) {
            arr[i] = b - 32u8
        }
    }
    return String.fromUtf8(arr)
}

func fuzzHttpHeaders(): Unit {
    let rng = Rng(0xABCD_EF01_2345_6789u64)
    let headerPool = [
        "host", "connection", "content-length", "transfer-encoding",
        "content-type", "accept", "date", "user-agent",
        "expect", "trailer", "upgrade", "keep-alive",
        "cookie", "authorization", "proxy-connection", "te",
        "set-cookie",
        "x-custom-0", "x-custom-1", "x-custom-2", "x-custom-3",
        "x-custom-4", "x-custom-5", "x-custom-6", "x-custom-7",
        "x-custom-8", "x-custom-9", "x-custom-10", "x-custom-11",
        "x-custom-12", "x-custom-13", "x-custom-14", "x-custom-15",
        "x-custom-16", "x-custom-17", "x-custom-18", "x-custom-19",
        "cache-control", "etag", "vary", "location"
    ]
    let hdrs = HttpHeaders()
    let refMap = HashMap<String, ArrayList<String>>()

    for (step in 0..10000) {
        let op = rng.nextInt(100)
        let keyBase = if (step >= 4000 && step < 4500) {
            headerPool[16 + (step % (headerPool.size - 16))]
        } else {
            headerPool[rng.nextInt(headerPool.size)]
        }
        var key = mixCase(keyBase, rng)
        if ((rng.nextU64() & 3u64) == 0u64) {
            key = makeSlicedString(key, 1 + rng.nextInt(8), 1 + rng.nextInt(8))
        }
        var val = "v${step % 97}"
        if ((rng.nextU64() & 3u64) == 0u64) {
            val = makeSlicedString(val, 1 + rng.nextInt(8), 1 + rng.nextInt(8))
        }

        if (step >= 4000 && step < 4500) {
            hdrs.del(key); let _ = refMap.remove(keyBase)
        } else if (op < 35) {
            hdrs.add(key, val)
            if (let Some(list) <- refMap.get(keyBase)) { list.add(val) }
            else { let list = ArrayList<String>(); list.add(val); refMap.add(keyBase, list) }
        } else if (op < 55) {
            hdrs.set(key, val)
            let list = ArrayList<String>(); list.add(val); refMap.add(keyBase, list)
        } else if (op < 75) {
            hdrs.del(key); let _ = refMap.remove(keyBase)
        } else if (op < 88) {
            let got = hdrs.get(key)
            let gotFirst = hdrs.getFirst(key)
            if (let Some(expList) <- refMap.get(keyBase)) {
                check(got.size == expList.size, "Hdr get('${keyBase}') size step=${step}")
                var idx = 0
                for (gv in got) {
                    if (idx < expList.size) { check(gv == expList[idx], "Hdr get elem") }
                    idx += 1
                }
                check(gotFirst == Some(expList[0]), "Hdr getFirst")
            } else {
                check(got.isEmpty() && gotFirst.isNone(), "Hdr missing")
            }
        } else {
            check(hdrs.isEmpty() == refMap.isEmpty(), "Hdr isEmpty")
            var seenKeys = 0
            let seenSet = HashSet<String>()
            for ((k, vs) in hdrs) {
                let kl = k.toAsciiLower()
                check(!seenSet.contains(kl), "Hdr iter dup '${kl}'")
                seenSet.add(kl); seenKeys += 1
                if (let Some(expList) <- refMap.get(kl)) {
                    check(vs.size == expList.size, "Hdr iter val count")
                    var idx = 0
                    for (v in vs) {
                        if (idx < expList.size) { check(v == expList[idx], "Hdr iter val") }
                        idx += 1
                    }
                } else {
                    check(false, "Hdr iter ghost key '${kl}'")
                }
            }
            check(seenKeys == refMap.size, "Hdr iter key count")
        }
    }
    for (k in headerPool) { hdrs.add(k, "x") }
    for (k in headerPool) { hdrs.del(mixCase(k, rng)) }
    check(hdrs.isEmpty(), "Hdr empty after clearing all")
}

func readSocketAvailable(sock: TcpSocket, maxWaitMs: Int64): String {
    sock.readTimeout = Duration.millisecond * maxWaitMs
    let out = ArrayList<UInt8>()
    let buf = Array<UInt8>(4096, repeat: 0u8)
    while (true) {
        try {
            let n = sock.read(buf)
            if (n <= 0) { break }
            for (i in 0..n) { out.add(buf[i]) }
        } catch (_: Exception) { break }
    }
    return String.fromUtf8(out.toArray())
}

func readUntilContains(sock: TcpSocket, needle: String, expectedCount: Int64): String {
    sock.readTimeout = Duration.millisecond * 3000
    let out = ArrayList<UInt8>()
    let buf = Array<UInt8>(4096, repeat: 0u8)
    while (true) {
        try {
            let n = sock.read(buf)
            if (n <= 0) { break }
            for (i in 0..n) { out.add(buf[i]) }
            let cur = String.fromUtf8(out.toArray())
            if (cur.count(needle) >= expectedCount) { return cur }
        } catch (_: Exception) { break }
    }
    return String.fromUtf8(out.toArray())
}

func fuzzHttp11EdgeCases(): Unit {
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.distributor.register("/echo", { ctx =>
        let bodyBytes = ArrayList<UInt8>()
        let tmp = Array<UInt8>(1024, repeat: 0u8)
        while (true) {
            let n = ctx.request.body.read(tmp)
            if (n <= 0) { break }
            for (i in 0..n) { bodyBytes.add(tmp[i]) }
        }
        let bodyStr = String.fromUtf8(bodyBytes.toArray())
        let tr = ctx.request.trailers.getFirst("X-Check") ?? "none"
        let big = ctx.request.headers.getFirst("X-Big") ?? ""
        ctx.responseBuilder.status(200).body("len=${bodyStr.size};body=${bodyStr};tr=${tr};big=${big.size}")
    })
    server.distributor.register("/ping", { ctx =>
        ctx.responseBuilder.status(200).body("pong:${ctx.request.headers.getFirst("X-Id") ?? "0"}")
    })
    server.distributor.register("/empty", { ctx => ctx.responseBuilder.status(204) })

    let started = SyncCounter(1)
    server.afterBind({ => started.dec() })
    spawn { server.serve() }
    started.waitUntilZero()
    let port = server.port

    try {
        // Pipelined requests
        let s1 = TcpSocket("127.0.0.1", port); s1.connect()
        let pipeReq = StringBuilder()
        for (i in 1..=5) { pipeReq.append("GET /ping HTTP/1.1\r\nHost: localhost\r\nX-Id: ${i}\r\n\r\n") }
        pipeReq.append("GET /ping HTTP/1.1\r\nHost: localhost\r\nX-Id: 6\r\nConnection: close\r\n\r\n")
        s1.write(pipeReq.toString().toArray())
        let resp1 = readUntilContains(s1, "pong:", 6); s1.close()
        for (i in 1..=6) { check(resp1.contains("pong:${i}"), "HTTP/1.1 pipelined ${i}") }

        // > 4 KiB header
        let s2 = TcpSocket("127.0.0.1", port); s2.connect()
        s2.write(("GET /echo HTTP/1.1\r\nHost: localhost\r\nX-Big: " + ("A" * 6000) + "\r\nConnection: close\r\n\r\n").toArray())
        let resp2 = readSocketAvailable(s2, 2000); s2.close()
        check(resp2.contains("200 OK") && resp2.contains("big=6000"), "HTTP/1.1 >4KiB header")

        // Chunked + trailers + pipelined next request
        let s3 = TcpSocket("127.0.0.1", port); s3.connect()
        let chunked = "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nTrailer: X-Check\r\n\r\n5;ext=1\r\nhello\r\n1\r\n \r\n5\r\nworld\r\n0\r\nX-Check: ok123\r\n\r\nGET /ping HTTP/1.1\r\nHost: localhost\r\nX-Id: after-chunk\r\nConnection: close\r\n\r\n"
        s3.write(chunked.toArray())
        let resp3 = readUntilContains(s3, "pong:after-chunk", 1); s3.close()
        check(resp3.contains("len=11;body=hello world;tr=ok123;big=0") && resp3.contains("pong:after-chunk"), "HTTP/1.1 chunked+trailers+pipeline")

        // 0-length POST + 204
        let s4 = TcpSocket("127.0.0.1", port); s4.connect()
        s4.write("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\nGET /empty HTTP/1.1\r\nHost: localhost\r\n\r\nGET /ping HTTP/1.1\r\nHost: localhost\r\nX-Id: after-204\r\nConnection: close\r\n\r\n".toArray())
        let resp4 = readUntilContains(s4, "pong:after-204", 1); s4.close()
        check(resp4.contains("len=0;body=;tr=none;big=0") && resp4.contains("204 No Content") && resp4.contains("pong:after-204"), "HTTP/1.1 0-len+204")

        // HTTP/1.0 bare
        let s5 = TcpSocket("127.0.0.1", port); s5.connect()
        s5.write("GET /ping HTTP/1.0\r\nX-Id: h10\r\n\r\n".toArray())
        let resp5 = readSocketAvailable(s5, 1500); s5.close()
        check(resp5.contains("200 OK") && !resp5.toAsciiLower().contains("connection: keep-alive"), "HTTP/1.0 bare")

        // Malformed requests
        for (bad in ["GET /ping HTTP/1.1\r\nHost: localhost\r\nBadHeaderNoColon\r\n\r\n", "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: abc\r\n\r\n", "GARBAGE\r\n\r\n"]) {
            let sb = TcpSocket("127.0.0.1", port); sb.connect()
            sb.write(bad.toArray())
            let r = readSocketAvailable(sb, 1000); sb.close()
            check(r.contains("400") || r.isEmpty(), "HTTP/1.1 malformed")
        }
    } finally {
        server.close()
    }
}

func fuzzEncodings(): Unit {
    let rng = Rng(0x1234_5678_9ABC_DEF0u64)

    for (n in [0, 1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 31, 32, 33, 64, 65, 129, 256, 1025]) {
        let raw = Array<UInt8>(n, repeat: 0u8)
        for (i in 0..n) { raw[i] = UInt8(rng.nextU64() & 0xFFu64) }
        let sliced = makeSlicedBytes(raw, 1 + (n % 19), 1 + (n % 11))

        let b64 = toBase64String(sliced)
        check(b64 == toBase64String(raw), "base64 sliced eq len=${n}")
        check(fromBase64String(makeSlicedString(b64, 1 + (n % 13), 5)) == Some(raw), "base64 round-trip len=${n}")

        let hx = toHexString(sliced)
        check(hx == toHexString(raw), "hex sliced eq len=${n}")
        check(fromHexString(makeSlicedString(hx, 1 + (n % 13), 5)) == Some(raw), "hex round-trip len=${n}")
        check(fromHexString(makeSlicedString(hx.toAsciiUpper(), 3, 3)) == Some(raw), "hex upper len=${n}")
    }
    for (bad in ["a", "ab", "abc", "=====", "a===", "a=b=", "ab=c", "!!!!", "AAAA!", "AA=A", "éééé"]) {
        check(fromBase64String(makeSlicedString(bad, 4, 4)).isNone(), "base64 invalid '${bad}'")
    }
    for (bad in ["0", "012", "0123456", "012345678", "zz", "01234567zz", "0123456g", "é"]) {
        check(fromHexString(makeSlicedString(bad, 5, 5)).isNone(), "hex invalid '${bad}'")
    }
    check(fromHexString(makeSlicedString("  01 23\t45\n67\r\n89 ab cd ef  ", 3, 3)) == Some([0x01u8, 0x23u8, 0x45u8, 0x67u8, 0x89u8, 0xABu8, 0xCDu8, 0xEFu8]), "hex ws")

    for (uStr in ["https://user:pass@example.com:8443/a/b?k1=v1&k2=hello+world&k3=%E4%B8%AD#frag", "http://[::1]:8080/p?empty=&=v&&d=1&d=2"]) {
        let u1 = URL.parse(uStr)
        let u2 = URL.parse(makeSlicedString(uStr, 7, 9))
        check(u1.toString() == u2.toString() && u1.queryForm.toEncodeString() == u2.queryForm.toEncodeString(), "URL sliced")
    }
    for (badForm in ["a=%", "a=%2", "a=%ZZ", "a=%2G"]) {
        var threw = false
        try { let _ = Form(makeSlicedString(badForm, 3, 3)) } catch (_: UrlSyntaxException) { threw = true }
        check(threw, "Form invalid '${badForm}'")
    }

    // JSON & JsonWriter streaming float edge cases (Regression for S4 BUG-X1: 1e-7, 1e-308, 1e308, Float64.Max!)
    let jsonFloatVals: Array<(String, Float64)> = [
        ("0.0", 0.0), ("-0.0", -0.0), ("1e-7", 1e-7), ("-1e-7", -1e-7),
        ("1e-308", 1e-308), ("1e308", 1e308), ("Max", Float64.Max), ("-Max", -Float64.Max),
        ("MinNormal", Float64.MinNormal), ("MinDenormal", Float64.MinDenormal), ("0.1+0.2", 0.1 + 0.2)
    ]
    for ((label, fv) in jsonFloatVals) {
        // DOM JsonObject/JsonFloat
        let obj = JsonObject()
        obj.put("x", JsonFloat(fv))
        let js = obj.toString()
        let parsed = JsonValue.fromStr(makeSlicedString(js, 5, 5)).asObject().get("x").getOrThrow()
        let back: Float64 = match (parsed) {
            case f: JsonFloat => f.getValue()
            case i: JsonInt => Float64(i.getValue())
            case _ => Float64.NaN
        }
        check(back == fv, "DOM JSON float exact round-trip ${label}: js='${js}' back=${back}")

        // Streaming JsonWriter + JsonReader
        let bb = ByteBuffer()
        let jw = JsonWriter(bb)
        jw.startObject()
        jw.writeName("x")
        jw.writeValue(fv)
        jw.endObject()
        jw.flush()
        let streamJs = String.fromUtf8(bb.bytes())
        let sParsed = JsonValue.fromStr(streamJs).asObject().get("x").getOrThrow()
        let sBack: Float64 = match (sParsed) {
            case f: JsonFloat => f.getValue()
            case i: JsonInt => Float64(i.getValue())
            case _ => Float64.NaN
        }
        check(sBack == fv, "JsonWriter float exact round-trip ${label}: js='${streamJs}' back=${sBack}")
    }

    // JsonWriter pretty with many Float64.Max values (verifies buffer flush boundary!)
    let bbMany = ByteBuffer()
    let jwMany = JsonWriter(bbMany)
    jwMany.writeConfig = WriteConfig.pretty
    jwMany.startArray()
    for (_ in 0..80) { jwMany.writeValue(Float64.Max) }
    jwMany.endArray()
    jwMany.flush()
    let arrParsed = JsonValue.fromStr(String.fromUtf8(bbMany.bytes())).asArray()
    check(arrParsed.size() == 80 && arrParsed.get(79).getOrThrow().asFloat().getValue() == Float64.Max, "JsonWriter pretty 80xFloat64.Max")

    // NaN / Inf / -Inf rejection in both DOM and streaming JsonWriter
    for (badF in [Float64.NaN, Float64.Inf, -Float64.Inf]) {
        var domThrew = false
        try { let o = JsonObject(); o.put("v", JsonFloat(badF)); let _ = o.toString() } catch (_: Exception) { domThrew = true }
        check(domThrew, "DOM JsonFloat(${badF}) throws")

        var streamThrew = false
        try {
            let bb = ByteBuffer(); let jw = JsonWriter(bb)
            jw.startObject(); jw.writeName("v"); jw.writeValue(badF); jw.endObject(); jw.flush()
        } catch (_: Exception) { streamThrew = true }
        check(streamThrew, "JsonWriter(${badF}) throws")
    }

    // JSON escapes at alignments 0..40 + deep nesting
    for (pos in 0..40) {
        for (sp in ["\"", "\\", "\n", "\u{0000}", "\u{001F}", "&", "é", "😀"]) {
            let orig = ("a" * pos) + sp + "z"
            let o = JsonObject(); o.put("s", JsonString(orig))
            check(JsonValue.fromStr(o.toString()).asObject().get("s").getOrThrow().asString().getValue() == orig, "JSON escape pos=${pos}")
        }
    }
    for (depth in [50, 200, 1000]) {
        let deep = ("[" * depth) + "1" + ("]" * depth)
        try { check(JsonValue.fromStr(deep).toString() == deep, "JSON depth=${depth}") } catch (_: JsonException) {}
    }
}

func compressAll(data: Array<UInt8>, wt: WrapType, chunkSize: Int64): Array<UInt8> {
    let out = ByteBuffer()
    let comp = CompressOutputStream(out, wrap: wt)
    var off = 0
    while (off < data.size) {
        let n = min(chunkSize, data.size - off)
        comp.write(makeSlicedBytes(data[off..(off + n)], 1 + (off % 7), 3))
        off += n
    }
    comp.flush(); comp.close()
    return out.bytes()
}

func decompressAll(compressed: Array<UInt8>, wt: WrapType, chunkSize: Int64): Array<UInt8> {
    let inp = ByteBuffer(); inp.write(compressed)
    let decomp = DecompressInputStream(inp, wrap: wt)
    let res = ArrayList<UInt8>()
    let bufFull = Array<UInt8>(chunkSize + 10, repeat: 0xAAu8)
    let buf = bufFull[5..(5 + chunkSize)]
    while (true) {
        let n = decomp.read(buf)
        if (n <= 0) { break }
        for (i in 0..n) { res.add(buf[i]) }
    }
    decomp.close()
    return res.toArray()
}

func fuzzZlib(): Unit {
    let rng = Rng(0x7777_8888_9999_AAAAu64)
    for (wt in [WrapType.DeflateFormat, WrapType.GzipFormat]) {
        for (sz in [0, 1, 7, 64, 4096, 65536]) {
            let data = Array<UInt8>(sz, repeat: 0u8)
            for (i in 0..sz) { data[i] = if ((i & 3) == 0) { UInt8(rng.nextU64() & 0xFFu64) } else { UInt8(b'A' + UInt8(i % 26)) } }
            let c1 = compressAll(data, wt, max(1, sz))
            let c2 = compressAll(data, wt, 13)
            check(decompressAll(c1, wt, max(1, sz + 1)) == data, "zlib one-shot sz=${sz}")
            check(decompressAll(c2, wt, 7) == data, "zlib chunked sz=${sz}")
            check(decompressAll(c1, wt, 1) == data, "zlib 1-byte sz=${sz}")
        }
        for (bad in [[0xFFu8, 0xFEu8, 0xFDu8, 0xFCu8], [0x1Fu8, 0x8Bu8, 0x08u8], [0x78u8, 0x9Cu8, 0x01u8]]) {
            let inp = ByteBuffer(); inp.write(bad)
            let ds = DecompressInputStream(inp, wrap: wt)
            let buf = Array<UInt8>(64, repeat: 0u8)
            var threw = false
            try { while (ds.read(buf) > 0) {}; ds.close() } catch (_: ZlibException) { threw = true }
            check(threw, "zlib malformed threw")
            var postThrew = false
            try { let _ = ds.read(buf) } catch (_: ZlibException) { postThrew = true }
            check(postThrew, "zlib post-error read threw")
        }
    }
}

func fuzzCryptoDigest(): Unit {
    let rng = Rng(0x3141_5926_5358_9793u64)
    let sha = SHA256()
    sha.write("".toArray())
    check(toHexString(sha.finish()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "SHA256 empty")
    sha.reset(); sha.write(makeSlicedBytes("abc".toArray(), 7, 5))
    check(toHexString(sha.finish()) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA256 abc")

    for (sz in [0, 1, 55, 56, 63, 64, 65, 128, 4096, 65536]) {
        let data = Array<UInt8>(sz, repeat: 0u8)
        for (i in 0..sz) { data[i] = UInt8(rng.nextU64() & 0xFFu64) }
        let s1 = SHA256(); s1.write(makeSlicedBytes(data, 5, 3))
        let h1 = s1.finish()
        sha.reset()
        var off = 0
        while (off < sz) {
            let n = min(7, sz - off)
            sha.write(makeSlicedBytes(data[off..(off + n)], 2, 2))
            off += n
        }
        check(sha.finish() == h1, "SHA256 stream+reset sz=${sz}")
    }

    let hmacKat = HMAC(makeSlicedBytes("Jefe".toArray(), 3, 3), HashType.SHA256)
    hmacKat.write(makeSlicedBytes("what do ya want for nothing?".toArray(), 5, 5))
    check(toHexString(hmacKat.finish()) == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", "HMAC RFC4231")

    // Empty key must cleanly reject with CryptoException
    var emptyKeyThrew = false
    try { let _ = HMAC(Array<UInt8>(), HashType.SHA256) } catch (_: Exception) { emptyKeyThrew = true }
    check(emptyKeyThrew, "HMAC empty key throws")

    for (kl in [1, 32, 63, 64, 65, 128, 200]) {
        let key = Array<UInt8>(kl, repeat: 0u8)
        for (i in 0..kl) { key[i] = UInt8((i * 37 + 11) & 0xFF) }
        let hm = HMAC(makeSlicedBytes(key, 3, 4), HashType.SHA256)
        for (msgLen in [0, 1, 63, 64, 65, 257, 4096]) {
            let msg = Array<UInt8>(msgLen, repeat: 0u8)
            for (i in 0..msgLen) { msg[i] = UInt8(rng.nextU64() & 0xFFu64) }
            let fresh = HMAC(key, HashType.SHA256); fresh.write(msg)
            let expected = fresh.finish()
            hm.reset()
            var off = 0
            while (off < msgLen) {
                let n = min(11, msgLen - off)
                hm.write(makeSlicedBytes(msg[off..(off + n)], 3, 3))
                off += n
            }
            check(hm.finish() == expected, "HMAC keyLen=${kl} msgLen=${msgLen}")
        }
    }
}

main(): Int64 {
    fuzzHttpHeaders()
    fuzzHttp11EdgeCases()
    fuzzEncodings()
    fuzzZlib()
    fuzzCryptoDigest()
    if (failures > 0) {
        println("STDX_S4_PUBLIC_FUZZ_FAIL: ${failures} failures out of ${checks} checks")
        return 1
    }
    println("STDX_S4_PUBLIC_FUZZ_PASS: all ${checks} checks passed!")
    return 0
}
