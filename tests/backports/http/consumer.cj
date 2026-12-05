/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

import std.collection.ArrayList
import std.env.getStdOut
import std.fs.*
import std.io.*
import std.net.{SocketAddress, SocketException, StreamingSocket, TcpSocket}
import std.runtime.*
import std.sync.{AtomicBool, AtomicInt64, Mutex, SyncCounter}
import std.time.MonoTime
import stdx.crypto.keys.GeneralPrivateKey
import stdx.crypto.kit.*
import stdx.crypto.x509.X509Certificate
import stdx.encoding.url.URL
import stdx.log.{Attr, Logger, LogLevel, LogRecord}
import stdx.net.http.*
import stdx.net.tls.*
import stdx.net.tls.common.*

func say(line: String): Unit {
    let out = getStdOut()
    out.write((line + "\n").toArray())
    out.flush()
}

func check(ok: Bool, name: String): Unit {
    if (!ok) {
        throw Exception("ASSERT " + name)
    }
}

func readAll(stream: InputStream): Array<UInt8> {
    let out = ByteBuffer()
    let buf = Array<UInt8>(4096, repeat: 0)
    while (true) {
        let n = stream.read(buf)
        if (n <= 0) {
            break
        }
        out.write(buf[..n])
    }
    return readToEnd(out)
}

func body(response: HttpResponse): String {
    String.fromUtf8(readAll(response.body))
}

func readFile(path: String): String {
    let f = File(path, Read)
    try {
        return String.fromUtf8(readToEnd(f))
    } finally {
        f.close()
    }
}

class ThrowOnceDataLogger <: Logger {
    private var _level: LogLevel = LogLevel.DEBUG
    private let armed = AtomicBool(true)
    private let firedCount: AtomicInt64
    private var closed = false

    init(firedCount: AtomicInt64) {
        this.firedCount = firedCount
    }

    public mut prop level: LogLevel {
        get() { _level }
        set(v) { _level = v }
    }

    public func withAttrs(_: Array<Attr>): Logger {
        this
    }

    public func log(record: LogRecord): Unit {
        if (record.message.contains("[HttpServer2#writeFrames] write frame: Data Frame [Length: 4096 ")) {
            if (armed.compareAndSwap(true, false)) {
                firedCount.fetchAdd(1)
                throw Exception("injected logger failure after pooled 4096B DATA write")
            }
        }
    }

    public func close(): Unit {
        closed = true
    }

    public func isClosed(): Bool {
        closed
    }
}

class PauseOnPingWriteLogger <: Logger {
    private var _level: LogLevel = LogLevel.DEBUG
    private let armed = AtomicBool(true)
    private let pausedCount: AtomicInt64
    private let releaseGate: SyncCounter
    private var closed = false

    init(pausedCount: AtomicInt64, releaseGate: SyncCounter) {
        this.pausedCount = pausedCount
        this.releaseGate = releaseGate
    }

    public mut prop level: LogLevel {
        get() { _level }
        set(v) { _level = v }
    }

    public func withAttrs(_: Array<Attr>): Logger {
        this
    }

    public func log(record: LogRecord): Unit {
        if (record.message.contains("[HttpServer2#writeFrames] write frame: Ping Frame")) {
            if (armed.compareAndSwap(true, false)) {
                pausedCount.fetchAdd(1)
                releaseGate.waitUntilZero(timeout: 5 * Duration.second)
            }
        }
    }

    public func close(): Unit {
        closed = true
    }

    public func isClosed(): Bool {
        closed
    }
}

class ProbePoolInputStream <: InputStream {
    private var done = false

    public func read(buf: Array<Byte>): Int64 {
        if (done) {
            return 0
        }
        done = true
        let firstByte = if (buf.size > 0) { Int64(buf[0]) } else { -1 }
        let msg = "FIRST_BYTE=${firstByte}".toArray()
        msg.copyTo(buf, 0, 0, msg.size)
        return msg.size
    }
}

class ThrowOnClientSendLogger <: Logger {
    private var _level: LogLevel = LogLevel.DEBUG
    private let firedCount: AtomicInt64
    private let armed1 = AtomicBool(true)
    private let armed5 = AtomicBool(true)
    private var closed = false

    init(firedCount: AtomicInt64) {
        this.firedCount = firedCount
    }

    public mut prop level: LogLevel {
        get() { _level }
        set(v) { _level = v }
    }

    public func withAttrs(_: Array<Attr>): Logger {
        this
    }

    public func log(record: LogRecord): Unit {
        if (record.message.contains("[HttpClientEngine2#send] start new stream,id:1")) {
            if (armed1.compareAndSwap(true, false)) {
                firedCount.fetchAdd(1)
                throw Exception("injected client logger throw on stream 1")
            }
        } else if (record.message.contains("[HttpClientEngine2#send] start new stream,id:5")) {
            if (armed5.compareAndSwap(true, false)) {
                firedCount.fetchAdd(1)
                throw Exception("injected client logger throw on stream 5")
            }
        }
    }

    public func close(): Unit {
        closed = true
    }

    public func isClosed(): Bool {
        closed
    }
}

class ThrowOnStartAndPurgeLogger <: Logger {
    private var _level: LogLevel = LogLevel.DEBUG
    private let startFired: AtomicInt64
    private let purgeFired: AtomicInt64
    private let armedStart1 = AtomicBool(true)
    private let armedPurge1 = AtomicBool(true)
    private let armedStart5 = AtomicBool(true)
    private let armedPurge5 = AtomicBool(true)
    private var closed = false

    init(startFired: AtomicInt64, purgeFired: AtomicInt64) {
        this.startFired = startFired
        this.purgeFired = purgeFired
    }

    public mut prop level: LogLevel {
        get() { _level }
        set(v) { _level = v }
    }

    public func withAttrs(_: Array<Attr>): Logger {
        this
    }

    public func log(record: LogRecord): Unit {
        if (record.message.contains("[HttpClientEngine2#send] start new stream,id:1")) {
            if (armedStart1.compareAndSwap(true, false)) {
                startFired.fetchAdd(1)
                throw Exception("injected start throw on stream 1")
            }
        } else if (record.message.contains("[HttpClientEngine2#purgeStream] purge stream 1.")) {
            if (armedPurge1.compareAndSwap(true, false)) {
                purgeFired.fetchAdd(1)
                throw Exception("injected purge throw on stream 1")
            }
        } else if (record.message.contains("[HttpClientEngine2#send] start new stream,id:5")) {
            if (armedStart5.compareAndSwap(true, false)) {
                startFired.fetchAdd(1)
                throw Exception("injected start throw on stream 5")
            }
        } else if (record.message.contains("[HttpClientEngine2#purgeStream] purge stream 5.")) {
            if (armedPurge5.compareAndSwap(true, false)) {
                purgeFired.fetchAdd(1)
                throw Exception("injected purge throw on stream 5")
            }
        }
    }

    public func close(): Unit {
        closed = true
    }

    public func isClosed(): Bool {
        closed
    }
}

class SignalOnStream5QueuedLogger <: Logger {
    private var _level: LogLevel = LogLevel.DEBUG
    private let queuedFired: AtomicInt64
    private let armed = AtomicBool(true)
    private var closed = false

    init(queuedFired: AtomicInt64) {
        this.queuedFired = queuedFired
    }

    public mut prop level: LogLevel {
        get() { _level }
        set(v) { _level = v }
    }

    public func withAttrs(_: Array<Attr>): Logger {
        this
    }

    public func log(record: LogRecord): Unit {
        if (record.message.contains("[ClientStream#writeHeaders] finish write header of stream: 5")) {
            if (armed.compareAndSwap(true, false)) {
                queuedFired.fetchAdd(1)
                say("IDLE5_QUEUED")
            }
        }
    }

    public func close(): Unit {
        closed = true
    }

    public func isClosed(): Bool {
        closed
    }
}

class ThrowLevelOnGoawayPurgeLogger <: Logger {
    private var _level: LogLevel = LogLevel.DEBUG
    private let levelThrowFired: AtomicInt64
    private let armed = AtomicBool(false)
    private var closed = false

    init(levelThrowFired: AtomicInt64) {
        this.levelThrowFired = levelThrowFired
    }

    public mut prop level: LogLevel {
        get() {
            if (armed.compareAndSwap(true, false)) {
                levelThrowFired.fetchAdd(1)
                throw Exception("injected logger.level throw during GOAWAY purge")
            }
            _level
        }
        set(v) { _level = v }
    }

    public func withAttrs(_: Array<Attr>): Logger {
        this
    }

    public func log(record: LogRecord): Unit {
        if (record.message.contains("[HttpClientEngine2#onGoawayRead]")) {
            armed.store(true)
        }
    }

    public func close(): Unit {
        closed = true
    }

    public func isClosed(): Bool {
        closed
    }
}

class TwoStepBody <: InputStream {
    private var step = 0

    public func read(buf: Array<Byte>): Int64 {
        if (step == 0) {
            step = 1
            buf[0] = b'r'
            return 1
        }
        return 0
    }
}

class RepeatByteInputStream <: InputStream {
    private let byteVal: Byte
    private var remaining: Int64

    init(byteVal: Byte, totalBytes: Int64) {
        this.byteVal = byteVal
        this.remaining = totalBytes
    }

    public func read(buf: Array<Byte>): Int64 {
        if (remaining <= 0 || buf.size == 0) {
            return 0
        }
        let n = min(remaining, buf.size)
        for (i in 0..n) {
            buf[i] = byteVal
        }
        remaining -= n
        return n
    }
}

func serve(args: Array<String>): Unit {
    let builder = ServerBuilder().addr("127.0.0.1").port(0)
    let loggerFired = AtomicInt64(0)
    let loggerPaused = AtomicInt64(0)
    let releaseGate = SyncCounter(1)
    let released = AtomicBool(false)
    if (args[0] == "server-h2" || args[0] == "server-h2-timeout" || args[0] == "server-h2-throw-logger" ||
        args[0] == "server-h2-pause-pool") {
        let cert = X509Certificate.decodeFromPem(readFile(args[1]))
        let key = GeneralPrivateKey.decodeFromPem(readFile(args[2]))
        var cfg = TlsServerConfig(cert, key)
        cfg.supportedAlpnProtocols = ["h2"]
        builder.tlsConfig(cfg)
        if (args[0] == "server-h2-timeout") {
            builder.writeTimeout(1200 * Duration.millisecond)
        }
        if (args[0] == "server-h2-throw-logger") {
            builder.logger(ThrowOnceDataLogger(loggerFired))
        }
        if (args[0] == "server-h2-pause-pool") {
            builder.logger(PauseOnPingWriteLogger(loggerPaused, releaseGate))
        }
    }
    let server = builder.build()
    server.afterBind({ => say("READY ${server.port}") })
    server.distributor.register("/plain", { ctx => ctx.responseBuilder.body("ok") })
    server.distributor.register("/bulk", { ctx =>
        ctx.responseBuilder.body(Array<UInt8>(65535, repeat: b'a'))
    })
    server.distributor.register("/bulk-16m", { ctx =>
        ctx.responseBuilder.body(RepeatByteInputStream(b'b', 16 * 1024 * 1024))
    })
    server.distributor.register("/pool-4k-a", { ctx =>
        ctx.responseBuilder.body(Array<UInt8>(4096, repeat: b'A'))
    })
    server.distributor.register("/pool-4k-x", { ctx =>
        ctx.responseBuilder.body(Array<UInt8>(4096, repeat: b'X'))
    })
    server.distributor.register("/pool-4k-y", { ctx =>
        ctx.responseBuilder.body(Array<UInt8>(4096, repeat: b'Y'))
    })
    server.distributor.register("/pool-16k-q", { ctx =>
        ctx.responseBuilder.body(Array<UInt8>(16384, repeat: b'Q'))
    })
    server.distributor.register("/pool-16k-x", { ctx =>
        ctx.responseBuilder.body(Array<UInt8>(16384, repeat: b'X'))
    })
    server.distributor.register("/pool-16k-y", { ctx =>
        ctx.responseBuilder.body(Array<UInt8>(16384, repeat: b'Y'))
    })
    server.distributor.register("/probe-16k-pool", { ctx =>
        ctx.responseBuilder.body(ProbePoolInputStream())
    })
    server.distributor.register("/resp-trailers", { ctx =>
        ctx.responseBuilder
            .header("trailer", "x-declared")
            .body("resp")
            .trailer("x-declared", "kept")
            .trailer("x-undeclared", "dropped")
    })
    server.distributor.register("/trailers", { ctx =>
        let payload = String.fromUtf8(readAll(ctx.request.body))
        let mark = ctx.request.trailers.getFirst("x-check") ?? "missing"
        let filtered = ctx.request.trailers.getFirst("authorization") ?? "filtered"
        ctx.responseBuilder.body(payload + "|" + mark + "|" + filtered)
    })
    let running = spawn { server.serve() }
    try {
        while (true) {
            let cmd = readln()
            if (cmd == "mem") {
                gc(heavy: true)
                gc(heavy: true)
                say("MEM ${getAllocatedHeapSize()}")
            } else if (cmd == "fired") {
                say("FIRED ${loggerFired.load()}")
            } else if (cmd == "paused") {
                say("PAUSED ${loggerPaused.load()}")
            } else if (cmd == "release") {
                if (released.compareAndSwap(false, true)) {
                    releaseGate.dec()
                }
                say("RELEASED")
            } else if (cmd == "stop") {
                if (released.compareAndSwap(false, true)) {
                    releaseGate.dec()
                }
                break
            } else {
                throw Exception("ASSERT server-unknown-command: " + cmd)
            }
        }
    } finally {
        if (released.compareAndSwap(false, true)) {
            releaseGate.dec()
        }
        server.close()
        running.get(5 * Duration.second)
    }
}

func cookieCase(mode: String): Unit {
    let jar = CookieJar.createDefaultCookieJar(ArrayList<String>(), true)
    let v4 = URL.parse("http://127.0.0.1/")
    let v6 = URL.parse("http://[::1]/")
    let dns = URL.parse("http://sub.example.test/")
    match (mode) {
        case "cookie-ip-domain" =>
            jar.storeCookies(v4, ArrayList<Cookie>([Cookie("scoped4", "fixture", domain: "127.0.0.1")]))
            let resp4 = HttpResponseBuilder().header("set-cookie", "scoped4_hdr=fixture; Domain=127.0.0.1").build()
            jar.storeCookies(v4, CookieJar.parseSetCookieHeader(resp4))
            jar.storeCookies(v6, ArrayList<Cookie>([Cookie("scoped6", "fixture", domain: "example.test")]))
            check(jar.getCookies(v4).isEmpty(), mode + "-v4")
            check(jar.getCookies(v6).isEmpty(), mode + "-v6")
        case "cookie-domain-control" =>
            jar.storeCookies(v4, ArrayList<Cookie>([Cookie("host", "v4")]))
            jar.storeCookies(v6, ArrayList<Cookie>([Cookie("host", "v6")]))
            jar.storeCookies(dns, ArrayList<Cookie>([Cookie("dns", "scoped", domain: "example.test")]))
            check(CookieJar.toCookieString(jar.getCookies(v4)) == "host=v4", "cookie-host-ipv4")
            check(CookieJar.toCookieString(jar.getCookies(v6)) == "host=v6", "cookie-host-ipv6")
            check(CookieJar.toCookieString(jar.getCookies(dns)) == "dns=scoped", "cookie-dns-domain")
        case "cookie-max-age" =>
            for (age in [0, -7]) {
                jar.storeCookies(dns, ArrayList<Cookie>([Cookie("age", "old", maxAge: 600)]))
                check(CookieJar.toCookieString(jar.getCookies(dns)) == "age=old", "cookie-positive-age")
                let expired: Cookie
                try {
                    expired = Cookie("age", "new", maxAge: age)
                } catch (e: IllegalArgumentException) {
                    throw Exception("ASSERT cookie-max-age constructor: ${e.message}")
                }
                check(expired.maxAge == Some(age), "cookie-max-age-roundtrip")
                jar.storeCookies(dns, ArrayList<Cookie>([expired]))
                check(jar.getCookies(dns).isEmpty(), "cookie-max-age-expiry")
            }
            var invalidNameRejected = false
            try {
                let _ = Cookie("bad name", "v", maxAge: 0)
            } catch (_: IllegalArgumentException) {
                invalidNameRejected = true
            }
            check(invalidNameRejected, "cookie-invalid-name-control")
        case "cookie-expires-control" =>
            let resp = HttpResponseBuilder().header("set-cookie", "keep=yes; Expires=Wed, 01 Jan 2098 00:00:00 GMT")
                .header("set-cookie", "past=no; Expires=Wed, 01 Jan 1998 00:00:00 GMT")
                .header("set-cookie", "session=yes; Expires=not-a-date").build()
            jar.storeCookies(dns, CookieJar.parseSetCookieHeader(resp))
            let cookies = CookieJar.toCookieString(jar.getCookies(dns))
            check(cookies.contains("keep=yes") && cookies.contains("session=yes") && !cookies.contains("past=no"),
                "cookie-expires-control")
            let remove = HttpResponseBuilder().header("set-cookie", "keep=gone; Max-Age=0").build()
            jar.storeCookies(dns, CookieJar.parseSetCookieHeader(remove))
            check(CookieJar.toCookieString(jar.getCookies(dns)) == "session=yes", "cookie-parsed-zero")
        case _ => throw Exception("unknown cookie case " + mode)
    }
}

func wsCase(client: Client, mode: String, base: String): Unit {
    let (ws, _) = WebSocket.upgradeFromClient(client, URL.parse(base))
    try {
        match (mode) {
            case "ws-read-utf8" =>
                var rejected = false
                try {
                    ws.read()
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("invalid UTF-8 in Text")
                }
                check(rejected, mode)
            case "ws-read-utf8-truncated" =>
                let first = ws.read()
                check(first.frameType == TextWebFrame && !first.fin && first.payload == [0xe2], mode + "-first")
                var rejected = false
                try {
                    ws.read()
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("invalid UTF-8 in Text")
                }
                check(rejected, mode)
            case "ws-read-sequence" =>
                var rejected = false
                try {
                    ws.read()
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("without an initial data frame")
                }
                check(rejected, mode)
            case "ws-read-interleaved-data" =>
                let first = ws.read()
                check(first.frameType == TextWebFrame && !first.fin, mode + "-first")
                var rejected = false
                try {
                    ws.read()
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("previous fragmented message")
                }
                check(rejected, mode)
            case "ws-read-close-len1" =>
                var rejected = false
                try {
                    ws.read()
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("close frame payload length")
                }
                check(rejected, mode)
            case "ws-read-close-status" =>
                var rejected = false
                try {
                    ws.read()
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("invalid close status code")
                }
                check(rejected, mode)
            case "ws-read-close-utf8" =>
                var rejected = false
                try {
                    ws.read()
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("close frame reason contains invalid UTF-8")
                }
                check(rejected, mode)
            case "ws-read-control" =>
                let first = ws.read()
                let ping = ws.read()
                let last = ws.read()
                let binary = ws.read()
                let close = ws.read()
                check(first.frameType == TextWebFrame && !first.fin && first.payload == [0xe2], "ws-text-start")
                check(ping.frameType == PingWebFrame && ping.payload == [b'p'], "ws-interleaved-ping")
                check(last.frameType == ContinuationWebFrame && last.fin && last.payload == [0x82, 0xac],
                    "ws-text-continuation")
                check(binary.frameType == BinaryWebFrame && binary.payload == [0xff], "ws-binary-control")
                check(close.frameType == CloseWebFrame && close.payload == [0x03, 0xe8], "ws-valid-close")
            case "ws-write-utf8" =>
                var rejected = false
                try {
                    ws.write(TextWebFrame, [0xff])
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("Invalid UTF-8")
                }
                ws.write(BinaryWebFrame, [0xff])
                check(rejected, mode)
            case "ws-after-close" =>
                ws.write(TextWebFrame, "before".toArray())
                ws.writeCloseFrame()
                var rejected = false
                try {
                    ws.write(BinaryWebFrame, [b'x'])
                } catch (e: WebSocketException) {
                    rejected = e.message.contains("after Close")
                }
                check(rejected, mode)
            case "ws-after-close-concurrent" =>
                ws.write(TextWebFrame, "before".toArray())
                let started = SyncCounter(1)
                let rejectedAfterClose = AtomicBool(false)
                let payload = Array<UInt8>(1024, repeat: b'z')
                let writer = spawn {
                    started.dec()
                    for (_ in 0..200) {
                        try {
                            ws.write(BinaryWebFrame, payload, frameSize: 32)
                        } catch (e: WebSocketException) {
                            if (e.message.contains("after Close")) {
                                rejectedAfterClose.store(true)
                            }
                            break
                        }
                    }
                }
                started.waitUntilZero(timeout: 3 * Duration.second)
                sleep(2 * Duration.millisecond)
                ws.writeCloseFrame()
                writer.get(5 * Duration.second)
                var rejectedSync = false
                try {
                    ws.write(BinaryWebFrame, [b'y'])
                } catch (e: WebSocketException) {
                    rejectedSync = e.message.contains("after Close")
                }
                check(rejectedAfterClose.load() || rejectedSync, mode)
            case _ => throw Exception("unknown WebSocket case " + mode)
        }
    } finally {
        ws.closeConn()
    }
}

func h2Request(url: String): HttpRequestBuilder {
    HttpRequestBuilder().url(url).version(HTTP2_0).get()
}

func h2Limit(client: Client, base: String): Unit {
    // Warm up so peer SETTINGS_MAX_HEADER_LIST_SIZE=384 is applied before checks.
    check(body(client.send(h2Request(base + "/warmup").build())) == "ok", "h2-limit-warmup")
    // Both field blocks below fit separately (<= 384) even though combined > 384.
    check(body(client.send(h2Request(base + "/limits").post().body("x")
        .trailer("x-check", String.fromUtf8(Array<UInt8>(240, repeat: b't'))).build())) == "ok",
        "h2-limit-separate-blocks")
    let large = String.fromUtf8(Array<UInt8>(385, repeat: b'a'))
    var rejectedHead = false
    try {
        client.send(h2Request(base + "/head").header("x-fixture", large).build())
    } catch (e: HttpException) {
        rejectedHead = e.message.contains("SETTINGS_MAX_HEADER_LIST_SIZE")
    }
    var rejectedTrailer = false
    try {
        client.send(h2Request(base + "/tail").post().body("t").trailer("x-check", large).build())
    } catch (e: HttpException) {
        rejectedTrailer = e.message.contains("SETTINGS_MAX_HEADER_LIST_SIZE")
    }
    check(body(client.send(h2Request(base + "/control").build())) == "ok", "h2-limit-next-stream")
    check(rejectedHead && rejectedTrailer, "h2-peer-header-limit")
}

func h2LimitConcurrent(client: Client, base: String): Unit {
    // Warm up so peer SETTINGS_MAX_HEADER_LIST_SIZE=8388608 is applied before waves.
    check(body(client.send(h2Request(base + "/warmup").build())) == "ok", "h2-conc-warmup")
    // Build a valid ~3.4 MB request (< 8 MiB limit) whose url.query decode and header-map
    // iteration in ClientStream.writeHeaders run strictly AFTER streamId allocation and BEFORE
    // enqueueing FieldsFrame, keeping the low-ID stream busy for tens of milliseconds so the
    // mid-ID normal stream deterministically enters cacheMap and the high-ID oversized stream
    // processes high-priority RstStreamFrame(Cancel) while the mid-ID stream is still cached.
    let qBuilder = StringBuilder()
    for (_ in 0..1000000) {
        qBuilder.append("%41")
    }
    let slowUrl = base + "/slow?q=" + qBuilder.toString()
    let slowHeaders = HttpHeaders()
    for (i in 0..15000) {
        slowHeaders.add("x-pad-${i}", "v")
    }
    let large = String.fromUtf8(Array<UInt8>(8500000, repeat: b'a'))
    let delays = [1, 2, 4, 8, 12, 18, 25, 35]
    for (wave in 0..delays.size) {
        let slowReq = h2Request(slowUrl).addHeaders(slowHeaders).build()
        let midReq = h2Request(base + "/mid-${wave}").build()
        let badReq = h2Request(base + "/bad-${wave}").header("x-fixture", large).build()
        let afterReq = h2Request(base + "/after-${wave}").build()

        let slowStarted = SyncCounter(1)
        let fSlow = spawn {
            slowStarted.dec()
            body(client.send(slowReq))
        }
        slowStarted.waitUntilZero(timeout: 3 * Duration.second)
        sleep(delays[wave] * Duration.millisecond)

        let midStarted = SyncCounter(1)
        let fMid = spawn {
            midStarted.dec()
            body(client.send(midReq))
        }
        midStarted.waitUntilZero(timeout: 3 * Duration.second)
        sleep(2 * Duration.millisecond)

        var rejected = false
        try {
            client.send(badReq)
        } catch (e: HttpException) {
            rejected = e.message.contains("SETTINGS_MAX_HEADER_LIST_SIZE")
        }
        check(rejected, "h2-conc-bad-rejected-${wave}")

        let fAfter = spawn {
            body(client.send(afterReq))
        }
        check(fSlow.get(6 * Duration.second) == "ok", "h2-conc-slow-${wave}")
        check(fMid.get(6 * Duration.second) == "ok", "h2-conc-mid-${wave}")
        check(fAfter.get(6 * Duration.second) == "ok", "h2-conc-after-${wave}")
    }
}

func h2PeerRstCursor(client: Client, base: String): Unit {
    // Drain the initial 65535-byte H2 connection send window so engine.remoteWindow == 0
    // while per-stream remoteWindow == 131072.
    let drainBody = Array<UInt8>(65535, repeat: b'd')
    check(body(client.send(h2Request(base + "/drain").post().body(drainBody).build())) == "ok",
        "h2-peer-rst-drain")

    // Slow GET holds a lower streamId in writeHeaders while a multi-frame POST
    // (HEADERS + 2x16KiB DATA) and follow-up GET streams enter cacheMap.
    let qBuilder = StringBuilder()
    for (_ in 0..1000000) {
        qBuilder.append("%41")
    }
    let slowUrl = base + "/slow?q=" + qBuilder.toString()
    let slowHeaders = HttpHeaders()
    for (i in 0..15000) {
        slowHeaders.add("x-pad-${i}", "v")
    }
    let postBody = Array<UInt8>(32768, repeat: b'p')
    let delays = [5, 12, 22]
    for (wave in 0..delays.size) {
        if (wave > 0) {
            check(body(client.send(h2Request(base + "/drain-wave-${wave}").post()
                .body(Array<UInt8>(32768, repeat: b'd')).build())) == "ok",
                "h2-peer-rst-redrain-${wave}")
        }
        let slowReq = h2Request(slowUrl).addHeaders(slowHeaders).build()
        let rstReq = h2Request(base + "/reset-me-${wave}").post().body(postBody).build()
        let after1Req = h2Request(base + "/after1-${wave}").build()
        let after2Req = h2Request(base + "/after2-${wave}").build()

        let slowStarted = SyncCounter(1)
        let fSlow = spawn {
            slowStarted.dec()
            body(client.send(slowReq))
        }
        slowStarted.waitUntilZero(timeout: 3 * Duration.second)
        sleep(delays[wave] * Duration.millisecond)

        let rstStarted = SyncCounter(1)
        let fRst = spawn {
            rstStarted.dec()
            var gotReset = false
            try {
                let _ = body(client.send(rstReq))
            } catch (_: HttpException) {
                gotReset = true
            }
            gotReset
        }
        rstStarted.waitUntilZero(timeout: 3 * Duration.second)
        sleep(5 * Duration.millisecond)

        let fAfter1 = spawn { body(client.send(after1Req)) }
        let fAfter2 = spawn { body(client.send(after2Req)) }

        check(fSlow.get(6 * Duration.second) == "ok", "h2-peer-rst-slow-${wave}")
        check(fRst.get(6 * Duration.second), "h2-peer-rst-reset-${wave}")
        check(fAfter1.get(6 * Duration.second) == "ok", "h2-peer-rst-after1-${wave}")
        check(fAfter2.get(6 * Duration.second) == "ok", "h2-peer-rst-after2-${wave}")
    }
}

func h2ClientLocalCancelZeroWindow(client: Client, base: String): Unit {
    // Drain connection remoteWindow to 0 (server never sends any connection WINDOW_UPDATE).
    let drainBody = Array<UInt8>(65535, repeat: b'd')
    check(body(client.send(h2Request(base + "/drain").post().body(drainBody).build())) == "drained",
        "h2-local-cancel-drain")

    // Stream A: POST with 16384B body (fits in per-stream window 131072, blocks in waitWindow
    // because connection remoteWindow == 0) and short local readTimeout=250ms.
    let blockedBody = Array<UInt8>(16384, repeat: b'b')
    let reqA = h2Request(base + "/blocked-cancel").post().body(blockedBody)
        .readTimeout(250 * Duration.millisecond).build()
    let fA = spawn {
        var timedOut = false
        try {
            let _ = body(client.send(reqA))
        } catch (_: HttpTimeoutException) {
            timedOut = true
        }
        timedOut
    }
    // Allow write thread to send HEADERS(3) and park in waitWindow on DATA(3).
    sleep(80 * Duration.millisecond)

    // Stream B: HEADERS-only GET queued behind Stream A while connection window stays 0.
    let fB = spawn {
        body(client.send(h2Request(base + "/after-cancel").build()))
    }

    check(fA.get(3 * Duration.second), "h2-local-cancel-stream-a-timeout")
    check(fB.get(3 * Duration.second) == "after-cancel-ok", "h2-local-cancel-stream-b-unblocked")
}

func h2ClientResponseCloseZeroWindow(client: Client, base: String): Unit {
    // Drain connection remoteWindow to 0 (server never sends any connection WINDOW_UPDATE).
    let drainBody = Array<UInt8>(65535, repeat: b'd')
    check(body(client.send(h2Request(base + "/drain").post().body(drainBody).build())) == "drained",
        "h2-resp-close-drain")

    // Stream 3: POST 16384B body (fits in per-stream window 131072, parks in waitWindow on
    // connection window == 0) with long readTimeout=10s so readTimer cannot rescue Stream 5.
    // Server replies immediately with response HEADERS (no END_STREAM), returning resp3 while
    // DATA(3) is still parked in waitWindow.
    let req3 = h2Request(base + "/early-resp-close").post().body(Array<UInt8>(16384, repeat: b'r'))
        .readTimeout(10 * Duration.second).build()
    let resp3 = client.send(req3)
    check(resp3.status == 200, "h2-resp-close-s3-status")

    // Stream 5: HEADERS-only GET queued behind Stream 3's parked DATA(3) while window stays 0.
    let req5 = h2Request(base + "/after-resp-close").readTimeout(1500 * Duration.millisecond).build()
    let f5 = spawn {
        body(client.send(req5))
    }
    sleep(60 * Duration.millisecond)

    // Public HttpResponse.close() must cancel Stream 3, wake waitWindow, emit RST_STREAM(3),
    // abandon DATA(3), and immediately unblock Stream 5 on the same connection.
    resp3.close()
    check(f5.get(3 * Duration.second) == "after-resp-close-ok", "h2-resp-close-s5-unblocked")
}

func h2ClientEarlyEmptyResponseCloseZeroWindow(client: Client, base: String): Unit {
    // Drain connection remoteWindow to 0 (server never sends any connection WINDOW_UPDATE).
    let drainBody = Array<UInt8>(65535, repeat: b'd')
    check(body(client.send(h2Request(base + "/drain").post().body(drainBody).build())) == "drained",
        "h2-early-empty-close-drain")

    // Stream 3: POST 16384B body parks on zero connection window while server immediately
    // returns 200 OK response HEADERS with END_STREAM (empty body, HalfClosedRemote).
    let req3 = h2Request(base + "/early-empty-close").post().body(Array<UInt8>(16384, repeat: b'e'))
        .readTimeout(10 * Duration.second).build()
    let resp3 = client.send(req3)
    check(resp3.status == 200, "h2-early-empty-close-s3-status")
    check((resp3.bodySize ?? -1) == 0, "h2-early-empty-close-s3-size-zero")
    check(resp3.body.read(Array<UInt8>(16, repeat: 0)) == 0, "h2-early-empty-close-s3-read-zero")

    // Stream 5: HEADERS-only GET queued behind Stream 3's parked DATA(3) while window stays 0.
    let req5 = h2Request(base + "/after-early-empty-close").readTimeout(1500 * Duration.millisecond).build()
    let f5 = spawn {
        body(client.send(req5))
    }
    sleep(60 * Duration.millisecond)

    // Public HttpResponse.close() on the early empty response must cancel Stream 3,
    // wake waitWindow, emit RST_STREAM(3), abandon DATA(3), and unblock Stream 5.
    resp3.close()
    check(f5.get(3 * Duration.second) == "after-early-empty-close-ok", "h2-early-empty-close-s5-unblocked")
}

func h2WsCloseFrameBeforeRst(client: Client, base: String): Unit {
    // Drain connection remoteWindow to 0 so the WebSocket Close DATA frames stay queued
    // behind flow control while ws.closeConn() runs immediately after ws.writeCloseFrame().
    let drainBody = Array<UInt8>(65535, repeat: b'd')
    check(body(client.send(h2Request(base + "/drain").post().body(drainBody).build())) == "drained",
        "h2-ws-close-drain")

    let wssUrl = "wss" + base[5..] + "/ws"
    let (ws, _) = WebSocket.upgradeFromClient(client, URL.parse(wssUrl), version: HTTP2_0)
    ws.writeCloseFrame(status: 1000, reason: "bye")
    ws.closeConn()
    say("WS_CLOSE_CALLED")
    check(readln() == "done", "h2-ws-close-barrier")
}

func h2PushCancel(client: Client, base: String): Unit {
    let parent = client.send(h2Request(base + "/parent").build())
    check(body(parent) == "parent", "h2-push-parent-body")
    let promised = parent.getPush().getOrThrow()
    check(promised.size == 1 && promised[0].status == 200, "h2-push-promise-delivered")
    promised[0].close()
    promised[0].close()
    check(body(client.send(h2Request(base + "/after-push").build())) == "next", "h2-push-next-stream")
}

func h2ConnectClose(client: Client, base: String): Unit {
    let drain = Array<UInt8>(65529, repeat: b'd')
    check(body(client.send(h2Request(base + "/connect-drain").post().body(drain).build())) == "drained",
        "h2-connect-drain")
    let (resp, socket) = client.connect(base, version: HTTP2_0)
    check(resp.status == 200 && socket.isSome(), "h2-connect-socket-transferred")
    let tunnel = socket.getOrThrow()
    resp.close()
    check(!tunnel.isClosed(), "h2-connect-response-close-keeps-tunnel")
    tunnel.write("before".toArray())
    let echoed = Array<UInt8>(1, repeat: 0)
    check(tunnel.read(echoed) == 1 && echoed[0] == b'y', "h2-connect-wire-control")

    // The preceding write used the last available connection credit. Closing
    // the ordinary CONNECT socket must cancel this queued DATA immediately.
    tunnel.write("blocked".toArray())
    tunnel.close()
    tunnel.close()
    check(body(client.send(h2Request(base + "/after-connect").build())) == "next", "h2-connect-next-stream")
}

class PauseInitialFieldsLogger <: Logger {
    let encodingReached = SyncCounter(1)
    let releaseWriter = SyncCounter(1)
    let shutdownReached = SyncCounter(1)
    let releaseShutdown = SyncCounter(1)
    private let blockShutdown: Bool
    private let once = AtomicBool(true)
    private let shutdownOnce = AtomicBool(true)
    private var current = LogLevel.TRACE

    init(blockShutdown: Bool) {
        this.blockShutdown = blockShutdown
    }

    public mut prop level: LogLevel {
        get() { current }
        set(v) { current = v }
    }

    public func withAttrs(_: Array<Attr>): Logger { this }
    public func isClosed(): Bool { false }
    public func close(): Unit {}

    public func log(record: LogRecord): Unit {
        if (record.message.contains("Encoder#encode] header:(x-r7-hold: held)") &&
            once.compareAndSwap(true, false)) {
            say("INITIAL_ENCODING_PAUSED")
            encodingReached.dec()
            releaseWriter.waitUntilZero(timeout: 8 * Duration.second)
        } else if (blockShutdown && record.message.contains("[HttpClientEngine2#shutdown]") &&
            shutdownOnce.compareAndSwap(true, false)) {
            shutdownReached.dec()
            releaseShutdown.waitUntilZero(timeout: 8 * Duration.second)
        }
    }
}

// The connector hands the HTTP client an already negotiated TLS connection.
// Pause its synchronous write entry after admission, before its real write.
class PauseWriteTls <: TlsConnection {
    private let armed = AtomicBool(true)
    PauseWriteTls(let delegate: TlsConnection, let release: SyncCounter) {}

    public prop localAddress: SocketAddress { get() { delegate.localAddress } }
    public prop remoteAddress: SocketAddress { get() { delegate.remoteAddress } }
    public mut prop readTimeout: ?Duration {
        get() { delegate.readTimeout }
        set(v) { delegate.readTimeout = v }
    }
    public mut prop writeTimeout: ?Duration {
        get() { delegate.writeTimeout }
        set(v) { delegate.writeTimeout = v }
    }
    public prop handshakeResult: ?TlsHandshakeResult { get() { delegate.handshakeResult } }
    public func handshake(timeout!: ?Duration): TlsHandshakeResult {
        delegate.handshake(timeout: timeout)
    }
    public func read(data: Array<Byte>): Int64 { delegate.read(data) }
    public func write(data: Array<Byte>): Unit {
        if (data.size >= 9 && data[3] == 1 && data[5..9] == [0, 0, 0, 3] &&
            armed.compareAndSwap(true, false)) {
            say("INITIAL_TRANSPORT_PAUSED")
            release.waitUntilZero(timeout: 8 * Duration.second)
        }
        delegate.write(data)
    }
    public func isClosed(): Bool { delegate.isClosed() }
    public func close(): Unit { delegate.close() }
    public func toString(): String { delegate.toString() }
}

// Hold the already-open request's trailer until the competing HEADERS is
// encoding. The peer must see the trailer as a literal if that block is refused.
class GatedTrailerBody <: InputStream {
    let entered = SyncCounter(1)
    let release = SyncCounter(1)

    public func read(_: Array<Byte>): Int64 {
        entered.dec()
        release.waitUntilZero(timeout: 7 * Duration.second)
        0
    }
}

class HeldEnd {
    let entered = SyncCounter(1)
    let earlyClose = AtomicBool(false)
    let written = AtomicBool(false)
}

class PoolLifecycleTls <: TlsConnection {
    private let called = AtomicBool(false)
    PoolLifecycleTls(let delegate: TlsConnection, let closed: SyncCounter, let fail: Bool,
        let held!: ?HeldEnd = None) {}

    public prop localAddress: SocketAddress { get() { delegate.localAddress } }
    public prop remoteAddress: SocketAddress { get() { delegate.remoteAddress } }
    public mut prop readTimeout: ?Duration {
        get() { delegate.readTimeout }
        set(v) { delegate.readTimeout = v }
    }
    public mut prop writeTimeout: ?Duration {
        get() { delegate.writeTimeout }
        set(v) { delegate.writeTimeout = v }
    }
    public prop handshakeResult: ?TlsHandshakeResult { get() { delegate.handshakeResult } }
    public func handshake(timeout!: ?Duration): TlsHandshakeResult { delegate.handshake(timeout: timeout) }
    public func read(bytes: Array<Byte>): Int64 { delegate.read(bytes) }
    public func write(bytes: Array<Byte>): Unit {
        if (let Some(gate) <- held && bytes.size >= 9 && bytes[3] == 1 && (bytes[4] & 1) == 1 &&
            bytes[5..9] == [0, 0, 0, 1]) {
            gate.entered.dec()
            // Hold the actual flush past the engine's one-second close grace period.
            closed.waitUntilZero(timeout: 3 * Duration.second)
            if (closed.count == 0) {
                gate.earlyClose.store(true)
                return
            }
            delegate.write(bytes)
            gate.written.store(true)
        } else {
            delegate.write(bytes)
        }
    }
    public func isClosed(): Bool { delegate.isClosed() }
    public func toString(): String { delegate.toString() }
    public func close(): Unit {
        delegate.close()
        if (!called.swap(true)) {
            closed.dec()
            if (fail) { throw HttpException("fixture close failure") }
        }
    }
}

class PoolLifecycleOwner {
    var client: ?Client = None
}

// Independent, single-response connections. Leaving a body unread keeps its
// connection in use; consuming it returns that connection to the idle list.
class BatchCloseSocket <: StreamingSocket {
    BatchCloseSocket(let addr: SocketAddress, let closeOrder: AtomicInt64, let first: Exception) {}
    let calls = AtomicInt64(0)
    private let reply = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx".toArray()
    private var offset = 0

    public prop localAddress: SocketAddress { get() { addr } }
    public prop remoteAddress: SocketAddress { get() { addr } }
    public mut prop readTimeout: ?Duration { get() { None } set(_) {} }
    public mut prop writeTimeout: ?Duration { get() { None } set(_) {} }
    public func isClosed(): Bool { calls.load() != 0 }
    public func toString(): String { "BatchCloseSocket" }
    public func read(buf: Array<Byte>): Int64 {
        let n = min(buf.size, reply.size - offset)
        reply.copyTo(buf, offset, 0, n)
        offset += n
        n
    }
    public func write(_: Array<Byte>): Unit {}
    public func close(): Unit {
        calls.fetchAdd(1)
        match (closeOrder.fetchAdd(1)) {
            case 0 => throw first
            case 1 => throw Exception("later close failure")
            case _ => ()
        }
    }
}

func h1BatchClose(): Unit {
    let sockets = ArrayList<BatchCloseSocket>()
    let order = AtomicInt64(0)
    let first = HttpException("first close failure")
    let client = ClientBuilder().noProxy().poolSize(3).connector({ addr: SocketAddress =>
        let socket = BatchCloseSocket(addr, order, first)
        sockets.add(socket)
        socket
    }).build()
    for (port in [8001, 8002]) {
        let req = HttpRequestBuilder().version(Protocol.HTTP1_1).url("http://127.0.0.1:${port}/").get().build()
        let a = client.send(req)
        let b = client.send(req)
        let c = client.send(req)
        check(c.status == 200 && body(a) == "x" && body(b) == "x", "two-idle-one-in-use")
    }
    check(sockets.size == 6 && order.load() == 0, "six-open-before-close")
    let original = try { client.close(); false } catch (e: Exception) { refEq(e, first) }
    check(original, "batch-close-propagates-first-error")
    client.close()
    for (socket in sockets) {
        check(socket.calls.load() == 1, "batch-close-reaches-every-socket-once")
    }
}

class PoolLifecycleTcp <: StreamingSocket {
    PoolLifecycleTcp(let delegate: TcpSocket, let closed: SyncCounter, let fail: Bool) {}

    public prop localAddress: SocketAddress { get() { delegate.localAddress } }
    public prop remoteAddress: SocketAddress { get() { delegate.remoteAddress } }
    public mut prop readTimeout: ?Duration {
        get() { delegate.readTimeout }
        set(v) { delegate.readTimeout = v }
    }
    public mut prop writeTimeout: ?Duration {
        get() { delegate.writeTimeout }
        set(v) { delegate.writeTimeout = v }
    }
    public func read(bytes: Array<Byte>): Int64 { delegate.read(bytes) }
    public func write(bytes: Array<Byte>): Unit { delegate.write(bytes) }
    public func isClosed(): Bool { delegate.isClosed() }
    public func toString(): String { delegate.toString() }
    public func close(): Unit {
        delegate.close()
        closed.dec()
        if (fail) { throw HttpException("fixture H1 close failure") }
    }
}

func h2PoolShutdownBoundaries(base: String, certPath: String, scenario: String, plain: String): Unit {
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2", "http/1.1"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let connectorCfg = cfg
    let attempts = AtomicInt64(0)
    let first = SyncCounter(1)
    let second = SyncCounter(1)
    let held = HeldEnd()
    let owner = PoolLifecycleOwner()
    let client = ClientBuilder().noProxy().tlsConfig(cfg)
        .readTimeout(8 * Duration.second).writeTimeout(8 * Duration.second)
        .connector({ addr: SocketAddress =>
            let i = attempts.fetchAdd(1)
            if (scenario == "reentrant" && i == 0) {
                check(body(owner.client.getOrThrow().send(h2Request(base + "/inner").build())) == "inner",
                    "h2-pool-reentrant-inner-response")
            }
            let tcp = TcpSocket(addr)
            tcp.connect()
            if (scenario == "alpn") {
                if (i == 0) { owner.client.getOrThrow().close() }
                return tcp
            }
            if ((scenario == "mixed" && i == 0) || scenario == "direct-h1") {
                if (scenario == "direct-h1") { owner.client.getOrThrow().close() }
                return PoolLifecycleTcp(tcp, first, scenario == "mixed")
            }
            let tls = TlsSocket.client(tcp, clientConfig: connectorCfg)
            tls.handshake()
            PoolLifecycleTls(tls, if (i == 0) { first } else { second }, false,
                held: if (scenario == "write") { Some(held) } else { None })
        }).build()
    owner.client = Some(client)
    try {
        if (scenario == "write") {
            let input = GatedTrailerBody()
            let response = spawn {
                body(client.send(h2Request(base + "/held").post().body(input).trailer("x-final", "yes").build()))
            }
            check(readln() == "release", "h2-pool-final-response-barrier")
            input.release.dec()
            held.entered.waitUntilZero(timeout: 5 * Duration.second)
            check(held.entered.count == 0 && response.get(5 * Duration.second) == "kept",
                "h2-pool-final-write-started")
            first.waitUntilZero(timeout: 7 * Duration.second)
            check(first.count == 0 && held.written.load() && !held.earlyClose.load(),
                "h2-retire-final-write-before-close")
        } else if (scenario == "alpn" || scenario == "direct-h1") {
            var rejected = false
            try {
                if (scenario == "alpn") {
                    // Auto protocol selection allows fallback after negotiation.
                    client.send(HttpRequestBuilder().url(base + "/late").get().build())
                } else {
                    client.send(HttpRequestBuilder().version(Protocol.HTTP1_1).url(plain + "/late").get().build())
                }
            } catch (e: HttpException) {
                rejected = if (scenario == "alpn") { e.message == "Client is already closed." } else { true }
            }
            if (scenario == "alpn") {
                check(rejected && attempts.load() == 1, "h2-alpn-close-stops-fallback")
            } else {
                check(rejected && attempts.load() == 1 && first.count == 0, "h1-connector-close-stops-publish")
            }
        } else if (scenario == "reentrant") {
            check(body(client.send(h2Request(base + "/outer").build())) == "outer" && attempts.load() == 2,
                "h2-pool-reentrant-outer-response")
            client.close()
            second.waitUntilZero(timeout: 4 * Duration.second)
            check(first.count == 0 && second.count == 0, "h2-reentrant-replaced-owned")
        } else {
            let http1 = client.send(HttpRequestBuilder().version(Protocol.HTTP1_1).url(plain + "/idle").get().build())
            check(http1.status == 200 && body(http1) == "" && first.count == 1, "h1-pool-idle-kept")
            check(body(client.send(h2Request(base + "/mixed").build())) == "mixed", "h2-pool-mixed-response")
            var firstFailure = false
            try { client.close() } catch (e: HttpException) { firstFailure = e.message == "fixture H1 close failure" }
            check(firstFailure && first.count == 0, "h1-pool-close-fault-injected")
            check(second.count == 0, "h2-mixed-close-reaches-h2")
        }
    } finally {
        client.close()
    }
}

class RefusedWriteTls <: TlsConnection {
    private let armed = AtomicBool(true)
    private let closeOnce = AtomicBool(false)
    RefusedWriteTls(let delegate: TlsConnection, let closed: SyncCounter,
        let unblocked: SyncCounter, let unblockedByClose: AtomicBool) {}

    public prop localAddress: SocketAddress { get() { delegate.localAddress } }
    public prop remoteAddress: SocketAddress { get() { delegate.remoteAddress } }
    public mut prop readTimeout: ?Duration {
        get() { delegate.readTimeout }
        set(v) { delegate.readTimeout = v }
    }
    public mut prop writeTimeout: ?Duration {
        get() { delegate.writeTimeout }
        set(v) { delegate.writeTimeout = v }
    }
    public prop handshakeResult: ?TlsHandshakeResult { get() { delegate.handshakeResult } }
    public func handshake(timeout!: ?Duration): TlsHandshakeResult { delegate.handshake(timeout: timeout) }
    public func read(bytes: Array<Byte>): Int64 { delegate.read(bytes) }
    public func write(bytes: Array<Byte>): Unit {
        if (bytes.size >= 9 && bytes[3] == 0 && bytes[5..9] == [0, 0, 0, 1] &&
            armed.compareAndSwap(true, false)) {
            say("REFUSED_DATA_WRITE_ENTERED")
            closed.waitUntilZero(timeout: 3 * Duration.second)
            let byClose = closed.count == 0
            unblockedByClose.store(byClose)
            unblocked.dec()
            if (byClose) {
                throw SocketException("fixture transport closed")
            }
            throw SocketException("fixture write unblock timeout")
        }
        delegate.write(bytes)
    }
    public func isClosed(): Bool { delegate.isClosed() }
    public func toString(): String { delegate.toString() }
    public func close(): Unit {
        if (!closeOnce.swap(true)) {
            closed.dec()
        }
        delegate.close()
    }
}

class InitLockOrderLogger <: Logger {
    let logLock = Mutex()
    let initEntered = SyncCounter(1)
    let closerLocked = SyncCounter(1)
    let closeLogs = AtomicInt64(0)
    private let once = AtomicBool(true)
    private var current = LogLevel.DEBUG

    public mut prop level: LogLevel {
        get() { current }
        set(v) { current = v }
    }

    public func withAttrs(_: Array<Attr>): Logger { this }
    public func isClosed(): Bool { false }
    public func close(): Unit {}

    public func log(record: LogRecord): Unit {
        if (record.message.contains("[HttpClient2#init]") && once.compareAndSwap(true, false)) {
            initEntered.dec()
            closerLocked.waitUntilZero(timeout: 4 * Duration.second)
            synchronized(logLock) {}
            return
        }
        synchronized(logLock) {
            if (record.message.contains("[HttpClient2#close]")) {
                closeLogs.fetchAdd(1)
            }
        }
    }
}

class InitReentrantLogger <: Logger {
    let innerOk = AtomicBool(false)
    let closeLogs = AtomicInt64(0)
    private let once = AtomicBool(true)
    private var current = LogLevel.DEBUG

    InitReentrantLogger(let owner: PoolLifecycleOwner, let base: String) {}

    public mut prop level: LogLevel {
        get() { current }
        set(v) { current = v }
    }

    public func withAttrs(_: Array<Attr>): Logger { this }
    public func isClosed(): Bool { false }
    public func close(): Unit {}

    public func log(record: LogRecord): Unit {
        if (record.message.contains("[HttpClient2#init]") && once.compareAndSwap(true, false)) {
            let resp = owner.client.getOrThrow().send(h2Request(base + "/inner").build())
            innerOk.store(body(resp) == "inner")
        } else if (record.message.contains("[HttpClient2#close]")) {
            closeLogs.fetchAdd(1)
        }
    }
}

func h2GoawayRefusedWriteAndH2Init(base: String, certPath: String, scenario: String): Unit {
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let connectorCfg = cfg
    let attempts = AtomicInt64(0)
    if (scenario == "refused-write") {
        let firstClosed = SyncCounter(1)
        let unblocked = SyncCounter(1)
        let unblockedByClose = AtomicBool(false)
        let client = ClientBuilder().noProxy().tlsConfig(cfg)
            .readTimeout(8 * Duration.second).writeTimeout(8 * Duration.second)
            .connector({ addr: SocketAddress =>
                let i = attempts.fetchAdd(1)
                let tcp = TcpSocket(addr)
                tcp.connect()
                let tls = TlsSocket.client(tcp, clientConfig: connectorCfg)
                tls.handshake()
                if (i == 0) {
                    return RefusedWriteTls(tls, firstClosed, unblocked, unblockedByClose)
                }
                tls
            }).build()
        try {
            var refused = false
            var timedOut = false
            try {
                let _ = body(client.send(h2Request(base + "/refused-data").post().body("payload").build()))
            } catch (_: HttpTimeoutException) {
                timedOut = true
            } catch (_: HttpException) {
                refused = true
            }
            firstClosed.waitUntilZero(timeout: 900 * Duration.millisecond)
            let closedFast = firstClosed.count == 0
            if (closedFast) {
                unblocked.waitUntilZero(timeout: 900 * Duration.millisecond)
            }
            check(refused && !timedOut && closedFast && unblocked.count == 0 && unblockedByClose.load(),
                "h2-goaway-refused-write-triggers-shutdown")
            check(body(client.send(h2Request(base + "/fresh").build())) == "fresh" && attempts.load() == 2,
                "h2-goaway-refused-write-fresh-conn")
        } finally {
            client.close()
        }
    } else if (scenario == "init-close-no-deadlock") {
        let logger = InitLockOrderLogger()
        let client = ClientBuilder().noProxy().tlsConfig(cfg).logger(logger)
            .readTimeout(5 * Duration.second).writeTimeout(5 * Duration.second)
            .connector({ addr: SocketAddress =>
                attempts.fetchAdd(1)
                let tcp = TcpSocket(addr)
                tcp.connect()
                tcp
            }).build()
        try {
            let closeFuture = spawn {
                logger.initEntered.waitUntilZero(timeout: 4 * Duration.second)
                synchronized(logger.logLock) {
                    logger.closerLocked.dec()
                    client.close()
                }
            }
            let sendFuture = spawn {
                try {
                    let _ = client.send(h2Request(base + "/init-close").build())
                    false
                } catch (e: HttpException) {
                    e.message == "Client is already closed."
                }
            }
            var closeDone = false
            var sendDone = false
            var closedErr = false
            try {
                closeFuture.get(2 * Duration.second)
                closeDone = true
            } catch (_: TimeoutException) {}
            try {
                closedErr = sendFuture.get(2 * Duration.second)
                sendDone = true
            } catch (_: TimeoutException) {}
            check(closeDone && sendDone && closedErr && attempts.load() == 0 && logger.closeLogs.load() == 1,
                "h2-init-close-no-deadlock")
        } finally {
            client.close()
        }
    } else {
        let owner = PoolLifecycleOwner()
        let logger = InitReentrantLogger(owner, base)
        let closed = [SyncCounter(1), SyncCounter(1)]
        let client = ClientBuilder().noProxy().tlsConfig(cfg).logger(logger)
            .readTimeout(5 * Duration.second).writeTimeout(5 * Duration.second)
            .connector({ addr: SocketAddress =>
                let i = attempts.fetchAdd(1)
                let tcp = TcpSocket(addr)
                tcp.connect()
                let tls = TlsSocket.client(tcp, clientConfig: connectorCfg)
                tls.handshake()
                PoolLifecycleTls(tls, closed[if (i < 2) { i } else { 1 }], false)
            }).build()
        owner.client = Some(client)
        try {
            let outerResp = body(client.send(h2Request(base + "/outer").build()))
            let preCloseAttempts = attempts.load()
            let preCloseLogs = logger.closeLogs.load()
            client.close()
            closed[0].waitUntilZero(timeout: 2 * Duration.second)
            check(logger.innerOk.load() && outerResp == "outer" && preCloseAttempts == 1 &&
                preCloseLogs == 1 && closed[0].count == 0,
                "h2-init-reentrant-preserves-inner-pool")
        } finally {
            client.close()
        }
    }
}

class GatedEmptyBody <: InputStream {
    private let gate: SyncCounter
    init(gate: SyncCounter) { this.gate = gate }
    public func read(_: Array<Byte>): Int64 {
        gate.waitUntilZero(timeout: 5 * Duration.second)
        check(gate.count == 0, "purged-body-gate-opened")
        0
    }
}

// Scripted connector for one CONNECT or POST. No TCP socket or wall-clock ordering:
// hold the DATA callback until the reader either closes or asks for more input.
class PrefaceWriteSocket <: TlsConnection {
    PrefaceWriteSocket(let addr: SocketAddress, let failAt: Int64, let failure: Exception) {}
    var writes = 0
    var closes = 0
    public prop localAddress: SocketAddress { get() { addr } }
    public prop remoteAddress: SocketAddress { get() { addr } }
    public mut prop readTimeout: ?Duration { get() { None } set(_) {} }
    public mut prop writeTimeout: ?Duration { get() { None } set(_) {} }
    public prop handshakeResult: ?TlsHandshakeResult { get() { None } }
    public func handshake(timeout!: ?Duration): TlsHandshakeResult { throw Exception("already connected") }
    public func isClosed(): Bool { closes != 0 }
    public func toString(): String { "PrefaceWriteSocket" }
    public func read(_: Array<Byte>): Int64 { throw Exception("unexpected read during failed writes") }
    public func write(bytes: Array<Byte>): Unit {
        writes++
        if (writes == 1) {
            check(bytes == "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".toArray(), "expected-preface")
        } else {
            check(bytes.size >= 9 && bytes[3] == 4, "expected-initial-settings")
        }
        if (writes == failAt) { throw failure }
    }
    public func close(): Unit {
        closes++
        throw Exception("secondary transport close failure")
    }
}

func h2PrefaceWriteCleanup(): Unit {
    let failure = HttpException("initial write failure")
    let sockets = ArrayList<PrefaceWriteSocket>()
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    let client = ClientBuilder().noProxy().tlsConfig(cfg).connector({ addr: SocketAddress =>
        let socket = PrefaceWriteSocket(addr, sockets.size + 1, failure)
        sockets.add(socket)
        socket
    }).build()
    try {
        for (writeNumber in 1..=2) {
            let original = try {
                client.send(h2Request("https://127.0.0.1").build())
                false
            } catch (e: Exception) {
                refEq(e, failure)
            }
            check(original && sockets.size == writeNumber, "preface-preserves-write-error")
            let socket = sockets[writeNumber - 1]
            check(socket.writes == writeNumber && socket.closes == 1, "preface-failure-closes-transport")
        }
    } finally {
        client.close()
    }
}

// A failed first handshake must leave the same address available to a fresh task.
func h2PrefaceRetry(base: String, certPath: String): Unit {
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let attempts = AtomicInt64(0)
    let failure = HttpException("first preface refused")
    let client = ClientBuilder().noProxy().tlsConfig(cfg).connector({ addr: SocketAddress =>
        if (attempts.fetchAdd(1) == 0) { return PrefaceWriteSocket(addr, 1, failure) }
        let tcp = TcpSocket(addr)
        tcp.connect()
        tcp
    }).build()
    try {
        let original = try {
            client.send(h2Request(base + "/plain").build())
            false
        } catch (e: Exception) { refEq(e, failure) }
        check(original, "retry-original-write-error")
        let retry = spawn { body(client.send(h2Request(base + "/plain").build())) }
        check(retry.get(5 * Duration.second) == "ok" && attempts.load() == 2, "retry-fresh-h2-engine")
    } finally {
        client.close()
    }
}

class ResetDrainTransport <: TlsConnection {
    private var step = 0
    private var pending: Array<Byte> = []
    private var offset = 0
    private let warmupHeaders = SyncCounter(1)
    private let headers = SyncCounter(1)
    private let data = SyncCounter(1)
    let decision = SyncCounter(1)
    let closedEvent = SyncCounter(1)
    private let releaseWrite = SyncCounter(1)
    private let releaseRead = SyncCounter(1)
    let outcome = AtomicInt64(0)
    private let closed = AtomicBool(false)
    private let closedSignaled = AtomicBool(false)
    private let writeReleased = AtomicBool(false)
    private let readReleased = AtomicBool(false)
    private let gateOpened = AtomicBool(false)
    private let goawayRead = AtomicBool(false)
    private let targetStream: Byte
    private let rstStream: Byte
    private let endStreamResp: Bool
    private let bodyGate: ?SyncCounter
    private let holdAfterGoaway: Bool

    var addr: ?SocketAddress = None

    init(targetStream!: Byte = 1, rstStream!: Byte = 1, endStreamResp!: Bool = false,
        bodyGate!: ?SyncCounter = None, holdAfterGoaway!: Bool = false) {
        this.targetStream = targetStream
        this.rstStream = rstStream
        this.endStreamResp = endStreamResp
        this.bodyGate = bodyGate
        this.holdAfterGoaway = holdAfterGoaway
    }

    public prop localAddress: SocketAddress { get() { addr.getOrThrow() } }
    public prop remoteAddress: SocketAddress { get() { addr.getOrThrow() } }
    public mut prop readTimeout: ?Duration { get() { None } set(_) {} }
    public mut prop writeTimeout: ?Duration { get() { None } set(_) {} }
    public prop handshakeResult: ?TlsHandshakeResult { get() { None } }
    public func handshake(timeout!: ?Duration): TlsHandshakeResult { throw Exception("already connected") }
    public func isClosed(): Bool { closed.load() }
    public func toString(): String { "ResetDrainTransport" }

    func openBodyGate(): Unit {
        if (let Some(g) <- bodyGate) {
            if (gateOpened.compareAndSwap(false, true)) { g.dec() }
        }
    }

    func unblockWrite(): Unit {
        if (writeReleased.compareAndSwap(false, true)) { releaseWrite.dec() }
    }

    func unblockRead(): Unit {
        if (readReleased.compareAndSwap(false, true)) { releaseRead.dec() }
    }

    private func record(result: Int64): Unit {
        if (outcome.compareAndSwap(0, result)) { decision.dec() }
    }

    public func close(): Unit {
        closed.store(true)
        if (goawayRead.load()) { record(1) }
        if (closedSignaled.compareAndSwap(false, true)) { closedEvent.dec() }
    }

    public func write(bytes: Array<Byte>): Unit {
        if (bytes.size >= 9) {
            if (targetStream == 3 && bytes[5..9] == [0, 0, 0, 1] && bytes[3] == 1) {
                warmupHeaders.dec()
            } else if (bytes[5..9] == [0, 0, 0, targetStream]) {
                if (bytes[3] == 1) {
                    headers.dec()
                } else if (bytes[3] == 0) {
                    if (endStreamResp) {
                        check((bytes[4] & 1) == 1, "purged-final-data-end-stream")
                    }
                    data.dec()
                    releaseWrite.waitUntilZero(timeout: 5 * Duration.second)
                    if (releaseWrite.count != 0) { record(3) }
                }
            }
        }
    }

    public func read(buf: Array<Byte>): Int64 {
        if (offset >= pending.size) {
            step++
            if (step == 2 && targetStream == 1) { step++ }
            if (step == 4 && rstStream == 0) {
                openBodyGate()
                data.waitUntilZero(timeout: 5 * Duration.second)
                check(data.count == 0, "connect-data-written")
                step++
            }
            pending = match (step) {
                case 1 => [0, 0, 6, 4, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 1] // SETTINGS(ENABLE_CONNECT_PROTOCOL=1)
                case 2 =>
                    warmupHeaders.waitUntilZero(timeout: 5 * Duration.second)
                    check(warmupHeaders.count == 0, "warmup-headers-written")
                    [0, 0, 1, 1, 5, 0, 0, 0, 1, 0x88] // stream 1 :status 200 END_HEADERS|END_STREAM
                case 3 =>
                    headers.waitUntilZero(timeout: 5 * Duration.second)
                    check(headers.count == 0, "connect-headers-written")
                    let flags: Byte = if (endStreamResp) { 5 } else { 4 }
                    [0, 0, 1, 1, flags, 0, 0, 0, targetStream, 0x88] // :status 200
                case 4 =>
                    openBodyGate()
                    data.waitUntilZero(timeout: 5 * Duration.second)
                    check(data.count == 0, "connect-data-written")
                    [0, 0, 4, 3, 0, 0, 0, 0, rstStream, 0, 0, 0, 8] // RST_STREAM(CANCEL)
                case 5 =>
                    goawayRead.store(true)
                    [0, 0, 8, 7, 0, 0, 0, 0, 0, 0, 0, 0, targetStream, 0, 0, 0, 0] // GOAWAY(NO_ERROR, last=targetStream)
                case _ =>
                    record(2) // another read after GOAWAY; capture before returning EOF
                    if (holdAfterGoaway) {
                        releaseRead.waitUntilZero(timeout: 5 * Duration.second)
                    }
                    return 0
            }
            offset = 0
        }
        let avail = pending.size - offset
        let n = if (buf.size < avail) { buf.size } else { avail }
        pending.copyTo(buf, offset, 0, n)
        offset += n
        n
    }
}

func h2PeerResetDrain(): Unit {
    let t = ResetDrainTransport()
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    let client = ClientBuilder().noProxy().tlsConfig(cfg).connector({ addr: SocketAddress =>
        t.addr = Some(addr)
        t
    }).build()
    try {
        let (response, socket) = client.connect("https://127.0.0.1", version: HTTP2_0)
        let tunnel = socket.getOrThrow()
        check(response.status == 200 && !tunnel.isClosed(), "connect-before-peer-reset")
        tunnel.write([0x61])
        t.decision.waitUntilZero(timeout: 4 * Duration.second)
        check(t.decision.count == 0 && tunnel.isClosed(), "peer-reset-processed")
        check(t.outcome.load() == 1, "peer-reset-drains-before-write-returns")
    } finally {
        t.unblockWrite()
        client.close()
    }
}

func runPurgedResetDrainCase(targetStream: Byte, rstStream: Byte, expectEarlyClose: Bool, label: String): Unit {
    let gate = SyncCounter(1)
    let t = ResetDrainTransport(
        targetStream: targetStream,
        rstStream: rstStream,
        endStreamResp: true,
        bodyGate: Some(gate),
        holdAfterGoaway: !expectEarlyClose
    )
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    let client = ClientBuilder().noProxy().tlsConfig(cfg).connector({ addr: SocketAddress =>
        t.addr = Some(addr)
        t
    }).build()
    try {
        if (targetStream == 3) {
            let warmup = client.send(h2Request("https://127.0.0.1/warmup").build())
            check(warmup.status == 200, label + "-warmup")
        }
        let resp = client.send(h2Request("https://127.0.0.1/target").post().body(GatedEmptyBody(gate)).build())
        check(resp.status == 200, label + "-response")
        t.decision.waitUntilZero(timeout: 4 * Duration.second)
        check(t.decision.count == 0, label + "-decided")
        if (expectEarlyClose) {
            check(t.outcome.load() == 1 && t.isClosed(), label)
        } else {
            check(t.outcome.load() == 2 && !t.isClosed(), label + "-keeps-write-flush")
            t.unblockWrite()
            t.closedEvent.waitUntilZero(timeout: 4 * Duration.second)
            check(t.closedEvent.count == 0 && t.isClosed(), label + "-drains-after-write")
        }
    } finally {
        t.openBodyGate()
        t.unblockWrite()
        t.unblockRead()
        client.close()
    }
}

func h2PurgedPeerResetDrain(): Unit {
    runPurgedResetDrainCase(3, 1, false, "purged-other-stream-reset")
    runPurgedResetDrainCase(1, 0, false, "purged-no-reset")
    say("CONTROL h2-goaway-purged-peer-reset-drain other-rst=pass no-rst=pass")
    runPurgedResetDrainCase(1, 1, true, "purged-peer-reset-drains-before-write-returns")
    say("CONTROL h2-goaway-purged-peer-reset-drain same-rst=pass")
}

class FailingAfterHeadersBody <: InputStream {
    public func read(_: Array<Byte>): Int64 {
        check(readln() == "cancel", "h2-cancelled-in-bound-cancel-barrier")
        throw HttpException("fixture cancel body")
    }
}

class CancelledRstWriteTls <: TlsConnection {
    private let armed = AtomicBool(true)
    private let closeOnce = AtomicBool(false)
    CancelledRstWriteTls(let delegate: TlsConnection, let entered: SyncCounter,
        let closed: SyncCounter, let unblocked: SyncCounter, let unblockedByClose: AtomicBool) {}

    public prop localAddress: SocketAddress { get() { delegate.localAddress } }
    public prop remoteAddress: SocketAddress { get() { delegate.remoteAddress } }
    public mut prop readTimeout: ?Duration {
        get() { delegate.readTimeout }
        set(v) { delegate.readTimeout = v }
    }
    public mut prop writeTimeout: ?Duration {
        get() { delegate.writeTimeout }
        set(v) { delegate.writeTimeout = v }
    }
    public prop handshakeResult: ?TlsHandshakeResult { get() { delegate.handshakeResult } }
    public func handshake(timeout!: ?Duration): TlsHandshakeResult { delegate.handshake(timeout: timeout) }
    public func read(bytes: Array<Byte>): Int64 { delegate.read(bytes) }
    public func write(bytes: Array<Byte>): Unit {
        if (bytes.size >= 9 && bytes[3] == 3 && bytes[5..9] == [0, 0, 0, 1] &&
            armed.compareAndSwap(true, false)) {
            say("CANCELLED_RST_WRITE_ENTERED")
            entered.dec()
            closed.waitUntilZero(timeout: 3 * Duration.second)
            let byClose = closed.count == 0
            unblockedByClose.store(byClose)
            unblocked.dec()
            if (byClose) {
                throw SocketException("fixture transport closed")
            }
            throw SocketException("fixture rst write unblock timeout")
        }
        delegate.write(bytes)
    }
    public func isClosed(): Bool { delegate.isClosed() }
    public func toString(): String { delegate.toString() }
    public func close(): Unit {
        if (!closeOnce.swap(true)) {
            closed.dec()
        }
        delegate.close()
    }
}

func h2GoawayCancelledInBoundWriteShutdown(base: String, certPath: String): Unit {
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let connectorCfg = cfg
    let attempts = AtomicInt64(0)
    let rstEntered = SyncCounter(1)
    let firstClosed = SyncCounter(1)
    let unblocked = SyncCounter(1)
    let unblockedByClose = AtomicBool(false)
    let client = ClientBuilder().noProxy().tlsConfig(cfg)
        .readTimeout(8 * Duration.second).writeTimeout(8 * Duration.second)
        .connector({ addr: SocketAddress =>
            let i = attempts.fetchAdd(1)
            let tcp = TcpSocket(addr)
            tcp.connect()
            let tls = TlsSocket.client(tcp, clientConfig: connectorCfg)
            tls.handshake()
            if (i == 0) {
                return CancelledRstWriteTls(tls, rstEntered, firstClosed, unblocked, unblockedByClose)
            }
            tls
        }).build()
    try {
        var cancelledErr = false
        var timedOut = false
        try {
            let _ = body(client.send(h2Request(base + "/cancelled-in-bound").post()
                .body(FailingAfterHeadersBody()).build()))
        } catch (_: HttpTimeoutException) {
            timedOut = true
        } catch (e: HttpException) {
            cancelledErr = e.message == "fixture cancel body"
        }
        rstEntered.waitUntilZero(timeout: 4 * Duration.second)
        check(cancelledErr && !timedOut && rstEntered.count == 0,
            "h2-goaway-cancelled-in-bound-rst-entered")
        firstClosed.waitUntilZero(timeout: 900 * Duration.millisecond)
        let closedFast = firstClosed.count == 0
        if (closedFast) {
            unblocked.waitUntilZero(timeout: 900 * Duration.millisecond)
        }
        check(closedFast && unblocked.count == 0 && unblockedByClose.load(),
            "h2-goaway-cancelled-in-bound-write-triggers-shutdown")
        check(body(client.send(h2Request(base + "/fresh").build())) == "fresh" && attempts.load() == 2,
            "h2-goaway-cancelled-in-bound-write-fresh-conn")
    } finally {
        client.close()
    }
}

func h2PoolLifecycle(base: String, certPath: String, scenario: String): Unit {
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let connectorCfg = cfg
    let attempts = AtomicInt64(0)
    let closed = [SyncCounter(1), SyncCounter(1), SyncCounter(1)]
    let owner = PoolLifecycleOwner()
    let client = ClientBuilder().noProxy().tlsConfig(cfg)
        .readTimeout(5 * Duration.second).writeTimeout(5 * Duration.second)
        .connector({ addr: SocketAddress =>
            let i = attempts.fetchAdd(1)
            let tcp = TcpSocket(addr)
            tcp.connect()
            let tls = TlsSocket.client(tcp, clientConfig: connectorCfg)
            tls.handshake()
            if (scenario == "connector-close") { owner.client.getOrThrow().close() }
            PoolLifecycleTls(tls, closed[i], scenario == "close-many" && i == 2)
        }).build()
    owner.client = Some(client)
    try {
        if (scenario == "connector-close") {
            var rejected = false
            try {
                client.send(h2Request(base + "/late").build())
            } catch (e: HttpException) {
                rejected = e.message == "Client is already closed."
            }
            check(rejected && closed[0].count == 0 && attempts.load() == 1, "h2-pool-connector-close-rejected")
            return
        }
        let first = client.send(h2Request(base + "/first").build())
        let marker = Array<Byte>(1, repeat: 0)
        check(first.body.read(marker) == 1 && marker[0] == b'k', "h2-pool-first-goaway-processed")
        let second = client.send(h2Request(base + "/second").build())
        if (scenario == "drain") {
            check(body(second) == "next" && body(first) == "ept", "h2-pool-drain-responses")
            closed[0].waitUntilZero(timeout: 4 * Duration.second)
            check(closed[0].count == 0 && closed[1].count == 1, "h2-pool-retired-auto-close")
        } else {
            check(second.body.read(marker) == 1 && marker[0] == b's', "h2-pool-second-goaway-processed")
            check(body(client.send(h2Request(base + "/next").build())) == "next", "h2-pool-close-many-current")
            var sawFailure = false
            try { client.close() } catch (e: HttpException) { sawFailure = e.message == "fixture close failure" }
            check(sawFailure && closed[2].count == 0, "h2-pool-close-many-fault-injected")
            check(closed[0].count == 0 && closed[1].count == 0, "h2-pool-close-many-kept-going")
        }
    } finally {
        client.close()
    }
}

func h2GoawayPoolRotation(base: String, certPath: String): Unit {
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let attempts = AtomicInt64(0)
    let failure = "fixture refused the first replacement connection"
    let client = ClientBuilder().noProxy().tlsConfig(cfg)
        .readTimeout(5 * Duration.second).writeTimeout(5 * Duration.second)
        .connector({ addr: SocketAddress =>
            if (attempts.fetchAdd(1) == 1) {
                throw HttpException(failure)
            }
            let tcp = TcpSocket(addr)
            tcp.connect()
            tcp
        }).build()
    try {
        let first = client.send(h2Request(base + "/first").build())
        let marker = Array<Byte>(1, repeat: 0)
        check(first.status == 200 && first.body.read(marker) == 1 && marker[0] == b'k',
            "h2-goaway-pool-first-in-progress")
        var refused = false
        try {
            client.send(h2Request(base + "/failed-replacement").build())
        } catch (e: HttpException) {
            refused = e.message == failure
        }
        check(refused && attempts.load() == 2, "h2-goaway-pool-first-replacement-refused")
        let second = client.send(h2Request(base + "/retry").build())
        check(attempts.load() == 3 && second.status == 200 && second.body.read(marker) == 1 && marker[0] == b's',
            "h2-goaway-pool-retry-in-progress")
        check(body(client.send(h2Request(base + "/next").build())) == "next" && attempts.load() == 4,
            "h2-goaway-pool-third-connection")
        let firstTail = try { body(first) } catch (_: Exception) { "" }
        check(firstTail == "ept", "h2-goaway-pool-old-stream-completed")
        check(body(second) == "econd", "h2-goaway-pool-second-stream-completed")
    } finally {
        client.close()
    }
}

func h2GoawayInitial(base: String, certPath: String, error: Bool, transport: Bool): Unit {
    let logger = PauseInitialFieldsLogger(error)
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let builder = ClientBuilder().noProxy().tlsConfig(cfg)
        .readTimeout(5 * Duration.second).writeTimeout(5 * Duration.second)
    if (transport) {
        let connectorConfig = cfg
        let first = AtomicBool(true)
        builder.connector({ addr: SocketAddress =>
            let tcp = TcpSocket(addr)
            tcp.connect()
            let tls = TlsSocket.client(tcp, clientConfig: connectorConfig)
            tls.handshake()
            if (first.compareAndSwap(true, false)) {
                return PauseWriteTls(tls, logger.releaseWriter)
            }
            return tls
        })
    } else {
        builder.logger(logger)
    }
    let client = builder.build()
    try {
        let needsTrailer = !error && !transport
        let input = GatedTrailerBody()
        let response = spawn {
            if (needsTrailer) {
                client.send(h2Request(base + "/kept").post().body(input).trailer("x-r7-hold", "held").build())
            } else {
                client.send(h2Request(base + "/kept").build())
            }
        }
        let alreadyOpened = if (needsTrailer) {
            input.entered.waitUntilZero(timeout: 5 * Duration.second)
            None<HttpResponse>
        } else {
            Some(response.get(6 * Duration.second))
        }
        let queued = spawn {
            try {
                let response = client.send(h2Request(base + "/opening").header("x-r7-hold", "held").build())
                transport && body(response) == "admitted"
            } catch (_: HttpTimeoutException) {
                false
            } catch (_: HttpException) {
                !transport
            }
        }
        if (needsTrailer) {
            try {
                logger.encodingReached.waitUntilZero(timeout: 5 * Duration.second)
            } finally {
                input.release.dec()
            }
        }
        let kept = alreadyOpened ?? response.get(6 * Duration.second)
        check(kept.status == 200, "h2-goaway-initial-kept-headers")
        try {
            if (error) {
                logger.shutdownReached.waitUntilZero(timeout: 4 * Duration.second)
            } else {
                let buf = Array<UInt8>(1, repeat: 0)
                check(kept.body.read(buf) == 1 && buf[0] == b'k', "h2-goaway-open-stream-read-progress")
            }
        } finally {
            logger.releaseWriter.dec()
        }
        try {
            check(readln() == "finish", "h2-goaway-writer-barrier")
        } finally {
            logger.releaseShutdown.dec()
        }
        check(queued.get(5 * Duration.second), "h2-goaway-first-headers-disposition")
        if (!error) {
            check(body(kept) == "ept", "h2-goaway-kept-stream-completed")
        }
        check(body(client.send(h2Request(base + "/after-goaway").build())) == "next",
            "h2-goaway-new-connection-control")
    } finally {
        client.close()
    }
}

func h2ClientGoawayThrowingLevelLogger(base: String, certPath: String): Unit {
    let levelThrowFired = AtomicInt64(0)
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let client = ClientBuilder()
        .noProxy()
        .poolSize(1)
        .readTimeout(3 * Duration.second)
        .writeTimeout(3 * Duration.second)
        .tlsConfig(cfg)
        .logger(ThrowLevelOnGoawayPurgeLogger(levelThrowFired))
        .build()
    try {
        let f1 = spawn {
            body(client.send(h2Request(base + "/inbound-1").build()))
        }
        sleep(60 * Duration.millisecond)

        let s3Start = MonoTime.now()
        let f3 = spawn {
            var refused = false
            var isTimeout = false
            try {
                let _ = body(client.send(h2Request(base + "/outbound-3").build()))
            } catch (_: HttpTimeoutException) {
                isTimeout = true
            } catch (e: HttpException) {
                refused = e.message.contains("Connection closed")
            }
            (refused && !isTimeout, MonoTime.now() - s3Start)
        }

        let (s3Refused, s3Elapsed) = f3.get(4 * Duration.second)
        check(levelThrowFired.load() == 1, "h2-goaway-level-throw-fired")
        check(s3Refused, "h2-goaway-level-s3-refused")
        check(s3Elapsed < 2 * Duration.second, "h2-goaway-level-s3-fast")
        check(f1.get(4 * Duration.second) == "inbound-1-level-ok", "h2-goaway-level-s1-ok")
        check(body(client.send(h2Request(base + "/after-goaway-level").build())) == "conn2-level-ok",
            "h2-goaway-level-conn2-ok")
    } finally {
        client.close()
    }
}

func h2ClientLoggerDoubleThrow(base: String, certPath: String): Unit {
    let startFired = AtomicInt64(0)
    let purgeFired = AtomicInt64(0)
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let client = ClientBuilder()
        .noProxy()
        .poolSize(1)
        .readTimeout(3 * Duration.second)
        .writeTimeout(3 * Duration.second)
        .tlsConfig(cfg)
        .logger(ThrowOnStartAndPurgeLogger(startFired, purgeFired))
        .build()
    try {
        // Stream 1: logger throws on BOTH start AND purgeStream; skip marker must still be delivered.
        var threw1 = false
        try {
            let _ = body(client.send(h2Request(base + "/s1-double-throw").build()))
        } catch (_: Exception) {
            threw1 = true
        }
        check(threw1, "h2-double-throw-s1")
        check(startFired.load() == 1 && purgeFired.load() == 1, "h2-double-throw-fired-1")

        // Stream 3: must succeed on the SAME connection without cursor stall or count leak.
        check(body(client.send(h2Request(base + "/s3-ok").build())) == "ok-3", "h2-double-throw-s3-ok")

        // Stream 5: logger throws on BOTH start AND purgeStream again.
        var threw5 = false
        try {
            let _ = body(client.send(h2Request(base + "/s5-double-throw").build()))
        } catch (_: Exception) {
            threw5 = true
        }
        check(threw5, "h2-double-throw-s5")
        check(startFired.load() == 2 && purgeFired.load() == 2, "h2-double-throw-fired-2")

        // Stream 7: must succeed on the SAME connection.
        check(body(client.send(h2Request(base + "/s7-ok").build())) == "ok-7", "h2-double-throw-s7-ok")
    } finally {
        client.close()
    }
}

func h2ClientGoawayIdleNoOpen(base: String, certPath: String): Unit {
    let queuedFired = AtomicInt64(0)
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let client = ClientBuilder()
        .noProxy()
        .poolSize(1)
        .readTimeout(3 * Duration.second)
        .writeTimeout(3 * Duration.second)
        .tlsConfig(cfg)
        .logger(SignalOnStream5QueuedLogger(queuedFired))
        .build()
    try {
        // Stream 1: drain connection window to 0.
        let drainBody = Array<UInt8>(65535, repeat: b'd')
        check(body(client.send(h2Request(base + "/drain").post().body(drainBody).build())) == "drained",
            "h2-goaway-idle-drain")

        // Stream 3: opened on wire (HEADERS(3)), DATA(3) parked in waitWindow on connection window == 0.
        // Server returns early response HEADERS(3) without END_STREAM so client.send() returns resp3
        // while Stream 3 remains Open and DATA(3) holds the write thread in waitWindow.
        let resp3 = client.send(h2Request(base + "/inbound-3-body").post()
            .body(Array<UInt8>(16384, repeat: b'i')).build())
        check(resp3.status == 200, "h2-goaway-idle-s3-status")
        sleep(30 * Duration.millisecond)

        // Stream 5: registered in streams (status=Idle) and FieldsFrame(5) queued behind DATA(3).
        // Logger emits IDLE5_QUEUED -> server sends GOAWAY(lastStreamId=99, NO_ERROR) then WINDOW_UPDATE.
        let s5Start = MonoTime.now()
        let f5 = spawn {
            var refused = false
            var isTimeout = false
            try {
                let _ = body(client.send(h2Request(base + "/idle-5").build()))
            } catch (_: HttpTimeoutException) {
                isTimeout = true
            } catch (e: HttpException) {
                refused = e.message.contains("Connection closed")
            }
            (refused && !isTimeout, MonoTime.now() - s5Start)
        }

        let (s5Refused, s5Elapsed) = f5.get(4 * Duration.second)
        check(queuedFired.load() == 1, "h2-goaway-idle-s5-queued-control")
        check(s5Refused, "h2-goaway-idle-s5-refused")
        check(s5Elapsed < 2 * Duration.second, "h2-goaway-idle-s5-fast")
        // Already-opened in-bound Stream 3 must finish writing DATA(3) and reading its response body.
        check(body(resp3) == "inbound-3-body-ok", "h2-goaway-idle-s3-body-ok")
        // Follow-up request must open Connection 2 cleanly.
        check(body(client.send(h2Request(base + "/after-idle-goaway").build())) == "conn2-idle-ok",
            "h2-goaway-idle-conn2-ok")
    } finally {
        client.close()
    }
}

func h2ClientHalfCloseConcurrent(client: Client, base: String): Unit {
    // Run 60 waves x 3 concurrent streams = 180 streams where server replies immediately with
    // END_STREAM upon seeing HEADERS while client concurrently sends DATA(END_STREAM).
    for (wave in 0..60) {
        let f1 = spawn {
            body(client.send(h2Request(base + "/race-${wave}-1").post().body(TwoStepBody()).build()))
        }
        let f2 = spawn {
            body(client.send(h2Request(base + "/race-${wave}-2").post().body(Array<UInt8>(128, repeat: b'x')).build()))
        }
        let f3 = spawn {
            body(client.send(h2Request(base + "/race-${wave}-3").post().body(TwoStepBody()).build()))
        }
        check(f1.get(5 * Duration.second) == "early", "h2-hc-race-${wave}-1")
        check(f2.get(5 * Duration.second) == "early", "h2-hc-race-${wave}-2")
        check(f3.get(5 * Duration.second) == "early", "h2-hc-race-${wave}-3")
        // The response can finish before our writer sends its final DATA. Start the next
        // wave only after the peer has seen all three local half-closes.
        check(readln() == "closed-${wave}", "h2-hc-wave-${wave}-local-ends")
    }

    // Open MAX_CONCURRENT_STREAMS (4) simultaneous streams; server holds all 4 until all 4 arrive.
    // Any leaked activeClientStreamNum from the 180 concurrent half-close streams triggers
    // HttpException("Active streams count '4' reaches limit.").
    let holds = ArrayList<Future<String>>()
    for (i in 0..4) {
        let idx = i
        holds.add(spawn {
            body(client.send(h2Request(base + "/hold-${idx}").build()))
        })
    }
    for (i in 0..4) {
        check(holds[i].get(5 * Duration.second) == "held", "h2-hc-hold-${i}")
    }
}

func h2ClientLoggerThrowNoHole(base: String, certPath: String): Unit {
    let firedCount = AtomicInt64(0)
    var cfg = TlsClientConfig()
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
    let client = ClientBuilder()
        .noProxy()
        .poolSize(1)
        .readTimeout(3 * Duration.second)
        .writeTimeout(3 * Duration.second)
        .tlsConfig(cfg)
        .logger(ThrowOnClientSendLogger(firedCount))
        .build()
    try {
        // Stream 1: logger throws inside HttpClientEngine2.send() right after streamId=1 reservation.
        var threw1 = false
        try {
            let _ = body(client.send(h2Request(base + "/s1-throw").build()))
        } catch (e: Exception) {
            threw1 = e.message.contains("injected client logger throw on stream 1")
        }
        check(threw1, "h2-logger-throw-s1")
        check(firedCount.load() == 1, "h2-logger-throw-fired-1")

        // Stream 3: must succeed on the SAME connection (MAX_CONCURRENT_STREAMS=1, no hole, no leak).
        check(body(client.send(h2Request(base + "/s3-ok").build())) == "ok-3", "h2-logger-throw-s3-ok")

        // Stream 5: logger throws again after streamId=5 reservation.
        var threw5 = false
        try {
            let _ = body(client.send(h2Request(base + "/s5-throw").build()))
        } catch (e: Exception) {
            threw5 = e.message.contains("injected client logger throw on stream 5")
        }
        check(threw5, "h2-logger-throw-s5")
        check(firedCount.load() == 2, "h2-logger-throw-fired-2")

        // Stream 7: must succeed on the SAME connection.
        check(body(client.send(h2Request(base + "/s7-ok").build())) == "ok-7", "h2-logger-throw-s7-ok")
    } finally {
        client.close()
    }
}

func h2ClientGoawayBoundary(baseHigh: String, baseLow: String, certPath: String): Unit {
    func makeClient(): Client {
        var cfg = TlsClientConfig()
        cfg.supportedAlpnProtocols = ["h2"]
        cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(certPath)).map({ c => c }))
        ClientBuilder()
            .noProxy()
            .poolSize(1)
            .readTimeout(3 * Duration.second)
            .writeTimeout(3 * Duration.second)
            .tlsConfig(cfg)
            .build()
    }

    // Part 1: GOAWAY(NO_ERROR, lastStreamId=99 > current lastStreamId=1) must close admission on conn 1.
    let c1 = makeClient()
    try {
        let fSlow1 = spawn {
            body(c1.send(h2Request(baseHigh + "/slow-high").build()))
        }
        // Wait for server to receive HEADERS(1) and send GOAWAY(lastStreamId=99, NO_ERROR).
        sleep(150 * Duration.millisecond)
        // New request must open a fresh Connection 2 instead of sending Stream 3 on closing Connection 1.
        check(body(c1.send(h2Request(baseHigh + "/new-after-high").build())) == "conn2-high-ok",
            "h2-goaway-high-new-conn")
        check(fSlow1.get(5 * Duration.second) == "conn1-high-ok", "h2-goaway-high-inbound-done")
    } finally {
        c1.close()
    }

    // Part 2: GOAWAY(NO_ERROR, lastStreamId=3) with in-bound Stream 3 and out-of-bound Stream 5
    // (Stream 5 blocked on zero connection window without any WINDOW_UPDATE).
    let c2 = makeClient()
    try {
        let drainBody = Array<UInt8>(65535, repeat: b'd')
        check(body(c2.send(h2Request(baseLow + "/drain").post().body(drainBody).build())) == "drained",
            "h2-goaway-low-drain")

        let fIn3 = spawn {
            body(c2.send(h2Request(baseLow + "/inbound-3").build()))
        }
        sleep(60 * Duration.millisecond)

        let outStart = MonoTime.now()
        let fOut5 = spawn {
            var failed = false
            var isTimeout = false
            try {
                let _ = body(c2.send(h2Request(baseLow + "/outbound-5").post()
                    .body(Array<UInt8>(16384, repeat: b'o')).build()))
            } catch (_: HttpTimeoutException) {
                isTimeout = true
            } catch (_: HttpException) {
                failed = true
            }
            (failed && !isTimeout, MonoTime.now() - outStart)
        }

        let (outFailedFast, outElapsed) = fOut5.get(4 * Duration.second)
        check(outFailedFast, "h2-goaway-low-out-of-bound-refused")
        check(outElapsed < 2 * Duration.second, "h2-goaway-low-out-of-bound-fast")
        check(fIn3.get(5 * Duration.second) == "inbound-3-ok", "h2-goaway-low-inbound-3-ok")
        check(body(c2.send(h2Request(baseLow + "/after-low").build())) == "conn2-low-ok",
            "h2-goaway-low-new-conn")
    } finally {
        c2.close()
    }
}

func pool(client: Client, mode: String, base: String): Unit {
    let first = client.get(base + "/first")
    let started = SyncCounter(1)
    let next = spawn {
        started.dec()
        body(client.get(base + "/second"))
    }
    started.waitUntilZero(timeout: 3 * Duration.second)
    var waited = false
    try {
        next.get(250 * Duration.millisecond)
    } catch (e: TimeoutException) {
        waited = true
    } catch (e: HttpException) {
        throw Exception("ASSERT ${mode}: second request completed early: ${e.message}")
    }
    check(waited, mode)
    if (mode == "h1-pool-wait") {
        check(body(first) == "first", "h1-pool-first-response")
        check(next.get(3 * Duration.second) == "second", "h1-pool-resumed")
    } else {
        client.close()
        var closed = false
        try {
            next.get(3 * Duration.second)
        } catch (e: HttpException) {
            closed = e.message.contains("closed")
        }
        check(closed, "h1-pool-close-wakes")
    }
}

main(args: Array<String>): Int64 {
    let mode = args[0]
    if (mode.startsWith("server")) {
        serve(args)
    } else if (mode.startsWith("cookie-")) {
        cookieCase(mode)
    } else if (mode == "h2-client-logger-throw-no-hole") {
        h2ClientLoggerThrowNoHole(args[1], args[2])
    } else if (mode == "h2-client-logger-double-throw") {
        h2ClientLoggerDoubleThrow(args[1], args[2])
    } else if (mode == "h2-client-goaway-boundary") {
        h2ClientGoawayBoundary(args[1], args[2], args[3])
    } else if (mode == "h2-client-goaway-idle-no-open") {
        h2ClientGoawayIdleNoOpen(args[1], args[2])
    } else if (mode == "h2-client-goaway-pool-rotation") {
        h2GoawayPoolRotation(args[1], args[2])
    } else if (mode == "h2-client-pool-lifecycle") {
        h2PoolLifecycle(args[1], args[2], args[3])
    } else if (mode == "h2-client-pool-shutdown-boundaries") {
        h2PoolShutdownBoundaries(args[1], args[2], args[3], args[4])
    } else if (mode == "h2-client-goaway-refused-write-and-h2-init") {
        h2GoawayRefusedWriteAndH2Init(args[1], args[2], args[3])
    } else if (mode == "h2-preface-retry") {
        h2PrefaceRetry(args[1], args[2])
    } else if (mode == "h2-preface-write-cleanup") {
        h2PrefaceWriteCleanup()
    } else if (mode == "h1-batch-close") {
        h1BatchClose()
    } else if (mode == "h2-goaway-peer-reset-drain") {
        h2PeerResetDrain()
    } else if (mode == "h2-goaway-purged-peer-reset-drain") {
        h2PurgedPeerResetDrain()
    } else if (mode == "h2-goaway-cancelled-in-bound-write-shutdown") {
        h2GoawayCancelledInBoundWriteShutdown(args[1], args[2])
    } else if (mode.startsWith("h2-client-goaway-initial-")) {
        h2GoawayInitial(args[1], args[2], mode == "h2-client-goaway-initial-error",
            mode == "h2-client-goaway-initial-transport")
    } else if (mode == "h2-client-goaway-throwing-level-logger") {
        h2ClientGoawayThrowingLevelLogger(args[1], args[2])
    } else {
        let base = args[1]
        let builder = ClientBuilder().noProxy().poolSize(1).readTimeout(3 * Duration.second)
            .writeTimeout(3 * Duration.second)
        if (mode.startsWith("h2-")) {
            var cfg = TlsClientConfig()
            cfg.supportedAlpnProtocols = ["h2"]
            cfg.verifyMode = CustomCA(X509Certificate.decodeFromPem(readFile(args[2])).map({ c => c }))
            builder.tlsConfig(cfg)
        }
        let client = builder.build()
        try {
            if (mode.startsWith("ws-")) {
                wsCase(client, mode, base)
            } else {
                match (mode) {
                    case "redirect-userinfo" => check(body(client.get(base + "/redirect")) == "none", mode)
                    case "redirect-direct-control" => check(body(client.get(base + "/auth")) == "Basic Zml4dHVyZTpvbmx5", mode)
                    case "redirect-no-location" =>
                        try {
                            let resp = client.get(base + "/no-location")
                            check(resp.status == 302 && body(resp) == "original", mode)
                        } catch (e: HttpException) {
                            throw Exception("ASSERT ${mode}: ${e.message}")
                        }
                    case "redirect-normal-control" => check(body(client.get(base + "/normal")) == "ok", mode)
                    case "redirect-multi-location-control" =>
                        var rejected = false
                        try {
                            client.get(base + "/multi-location")
                        } catch (e: HttpException) {
                            rejected = e.message.contains("Location")
                        }
                        check(rejected, mode)
                    case "h1-lf-response-control" => check(body(client.get(base + "/lf-response")) == "ok", mode)
                    case "h1-trailers-send" =>
                        let req = HttpRequestBuilder().url(base + "/trailers").post().body("x")
                            .trailer("X-Check", "yes").build()
                        check(body(client.send(req)) == "x|yes|filtered", mode)
                    case "h1-trailers-reject" =>
                        for (field in ["authorization", "content-length"]) {
                            var req = HttpRequestBuilder().url(base + "/plain").post().body("x").trailer("x-check", "yes")
                            if (field == "content-length") {
                                req.header(field, "1")
                            } else {
                                req.trailer(field, "fixture")
                            }
                            var rejected = false
                            try {
                                client.send(req.build())
                            } catch (e: HttpException) {
                                rejected = e.message.contains(field) && e.message.contains("trailer")
                            }
                            check(rejected, mode + "-" + field)
                        }
                        var traceRejected = false
                        try {
                            client.send(HttpRequestBuilder().url(base + "/plain").trace().trailer("x-check", "yes").build())
                        } catch (e: HttpException) {
                            traceRejected = e.message.contains("TRACE") || e.message.contains("trailer")
                        }
                        check(traceRejected, mode + "-trace")
                    case "h1-trailers-redirect-same" =>
                        let req = HttpRequestBuilder().url(base + "/redir-307").post().body("x")
                            .trailer("X-Check", "kept").build()
                        check(body(client.send(req)) == "x|kept", mode)
                    case "h1-trailers-redirect-get" =>
                        let req = HttpRequestBuilder().url(base + "/redir-302").post().body("x")
                            .trailer("X-Check", "dropped").build()
                        check(body(client.send(req)) == "|missing", mode)
                    case "h1-trailers-redirect-get-307" =>
                        let req = HttpRequestBuilder().url(base + "/redir-307").get()
                            .trailer("X-Check", "kept").build()
                        check(body(client.send(req)) == "|kept", mode)
                    case "h1-trailers-redirect-get-308" =>
                        let req = HttpRequestBuilder().url(base + "/redir-308").get()
                            .trailer("X-Check", "kept").build()
                        check(body(client.send(req)) == "|kept", mode)
                    case "h1-trailers-redirect-get-body-307-308" =>
                        let req307 = HttpRequestBuilder().url(base + "/redir-307").get().body("gbody")
                            .trailer("X-Check", "kept").build()
                        check(body(client.send(req307)) == "|kept", mode + "-307")
                        let req308 = HttpRequestBuilder().url(base + "/redir-308").get().body("gbody")
                            .trailer("X-Check", "kept").build()
                        check(body(client.send(req308)) == "|kept", mode + "-308")
                        let reqCross = HttpRequestBuilder().url(base + "/redir-cross-308").get().body("gbody")
                            .trailer("X-Check", "dropped").build()
                        check(body(client.send(reqCross)) == "|missing|no-trailer-hdr", mode + "-cross-308")
                    case "h1-trailers-redirect-cross-origin" =>
                        let reqPost = HttpRequestBuilder().url(base + "/redir-cross-307").post().body("x")
                            .trailer("X-Check", "dropped").build()
                        check(body(client.send(reqPost)) == "x|missing|no-trailer-hdr", mode + "-post-307")
                        let reqGet = HttpRequestBuilder().url(base + "/redir-cross-308").get()
                            .trailer("X-Check", "dropped").build()
                        check(body(client.send(reqGet)) == "|missing|no-trailer-hdr", mode + "-get-308")
                    case "h1-trailers-redirect-post-303" =>
                        let req = HttpRequestBuilder().url(base + "/redir-303").post().body("x")
                            .trailer("X-Check", "dropped").build()
                        check(body(client.send(req)) == "|missing", mode)
                    case "h1-trailers-response-control" =>
                        let resp = client.get(base + "/chunked-resp-trailers")
                        check(body(resp) == "chunked-ok", mode + "-body")
                        check((resp.trailers.getFirst("x-declared") ?? "") == "d1", mode + "-declared")
                        check((resp.trailers.getFirst("x-undeclared") ?? "") == "u1", mode + "-undeclared")
                        check(resp.trailers.getFirst("authorization").isNone(), mode + "-forbidden-filtered")
                    case "h1-pool-wait" | "h1-pool-close" => pool(client, mode, base)
                    case "h2-trailers-send" =>
                        let req = h2Request(base + "/trailers").post().body("x")
                            .trailer("X-Check", "yes").build()
                        check(body(client.send(req)) == "x|yes|filtered", mode)
                    case "h2-trailers-response-filter" =>
                        let resp = client.send(h2Request(base + "/resp-trailers").build())
                        check(body(resp) == "resp", mode + "-body")
                        check((resp.trailers.getFirst("x-declared") ?? "") == "kept", mode + "-declared")
                        check(resp.trailers.getFirst("x-undeclared").isNone(), mode + "-undeclared-filtered")
                    case "h2-trailers-reject" =>
                        var authRejected = false
                        try {
                            client.send(h2Request(base + "/plain").post().body("x")
                                .trailer("authorization", "fixture").build())
                        } catch (e: HttpException) {
                            authRejected = e.message.contains("authorization") && e.message.contains("trailer")
                        }
                        check(authRejected, mode + "-authorization")
                        var traceRejected = false
                        try {
                            client.send(h2Request(base + "/plain").trace().trailer("x-check", "yes").build())
                        } catch (e: HttpException) {
                            traceRejected = e.message.contains("TRACE") || e.message.contains("trailer")
                        }
                        check(traceRejected, mode + "-trace")
                    case "h2-peer-header-limit" => h2Limit(client, base)
                    case "h2-peer-header-limit-concurrent" => h2LimitConcurrent(client, base)
                    case "h2-peer-rst-cursor" => h2PeerRstCursor(client, base)
                    case "h2-client-local-cancel-zero-window" => h2ClientLocalCancelZeroWindow(client, base)
                    case "h2-client-response-close-zero-window" => h2ClientResponseCloseZeroWindow(client, base)
                    case "h2-client-early-empty-response-close-zero-window" => h2ClientEarlyEmptyResponseCloseZeroWindow(client, base)
                    case "h2-client-push-cancel" => h2PushCancel(client, base)
                    case "h2-client-connect-close" => h2ConnectClose(client, base)
                    case "h2-ws-close-frame-before-rst" => h2WsCloseFrameBeforeRst(client, base)
                    case "h2-client-half-close-concurrent" => h2ClientHalfCloseConcurrent(client, base)
                    case "h2-client-reconnect" =>
                        check(body(client.send(h2Request(base + "/first").build())) == "first", "h2-first-stream")
                        say("FIRST")
                        check(readln() == "retry", "h2-retry-barrier")
                        check(body(client.send(h2Request(base + "/second").build())) == "second", mode)
                    case "h2-client-reuse-control" =>
                        check(body(client.send(h2Request(base + "/first").build())) == "first", "h2-reuse-first")
                        check(body(client.send(h2Request(base + "/second").build())) == "second", "h2-reuse-second")
                    case _ => throw Exception("unknown client case " + mode)
                }
            }
        } finally {
            client.close()
        }
    }
    say("PASS " + mode)
    return 0
}
