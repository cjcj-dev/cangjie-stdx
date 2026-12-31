/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Microbenchmark for v0.0.10 P0 stdx HTTP/1.1 & JSON performance upgrades.
// Runs N=7 measured batches after warmup and reports median ns/op and ops/sec.
import std.collection.*
import std.io.*
import std.net.*
import std.sort.*
import std.sync.*
import std.time.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*
import stdx.log.*
import stdx.net.http.*

// Process CPU time in microseconds (including GC), matching encoding_logger_bench.cj.
foreign func clock(): Int64

private func benchMedian(name: String, batches: Int64, itersPerBatch: Int64, warmup: Int64, fn: () -> Int64): Unit {
    var sink: Int64 = 0
    for (_ in 0..warmup) {
        sink += fn()
    }
    let samples = Array<Int64>(batches, repeat: 0)
    for (b in 0..batches) {
        let t0 = unsafe { clock() }
        for (_ in 0..itersPerBatch) {
            sink += fn()
        }
        samples[b] = (unsafe { clock() } - t0) * 1000
    }
    samples.sort()
    let medNs = samples[batches / 2]
    let nsPerOp = Float64(medNs) / Float64(itersPerBatch)
    let opsPerSec = Float64(itersPerBatch) * 1_000_000_000.0 / Float64(medNs)
    println("BENCH ${name} N=${batches} iters=${itersPerBatch} median_ns=${medNs} ns_per_op=${nsPerOp} ops_per_sec=${opsPerSec} sink=${sink}")
}

private func buildRecordsJson(count: Int64): String {
    let sb = StringBuilder(count * 160)
    sb.append("[")
    for (i in 0..count) {
        if (i > 0) { sb.append(",") }
        sb.append("{\"id\":")
        sb.append(i * 17 + 1000)
        sb.append(",\"username\":\"user_account_profile_name_")
        sb.append(i)
        sb.append("\",\"email\":\"benchmark.user.")
        sb.append(i)
        sb.append("@example.organization.internal\",\"active\":true,\"score\":98.625,\"role\":\"standard_member\",\"region\":\"us-east-1\"}")
    }
    sb.append("]")
    return sb.toString()
}

private func buildPrettyJson(count: Int64): String {
    let sb = StringBuilder(count * 240)
    sb.append("[\n")
    for (i in 0..count) {
        if (i > 0) { sb.append(",\n") }
        sb.append("    {\n")
        sb.append("        \"id\": ")
        sb.append(i * 31 + 100)
        sb.append(",\n")
        sb.append("        \"title\": \"A moderately long plain ASCII description string for SWAR scanner throughput testing number ")
        sb.append(i)
        sb.append("\",\n")
        sb.append("        \"endpoint\": \"/api/v2/workspaces/projects/items/details/")
        sb.append(i)
        sb.append("\",\n")
        sb.append("        \"enabled\": true,\n")
        sb.append("        \"retries\": 42\n")
        sb.append("    }")
    }
    sb.append("\n]")
    return sb.toString()
}

private func buildLongStringsJson(): String {
    let longStr = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-/." * 6
    let sb = StringBuilder(8192)
    sb.append("{")
    for (i in 0..16) {
        if (i > 0) { sb.append(",") }
        sb.append("\"field_long_ascii_key_")
        sb.append(i)
        sb.append("\":\"")
        sb.append(longStr)
        sb.append("\"")
    }
    sb.append("}")
    return sb.toString()
}

private func benchJson(): Unit {
    let compact = #"{"id":12345,"user":"alice_wonderland","active":true,"score":3.75,"tags":["fast","blue","green",null],"nested":{"url":"https://example.com/api/v1/orders?q=hi&lang=en","msg":"plain ascii message body for json parser","items":[1,2,3,4,5,6,7,8]}}"#
    let longStrs = buildLongStringsJson()
    let records = buildRecordsJson(40)
    let pretty = buildPrettyJson(25)

    benchMedian("json_dom_compact", 7, 10000, 1000) { =>
        JsonValue.fromStr(compact).asObject().size()
    }
    benchMedian("json_dom_long_strings", 7, 4000, 400) { =>
        JsonValue.fromStr(longStrs).asObject().size()
    }
    benchMedian("json_dom_records_40", 7, 500, 50) { =>
        JsonValue.fromStr(records).asArray().size()
    }
    benchMedian("json_dom_pretty_25", 7, 800, 80) { =>
        JsonValue.fromStr(pretty).asArray().size()
    }

    let longBytes = longStrs.toArray()
    let recBytes = records.toArray()
    let prettyBytes = pretty.toArray()

    benchMedian("json_stream_long_strings", 7, 6000, 600) { =>
        let buf = ByteBuffer()
        buf.write(longBytes)
        let r = JsonReader(buf)
        r.startObject()
        var total: Int64 = 0
        while (r.peek() != Some(JsonToken.EndObject)) {
            let k = r.readName()
            let v = r.readValue<String>()
            total += k.size + v.size
        }
        r.endObject()
        total
    }

    benchMedian("json_stream_records_40", 7, 800, 80) { =>
        let buf = ByteBuffer()
        buf.write(recBytes)
        let r = JsonReader(buf)
        r.startArray()
        var total: Int64 = 0
        while (r.peek() != Some(JsonToken.EndArray)) {
            r.startObject()
            while (r.peek() != Some(JsonToken.EndObject)) {
                let k = r.readName()
                match (k) {
                    case "id" => total += r.readValue<Int64>()
                    case "active" => if (r.readValue<Bool>()) { total += 1 }
                    case "score" => total += Int64(r.readValue<Float64>())
                    case _ => total += r.readValue<String>().size
                }
            }
            r.endObject()
        }
        r.endArray()
        total
    }

    benchMedian("json_stream_raw_bytes", 7, 3000, 300) { =>
        let buf = ByteBuffer()
        buf.write(prettyBytes)
        let r = JsonReader(buf)
        r.readValueBytes().size
    }

    benchMedian("json_stream_skip", 7, 4000, 400) { =>
        let buf = ByteBuffer()
        buf.write(prettyBytes)
        let r = JsonReader(buf)
        r.skip()
        1
    }
}

private func benchHttp(): Unit {
    benchMedian("http_headers_add_get", 7, 30000, 3000) { =>
        let h = HttpHeaders()
        h.add("Host", "api.example.com:8080")
        h.add("Connection", "keep-alive")
        h.add("User-Agent", "bench-client/1.0")
        h.add("Accept", "application/json")
        h.add("Accept-Encoding", "gzip, deflate")
        h.add("Content-Type", "application/json; charset=utf-8")
        h.add("X-Request-Id", "req-0123456789abcdef")
        var n = 0
        if (let Some(v) <- h.getFirst("host")) { n += v.size }
        if (let Some(v) <- h.getFirst("content-type")) { n += v.size }
        if (let Some(v) <- h.getFirst("x-request-id")) { n += v.size }
        n
    }

    let ready = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    let bodyBytes = "OK-payload-0123456789".toArray()
    server.distributor.register("/api/v1/items/status", { ctx =>
        ctx.responseBuilder.body(bodyBytes)
    })
    let loop = spawn { server.serve() }
    try {
        for (_ in 0..1000 where !ready.load()) { sleep(Duration.millisecond * 2) }
        let oneReq = "GET /api/v1/items/status HTTP/1.1\r\n" +
            "Host: api.example.com:8080\r\n" +
            "Connection: keep-alive\r\n" +
            "User-Agent: Mozilla/5.0 bench-client\r\n" +
            "Accept: application/json\r\n" +
            "Accept-Encoding: gzip, br\r\n" +
            "Cookie: session=abcdef1234567890; theme=dark\r\n" +
            "X-Request-Id: trace-9876543210fedcba\r\n\r\n"
        let pipeDepth = 16
        let pipeReq = (oneReq * pipeDepth).toArray()
        let respBuf = Array<Byte>(8192, repeat: 0)

        try (sock = TcpSocket("127.0.0.1", server.port)) {
            sock.connect()
            sock.readTimeout = Duration.second * 5
            let marker = "OK-payload-0123456789"
            benchMedian("http1_pipelined_16req", 7, 250, 30) { =>
                sock.write(pipeReq)
                var got = 0
                var totalBytes = 0
                while (got < pipeDepth) {
                    let n = sock.read(respBuf)
                    if (n <= 0) { throw Exception("EOF") }
                    totalBytes += n
                    let s = unsafe { String.fromUtf8Unchecked(respBuf[..n]) }
                    var idx = 0
                    while (let Some(pos) <- s.indexOf(marker, idx)) {
                        got++
                        idx = pos + marker.size
                    }
                }
                totalBytes
            }
        }
    } finally {
        server.close()
        loop.get()
    }
}

main(): Unit {
    benchJson()
    benchHttp()
}
