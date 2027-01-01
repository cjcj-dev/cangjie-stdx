/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Build with cjc -O2 against the stdx libraries under test. Times JSON writing, URL
// parsing and complete loopback exchanges. Reports median process CPU time, which
// includes GC and stays usable on a busy host, followed by median elapsed time.
import std.collection.*
import std.io.*
import std.net.*
import std.sort.*
import std.sync.AtomicBool
import std.time.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*
import stdx.encoding.url.*
import stdx.log.LogLevel
import stdx.net.http.*

// Process CPU time in microseconds.
foreign func clock(): Int64

func measure(name: String, iterations: Int64, fn: () -> Int64): Unit {
    var sink = 0
    for (_ in 0..iterations / 2) { sink += fn() }
    let cpu = Array<Int64>(7, repeat: 0)
    let wall = Array<Int64>(7, repeat: 0)
    for (s in 0..7) {
        let start = MonoTime.now()
        let used = unsafe { clock() }
        for (_ in 0..iterations) { sink += fn() }
        cpu[s] = (unsafe { clock() } - used) * 1000
        wall[s] = (MonoTime.now() - start).toNanoseconds()
    }
    cpu.sort()
    wall.sort()
    let count = Float64(iterations)
    println("BENCH ${name} ${Float64(cpu[3]) / count} ns cpu ${Float64(wall[3]) / count} ns wall ${sink % 10}")
}

func record(i: Int64): JsonObject {
    let o = JsonObject()
    o.put("id", JsonInt(i * 7919 + 100000))
    o.put("username", JsonString("user_account_profile_${i}"))
    o.put("email", JsonString("first.last.${i}@example.organization.internal"))
    o.put("active", JsonBool(i % 2 == 0))
    o.put("bio", JsonString("Plain description text of ordinary length for record number ${i}."))
    return o
}

func writeRecords(count: Int64): Int64 {
    let out = ByteBuffer()
    let w = JsonWriter(out)
    w.startArray()
    for (i in 0..count) {
        w.startObject()
        w.writeName("id").writeValue(i * 7919 + 100000)
        w.writeName("username").writeValue("user_account_profile_name")
        w.writeName("email").writeValue("first.last.name@example.organization.internal")
        w.writeName("active").writeValue(true)
        w.writeName("bio").writeValue("Plain description text of ordinary length for this record.")
        w.endObject()
    }
    w.endArray()
    w.flush()
    return out.remainLength
}

func serve(name: String, port: UInt16, target: String, tail: String, depth: Int64, rounds: Int64): Unit {
    let one = "GET ${target} HTTP/1.1\r\nHost: api.example.org\r\nUser-Agent: client/1.1\r\nAccept: */*\r\n\r\n"
    let packet = (one * depth).toArray()
    let buffer = Array<Byte>(1 << 20, repeat: 0)
    try (sock = TcpSocket("127.0.0.1", port)) {
        sock.connect()
        sock.readTimeout = Duration.second * 10
        sock.write(one.toArray())
        var size = 0
        while (!unsafe { String.fromUtf8Unchecked(buffer[0..size]) }.endsWith(tail)) { size += sock.read(buffer[size..]) }
        let total = size * depth
        measure("${name}_d${depth}", rounds) { =>
            sock.write(packet)
            var used = 0
            while (used < total) {
                let n = sock.read(buffer[used..])
                if (n <= 0) { throw Exception("Incomplete response") }
                used += n
            }
            used
        }
    }
}

// Pass "json" to skip the loopback exchanges.
main(args: Array<String>): Unit {
    let small = record(1)
    let list = JsonArray()
    for (i in 0..40) { list.add(record(i)) }
    let long = JsonString("The quick brown fox jumps over the lazy dog; 0123456789. " * 40)
    let unicode = JsonString("\u{4F60}\u{597D}\u{4E16}\u{754C}\u{FF0C}caf\u{E9} " * 40)
    let dense = JsonString("a\"b\\c\nd&e\t" * 40)
    let numbers = JsonArray()
    for (i in 0..200) { numbers.add(JsonInt(i * i * i * 1009 - 50000)) }
    measure("json_small_object", 100000) { => small.toString().size }
    measure("json_records_40", 4000) { => list.toString().size }
    measure("json_long_string", 50000) { => long.toString().size }
    measure("json_unicode", 50000) { => unicode.toString().size }
    measure("json_escape_dense", 50000) { => dense.toString().size }
    measure("json_ints_200", 10000) { => numbers.toString().size }
    measure("writer_records_40", 4000) { => writeRecords(40) }
    let text = "The quick brown fox jumps over the lazy dog; 0123456789. " * 40
    measure("writer_long_string", 50000) { =>
        let out = ByteBuffer()
        let w = JsonWriter(out)
        w.writeValue(text)
        w.flush()
        out.remainLength
    }
    measure("url_path", 300000) { => URL.parse("/api/v1/users/list").path.size }
    measure("url_query", 300000) { => URL.parse("/api/v1/users/list?page=2&limit=50&sort=name").path.size }

    if (args.size > 0 && args[0] == "json") { return }
    let ready = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    server.distributor.register("/api/v1/users/ping", { ctx => ctx.responseBuilder.body("pong!") })
    server.distributor.register("/api/v1/users/list", { ctx =>
        ctx.responseBuilder.header("content-type", "application/json").body(list.toString())
    })
    let serving = spawn { server.serve() }
    for (_ in 0..1000 where !ready.load()) { sleep(Duration.millisecond * 2) }
    let query = "?page=2&limit=50&sort=name"
    serve("http_path", server.port, "/api/v1/users/ping", "pong!", 1, 8000)
    serve("http_path", server.port, "/api/v1/users/ping", "pong!", 32, 1500)
    serve("http_query", server.port, "/api/v1/users/ping" + query, "pong!", 1, 8000)
    serve("http_query", server.port, "/api/v1/users/ping" + query, "pong!", 32, 1500)
    serve("http_json_query", server.port, "/api/v1/users/list" + query, "}]", 1, 4000)
    server.close()
    serving.get()
}
