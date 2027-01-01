/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Public regression test for JSON word scanning, integer formatting and origin-form
// query targets. Build with cjc against the stdx libraries under test.
// Expected escapes come from bytewise reference writers. URL results are compared
// with the full parser, which an empty fragment always selects.
import std.collection.*
import std.io.*
import std.net.*
import std.sync.*
import std.time.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*
import stdx.encoding.url.*
import stdx.log.LogLevel
import stdx.net.http.*

var checks: Int64 = 0
var failures: Int64 = 0

func expect(cond: Bool, label: String): Unit {
    checks++
    if (!cond) {
        failures++
        if (failures <= 40) { println("FAIL: ${label}") }
    }
}

let HEX = "0123456789abcdef".toArray()

func reference(raw: Array<Byte>, extraEscapes: String): Array<Byte> {
    let out = ArrayList<Byte>()
    out.add(b'"')
    for (b in raw) {
        let short: Byte = match (b) {
            case b'\b' => b'b'
            case b'\t' => b't'
            case b'\n' => b'n'
            case b'\f' => b'f'
            case b'\r' => b'r'
            case b'"' => b'"'
            case b'\\' => b'\\'
            case _ => 0
        }
        var special = b < 32 || b == 127
        for (e in extraEscapes) {
            if (e == b) { special = true }
        }
        if (short != 0) {
            out.add(b'\\')
            out.add(short)
        } else if (special) {
            out.add(all: "\\u00".toArray())
            out.add(HEX[Int64(b >> 4)])
            out.add(HEX[Int64(b & 15)])
        } else {
            out.add(b)
        }
    }
    out.add(b'"')
    return out.toArray()
}

func streamed(value: String, htmlSafe: Bool): Array<Byte> {
    let out = ByteBuffer()
    let w = JsonWriter(out)
    var config = WriteConfig.compact
    config.htmlSafe = htmlSafe
    w.writeConfig = config
    w.writeValue(value)
    w.flush()
    return readToEnd(out)
}

func checkString(raw: Array<Byte>, label: String): Unit {
    let s = unsafe { String.fromUtf8Unchecked(raw) }
    let safe = reference(raw, "&")
    let plain = reference(raw, "")
    let v = JsonString(s)
    let obj = JsonObject()
    obj.put(s, v)
    let arr = JsonArray()
    arr.add(v)
    arr.add(v)
    let joined = ArrayList<Byte>()
    joined.add(b'{')
    joined.add(all: safe)
    joined.add(b':')
    joined.add(all: safe)
    joined.add(b'}')
    expect(obj.toString().toArray() == joined.toArray(), "object ${label}")
    joined.clear()
    joined.add(b'[')
    joined.add(all: safe)
    joined.add(b',')
    joined.add(all: safe)
    joined.add(b']')
    expect(arr.toString().toArray() == joined.toArray(), "array ${label}")
    expect(v.toString().toArray() == safe, "string ${label}")
    expect(v.toStringWithoutEscaping().toArray() == plain, "plain ${label}")
    expect(streamed(s, false) == plain, "stream ${label}")
    expect(streamed(s, true) == reference(raw, "<>&='"), "stream html ${label}")
}

func testStrings(): Unit {
    // Every byte at every word offset, on both sides of the scan thresholds.
    for (b in 0..256) {
        for (offset in 0..=33) {
            let raw = Array<Byte>(offset + 1 + b % 11, repeat: b'a')
            raw[offset] = UInt8(b)
            checkString(raw, "byte ${b} at ${offset}")
        }
    }
    for (size in 0..=70) {
        checkString(Array<Byte>(size, repeat: b'z'), "clean ${size}")
        checkString(Array<Byte>(size, repeat: b'"'), "dirty ${size}")
        checkString(Array<Byte>(size, {i => UInt8((i * 37 + size) % 256)}), "mixed ${size}")
    }
    for (size in [3490, 3499, 3500, 3501, 4080, 4094, 4095, 4096, 4097, 9000]) {
        checkString(Array<Byte>(size, repeat: b'q'), "long ${size}")
        checkString(Array<Byte>(size, {i => if (i % 29 == 7) { b'\n' } else { b'p' }}), "long escaped ${size}")
        checkString(Array<Byte>(size, {i => if (i == size - 1) { 1 } else { b'?' }}), "long tail ${size}")
    }
    let texts = ["\u{4F60}\u{597D}\u{4E16}\u{754C} \"quoted\" \u{1F600} & <b>='x'", "caf\u{E9} \u{2028}\u{2029}\u{7F} end",
        "\u{1F600}" * 12, "plain ascii text ? with ; many : safe , symbols / and @ more"]
    for (text in texts) {
        checkString(text.toArray(), text)
        let encoded = JsonString(text).toString()
        expect(JsonValue.fromStr(encoded).asString().getValue() == text, "round trip ${text}")
    }
}

func testNumbers(): Unit {
    let values = ArrayList<Int64>([Int64.Min, Int64.Min + 1, Int64.Max, Int64.Max - 1, 0, -1, 1])
    var power: Int64 = 1
    for (_ in 0..18) {
        power *= 10
        values.add(all: [power, power - 1, power + 1, -power, 1 - power, -1 - power])
    }
    for (i in -1100..1100) { values.add(i) }
    let arr = JsonArray()
    let text = StringBuilder("[")
    for (i in 0..values.size) {
        let n = values[i]
        arr.add(JsonInt(n))
        if (i > 0) { text.append(",") }
        text.append(n.toString())
        let single = JsonArray()
        single.add(JsonInt(n))
        expect(single.toString() == "[${n}]", "int ${n}")
    }
    text.append("]")
    expect(arr.toString() == text.toString(), "int array")
    let mixed = JsonArray()
    mixed.add(JsonBool(true))
    mixed.add(JsonBool(false))
    mixed.add(JsonNull())
    mixed.add(JsonFloat(-1.5))
    mixed.add(JsonObject())
    mixed.add(JsonArray())
    expect(mixed.toString() == "[true,false,null,-1.5,{},[]]", "literals")
}

func show(value: ?String): String {
    match (value) {
        case Some(v) => "Some(${v})"
        case None => "None"
    }
}

func describe(target: String): String {
    let url = try { URL.parse(target) } catch (_: Exception) { return "rejected" }
    let query = try { show(url.query) } catch (_: Exception) { "bad query" }
    let form = try { "${show(url.queryForm.get("a"))}/${url.queryForm.getAll("a").size}" } catch (_: Exception) { "bad form" }
    return "${url.scheme}|${url.host}|${url.path}|${url.rawPath}|${show(url.rawQuery)}|${query}|${form}"
}

func testUrls(): Unit {
    let paths = ["/", "/a", "/a/b.json", "/a//b", "/a/../b", "/a:b@c", "/%2F", "/%zz", "/%", "/\u{4F60}", "//host/a", "/a b", "/[x]", "a", "",
        "/a\\b", "/a|b"]
    let queries = ["", "?", "?a=1", "?a=1&a=2&b", "?a=%20+x", "?a=%zz", "?a=%", "?a?b=/c", "?a=\u{4F60}", "?a=b c", "?a=[1]", "?a=//h:1@x", "?a\\b",
        "?a=%E4%BD%A0", "?&&=&a", "?a=%00", "?a='<>\""]
    for (path in paths) {
        for (query in queries) {
            let target = path + query
            expect(describe(target) == describe(target + "#"), "url ${target}")
            if (!target.isEmpty()) {
                let url = try { Some(URL.parse(target)) } catch (_: Exception) { Option<URL>.None }
                if (let Some(u) <- url) { expect(u.toString() + "#" == URL.parse(target + "#").toString(), "text ${target}") }
            }
        }
    }
    for (b in 0..128) {
        let c = unsafe { String.fromUtf8Unchecked([UInt8(b)]) }
        if (b != 35) {
            for (target in ["/p${c}q?a=1", "/p?a=1${c}2", "/${c}?a", "/p?${c}"]) {
                expect(describe(target) == describe(target + "#"), "url byte ${b}")
            }
        }
    }
    let url = URL.parse("/items?a=1&b=two#frag?x")
    expect(url.path == "/items" && show(url.rawQuery) == "Some(a=1&b=two)" && show(url.fragment) == "Some(frag?x)", "fragment")
}

func exchange(sock: TcpSocket, request: String): String {
    sock.write(request.toArray())
    let buffer = Array<Byte>(8192, repeat: 0)
    var used = 0
    while (true) {
        let n = sock.read(buffer[used..])
        if (n <= 0) { break }
        used += n
        let text = unsafe { String.fromUtf8Unchecked(buffer[0..used]) }
        if (let Some(end) <- text.indexOf("\r\n\r\n")) {
            let head = text[0..end]
            let at = head.indexOf("content-length: ") ?? throw Exception("Missing length: ${head}")
            var length = 0
            var i = at + 16
            while (i < head.size && head[i] >= b'0' && head[i] <= b'9') {
                length = length * 10 + Int64(head[i] - b'0')
                i++
            }
            if (used >= end + 4 + length) { return text[9..12] + " " + text[end + 4..end + 4 + length] }
        }
    }
    throw Exception("Connection closed")
}

func testServer(): Unit {
    let ready = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    for (route in 0..8) {
        server.distributor.register("/api/r${route}", { ctx =>
            let url = ctx.request.url
            let reply = JsonObject()
            reply.put("route", JsonInt(route))
            reply.put("path", JsonString(url.path))
            reply.put("query", JsonString(url.rawQuery ?? "none"))
            reply.put("id", JsonString(url.queryForm.get("id") ?? "none"))
            ctx.responseBuilder.header("content-type", "application/json").body(reply.toString())
        })
    }
    let serving = spawn { server.serve() }
    for (_ in 0..1000 where !ready.load()) { sleep(Duration.millisecond * 2) }
    let port = server.port
    let clients = ArrayList<Future<Int64>>()
    for (client in 0..16) {
        clients.add(spawn {
            var bad = 0
            try (sock = TcpSocket("127.0.0.1", port)) {
                sock.connect()
                sock.readTimeout = Duration.second * 10
                for (i in 0..200) {
                    let route = (client + i) % 8
                    // Requests without a query follow requests with one on each connection.
                    let (target, path, query, id) = match (i % 4) {
                        case 0 => ("/api/r${route}?id=c${client}-${i}&x=1", "/api/r${route}", "id=c${client}-${i}\\u0026x=1", "c${client}-${i}")
                        case 1 => ("/api/r${route}", "/api/r${route}", "none", "none")
                        case 2 => ("/api/r${route}?", "/api/r${route}", "", "none")
                        case _ => ("/api//./r${route}?id=${i}", "/api//./r${route}", "id=${i}", "${i}")
                    }
                    let got = exchange(sock, "GET ${target} HTTP/1.1\r\nHost: localhost\r\n\r\n")
                    if (got != "200 {\"route\":${route},\"path\":\"${path}\",\"query\":\"${query}\",\"id\":\"${id}\"}") {
                        if (bad == 0) { println("BAD ${target} -> ${got}") }
                        bad++
                    }
                }
                if (!exchange(sock, "GET /missing?id=1 HTTP/1.1\r\nHost: localhost\r\n\r\n").startsWith("404")) { bad++ }
            }
            bad
        })
    }
    for (client in 0..16) { expect(clients[client].get() == 0, "client ${client}") }
    for (target in ["/%zz?a=1", "/a|b?a=1", "/a?b\\c", "?a=1"]) {
        try (sock = TcpSocket("127.0.0.1", port)) {
            sock.connect()
            sock.readTimeout = Duration.second * 10
            expect(exchange(sock, "GET ${target} HTTP/1.1\r\nHost: localhost\r\n\r\n").startsWith("400"), "reject ${target}")
        }
    }
    server.close()
    serving.get()
}

main(): Int64 {
    testStrings()
    testNumbers()
    testUrls()
    testServer()
    println("checks=${checks} failures=${failures}")
    return if (failures == 0) { 0 } else { 1 }
}
