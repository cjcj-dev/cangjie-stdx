/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.{ArrayList, HashMap}
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.encoding.url.URL

@Test
class CookieJarTest {
    @TestCase
    func testCookieExpiresFormattedInUtc(): Unit {
        let tzPlus8 = TimeZone("UTC+8", Duration.hour * 8)
        let localDt = DateTime.of(year: 2026, month: 6, dayOfMonth: 15, hour: 16, minute: 30, second: 45, timeZone: tzPlus8)
        let cookie = Cookie("sid", "abc", expires: localDt)
        let header = cookie.toSetCookieString()
        // 16:30:45 UTC+8 == 08:30:45 GMT
        @Expect(header.contains("Expires=Mon, 15 Jun 2026 08:30:45 GMT"), true)
        cookie.others.add("extension")
        @Expect(cookie.toSetCookieString(), header)
    }

    @TestCase
    func testCookieJarReplaceAtCapacityPreservesCreationTime(): Unit {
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

    @TestCase
    func testCookieJarDeletionMarkerDoesNotTriggerFalseEviction(): Unit {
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

    @TestCase
    func testCookieJarRemoveCookiesCaseInsensitiveDomain(): Unit {
        let jar = CookieJar.createDefaultCookieJar(ArrayList<String>(), true)
        jar.storeCookies(URL.parse("https://A.Example/"), ArrayList<Cookie>([Cookie("c", "1")]))
        @Expect(jar.getCookies(URL.parse("https://a.example/")).size, 1)
        jar.removeCookies("A.Example")
        @Expect(jar.getCookies(URL.parse("https://a.example/")).size, 0)
    }

    @TestCase
    func testCookieJarExpiryBoundaryConsistent(): Unit {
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

    @TestCase
    func testCookieMaxAgeParsing(): Unit {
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
}
