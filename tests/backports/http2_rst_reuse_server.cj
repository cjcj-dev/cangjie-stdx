/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// HTTP/2 server for http2_rst_reuse_test.py.
// Verifies that RST_STREAM on an active handler does not pool and reuse its Stream
// for a subsequent stream on the same connection.
// Usage: http2_rst_reuse_server <certificate.pem> <key.pem>

import std.env.*
import std.fs.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.log.*
import stdx.net.http.*
import stdx.net.tls.*

func readText(path: String): String {
    String.fromUtf8(File.readFrom(path))
}

main(args: Array<String>): Int64 {
    var tls = TlsServerConfig(
        X509Certificate.decodeFromPem(readText(args[0])),
        GeneralPrivateKey.decodeFromPem(readText(args[1]))
    )
    tls.supportedAlpnProtocols = ["h2"]
    let server = ServerBuilder().addr("127.0.0.1").port(0).tlsConfig(tls).build()
    server.logger.level = LogLevel.OFF

    server.distributor.register("/slow", { ctx =>
        sleep(Duration.millisecond * 120)
        ctx.responseBuilder.status(200).header("x-source", "slow").body("BODY_FROM_SLOW")
    })
    server.distributor.register("/slow_throw", { _ =>
        sleep(Duration.millisecond * 120)
        throw Exception("boom_from_slow")
    })
    server.distributor.register("/target", { ctx =>
        sleep(Duration.millisecond * 240)
        ctx.responseBuilder.status(200).header("x-source", "target").body("BODY_FROM_TARGET")
    })

    server.afterBind({ =>
        println("port=${server.port}")
        getStdOut().flush()
    })
    server.serve()
    0
}
