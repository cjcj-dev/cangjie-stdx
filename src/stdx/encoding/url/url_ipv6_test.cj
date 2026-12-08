/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.encoding.url

import std.unittest.*
import std.unittest.testmacro.*

@Test
class UrlIpv6RegressionTest {
    private static func expectUrlSyntaxException(action: () -> Unit): Unit {
        var threwSyntax = false
        try {
            action()
        } catch (_: UrlSyntaxException) {
            threwSyntax = true
        }
        @Assert(threwSyntax)
    }

    @TestCase
    func shortMalformedIpv6ThrowsUrlSyntaxExceptionInsteadOfOob(): Unit {
        expectUrlSyntaxException { let _ = URL.parse("http://[:]/") }
        expectUrlSyntaxException { let _ = URL.parse("http://[:]") }
        expectUrlSyntaxException { let _ = URL.parse("http://[%25x]/") }
        let base = URL.parse("http://example.com/")
        expectUrlSyntaxException { let _ = base.replace(hostName: ":") }
        expectUrlSyntaxException { let _ = base.replace(hostName: ":%eth0") }
    }

    @TestCase
    func uncompressedIpv4EmbeddedIpv6ParsesAndInvalidCountsFail(): Unit {
        let u1 = URL.parse("http://[0:0:0:0:0:0:192.0.2.1]/")
        @Assert(u1.hostName, "0:0:0:0:0:0:192.0.2.1")

        let u2 = URL.parse("http://[0:0:0:0:0:ffff:192.0.2.1]/")
        @Assert(u2.hostName, "0:0:0:0:0:ffff:192.0.2.1")

        let u3 = URL.parse("http://[::1:2:3:4:5:192.0.2.1]/")
        @Assert(u3.hostName, "::1:2:3:4:5:192.0.2.1")

        let u4 = URL.parse("http://[::ffff:192.0.2.1]/")
        @Assert(u4.hostName, "::ffff:192.0.2.1")

        // Too few uncompressed fields (5 hextets + IPv4 = 14 bytes).
        expectUrlSyntaxException { let _ = URL.parse("http://[0:0:0:0:0:192.0.2.1]/") }
        // Too many uncompressed fields (7 hextets + IPv4).
        expectUrlSyntaxException { let _ = URL.parse("http://[0:0:0:0:0:0:0:192.0.2.1]/") }
        // Too many compressed fields (ellipsis + 6 hextets + IPv4 = 16 bytes with ellipsis).
        expectUrlSyntaxException { let _ = URL.parse("http://[::1:2:3:4:5:6:192.0.2.1]/") }
    }
}
