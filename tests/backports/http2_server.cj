/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// HTTP/2 server for http2_single_response.py.
// Usage: http2_server <certificate.pem> <key.pem>; prints the port once it is bound.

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

main(args: Array<String>): Int64 {
    var tls = TlsServerConfig(X509Certificate.decodeFromPem(readText(args[0])),
        GeneralPrivateKey.decodeFromPem(readText(args[1])))
    tls.supportedAlpnProtocols = ["h2"]
    let server = ServerBuilder().addr("127.0.0.1").port(0).tlsConfig(tls).build()
    server.logger.level = LogLevel.OFF
    server.distributor.register("/ok", {ctx => ctx.responseBuilder.body("ok")})
    server.distributor.register("/big", {ctx => ctx.responseBuilder.body(Array<UInt8>(100000, repeat: b'x'))})
    server.afterBind({=>
        println("port=${server.port}")
        getStdOut().flush()
    })
    server.serve()
    0
}
