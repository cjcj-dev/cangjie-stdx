// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.

import std.io.*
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
    check(rejected(client, HttpRequestBuilder().url(base).connect().build()), "CONNECT")
    check(rejected(client, HttpRequestBuilder().url(base).trace().body("x").build()), "TRACE")
    check(rejected(client, HttpRequestBuilder().url(base).header("Upgrade", "test").build()), "Upgrade")
    check(rejected(client, HttpRequestBuilder().url("ftp://localhost/").build()), "scheme")

    check(rejected(client, HttpRequestBuilder().url(base).post().header("Content-Length", "9").body("bad").build()),
        "Content-Length")
    let get = HttpRequestBuilder().get().url(base + "/empty?q=a%2Fb#fragment").build()
    let empty = client.send(get)
    check(empty.status == 204 && readAll(empty).isEmpty(), "GET 204")
    let payload = Array<Byte>(131073, {i => UInt8(i % 256)})
    let post = HttpRequestBuilder().post().url(base + "/echo")
        .header("X-Order", "one").header("x-order", "two")
        .body(ByteBuffer(payload)).build()
    let echo = client.send(post)
    check(echo.status == 201, "POST 201")
    check(echo.headers.get("Set-Cookie").toArray() == ["a=1", "b=2"], "duplicate response headers")
    check(echo.bodySize == Some(payload.size) && readAll(echo) == payload, "binary echo")

    for (path in ["/slow", "/slow-body"]) {
        var timedOut = false
        try {
            client.send(HttpRequestBuilder().url(base + path).readTimeout(Duration.millisecond * 150).build())
        } catch (_: HttpTimeoutException) {
            timedOut = true
        }
        check(timedOut, "request timeout ${path}")
    }
    let missing = client.get(base + "/missing")
    check(missing.status == 404 && String.fromUtf8(readAll(missing)) == "missing", "404 after timeout")
    client.close()
    check(rejected(client, get), "closed")
    if (failed) {
        throw Exception("Client.send assertions failed")
    }
    println("PASS wasi:http Client.send")
}
