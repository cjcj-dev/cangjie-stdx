/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// End-to-end HTTP/2 HPACK regression test exercising static/dynamic table hits,
// dynamic table eviction, duplicate names/values, oversized headers, Huffman and
// raw string encoding, and multi-byte integer prefixes.
// Usage: hpack_fastpath_test <cert.pem> <key.pem>

import std.fs.*
import std.io.*
import std.sync.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.log.*
import stdx.net.http.*
import stdx.net.tls.*
import stdx.net.tls.common.*

func readText(path: String): String {
    String.fromUtf8(File.readFrom(path))
}

main(args: Array<String>): Int64 {
    var srvTls = TlsServerConfig(
        X509Certificate.decodeFromPem(readText(args[0])),
        GeneralPrivateKey.decodeFromPem(readText(args[1]))
    )
    srvTls.supportedAlpnProtocols = ["h2"]

    let server = ServerBuilder()
        .addr("127.0.0.1")
        .port(0)
        .tlsConfig(srvTls)
        .headerTableSize(1024)
        .build()
    server.logger.level = LogLevel.OFF

    let bigBuf = StringBuilder()
    for (_ in 0..200) {
        bigBuf.append("0123456789")
    }
    let oversizedVal = bigBuf.toString() // 2000 bytes > 1024 headerTableSize

    server.distributor.register("/hpack", { ctx =>
        let reqId = ctx.request.headers.getFirst("x-req-id") ?? ""
        let dupA = ctx.request.headers.getFirst("x-dup-static") ?? ""
        let rawH = ctx.request.headers.getFirst("x-raw-str") ?? ""
        let overH = ctx.request.headers.getFirst("x-oversized") ?? ""
        if (overH != oversizedVal) {
            ctx.responseBuilder.status(500).body("oversized mismatch")
            return
        }
        ctx.responseBuilder
            .status(200)
            .header("x-echo-id", reqId)
            .header("x-echo-dup", dupA)
            .header("x-echo-raw", rawH)
            .header("x-oversized-resp", oversizedVal)
            .header("x-evict-a", "evict-payload-alpha-${reqId}")
            .header("x-evict-b", "evict-payload-beta-${reqId}")
            .header("cache-control", "no-cache")
            .body("ok-${reqId}")
    })

    let bound = AtomicBool(false)
    server.afterBind({ => bound.store(true) })
    let srvFut = spawn { server.serve() }
    while (!bound.load()) {
        sleep(Duration.millisecond * 5)
    }
    let port = server.port

    var cliTls = TlsClientConfig()
    cliTls.verifyMode = TrustAll
    cliTls.supportedAlpnProtocols = ["h2"]
    let client = ClientBuilder()
        .tlsConfig(cliTls)
        .headerTableSize(1024)
        .build()

    // Use ASCII characters whose Huffman codes exceed 8 bits (e.g. '~', '^', '|')
    // to exercise the raw (non-Huffman) string path alongside Huffman strings.
    let rawStr = "~~~~^^^^||||~~~~^^^^||||"

    try {
        for (i in 0..80) {
            let reqId = "req-${i}"
            let dupVal = if (i % 3 == 0) { "repeated-val" } else { "unique-${i}" }
            let req = HttpRequestBuilder()
                .version(HTTP2_0)
                .get()
                .url("https://127.0.0.1:${port}/hpack?n=${i}")
                .header("x-req-id", reqId)
                .header("x-dup-static", dupVal)
                .header("x-raw-str", rawStr)
                .header("x-oversized", oversizedVal)
                .header("accept", "application/json")
                .header("cache-control", "no-cache")
                .build()
            let resp = client.send(req)
            if (resp.status != 200) {
                throw Exception("iter ${i}: bad status ${resp.status}")
            }
            if ((resp.headers.getFirst("x-echo-id") ?? "") != reqId) {
                throw Exception("iter ${i}: x-echo-id mismatch")
            }
            if ((resp.headers.getFirst("x-echo-dup") ?? "") != dupVal) {
                throw Exception("iter ${i}: x-echo-dup mismatch")
            }
            if ((resp.headers.getFirst("x-echo-raw") ?? "") != rawStr) {
                throw Exception("iter ${i}: x-echo-raw mismatch")
            }
            if ((resp.headers.getFirst("x-oversized-resp") ?? "") != oversizedVal) {
                throw Exception("iter ${i}: x-oversized-resp mismatch")
            }
            if ((resp.headers.getFirst("x-evict-a") ?? "") != "evict-payload-alpha-${reqId}") {
                throw Exception("iter ${i}: x-evict-a mismatch")
            }
            let bodyBuf = Array<Byte>(64, repeat: 0)
            let bn = resp.body.read(bodyBuf)
            let body = String.fromUtf8(bodyBuf[..bn])
            if (body != "ok-${reqId}") {
                throw Exception("iter ${i}: body mismatch: ${body}")
            }
        }
    } finally {
        client.close()
        server.close()
        srvFut.get()
    }

    println("HPACK_FASTPATH_H2_PASS (80 requests)")
    0
}
