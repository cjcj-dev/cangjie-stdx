/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Companion HTTP/2 server for wave2_http2_wire_test.py.
// Usage: wave2_http2_server <cert.pem> <key.pem>
import std.env.*
import std.fs.*
import std.io.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.log.*
import stdx.net.http.*
import stdx.net.tls.*

func readText(path: String): String {
    String.fromUtf8(File.readFrom(path))
}

main(args: Array<String>): Unit {
    var tls = TlsServerConfig(
        X509Certificate.decodeFromPem(readText(args[0])),
        GeneralPrivateKey.decodeFromPem(readText(args[1]))
    )
    tls.supportedAlpnProtocols = ["h2"]

    let server = ServerBuilder()
        .addr("127.0.0.1")
        .port(0)
        .tlsConfig(tls)
        .maxConcurrentStreams(2)
        .build()
    server.logger.level = LogLevel.OFF

    // #3: Access ctx.request.form on pooled HTTP/2 requests.
    server.distributor.register("/form", { ctx =>
        let k = ctx.request.form.get("k") ?? "NONE"
        ctx.responseBuilder.status(200).body("k=${k}")
    })

    // #6, #10, #11: Echo full request body read from ctx.request.body.
    server.distributor.register("/echo", { ctx =>
        let out = ByteBuffer()
        let buf = Array<Byte>(4096, repeat: 0)
        while (true) {
            let n = ctx.request.body.read(buf)
            if (n <= 0) {
                break
            }
            out.write(buf[..n])
        }
        ctx.responseBuilder.status(200).body(out.bytes())
    })

    // F1: Handler that finishes cleanly even if peer resets mid-flight.
    server.distributor.register("/rst_ok", { ctx =>
        sleep(Duration.millisecond * 30)
        ctx.responseBuilder.status(200).body("ok")
    })

    server.afterBind({ =>
        println("PORT=${server.port}")
        getStdOut().flush()
    })
    server.serve()
}
