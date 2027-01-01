/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
// Covers Wave 16 Cookie, CookieJar, HttpHeaders, and MultipartReader fixes.
package stdx.net.http

import std.collection.{ArrayList, HashMap}
import std.io.InputStream
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.encoding.url.URL

private class ChunkedStream <: InputStream {
    private let chunks: Array<Array<Byte>>
    private var idx = 0

    init(chunks: Array<Array<Byte>>) {
        this.chunks = chunks
    }

    public func read(buffer: Array<Byte>): Int64 {
        if (idx >= chunks.size) {
            return 0
        }
        let chunk = chunks[idx]
        idx++
        let n = if (chunk.size < buffer.size) { chunk.size } else { buffer.size }
        chunk.copyTo(buffer, 0, 0, n)
        return n
    }
}

@Test
public class Wave16CookieHeaderMultipartTest {
    // 1. Cookie.toSetCookieString converts non-UTC Expires to UTC/GMT
    @TestCase
    public func testCookieExpiresFormattedInUtc(): Unit {
        let tzPlus8 = TimeZone("UTC+8", Duration.hour * 8)
        let localDt = DateTime.of(year: 2026, month: 6, dayOfMonth: 15, hour: 16, minute: 30, second: 45, timeZone: tzPlus8)
        let cookie = Cookie("sid", "abc", expires: localDt)
        let header = cookie.toSetCookieString()
        // 16:30:45 UTC+8 == 08:30:45 GMT
        @Expect(header.contains("Expires=Mon, 15 Jun 2026 08:30:45 GMT"), true)
        cookie.others.add("extension")
        @Expect(cookie.toSetCookieString(), header)
    }

    // 2. Replacing an existing cookie at capacity preserves original creationTime
    @TestCase
    public func testCookieJarReplaceAtCapacityPreservesCreationTime(): Unit {
        let jar = CookieJarImpl(ArrayList<String>(), true)
        let t0 = DateTime.ofUTC(year: 2026, month: 1, dayOfMonth: 1, hour: 0, minute: 0, second: 0)
        let end = DateTime.nowUTC() + Duration.day * 30
        for (i in 0..MAXCOOKIECOUNT) {
            let dom = "d${i / 30}.example"
            let t = t0 + Duration.second * i
            let entry = CookieEntry("k${i}", "v1", end, dom, "/", t, t, true, true, false, false)
            jar.cookieEntries
                .getIfAbsent(dom, HashMap<String, HashMap<String, CookieEntry>>())
                .getIfAbsent("/", HashMap<String, CookieEntry>())
                .add("k${i}", entry)
            jar.cookieCount++
        }
        @Expect(jar.cookieCount, MAXCOOKIECOUNT)

        // Replace k0 (oldest access time, which would have been evicted if eviction ran first)
        jar.storeCookies(URL.parse("https://d0.example/"), ArrayList<Cookie>([Cookie("k0", "v2", maxAge: 3600)]))
        let stored = jar.cookieEntries["d0.example"]["/"]["k0"]
        @Expect(stored.value, "v2")
        @Expect(stored.creationTime == t0, true)
        @Expect(jar.cookieCount, MAXCOOKIECOUNT)
    }

    // 3. Pending deletion marker in batch does not inflate cookieCount and trigger false eviction
    @TestCase
    public func testCookieJarDeletionMarkerDoesNotTriggerFalseEviction(): Unit {
        let jar = CookieJarImpl(ArrayList<String>(), true)
        let t0 = DateTime.ofUTC(year: 2026, month: 1, dayOfMonth: 1, hour: 0, minute: 0, second: 0)
        let end = DateTime.nowUTC() + Duration.day * 30
        for (i in 0..(MAXCOOKIECOUNT - 1)) {
            let dom = "d${i / 30}.example"
            let t = t0 + Duration.second * i
            let entry = CookieEntry("k${i}", "v1", end, dom, "/", t, t, true, true, false, false)
            jar.cookieEntries
                .getIfAbsent(dom, HashMap<String, HashMap<String, CookieEntry>>())
                .getIfAbsent("/", HashMap<String, CookieEntry>())
                .add("k${i}", entry)
            jar.cookieCount++
        }
        @Expect(jar.cookieCount, MAXCOOKIECOUNT - 1)

        let batch = ArrayList<Cookie>([
            Cookie("absent", "", maxAge: 0),
            Cookie("fresh", "ok", maxAge: 3600)
        ])
        jar.storeCookies(URL.parse("https://new.example/"), batch)
        // Must have all 2999 existing cookies + 1 fresh = 3000 (NO false eviction to 2001)
        @Expect(jar.cookieCount, MAXCOOKIECOUNT)
    }

    // 4. removeCookies canonicalizes mixed-case domain
    @TestCase
    public func testCookieJarRemoveCookiesCaseInsensitiveDomain(): Unit {
        let jar = CookieJar.createDefaultCookieJar(ArrayList<String>(), true)
        jar.storeCookies(URL.parse("https://A.Example/"), ArrayList<Cookie>([Cookie("c", "1")]))
        @Expect(jar.getCookies(URL.parse("https://a.example/")).size, 1)
        jar.removeCookies("A.Example")
        @Expect(jar.getCookies(URL.parse("https://a.example/")).size, 0)
    }

    // 5. Lookup discards cookie at exact expiry boundary (expiryTime == now)
    @TestCase
    public func testCookieJarExpiryBoundaryConsistent(): Unit {
        let jar = CookieJarImpl(ArrayList<String>(), true)
        let now = DateTime.ofUTC(year: 2026, month: 6, dayOfMonth: 1, hour: 12, minute: 0, second: 0)
        let entry = CookieEntry("exp", "1", now, "a.example", "/", now - Duration.second, now - Duration.second, true, true, false, false)
        let nameMap = HashMap<String, CookieEntry>()
        nameMap.add("exp", entry)
        jar.cookieCount = 1
        let out = ArrayList<CookieEntry>()
        jar.computeCookieEntryAttributes(nameMap, out, now, true, "a.example")
        @Expect(out.size, 0)
        @Expect(nameMap.isEmpty(), true)
        @Expect(jar.cookieCount, 0)
    }

    // 6. Max-Age parsing: reject non-decimal 0x10, saturate < Int64.Min to immediate delete, ignore invalid later Max-Age
    @TestCase
    public func testCookieMaxAgeParsing(): Unit {
        let c1 = Cookie("a", "1")
        parseAttributes(c1, ["Max-Age=0x10"], "/")
        @Expect(c1.maxAge.isNone(), true)

        let c2 = Cookie("a", "1")
        parseAttributes(c2, ["Max-Age=1_000"], "/")
        @Expect(c2.maxAge.isNone(), true)

        let c3 = Cookie("a", "1")
        parseAttributes(c3, ["Max-Age=5", "Max-Age=bad", "Max-Age=0x10"], "/")
        @Expect(c3.maxAge, Some(5))

        let c4 = Cookie("a", "1")
        parseAttributes(c4, ["Max-Age=-9223372036854775809"], "/")
        let ma4 = c4.maxAge.getOrThrow()
        @Expect(ma4 <= 0, true)

        let c5 = Cookie("a", "1")
        parseAttributes(c5, ["Max-Age=99999999999999999999"], "/")
        let ma5 = c5.maxAge.getOrThrow()
        @Expect(ma5 > 0, true)
    }

    // 7. MultipartReader preserves payload across boundary refill and handles 1-byte short suffix refill
    @TestCase
    public func testMultipartPayloadRefillAndShortSuffix(): Unit {
        // Case A: boundary ends right at chunk end; refill must not overwrite payload "hello"
        let streamA = ChunkedStream([
            "hello\r\n--Mix42".toArray(),
            "--\r\n".toArray()
        ])
        let rA = MultipartReader(streamA, "Mix42", 4096)
        rA.curRead = streamA.read(rA.buffer)
        let (pA, secEndA, mpEndA) = rA.readPayload()
        @Expect(String.fromUtf8(pA), "hello")
        @Expect(secEndA, true)
        @Expect(mpEndA, true)

        // Case B: 1-byte short refill ("-") followed by "-\r\n" must read both suffix bytes safely
        let streamB = ChunkedStream([
            "world\r\n--Mix42".toArray(),
            "-".toArray(),
            "-\r\n".toArray()
        ])
        let rB = MultipartReader(streamB, "Mix42", 4096)
        rB.curRead = streamB.read(rB.buffer)
        let (pB, secEndB, mpEndB) = rB.readPayload()
        @Expect(String.fromUtf8(pB), "world")
        @Expect(secEndB, true)
        @Expect(mpEndB, true)

        // Case C: mid-line boundary without preceding CRLF does not truncate payload
        let streamC = ChunkedStream([
            "abc--Mix42--inside\r\n--Mix42--\r\n".toArray()
        ])
        let rC = MultipartReader(streamC, "Mix42", 4096)
        rC.curRead = streamC.read(rC.buffer)
        let (pC, secEndC, mpEndC) = rC.readPayload()
        @Expect(String.fromUtf8(pC), "abc--Mix42--inside")
        @Expect(secEndC, true)
        @Expect(mpEndC, true)
    }

    // 8. HttpHeaders joins multiple Cookie values with "; " and rejects trailing CR
    @TestCase
    public func testHeadersCookieJoinAndRejectTrailingCr(): Unit {
        let h = HttpHeaders()
        h.add("Cookie", "a=1")
        h.add("Cookie", "b=2")
        let wire = h.toString()
        @Expect(wire, "cookie: a=1; b=2\r\n\r\n")

        // Non-Cookie multi-value headers still join with ","
        let h2 = HttpHeaders()
        h2.add("Accept", "text/html")
        h2.add("Accept", "application/json")
        @Expect(h2.toString(), "accept: text/html,application/json\r\n\r\n")

        // Trailing CR/LF must be rejected, not silently stripped by trimAscii
        var threwCr = false
        try {
            h.add("X-Test", "abc\r")
        } catch (_: HttpException) {
            threwCr = true
        }
        @Expect(threwCr, true)

        var threwLf = false
        try {
            h.set("X-Test", "abc\n")
        } catch (_: HttpException) {
            threwLf = true
        }
        @Expect(threwLf, true)

        // Valid SP/HTAB OWS is still trimmed cleanly
        h.set("X-Ows", " \tok\t ")
        @Expect(h.getFirst("X-Ows"), Some("ok"))
    }
}
