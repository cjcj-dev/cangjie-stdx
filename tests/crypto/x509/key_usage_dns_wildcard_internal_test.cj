/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.crypto.x509

import std.unittest.*
import std.unittest.testmacro.*

@Test
class KeyUsageDnsWildcardInternalTest {
    @TestCase
    func extKeyUsageInitPreservesUnknownAndDoesNotMutateCaller(): Unit {
        let input: Array<UInt16> = [ExtKeyUsage.ServerAuth, 99u16, ExtKeyUsage.UnknownKey]
        let eku = ExtKeyUsage(input)
        // Caller array must not be mutated in-place.
        @Expect(input[1], 99u16)
        // Unknown values must never be coerced to AnyKey (0).
        @Expect(eku.toString(), "ServerAuth, Unknown, Unknown")
        @Expect(eku.toString().contains("AnyKey"), false)
    }

    @TestCase
    func matchWildcardRejectsIpLiteralsAndInvalidWildcards(): Unit {
        // RFC 6125 §1.7.2: wildcards must never match IPv4/IPv6 literals.
        @Expect(X509Certificate.matchWildcard("*.0.0.1", "127.0.0.1"), false)
        @Expect(X509Certificate.matchWildcard("*.127.127.127", "127.127.127.127"), false)
        @Expect(X509Certificate.matchWildcard("*.example.com", "a.example.com"), true)
        @Expect(X509Certificate.matchWildcard("*.com", "foo.com"), false)
        @Expect(X509Certificate.matchWildcard("*.com", "*.com"), false)
        @Expect(X509Certificate.matchWildcard("*.*.example.com", "a.b.example.com"), false)
    }

    @TestCase
    func normalizeDnsNameHandlesTrailingDot(): Unit {
        @Expect(X509Certificate.normalizeDnsName("Example.COM."), Some("example.com"))
        @Expect(X509Certificate.normalizeDnsName("example.com"), Some("example.com"))
        @Expect(X509Certificate.normalizeDnsName("."), None)
        @Expect(X509Certificate.normalizeDnsName("example.com.."), None)
        @Expect(X509Certificate.isIpLiteral("127.0.0.1"), true)
        @Expect(X509Certificate.isIpLiteral("[::1]"), true)
        @Expect(X509Certificate.isIpLiteral("fe80::1%eth0"), true)
        @Expect(X509Certificate.isIpLiteral("example.com"), false)
    }
}
