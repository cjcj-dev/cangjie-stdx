/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
package stdx.net.http

import std.net.TcpSocket
import std.unittest.*
import std.unittest.testmacro.*

@Test
func testDuplicateAuthorityAfterEmptyValue() {
    try (socket = TcpSocket("127.0.0.1", 443)) {
        let server = HttpServer2(socket)
        server._server = ServerBuilder().addr("127.0.0.1").port(0).build()
        server.localSettings = initializeSettings()
        let fields = FieldsList([(":method", "GET"), (":scheme", "https"), (":path", "/"), (":authority", "")])
        HttpEngineConn2(Stream(server, 1)).constructRequest(fields)

        fields.add((":authority", "x"))
        try {
            HttpEngineConn2(Stream(server, 3)).constructRequest(fields)
            @Fail("Accepted duplicate :authority after an empty value")
        } catch (e: HttpStreamException) {
            @Expect(e.h2Error.code, H2Error.ProtocolError.code)
            @Expect(e.message, "Pseudo header ':authority' is set more than once.")
        }
    }
}

@Test
func testCanonicalPathFinalDotSegments() {
    @Expect(canonicalPath("/a/.."), "/")
    @Expect(canonicalPath("/a/../"), "/")
    @Expect(canonicalPath("/a/."), "/a/")
    @Expect(canonicalPath("/a//b/.."), "/a/")
    @Expect(canonicalPath("/a/./b/."), "/a/b/")
    @Expect(canonicalPath("/.."), "/")
    @Expect(canonicalPath("/a/..."), "/a/...")
    @Expect(canonicalPath("/a//b.."), "/a/b..")
}
