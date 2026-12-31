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

    private static func waitUntil(done: () -> Bool): Bool {
        let deadline = MonoTime.now() + Duration.second * 5
        while (!done()) {
            if (MonoTime.now() >= deadline) {
                return false
            }
            sleep(Duration.millisecond)
        }
        return true
    }

    @TestCase
    public func testTimeoutWheelSurvivesErrorFromCallback(): Unit {
        let wheel = HttpTimeoutWheel()
        let entered = AtomicBool(false)
        let gate = AtomicBool(false)
        let errors = AtomicInt64(0)
        let batch = AtomicInt64(0)
        let pending = AtomicInt64(0)
        let boom = { =>
            errors.fetchAdd(1)
            exhaustStack(AtomicInt64(0))
            ()
        }
        // Hold the driver so that the next timers become due together and form one batch.
        wheel.arm(Duration.Zero, { =>
            entered.store(true)
            while (!gate.load()) {
                sleep(Duration.millisecond)
            }
        })
        @Assert(waitUntil({ => entered.load() }), true)
        wheel.arm(Duration.millisecond * 300, { => pending.fetchAdd(1); () })
        for (_ in 0..3) {
            wheel.arm(Duration.millisecond, { => batch.fetchAdd(1); () })
            wheel.arm(Duration.millisecond, boom)
        }
        wheel.arm(Duration.millisecond, { => batch.fetchAdd(1); () })
        sleep(Duration.millisecond * 20)
        gate.store(true)

        // Neither the rest of the batch nor a timer that was already armed is lost.
        @Expect(waitUntil({ => batch.load() == 4 }), true)
        @Expect(waitUntil({ => pending.load() == 1 }), true)
        @Expect(errors.load(), 3)

        // An Error in the only timer leaves no worker behind, and the next arm starts one.
        for (round in 1..=3) {
            let later = AtomicInt64(0)
            wheel.arm(Duration.millisecond, boom)
            @Expect(waitUntil({ => errors.load() == 3 + round }), true)
            sleep(Duration.millisecond * 5)
            wheel.arm(Duration.millisecond, { => later.fetchAdd(1); () })
            @Expect(waitUntil({ => later.load() == 1 }), true)
        }
        sleep(Duration.millisecond * 20)
        @Expect(batch.load(), 4)
        @Expect(pending.load(), 1)
        @Expect(errors.load(), 6)
    }

    @TestCase
    public func testTimeoutWheelNeverFiresBeforeDelay(): Unit {
        let nows: Array<UInt64> = [0, 1, 499_999, 999_999, 1_000_000, 1_000_001, 7_654_321, 86_400_000_999_999]
        let delays: Array<Int64> = [1, 999_999, 1_000_000, 1_000_001, 2_300_000, 30_000_000_000]
        for (now in nows) {
            for (delay in delays) {
                let due = HttpTimeoutWheel.dueMillis(now, Duration.nanosecond * delay) * 1_000_000
                let exact = now + UInt64(delay)
                @Expect(due >= exact, true)
                @Expect(due < exact + 1_000_000, true)
            }
            @Expect(HttpTimeoutWheel.dueMillis(now, Duration.Zero), now / 1_000_000)
        }
        // Rounding the delay alone gave 1 ms here, which is 999,999 ns early.
        @Expect(HttpTimeoutWheel.dueMillis(999_999, Duration.millisecond), 2)

        let wheel = HttpTimeoutWheel()
        let delay = Duration.microsecond * 1500
        let early = AtomicInt64(0)
        for (i in 1..=100) {
            let fired = AtomicInt64(0)
            let start = MonoTime.now()
            wheel.arm(delay, { =>
                if (MonoTime.now() - start < delay) {
                    early.fetchAdd(1)
                }
                fired.store(1)
            })
            @Expect(waitUntil({ => fired.load() == 1 }), true)
            sleep(Duration.microsecond * (i * 7))
        }
        @Expect(early.load(), 0)
    }

    // A request head made of whitespace-heavy fields whose last field line ends at offset lastEnd.
    private static func paddedHead(lastEnd: Int64): String {
        let sb = StringBuilder("GET / HTTP/1.1\r\n")
        var pos = 16
        while (lastEnd - pos > 4000) {
            sb.append("a:" + " " * 1995 + "b\r\n")
            pos += 2000
        }
        sb.append("z:" + " " * (lastEnd - pos - 3) + "v\r\n\r\n")
        return sb.toString()
    }

    @TestCase
    public func testParserRejectsOffsetsBeyondUInt16(): Unit {
        let spans = Array<FieldSpan>(64, repeat: FieldSpan(0, 0, 0, 0, -1))
        let fits = paddedHead(65535).toArray()
        for (prefix in [0, 10]) {
            // Offsets are relative to the request start, so a prefix does not matter.
            let buf = Array<Byte>(prefix + fits.size, repeat: b'x')
            fits.copyTo(buf, 0, prefix, fits.size)
            let head = parseRequestHeadBytes(buf, prefix, buf.size, 0, spans).getOrThrow()
            @Expect(head.headEnd, buf.size)
            let last = spans[head.fieldCount - 1]
            @Expect(Int64(last.end), 65535)
            @Expect(Int64(last.beg), 65534)
            @Expect(buf[prefix + Int64(last.beg)] == b'v', true)
        }
        // Without the guard these returned truncated offsets. Whitespace is not counted as header size.
        for (end in [65536, 65537, 70000, 100_000]) {
            let buf = paddedHead(end).toArray()
            @Expect(parseRequestHeadBytes(buf, 0, buf.size, 8192, spans).isNone(), true)
            @Expect(parseRequestHeadBytes(buf, 0, buf.size, 0, spans).isNone(), true)
        }
        // A short head at the start of a large buffer is still accepted.
        let large = Array<Byte>(200_000, repeat: b'x')
        let small = "GET / HTTP/1.1\r\nHost: a\r\n\r\n".toArray()
        small.copyTo(large, 0, 0, small.size)
        @Expect(parseRequestHeadBytes(large, 0, large.size, 8192, spans).getOrThrow().headEnd, small.size)
    }

    @TestCase
    public func testHeaderMaskTracksPutAndRemove(): Unit {
        let tracked: Array<(String, UInt64)> = [
            ("Accept-Encoding", 1u64 << 16),
            ("If-None-Match", 1u64 << 17),
            ("If-Modified-Since", 1u64 << 18),
            ("Range", 1u64 << 19),
            ("If-Range", 1u64 << 20)
        ]
        for ((name, bit) in tracked) {
            let h = HttpHeaders()
            h.add(name, "a")
            @Expect(h.headerMask, bit | HDR_MASK_CUSTOM)
            h.add(name, "b")
            h.set(name, "c")
            @Expect(h.headerMask, bit | HDR_MASK_CUSTOM)
            h.del(name)
            @Expect(h.headerMask, 0u64)
            h.del(name)
            @Expect(h.headerMask, 0u64)
            h.set(name, "d")
            @Expect(h.headerMask, bit | HDR_MASK_CUSTOM)
        }

        let all = HttpHeaders()
        all.set("Host", "h")
        all.set("X-Other", "o")
        var expected = HDR_MASK_HOST | HDR_MASK_CUSTOM
        @Expect(all.headerMask, expected)
        for ((name, bit) in tracked) {
            all.set(name, "v")
            expected |= bit
            @Expect(all.headerMask, expected)
        }
        for ((name, bit) in tracked) {
            all.del(name.toAsciiLower())
            expected &= !bit
            @Expect(all.headerMask, expected)
        }
        all.del("x-other")
        @Expect(all.headerMask, HDR_MASK_HOST)
        all.del("host")
        @Expect(all.headerMask, 0u64)
    }
}

// Error has no public constructor, so raise a real StackOverflowError.
private func exhaustStack(depth: AtomicInt64): Int64 {
    depth.fetchAdd(1)
    let deeper = exhaustStack(depth)
    return deeper + depth.fetchAdd(1)
}
