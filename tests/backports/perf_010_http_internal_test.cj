/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test -O2 alongside src/stdx/net/http/*.cj on Linux.
// Covers v0.0.10 P0 HTTP/1.1 Date cache, byte-slice LUT + 64-bit headerMask parser,
// and zero-allocation 2-tier hierarchical TimerWheel + HttpTimer integration.
package stdx.net.http

import std.collection.ArrayList
import std.sync.{AtomicBool, AtomicInt64}
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class Perf010HttpInternalTest {
    @TestCase
    public func testRfc9110DateLine37BytesAndCalendarVectors(): Unit {
        let vectors: Array<(Int64, String)> = [
            (0, "Date: Thu, 01 Jan 1970 00:00:00 GMT\r\n"),
            (951868799, "Date: Tue, 29 Feb 2000 23:59:59 GMT\r\n"),
            (1709210096, "Date: Thu, 29 Feb 2024 12:34:56 GMT\r\n"),
            (2147483648, "Date: Tue, 19 Jan 2038 03:14:08 GMT\r\n"),
            (4107542400, "Date: Mon, 01 Mar 2100 00:00:00 GMT\r\n")
        ]
        for ((sec, expected) in vectors) {
            let line = formatRfc9110DateLine(sec, lowercase: false)
            @Expect(line.size, 37)
            @Expect(String.fromUtf8(line), expected)

            let wire = formatRfc9110DateLine(sec, lowercase: true)
            @Expect(wire.size, 37)
            @Expect(wire[0], b'd')
            @Expect(String.fromUtf8(wire[1..]), expected[1..])

            // Cross-check against std.time.DateTime + getRFC1123String
            let scratch = "xxx, xx xxx xxxxxxxxxxxxxxxxxxxxxx xx:xx:xx GMT".toArray()
            let stamp = DateTime.ofEpoch(second: sec, nanosecond: 0)
            @Expect(String.fromUtf8(line[6..35]), getRFC1123String(scratch, t: stamp).toString())
        }

        // CachedHttpDate returns identical immutable snapshot within the same second
        let d1 = currentHttpDate()
        let d2 = currentHttpDate()
        @Expect(d1.dateHeaderLine.size, 37)
        @Expect(d1.wireDateLine.size, 37)
        @Expect(d1.headerBytes.size, 29)
        @Expect(String.fromUtf8(d1.dateHeaderLine).startsWith("Date: "), true)
        @Expect(String.fromUtf8(d1.wireDateLine).startsWith("date: "), true)
        @Expect(String.fromUtf8(d1.dateHeaderLine).endsWith(" GMT\r\n"), true)
        @Expect(String.fromUtf8(d1.dateHeaderLine[6..35]), d1.headerStr)
        if (d1.epochSecond == d2.epochSecond) {
            @Expect(refEq(d1, d2), true)
        }
    }

    @TestCase
    public func testHttpCharLutMatchesRfc9110And3986(): Unit {
        for (code in 0..256) {
            let b = Byte(code)
            let flags = HTTP_CHAR_LUT[code]

            let refToken = b.isAsciiNumberOrLetter() || match (b) {
                case b'!' | b'#' | b'$' | b'%' | b'&' | b'\'' | b'*' | b'+' | b'-' | b'.' | b'^' | b'_' | b'`' | b'|' | b'~' => true
                case _ => false
            }
            @Expect((flags & CHAR_TOKEN) != 0, refToken)

            let refFieldVal = (b >= 0x20 && b != 0x7f) || b == b'\t'
            @Expect((flags & CHAR_FIELD_VALUE) != 0, refFieldVal)
            @Expect((flags & CHAR_ASCII_VALUE) != 0, refFieldVal && b < 0x80)

            let refOws = (b == b' ' || b == b'\t')
            @Expect((flags & CHAR_OWS) != 0, refOws)

            let refHost = b.isAsciiNumberOrLetter() || VALID_HOST_SYMBOLS.contains(b)
            @Expect((flags & CHAR_HOST) != 0, refHost)
            @Expect(isValidHostByte(b), refHost)

            let refLower = if (b >= b'A' && b <= b'Z') { b + (b'a' - b'A') } else { b }
            @Expect(ASCII_LOWER_LUT[code], refLower)
        }
    }

    @TestCase
    public func testByteSliceRequestHeadParserAnd64BitHeaderMask(): Unit {
        let spans = Array<FieldSpan>(DEFAULT_MAX_HEADER_COUNT, repeat: FieldSpan(0, 0, 0, 0, Int8(HDR_CUSTOM)))
        let raw = ("POST /api/v1/items_42 HTTP/1.1\r\n" +
            "Host: example.com:8080\r\n" +
            "Connection: keep-alive, Upgrade\r\n" +
            "Content-Length: 128\r\n" +
            "Transfer-Encoding: chunked\r\n" +
            "Upgrade: websocket\r\n" +
            "Expect: 100-continue\r\n" +
            "Accept-Encoding: gzip, br\r\n" +
            "If-None-Match: \"etag-1\"\r\n" +
            "If-Modified-Since: Thu, 01 Jan 1970 00:00:00 GMT\r\n" +
            "Range: bytes=0-10\r\n" +
            "If-Range: \"etag-1\"\r\n" +
            "X-Custom-Trace: abc\r\n" +
            "\r\nBODY").toArray()

        let head = parseRequestHeadBytes(raw, 0, raw.size, 8192, spans).getOrThrow()
        @Expect(head.method, "POST")
        @Expect(head.version, http11)
        @Expect(head.fieldCount, 12)
        @Expect(head.ascii, true)
        @Expect(head.simpleOrigin, true)
        @Expect(head.headEnd, raw.size - 4)

        let expectedMask: UInt64 = HDR_MASK_HOST | HDR_MASK_CONNECTION | HDR_MASK_CONTENT_LENGTH |
            HDR_MASK_TRANSFER_ENCODING | HDR_MASK_UPGRADE | HDR_MASK_EXPECT |
            HDR_MASK_ACCEPT_ENCODING | HDR_MASK_IF_NONE_MATCH | HDR_MASK_IF_MODIFIED_SINCE |
            HDR_MASK_RANGE | HDR_MASK_IF_RANGE | HDR_MASK_CUSTOM
        @Expect(head.headerMask, expectedMask)
        @Expect((head.headerMask & HDR_MASK_DUPLICATE_HOST) == 0u64, true)
        @Expect(Int64(spans[0].id), HDR_HOST)
        @Expect(Int64(spans[1].id), HDR_CONNECTION)
        @Expect(Int64(spans[2].id), HDR_CONTENT_LENGTH)
        @Expect(Int64(spans[3].id), HDR_TRANSFER_ENCODING)
        @Expect(Int64(spans[4].id), HDR_UPGRADE)
        @Expect(Int64(spans[5].id), HDR_EXPECT)
        @Expect(Int64(spans[11].id), HDR_CUSTOM)

        // Duplicate Host sets HDR_MASK_DUPLICATE_HOST in single pass
        let dupHost = "GET / HTTP/1.1\r\nHost: a\r\nHOST: b\r\n\r\n".toArray()
        let dh = parseRequestHeadBytes(dupHost, 0, dupHost.size, 8192, spans).getOrThrow()
        @Expect((dh.headerMask & HDR_MASK_DUPLICATE_HOST) != 0u64, true)
        @Expect(dh.simpleOrigin, true)

        // CONNECT must never take simpleOrigin fast path
        let connReq = "CONNECT /bad HTTP/1.1\r\nHost: a\r\n\r\n".toArray()
        let ch = parseRequestHeadBytes(connReq, 0, connReq.size, 8192, spans).getOrThrow()
        @Expect(ch.simpleOrigin, false)

        // Paths with query, dot-after-slash, or double-slash must set simpleOrigin = false
        for (target in ["/a?b=1", "/a//b", "/.", "/a/..", "http://example.com/"]) {
            let req = "GET ${target} HTTP/1.1\r\nHost: a\r\n\r\n".toArray()
            let ph = parseRequestHeadBytes(req, 0, req.size, 8192, spans).getOrThrow()
            @Expect(ph.simpleOrigin, false)
        }

        // RFC 9112 strict rejections
        let badRequests: Array<String> = [
            "GET / HTTP/1.1\nHost: a\r\n\r\n",               // bare LF request line
            "GET / HTTP/1.1\r\nHost: a\n\r\n",               // bare LF header line
            "GET / HTTP/1.1\r\nHost : a\r\n\r\n",            // space before colon
            "GET / HTTP/1.1\r\n Host: a\r\n\r\n",            // obs-fold / leading space
            "GET / HTTP/1.1\r\nHost: a\rb\r\n\r\n",          // bare CR in value
            "GET / HTTP/1.1\r\nHost: a\u{0000}b\r\n\r\n",    // NUL in value
            "GET / HTTP/1.1\r\nHost: a\u{007f}b\r\n\r\n",    // DEL in value
            "GET /a\u{0001}b HTTP/1.1\r\nHost: a\r\n\r\n",   // CTL in target
            "GET / HTTP/2.0\r\nHost: a\r\n\r\n",             // non-HTTP/1.x
            "\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n"      // two leading empty lines
        ]
        for (bad in badRequests) {
            let arr = bad.toArray()
            @Expect(parseRequestHeadBytes(arr, 0, arr.size, 8192, spans).isNone(), true)
        }

        // Single leading CRLF tolerated (RFC 9112 §2.2)
        let lead = "\r\nGET /ok HTTP/1.0\r\n\r\n".toArray()
        let lh = parseRequestHeadBytes(lead, 0, lead.size, 8192, spans).getOrThrow()
        @Expect(lh.version, http10)
        @Expect(lh.fieldCount, 0)
        @Expect(lh.simpleOrigin, true)
    }

    @TestCase
    public func testTimerWheelTwoTierCascadeAndExactDeadlines(): Unit {
        let w = TimerWheel(initialCapacity: 32)
        @Expect(w.isEmpty(), true)
        @Expect(w.size, 0)
        @Expect(w.next().isNone(), true)
        @Expect(w.popDue(0u64).isNone(), true)

        // Arm across L0 (0..16s), L1 (16s..1024s), and Overflow (>1024s)
        w.set(0, Some(100u64))           // L0 bucket 0
        w.set(1, Some(150u64))           // L0 bucket 0 (same bucket as slot 0)
        w.set(2, Some(50u64))            // L0 bucket 0 (earlier than slot 0)
        w.set(3, Some(5_000u64))         // L0 bucket 20
        w.set(4, Some(20_000u64))        // L1 (20s)
        w.set(5, Some(500_000u64))       // L1 (500s)
        w.set(6, Some(2_000_000u64))     // Overflow (2000s)
        w.set(7, Some(UInt64.Max))       // Overflow max boundary
        w.set(8, Some(0u64))             // Earliest possible deadline 0

        @Expect(w.size, 9)
        @Expect(w.dueOf(4), Some(20_000u64))
        @Expect(w.dueOf(99).isNone(), true)
        @Expect(w.next(), Some(0u64))
        @Expect(w.nextCached(), Some(0u64))

        // Re-arming to identical deadline is an O(1) no-op
        w.set(2, Some(50u64))
        @Expect(w.size, 9)

        // Pop slot 8 at now=0
        @Expect(w.popDue(0u64), Some(8))
        @Expect(w.popDue(0u64).isNone(), true)
        @Expect(w.next(), Some(50u64))

        // Cancel current minimum (slot 2) -> dirty bit triggers exact min refresh to 100
        w.set(2, None)
        @Expect(w.dueOf(2).isNone(), true)
        @Expect(w.next(), Some(100u64))
        @Expect(w.nextCached(), Some(100u64))

        // Mixed due/future inside same L0 bucket (100 due at 120, 150 still future)
        @Expect(w.popDue(120u64), Some(0))
        @Expect(w.popDue(120u64).isNone(), true)
        @Expect(w.next(), Some(150u64))

        // Move slot 1 from L0 (150ms) to L1 (30_000ms)
        w.set(1, Some(30_000u64))
        @Expect(w.next(), Some(5_000u64))

        // Drain in exact deadline order across L0 -> L1 -> Overflow
        @Expect(w.popDue(4_999u64).isNone(), true)
        @Expect(w.popDue(5_000u64), Some(3))
        @Expect(w.popDue(19_999u64).isNone(), true)
        @Expect(w.popDue(20_000u64), Some(4))
        @Expect(w.popDue(30_000u64), Some(1))
        @Expect(w.popDue(500_000u64), Some(5))
        @Expect(w.popDue(1_999_999u64).isNone(), true)
        @Expect(w.popDue(2_000_000u64), Some(6))
        @Expect(w.next(), Some(UInt64.Max))
        @Expect(w.popDue(UInt64.Max), Some(7))
        @Expect(w.isEmpty(), true)
        @Expect(w.next().isNone(), true)
    }

    @TestCase
    public func testTimerWheelSpeculativeTickRewindAndDuplicates(): Unit {
        let w = TimerWheel()
        // First armed deadline is far in the future (speculative curTick = 100s)
        w.set(0, Some(100_000u64))
        w.set(1, Some(100_000u64)) // duplicate exact min
        w.set(2, Some(100_050u64))
        @Expect(w.next(), Some(100_000u64))

        // popDue called at earlier time 10_000ms rewinds speculative curTick safely
        @Expect(w.popDue(10_000u64).isNone(), true)
        @Expect(w.size, 3)
        @Expect(w.next(), Some(100_000u64))

        // Arming an earlier deadline after rewind still fires first
        w.set(3, Some(12_000u64))
        @Expect(w.next(), Some(12_000u64))
        @Expect(w.popDue(12_000u64), Some(3))

        // Cancelling one of two duplicate minimums keeps min_due clean at 100_000
        w.set(0, None)
        @Expect(w.next(), Some(100_000u64))
        @Expect(w.popDue(100_000u64), Some(1))
        @Expect(w.next(), Some(100_050u64))
        @Expect(w.popDue(100_050u64), Some(2))
        @Expect(w.isEmpty(), true)
    }

    @TestCase
    public func testHttpTimerWheelIntegrationFireAndCancel(): Unit {
        let cancelledFired = AtomicBool(false)
        let tCancel = HttpTimer(start: Duration.millisecond * 40, task: { => cancelledFired.store(true) })
        tCancel.cancel()
        tCancel.cancel() // idempotent double cancel

        let firedCount = AtomicInt64(0)
        let tFire = HttpTimer(start: Duration.millisecond * 25, task: { => firedCount.fetchAdd(1) })
        let deadline = MonoTime.now() + Duration.second * 2
        while (firedCount.load() == 0 && MonoTime.now() < deadline) {
            sleep(Duration.millisecond * 5)
        }
        @Expect(firedCount.load(), 1)
        tFire.cancel() // cancel after fire is safe no-op

        sleep(Duration.millisecond * 50)
        @Expect(cancelledFired.load(), false)

        // Burst arm + cancel cycles to exercise slot reuse and ABA generation safety
        let burstFired = AtomicInt64(0)
        let handles = ArrayList<HttpTimer>(128)
        for (_ in 0..128) {
            handles.add(HttpTimer(start: Duration.second * 30, task: { => burstFired.fetchAdd(1) }))
        }
        for (h in handles) {
            h.cancel()
        }
        @Expect(burstFired.load(), 0)
    }
}
