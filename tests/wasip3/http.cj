// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.

import std.collection.ArrayList
import std.io.*
import stdx.encoding.url.UrlSyntaxException
import stdx.net.http.*

var failed = false

func check(ok: Bool, label: String) {
    println("CHECK ${label} = ${ok}")
    if (!ok) {
        failed = true
    }
}

func rejected(client: Client, req: HttpRequest): Bool {
    try {
        client.send(req)
    } catch (_: HttpException) {
        return true
    }
    false
}

func readAll(response: HttpResponse): Array<Byte> {
    let output = ByteBuffer()
    let chunk = Array<Byte>(1009, repeat: 0)
    while (true) {
        let n = response.body.read(chunk)
        if (n == 0) {
            break
        }
        output.write(chunk[..n])
    }
    response.close()
    output.bytes()
}

main(args: Array<String>) {
    let base = args[0]
    let client = ClientBuilder().readTimeout(Duration.second * 5).build()

    if (args.size > 1 && args[1] == "--expect-unwired") {
        check(rejected(client, HttpRequestBuilder().get().url(base + "/empty").build()), "unwired rejected")
        if (failed) {
            throw Exception("Unwired check failed")
        }
        println("PASS wasi:http@0.3.0 unwired guard")
        return
    }

    check(rejected(client, HttpRequestBuilder().url(base).connect().build()), "CONNECT")
    check(rejected(client, HttpRequestBuilder().url(base).trace().body("x").build()), "TRACE")
    check(rejected(client, HttpRequestBuilder().url(base).header("Upgrade", "test").build()), "Upgrade")
    check(rejected(client, HttpRequestBuilder().url("ftp://localhost/").build()), "scheme")
    let credentials = HttpRequestBuilder().url("http://:password@example.com/").readTimeout(Duration.Zero).build()
    try {
        check(rejected(client, credentials), "password without username")
    } catch (_: HttpTimeoutException) {
        check(false, "password without username")
    }
    for (escape in ["%zz", "%00"]) {
        var invalid = false
        try {
            client.get(base + "/invalid?q=" + escape)
        } catch (_: UrlSyntaxException) {
            invalid = true
        }
        check(invalid, "invalid query ${escape}")
    }

    check(rejected(client, HttpRequestBuilder().url(base).post().header("Content-Length", "9").body("bad").build()),
        "Content-Length")

    let get = HttpRequestBuilder().get().url(base + "/empty?q=a%2Fb#fragment").build()
    let empty = client.send(get)
    check(empty.status == 204 && readAll(empty).isEmpty(), "GET 204")

    let payload = Array<Byte>(131073, {i => UInt8(i % 256)})
    let post = HttpRequestBuilder().post().url(base + "/echo")
        .header("X-Order", "one").header("x-order", "two")
        .header("X-Custom-P3", "wasip3-async")
        .body(ByteBuffer(payload)).build()
    let echo = client.send(post)
    check(echo.status == 201, "POST 201")
    check(echo.headers.get("Set-Cookie").toArray() == ["a=1", "b=2"], "duplicate response headers")
    check(echo.headers.getFirst("X-Echo-Custom") == Some("wasip3-async"), "custom request/response header")
    check(echo.bodySize == Some(payload.size) && readAll(echo) == payload, "binary echo")

    try {
        let early = client.send(HttpRequestBuilder().post().url(base + "/reject")
            .writeTimeout(Duration.second * 2).body(Array<Byte>(8 * 1024 * 1024, repeat: 1)).build())
        check(early.status == 413 && String.fromUtf8(readAll(early)) == "too large", "early POST 413")
    } catch (e: Exception) {
        println(e.message)
        check(false, "early POST 413")
    }

    var truncated = false
    try {
        client.get(base + "/truncated")
    } catch (_: ConnectionException) {
        truncated = true
    }
    check(truncated, "truncated response")

    let chunked = client.get(base + "/trailers")
    check(chunked.status == 200 && String.fromUtf8(readAll(chunked)) == "ok", "chunked response with trailers")

    for (path in ["/slow", "/slow-body"]) {
        var timedOut = false
        try {
            client.send(HttpRequestBuilder().url(base + path).readTimeout(Duration.millisecond * 150).build())
        } catch (_: HttpTimeoutException) {
            timedOut = true
        }
        check(timedOut, "request timeout ${path}")
    }

    var uploadTimedOut = false
    try {
        client.send(HttpRequestBuilder().post().url(base + "/stall-upload")
            .writeTimeout(Duration.millisecond * 150).body(Array<Byte>(8 * 1024 * 1024, repeat: 2)).build())
    } catch (_: HttpTimeoutException) {
        uploadTimedOut = true
    }
    check(uploadTimedOut, "upload writeTimeout /stall-upload")

    // Concurrent async HTTP requests via spawn: all 4 fibers issue overlapping multi-chunk (48 KiB)
    // POST requests through CjWasmWasip3's scheduler and waitable-set to a 4-party server barrier.
    let concurrentSize = 49152
    let tasks = ArrayList<Future<String>>()
    for (idx in 0..4) {
        let id = idx
        tasks.add(spawn {
            let body = Array<Byte>(concurrentSize, repeat: UInt8(id + 1))
            let req = HttpRequestBuilder().post().url(base + "/concurrent/${id}")
                .header("X-Spawn-Id", "${id}")
                .body(body).build()
            let resp = client.send(req)
            "${resp.status}:" + String.fromUtf8(readAll(resp))
        })
    }
    var allConcurrentOk = true
    for (idx in 0..4) {
        let got = tasks[idx].get()
        if (got != "200:ack-${idx}:${concurrentSize}") {
            println("unexpected concurrent[${idx}] = ${got}")
            allConcurrentOk = false
        }
    }
    check(allConcurrentOk, "concurrent spawn HTTP x4")

    let missing = client.get(base + "/missing")
    check(missing.status == 404 && String.fromUtf8(readAll(missing)) == "missing", "404 after concurrent and timeout")

    client.close()
    check(rejected(client, get), "closed")
    if (failed) {
        throw Exception("WASI 0.3 Client.send assertions failed")
    }
    println("PASS wasi:http@0.3.0 Client.send")
}
