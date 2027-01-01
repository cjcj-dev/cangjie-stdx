/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj.
package stdx.net.http

import std.net.*
import std.sync.*
import std.unittest.*
import std.unittest.testmacro.*

func contentLength(value: String): ?Int64 {
    let headers = HttpHeaders()
    headers.add("content-length", value)
    checkCl(headers)
}

/* Returns the status code of the response to a POST with the given Content-Length and a 10-byte body. */
func postStatus(value: String): String {
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.distributor.register("/", {ctx => ctx.responseBuilder.status(200).body("ok")})
    let bound = SyncCounter(1)
    server.afterBind({=> bound.dec()})
    let serving = spawn { server.serve() }
    bound.waitUntilZero()
    var status = ""
    try (socket = TcpSocket("127.0.0.1", server.port)) {
        socket.connect(timeout: Duration.second * 10)
        socket.readTimeout = Duration.second * 10
        socket.write(
            "POST / HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: ${value}\r\n\r\n0123456789".toArray())
        let buffer = Array<UInt8>(4096, repeat: 0)
        let size = socket.read(buffer)
        status = String.fromUtf8(buffer[0..size]).split(" ")[1]
    } finally {
        server.close()
        serving.get()
    }
    status
}

@Test
class ContentLengthGrammarInternalTest {
    @TestCase
    func decimalContentLengthIsAccepted(): Unit {
        @Expect(contentLength("0"), Some(0))
        @Expect(contentLength("10"), Some(10))
        @Expect(contentLength("10, 10"), Some(10))
        @Expect(contentLength("9223372036854775807"), Some(Int64.Max))
    }

    @TestCase
    func digitSeparatorIsRejected(): Unit {
        for (value in ["1_0", "1_", "90_0", "1_0, 1_0"]) {
            @ExpectThrows[HttpException](contentLength(value))
        }
    }

    @TestCase
    func negativeZeroIsRejected(): Unit {
        @ExpectThrows[HttpException](contentLength("-0"))
    }

    @TestCase
    func otherInvalidValuesAreRejected(): Unit {
        for (value in ["-1", "+1", "01", "00", "0x10", "1a", "1 0", "9223372036854775808"]) {
            @ExpectThrows[HttpException](contentLength(value))
        }
    }

    @TestCase
    func serverRejectsDigitSeparator(): Unit {
        @Expect(postStatus("10"), "200")
        @Expect(postStatus("1_0"), "400")
    }
}
