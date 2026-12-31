/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/crypto/x509/*.cj.
package stdx.crypto.x509

import std.time.DateTime
import std.unittest.*
import std.unittest.testmacro.*

// Self-signed, valid from 2026 to 2036. The DNS entries are 10.0.0.1, 2001:db8::1 and www.example.com.
let IP_IN_DNS_SAN = """
-----BEGIN CERTIFICATE-----
MIIBpTCCAUygAwIBAgIUJtqJYbIN/bfwrlTGAV+7jQGeOUcwCgYIKoZIzj0EAwIw
DjEMMAoGA1UEAwwDc2FuMB4XDTI2MDEwMTAwMDAwMFoXDTM2MDEwMTAwMDAwMFow
DjEMMAoGA1UEAwwDc2FuMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEN35ZYYaq
Rpp+34i+D98jgShfskYv11RXMayXpnq46/T9QpyuECsaiWvqj8g1sBb3XqtrmH7i
RmPlqyUhicIeu6OBhzCBhDAdBgNVHQ4EFgQUN7+8zQeJ0AyrA7T0Wie83M+wPBkw
HwYDVR0jBBgwFoAUN7+8zQeJ0AyrA7T0Wie83M+wPBkwDwYDVR0TAQH/BAUwAwEB
/zAxBgNVHREEKjAogggxMC4wLjAuMYILMjAwMTpkYjg6OjGCD3d3dy5leGFtcGxl
LmNvbTAKBggqhkjOPQQDAgNHADBEAiAiKr5Fwm3w2EivAzEYGTdbkiltRIqqEsNh
6kAPeZ+7igIgDe8a+jb8m6qXO8lEMXCSqq/Yam9Hl5wU47QZRm2uZUc=
-----END CERTIFICATE-----
"""

func wave37Verify(dnsName: String): Bool {
    let cert = X509Certificate.decodeFromPem(IP_IN_DNS_SAN)[0]
    var option = VerifyOption()
    option.time = DateTime.ofUTC(year: 2030, month: 1, dayOfMonth: 1)
    option.roots = [cert]
    option.dnsName = dnsName
    cert.verify(option)
}

@Test
class Wave37X509InternalTest {
    @TestCase
    func certificateHoldsIpLiteralsAsDnsNames(): Unit {
        let cert = X509Certificate.decodeFromPem(IP_IN_DNS_SAN)[0]
        @Expect(cert.dnsNames, ["10.0.0.1", "2001:db8::1", "www.example.com"])
    }

    @TestCase
    func ipLiteralDoesNotMatchDnsName(): Unit {
        @Expect(wave37Verify("10.0.0.1"), false)
        @Expect(wave37Verify("10.0.0.1."), false)
        @Expect(wave37Verify("2001:db8::1"), false)
        @Expect(wave37Verify("2001:DB8::1"), false)
    }

    @TestCase
    func hostNameStillMatchesDnsName(): Unit {
        @Expect(wave37Verify(""), true)
        @Expect(wave37Verify("www.example.com"), true)
        @Expect(wave37Verify("WWW.Example.com."), true)
        @Expect(wave37Verify("other.example.com"), false)
    }
}
