/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj to exercise package-internal operations.
package stdx.net.http

import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

@Test
func resetMixedHeaders() {
    let headers = HttpHeaders()
    for (name in headerNames) {
        headers.add(name, "a")
        headers.add(name, "b")
    }
    headers.add("X-Custom", "c")
    let snapshot = headers.clone()
    headers.reset()
    @Assert(headers.isEmpty())
    @Assert(headers.simpleRequest())
    @Assert(headers.simpleResponse())
    for (name in headerNames) {
        @Assert(headers.getFirst(name).isNone())
        @Assert(snapshot.get(name).size, 2)
    }
    @Assert(snapshot.getFirst("x-custom").getOrThrow(), "c")
    @Assert(headers.getFirst("x-custom").isNone())
    headers.add("DATE", "again")
    @Assert(headers.getFirst("date").getOrThrow(), "again")
}

@Test
func hopByHop() {
    for (name in HopByHopHeaders) {
        let headers = HttpHeaders()
        headers.add(name, "token")
        checkConnection(headers)
        @Assert(headers.connectionContains(name))
        headers.reset()
        headers.add("X-Custom", "1")
        checkConnection(headers)
        @Assert(headers.connectionContains("keep-alive"))
        headers.set("connection", "CLOSE")
        checkConnection(headers)
        @Assert(!headers.connectionContains("keep-alive"))
    }
}

@Test
func trailerFilterAndExclude() {
    let headers = HttpHeaders()
    headers.add("Date", "date")
    headers.add("Accept", "text/plain")
    headers.add("X-A", "one")
    headers.add("X-B", "two")
    checkTrailer(headers, HeaderValue("date, x-b"))
    @Assert(headers.getFirst("accept").isNone())
    @Assert(headers.getFirst("x-a").isNone())
    let b = StringBuilder()
    headers.writeTo(b, "DaTe")
    @Assert(b.toString(), "x-b: two\r\n\r\n")
    @Assert(headers.getFirst("date").isSome())
}

private class CapturingLogger <: Logger {
    var last: ?LogRecord = None
    var calls = 0
    var threshold = LogLevel.ALL

    public mut prop level: LogLevel {
        get() { threshold }
        set(v) { threshold = v }
    }
    public func withAttrs(attrs: Array<Attr>): Logger { this }
    public func isClosed(): Bool { false }
    public func close(): Unit {}
    public func log(record: LogRecord): Unit {
        last = record
        calls++
    }
}

@Test
func connectionLogRecords() {
    let logger = CapturingLogger()
    let id = UInt64.Max
    httpLogConn(logger, LogLevel.DEBUG, id, "first\r\n")
    let first = logger.last.getOrThrow()
    @Assert(first.message, "[thread#${Thread.currentThread.id}][conn#${id}] first\r\n")
    @Assert(first.attrs.isEmpty())
    first.attrs = [("key", "value")]
    httpLogConn(logger, LogLevel.TRACE, None, "second")
    let second = logger.last.getOrThrow()
    @Assert(second.attrs.isEmpty())
    @Assert(second.level, LogLevel.TRACE)
    @Assert(second.message, "[thread#${Thread.currentThread.id}] second")
    @Assert(first.attrs.size, 1)
    logger.level = LogLevel.OFF
    httpLogConn(logger, LogLevel.DEBUG, id, "disabled")
    @Assert(logger.calls, 2)
}
