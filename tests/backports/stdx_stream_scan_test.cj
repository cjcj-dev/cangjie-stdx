/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// A consumer of the installed stdx. Checks JsonReader.readValueBytes()/skip() across read boundaries and
// HTTP/1.1 line and chunk framing. Exits 0 when every check passes.

import std.collection.*
import std.convert.*
import std.io.*
import std.net.*
import std.sync.*
import stdx.encoding.json.stream.*
import stdx.log.*
import stdx.net.http.*

var totalChecks: Int64 = 0
var failedChecks: Int64 = 0

func expect(cond: Bool, label: String): Unit {
    totalChecks++
    if (!cond) {
        failedChecks++
        println("FAIL: ${label}")
    }
}

// Hands out at most `step` bytes per read, so that tokens straddle the reader's buffer refills.
class SteppedInput <: InputStream {
    let data: Array<Byte>
    let step: Int64
    var pos = 0

    init(text: String, step: Int64) {
        this.data = text.toArray()
        this.step = step
    }

    public func read(buffer: Array<Byte>): Int64 {
        let n = min(min(step, buffer.size), data.size - pos)
        if (n > 0) {
            data.copyTo(buffer, pos, 0, n)
            pos += n
        }
        return n
    }
}

let STEPS: Array<Int64> = [1, 2, 3, 7, 8191, 8192, 1 << 30]

func capture(text: String, step: Int64): String {
    try {
        return unsafe { String.fromUtf8Unchecked(JsonReader(SteppedInput(text, step)).readValueBytes()) }
    } catch (e: IllegalStateException) {
        return "ERR ${e.message}"
    }
}

// Skips the first element of the array wrapped around `text` and returns the number after it.
func skipThenRead(text: String, step: Int64): String {
    try {
        let r = JsonReader(SteppedInput("[${text},42]", step))
        r.startArray()
        r.skip()
        let n = r.readValue<Int64>()
        r.endArray()
        return "${n}"
    } catch (e: IllegalStateException) {
        return "ERR ${e.message}"
    }
}

const CONTROL_ERROR = "ERR Unescaped control character in JSON string."
const EOF_ERROR = "ERR The JSON stream ends at an incorrect location."

func checkValue(label: String, text: String): Unit {
    for (step in STEPS) {
        expect(capture(text, step) == text, "capture_${label}_${step}")
        expect(skipThenRead(text, step) == "42", "skip_${label}_${step}")
    }
}

func checkError(label: String, text: String, captureError: String, skipError: String): Unit {
    for (step in STEPS) {
        expect(capture(text, step) == captureError, "capture_error_${label}_${step}")
        expect(skipThenRead(text, step) == skipError, "skip_error_${label}_${step}")
    }
}

func repeated(unit: String, count: Int64): String {
    let sb = StringBuilder()
    for (_ in 0..count) {
        sb.append(unit)
    }
    return sb.toString()
}

func testJsonValues(): Unit {
    checkValue("empty_array", "[]")
    checkValue("empty_object", "{}")
    checkValue("empty_string", "\"\"")
    checkValue("literals", "[null,true,false,-0,1.5e-7]")
    checkValue("number", "-123.456E+7")
    checkValue("escapes", ##"["\"","\\","\\\"","\/\b\f\n\r\t",{"k\"}]":"v\\"}]"##)
    checkValue("escape_only_string", ##""\\\\\"\"\\""##)
    checkValue("surrogates", ##"["\uD83D\uDE00","\uD800","\u00e9","\uZZZZ"]"##) // raw bytes are not decoded
    checkValue("utf8", "{\"é\":\"中文😀\"}")
    checkValue("brackets_in_string", ##"{"a":"]}[{|","b":["}","{"]}"##)
    checkValue("whitespace", "{ \"a\" :\t[ 1 ,\r\n 2 ] , \"b\" : { } }")
    checkValue("del_in_string", "\"a\u{7f}b|c\"")

    // Each token kind across the 8192-byte buffer boundary
    for (pad in 8180..8200) {
        let filler = repeated("x", pad)
        for ((name, tail) in [("quote", "\""), ("escaped_quote", ##"\"y""##), ("escaped_backslash", ##"\\""##),
            ("unicode", ##"\u00e9""##), ("utf8", "é\"")]) {
            let text = "[\"${filler}${tail},{\"k\":[]}]"
            expect(capture(text, 1 << 30) == text, "boundary_capture_${name}_${pad}")
            expect(skipThenRead(text, 1 << 30) == "42", "boundary_skip_${name}_${pad}")
        }
    }
    let large = "{\"big\":\"${repeated("abc\\n\\\"", 150000)}\",\"n\":[${repeated("12345,", 100000)}0]}"
    expect(capture(large, 1 << 30) == large, "capture_large")
    expect(skipThenRead(large, 1 << 30) == "42", "skip_large")
}

func testJsonScalarsAndNames(): Unit {
    for (step in STEPS) {
        // Trailing whitespace is trimmed, inner whitespace is not
        expect(capture("  12 3 \t\r\n ", step) == "12 3", "trim_eof_${step}")
        expect(capture("7${repeated(" ", 9000)}", step) == "7", "trim_long_${step}")
        expect(capture("", step) == "", "empty_input_${step}")

        let r = JsonReader(SteppedInput(##"{"a\"b" : [1,"]"] , "c":3 ,"d":"x"}"##, step))
        r.startObject()
        let raw = unsafe { String.fromUtf8Unchecked(r.readValueBytes()) }
        expect(raw == ##""a\"b" : [1,"]"]"##, "name_value_${step}")
        r.skip() // name and value
        expect(r.readName() == "d", "name_after_skip_${step}")
        expect(r.readValue<String>() == "x", "value_after_skip_${step}")
        r.endObject()
    }
}

func testTypedJsonReads(): Unit {
    for (step in STEPS) {
        let r = JsonReader(SteppedInput("[[ \t\r\n],7,true,false,null,\"中🌍\"]", step))
        r.startArray()
        r.startArray()
        r.endArray()
        expect(r.readValue<Int64>() == 7, "empty_array_${step}")
        expect(r.readValue<Bool>(), "true_${step}")
        expect(!r.readValue<Bool>(), "false_${step}")
        expect(r.readValue<Option<Bool>>().isNone(), "null_${step}")
        expect(r.readValue<String>() == "中🌍", "utf8_${step}")
        r.endArray()

        for (s in ["5e-324", "1e-308", "2.2250738585072014e-308", "1.7976931348623157e+308",
            "-1.25e+200", "-0.0", "1.2345678901234567", "1E-05"]) {
            let nums = JsonReader(SteppedInput("[${s},\"next\"]", step))
            nums.startArray()
            expect(nums.readValue<Float64>().toBits() == Float64.parse(s).toBits(), "bits_${s}_${step}")
            expect(nums.readValue<String>() == "next", "after_float_${step}")
            nums.endArray()
        }
        for (s in ["+1", "-", "01", ".5", "5.", "1.2.3", "1e", "1e +5", "1e+", "1e309"]) {
            try {
                JsonReader(SteppedInput(s, step)).readValue<Float64>()
                expect(false, "invalid_float_${s}_${step}")
            } catch (_: IllegalStateException) {}
        }
    }
}

func testJsonErrors(): Unit {
    checkError("control_in_string", "\"a\u{1}b\"", CONTROL_ERROR, CONTROL_ERROR)
    checkError("control_after_backslash", "\"a\\\u{1f}b\"", CONTROL_ERROR, CONTROL_ERROR)
    checkError("control_in_nested_string", "[\"a\nb\"]", CONTROL_ERROR, CONTROL_ERROR)
    checkError("control_after_nested_backslash", "[\"\\\n\"]", CONTROL_ERROR, CONTROL_ERROR)
    checkError("mismatched_array", "[1}", "ERR Failed to read symmetry end of '['.", "ERR Failed to skip.")
    checkError("mismatched_object", "{\"a\":[1}]", "ERR Failed to read symmetry end of '{'.", "ERR Failed to skip.")
    checkError("backslash_outside_string", "[\\]", "ERR Unexpected character: '\\'.",
        "ERR Unexpected character: '\\'.")

    // The reader's own level counts, and skipThenRead() adds one more array
    let depthError = "ERR JSON nested depth '100' exceeds maximum '100'."
    let deep99 = repeated("[", 99) + repeated("]", 99)
    let deep100 = repeated("[", 100) + repeated("]", 100)
    let deep98 = repeated("[", 98) + repeated("]", 98)
    for (step in STEPS) {
        expect(capture(deep99, step) == deep99, "depth_max_${step}")
        expect(capture(deep100, step) == depthError, "depth_over_${step}")
        expect(skipThenRead(deep98, step) == "42", "skip_depth_max_${step}")
        expect(skipThenRead(deep99, step) == depthError, "skip_depth_over_${step}")
    }

    // Every proper prefix of a container is an error
    let full = ##"{"a\\":["x\"y",{"z":"\u0041"}]}"##
    let bytes = full.toArray()
    for (len in 1..bytes.size) {
        let prefix = String.fromUtf8(bytes[0..len])
        for (step in [1, 1 << 30]) {
            expect(capture(prefix, step) == EOF_ERROR, "truncated_${len}_${step}")
        }
    }
}

const LAST_CHUNK = "0\r\n\r\n"

// Serves a canned response and records what the client writes. With `awaitUpload` the response is held back
// until the last chunk has been written.
class ScriptedSocket <: StreamingSocket {
    let input: SteppedInput
    let written = ArrayList<Byte>()
    let writeSizes = ArrayList<Int64>()
    private let closed = AtomicBool(false)
    private let responseReady: AtomicBool
    private var rt: ?Duration = None
    private var wt: ?Duration = None

    init(response: String, step: Int64, awaitUpload!: Bool = false) {
        this.input = SteppedInput(response, step)
        this.responseReady = AtomicBool(!awaitUpload)
    }

    public prop localAddress: SocketAddress {
        get() {
            IPSocketAddress("127.0.0.1", 1)
        }
    }
    public prop remoteAddress: SocketAddress {
        get() {
            IPSocketAddress("127.0.0.1", 80)
        }
    }
    public mut prop readTimeout: ?Duration {
        get() {
            rt
        }
        set(v) {
            rt = v
        }
    }
    public mut prop writeTimeout: ?Duration {
        get() {
            wt
        }
        set(v) {
            wt = v
        }
    }
    public func read(buffer: Array<Byte>): Int64 {
        while (!responseReady.load()) {
            sleep(Duration.millisecond)
        }
        input.read(buffer)
    }
    public func write(buffer: Array<Byte>): Unit {
        written.add(all: buffer)
        writeSizes.add(buffer.size)
        let tail = written.size - LAST_CHUNK.size
        if (!responseReady.load() && tail >= 0 && String.fromUtf8(written.toArray()[tail..]) == LAST_CHUNK) {
            responseReady.store(true)
        }
    }
    public func isClosed(): Bool {
        closed.load()
    }
    public func close(): Unit {
        closed.store(true)
    }
    public func toString(): String {
        "ScriptedSocket"
    }
}

func fetch(response: String, step: Int64): String {
    let socket = ScriptedSocket(response, step)
    let client = ClientBuilder().connector({_ => socket}).build()
    try {
        let resp = client.get("http://127.0.0.1/")
        let body = StringReader(resp.body).readToEnd()
        return "${resp.status}|${resp.headers.getFirst("x-h") ?? "-"}|${body}|${resp.trailers.getFirst("x-t") ?? "-"}"
    } catch (e: HttpException) {
        return "ERR ${e.message}"
    } finally {
        client.close()
    }
}

const CHUNKED_HEAD = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\ntrailer: x-t\r\n"

func testHttpRead(): Unit {
    let longValue = repeated("v", 5000)
    for (step in [1, 2, 3, 5, 4095, 4096, 1 << 30]) {
        expect(fetch(CHUNKED_HEAD + "x-h: a b\r\n\r\n5\r\nhello\r\n6;ext=1\r\n world\r\n0\r\nx-t: end\r\n\r\n", step) ==
            "200|a b|hello world|end", "chunked_${step}")
        // Header lines longer than the 4096-byte read buffer
        expect(fetch(CHUNKED_HEAD + "x-h: ${longValue}\r\n\r\n1\r\n\n\r\n0\r\n\r\n", step) ==
            "200|${longValue}|\n|-", "long_header_${step}")
        expect(fetch(CHUNKED_HEAD + "x-h: a\r\n\r\n0A\r\n${longValue[0..10]}\r\n0\r\n\r\n", step) ==
            "200|a|vvvvvvvvvv|-", "hex_size_${step}")
        // A client accepts a bare LF as line terminator, but not a bare CR
        expect(fetch("HTTP/1.1 200 OK\nx-h: lf\ncontent-length: 2\n\nok", step) == "200|lf|ok|-", "bare_lf_${step}")
        expect(fetch("HTTP/1.1 200 OK\r\nx-h: a\rb\r\ncontent-length: 2\r\n\r\nok", step) ==
            "ERR Status line or header section cannot contain raw CR.", "bare_cr_${step}")
        expect(fetch(CHUNKED_HEAD + "\r\nzz\r\nhello\r\n0\r\n\r\n", step) == "ERR Invalid chunked data.",
            "bad_size_${step}")
        expect(fetch(CHUNKED_HEAD + "\r\n3\r\nhello\r\n0\r\n\r\n", step) == "ERR Invalid chunked data.",
            "bad_chunk_end_${step}")
    }
}

func upload(body: String, step: Int64): ScriptedSocket {
    let socket = ScriptedSocket("HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n", 1 << 30, awaitUpload: true)
    let client = ClientBuilder().connector({_ => socket}).build()
    let request = HttpRequestBuilder()
        .post()
        .url("http://127.0.0.1/")
        .header("transfer-encoding", "chunked")
        .body(SteppedInput(body, step))
        .build()
    client.send(request)
    client.close()
    return socket
}

// Hands out one connection, then nothing until it is closed.
class ScriptedListener <: ServerSocket {
    private let pending: AtomicOptionReference<ScriptedSocket>
    private let closed = AtomicBool(false)

    init(socket: ScriptedSocket) {
        this.pending = AtomicOptionReference<ScriptedSocket>(socket)
    }

    public prop localAddress: SocketAddress {
        get() {
            IPSocketAddress("127.0.0.1", 80)
        }
    }
    public func bind(): Unit {}
    public func accept(): StreamingSocket {
        accept(timeout: None)
    }
    public func accept(timeout!: ?Duration): StreamingSocket {
        if (let Some(socket) <- pending.swap(None)) {
            return socket
        }
        if (closed.load()) {
            throw SocketException("closed")
        }
        sleep(Duration.millisecond * 5)
        throw SocketTimeoutException("no connection")
    }
    public func isClosed(): Bool {
        closed.load()
    }
    public func close(): Unit {
        closed.store(true)
    }
    public func toString(): String {
        "ScriptedListener"
    }
}

// Sends `request` to a server whose handler writes `chunks` one by one.
func respond(request: String, step: Int64, chunks: Array<String>): ScriptedSocket {
    return respondWith(request, step) { ctx =>
        ctx.responseBuilder.header("transfer-encoding", "chunked")
        let writer = HttpResponseWriter(ctx)
        for (chunk in chunks) {
            writer.write(chunk.toArray())
        }
    }
}

func respondWith(request: String, step: Int64, handler: (HttpContext) -> Unit): ScriptedSocket {
    let socket = ScriptedSocket(request, step)
    let server = ServerBuilder().listener(ScriptedListener(socket)).build()
    server.logger.level = LogLevel.OFF
    server.distributor.register("/", handler)
    let serving = spawn {
        server.serve()
    }
    var waited = 0
    while (!socket.isClosed() && waited < 10000) {
        sleep(Duration.millisecond)
        waited++
    }
    server.close()
    serving.get()
    return socket
}

func testServer(): Unit {
    let get = "GET / HTTP/1.1\r\nhost: a\r\nconnection: close\r\n"
    let big = repeated("v", 5000)
    for (step in [1, 3, 1 << 30]) {
        let socket = respond(get + "\r\n", step, ["a", "", "0123456789abcdef", big])
        let wire = String.fromUtf8(socket.written.toArray())
        let split = (wire.indexOf("\r\n\r\n") ?? -4) + 4
        expect(wire.startsWith("HTTP/1.1 200 OK\r\n"), "server_status_${step}")
        expect(wire[split..] == "1\r\na\r\n10\r\n0123456789abcdef\r\n1388\r\n${big}\r\n0\r\n\r\n",
            "server_chunked_wire_${step}")
        expect(socket.writeSizes.toArray().contains(22), "server_chunk_in_one_write_${step}")
        // A server rejects a bare CR and a bare LF
        for ((name, line) in [("cr", "x: a\rb\r\n"), ("lf", "x: a\n")]) {
            let rejected = respond(get + line + "\r\n", step, ["a"])
            let status = String.fromUtf8(rejected.written.toArray())
            expect(status.startsWith("HTTP/1.1 400 Bad Request\r\n"), "server_bare_${name}_${step}")
        }
    }
}

func testFixedResponses(): Unit {
    let get = "GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"
    for (size in [0, 10, 4096, 4097]) {
        let body = repeated("x", size)
        let socket = respondWith(get, 3) { ctx =>
            ctx.responseBuilder.header("Set-Cookie", "a=1").header("set-cookie", "b=2").body(body)
        }
        let wire = String.fromUtf8(socket.written.toArray())
        expect(wire.contains("content-length: ${size}\r\n"), "fixed_length_${size}")
        expect(wire.contains("set-cookie: a=1\r\nset-cookie: b=2\r\n"), "fixed_cookies_${size}")
        expect(wire.endsWith("\r\n\r\n${body}"), "fixed_wire_${size}")
        if (size <= 4096) {
            expect(socket.writeSizes.size == 1, "fixed_single_write_${size}")
        }
    }

    let binary: Array<Byte> = [0, 255, 13, 10, 128]
    let raw = respondWith(get, 2) { ctx => ctx.responseBuilder.body(binary) }
    let data = raw.written.toArray()
    expect(raw.writeSizes.size == 1 && data[data.size - binary.size..] == binary, "fixed_binary")
    let stream = respondWith(get, 1) { ctx =>
        ctx.responseBuilder.header("Content-Length", "5").body(SteppedInput("abcdef", 2))
    }
    expect(stream.writeSizes.size == 1, "fixed_stream_single_write")
    expect(String.fromUtf8(stream.written.toArray()).endsWith("\r\n\r\nabcde"), "fixed_stream_prefix")

    // A short declared length must restrict the coalesced bytes too.
    let short = respondWith(get, 1) { ctx =>
        ctx.responseBuilder.header("Content-Length", "3").body("abcdef")
    }
    expect(String.fromUtf8(short.written.toArray()).endsWith("\r\n\r\nabc"), "fixed_prefix")
    let writer = respondWith(get, 3) { ctx =>
        ctx.responseBuilder.header("Content-Length", "3")
        HttpResponseWriter(ctx).write("abc".toArray())
    }
    expect(writer.writeSizes.size == 1, "fixed_writer_single_write")
    expect(String.fromUtf8(writer.written.toArray()).endsWith("\r\n\r\nabc"), "fixed_writer_no_last_chunk")

    // Force a refill between requests. A custom name must survive the next
    // read, and a HEAD response cannot leave body bytes before the next status.
    let first = "HEAD / HTTP/1.1\r\nHost: a\r\nX-MiXeD: first\r\n\r\n"
    let second = "PATCH / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"
    let previous = ArrayList<HttpHeaders>()
    let pipeline = respondWith(first + second, 7) { ctx =>
        if (ctx.request.method == "HEAD") {
            previous.add(ctx.request.headers)
            ctx.responseBuilder.status(404).body("absent")
        } else {
            let value = previous[0].getFirst("x-mixed") ?? "missing"
            ctx.responseBuilder.body("${ctx.request.method} ${value}")
        }
    }
    let wire = String.fromUtf8(pipeline.written.toArray())
    expect(pipeline.writeSizes.size == 2, "pipeline_write_count")
    expect(wire.contains("\r\n\r\nHTTP/1.1 200 OK\r\n"), "pipeline_no_head_body")
    expect(wire.endsWith("\r\n\r\nPATCH first"), "pipeline_stable_headers")
    let empty = respondWith(get, 2) { ctx => ctx.responseBuilder.status(204).body("ignored") }
    let emptyWire = String.fromUtf8(empty.written.toArray())
    expect(emptyWire.endsWith("\r\n\r\n") && !emptyWire.contains("content-length:"), "no_content_framing")
}

func testKeepAliveOwnership(): Unit {
    // The first handler leaves a body to drain. The next request is already
    // in the same read window, and a later request forces a larger refill.
    let first = "POST / HTTP/1.1\r\nHost: first\r\nContent-Type: text/plain; x=A\r\nContent-Length: 3\r\nCookie: a\r\nCookie: b\r\n\r\nabc"
    let second = "GET / HTTP/1.1\r\nHost: second\r\ncontent-type: text/plain; x=a\r\n\r\n"
    let last = "GET / HTTP/1.1\r\nHost: last\r\nX-Pad: ${repeated("p", 6000)}\r\nConnection: close\r\n\r\n"
    let held = ArrayList<HttpContext>()
    let supplied = HttpHeaders()
    supplied.add("Content-Type", "text/plain")
    let socket = respondWith(first + second + last, 1 << 30) { ctx =>
        held.add(ctx)
        match (held.size) {
            case 1 => ctx.responseBuilder.setHeaders(supplied).body("one")
            case 2 => ctx.responseBuilder.status(201).body("two")
            case _ => ctx.responseBuilder.status(202).body("last")
        }
    }
    expect(held.size == 3, "pipeline_after_drain")
    if (held.size != 3) {
        return
    }
    expect(held[0].request.headers.getFirst("HOST") == "first", "retained_host")
    expect(held[0].request.headers.getFirst("content-type") == "text/plain; x=A", "retained_content_type")
    expect(held[1].request.headers.getFirst("Content-Type") == "text/plain; x=a", "exact_content_type")
    expect(held[2].request.headers.getFirst("Content-Type").isNone(), "absent_content_type")
    expect(held[0].request.headers.get("cookie").size == 2, "retained_cookie")
    expect(held[1].request.headers.getFirst("host") == "second", "retained_second")
    expect(held[2].request.headers.getFirst("X-Pad")?.size == 6000, "large_refill")
    expect(held[0].responseBuilder.build().headers.getFirst("content-length") == "3", "retained_builder")
    expect(supplied.getFirst("connection") == "keep-alive", "retained_supplied_headers")
    let wire = String.fromUtf8(socket.written.toArray())
    expect(wire.contains("oneHTTP/1.1 201") && wire.contains("twoHTTP/1.1 202"), "pipeline_boundaries")
    expect(wire.contains("content-length: 4\r\n") && wire.endsWith("\r\n\r\nlast"), "reset_wire_headers")
}

func testLargeResponseBodies(): Unit {
    let get = "GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"
    let body = repeated("abcd", 4096)
    let writer = respondWith(get, 256) { ctx =>
        ctx.responseBuilder.header("Content-Length", body.size.toString())
        HttpResponseWriter(ctx).write(body.toArray())
    }
    expect(String.fromUtf8(writer.written.toArray()).endsWith("\r\n\r\n${body}"), "large_writer")
    let stream = respondWith(get, 256) { ctx =>
        ctx.responseBuilder.header("Content-Length", body.size.toString()).body(SteppedInput(body + "extra", 5001))
    }
    expect(String.fromUtf8(stream.written.toArray()).endsWith("\r\n\r\n${body}"), "large_stream_limit")
    let raw = respondWith(get, 256) { ctx =>
        ctx.responseBuilder.header("Content-Length", body.size.toString()).body(body + "extra")
    }
    expect(String.fromUtf8(raw.written.toArray()).endsWith("\r\n\r\n${body}"), "large_raw_limit")
}

// Use a real socket so the Linux raw read, write and writev paths all run.
// The body is an unaligned slice with an incomplete final word.
func testTcpKeepAlive(): Unit {
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    let ready = AtomicBool(false)
    let text = repeated("abcd", 4097)
    let bytes = text.toArray()
    server.afterBind({ => ready.store(true) })
    server.distributor.register("/", { ctx =>
        if (ctx.request.headers.getFirst("host") == "small") {
            ctx.responseBuilder.body("ok")
        } else {
            ctx.responseBuilder.header("Content-Type", "text/plain").body(bytes[1..])
        }
    })
    let serving = spawn { server.serve() }
    try {
        for (_ in 0..1000 where !ready.load()) {
            sleep(Duration.millisecond * 5)
        }
        try (socket = TcpSocket("127.0.0.1", server.port)) {
            socket.connect(timeout: Duration.second * 5)
            socket.readTimeout = Duration.second * 5
            let small = "GET / HTTP/1.1\r\nHost: small\r\n\r\n"
            let large = "GET / HTTP/1.1\r\nHost: large\r\nConnection: close\r\n\r\n"
            socket.write((small + large).toArray())
            let reply = ArrayList<Byte>()
            let buf = Array<Byte>(511, repeat: 0)
            var n = socket.read(buf)
            while (n > 0) {
                reply.add(all: buf[..n])
                n = socket.read(buf)
            }
            let wire = String.fromUtf8(reply.toArray())
            expect(wire.contains("\r\n\r\nokHTTP/1.1 200 OK\r\n"), "tcp_pipeline_boundary")
            expect(wire.endsWith("\r\n\r\n" + text[1..]), "tcp_writev_slice")
        }
    } finally {
        server.close()
        serving.get()
    }
}

func testInvalidFields(): Unit {
    for ((name, field) in [("empty", ": x"), ("space", "x : y"), ("control", "x: \u{b}v"),
        ("duplicate", "hOst: b"), ("length", "content-length: "),
        ("conflict", "Content-Length: 1\r\nTransfer-Encoding: chunked")]) {
        let request = "GET / HTTP/1.1\r\nHost: a\r\n${field}\r\n\r\n"
        let socket = respond(request, 2, ["ok"])
        let wire = String.fromUtf8(socket.written.toArray())
        expect(wire.startsWith("HTTP/1.1 400 Bad Request\r\n"), "invalid_field_${name}")
    }
}

func hexSize(value: Int64): String {
    return value.format("x")
}

func testHttpWrite(): Unit {
    for (size in [1, 15, 16, 100, 4088, 4089, 4090, 4091, 4096, 8192]) {
        let body = repeated("0123456789", size * 3 / 10 + 1)
        let socket = upload(body, size)
        let wire = String.fromUtf8(socket.written.toArray())
        let expected = StringBuilder()
        var pos = 0
        while (pos < body.size) {
            let len = min(size, body.size - pos)
            expected.append("${hexSize(len)}\r\n${body[pos..pos + len]}\r\n")
            pos += len
        }
        expected.append(LAST_CHUNK)
        let split = (wire.indexOf("\r\n\r\n") ?? -4) + 4
        expect(wire[split..] == expected.toString(), "chunked_upload_wire_${size}")
        if (size <= 4000) {
            let chunk = size + hexSize(size).size + 4
            expect(socket.writeSizes.toArray().contains(chunk), "chunk_in_one_write_${size}")
        }
    }
}

main(): Int64 {
    testJsonValues()
    testJsonScalarsAndNames()
    testTypedJsonReads()
    testJsonErrors()
    testHttpRead()
    testHttpWrite()
    testServer()
    testFixedResponses()
    testKeepAliveOwnership()
    testLargeResponseBodies()
    testTcpKeepAlive()
    testInvalidFields()
    println("stdx_stream_scan_test: total=${totalChecks} failed=${failedChecks}")
    return if (failedChecks == 0) {
        0
    } else {
        1
    }
}
