/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Companion to tls_context_cache.py. Retain the first stream across cache eviction.
import std.env.*
import std.fs.*
import std.io.*
import std.net.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.net.tls.*
import stdx.net.tls.common.*

main(args: Array<String>) {
    var cfg = TlsServerConfig(X509Certificate.decodeFromPem(String.fromUtf8(File.readFrom(args[0]))),
        GeneralPrivateKey.decodeFromPem(String.fromUtf8(File.readFrom(args[1]))))
    cfg.supportedAlpnProtocols = ["h2"]
    cfg.supportedVersions = [V1_3]
    let session = TlsServerSession.fromName("server")
    let other = TlsServerSession.fromName("server")
    try (listener = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", 0))) {
        listener.bind()
        println((listener.localAddress as IPSocketAddress).getOrThrow().port)
        getStdOut().flush()
        try (first = TlsSocket.server(listener.accept(), serverConfig: cfg, session: session)) {
            first.handshake()
            first.write([1])
            for (i in 1..32) {
                let scope: ?TlsServerSession = match (i) {
                    case 2 => other
                    case 3 | 4 => None
                    case _ => session
                }
                if (i >= 5) {
                    cfg.supportedAlpnProtocols[0] = "p${i}"
                }
                try (tls = TlsSocket.server(listener.accept(), serverConfig: cfg, session: scope)) {
                    tls.handshake()
                    tls.write([1])
                    tls.read([0])
                }
            }
            first.write(Array<Byte>(100000, repeat: 42))
            first.read([0])
        }
    }
}
