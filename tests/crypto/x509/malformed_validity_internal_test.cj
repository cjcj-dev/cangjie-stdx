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
import stdx.crypto.common.*

private let CERTIFICATE = """
-----BEGIN CERTIFICATE-----
MIICoTCCAkegAwIBAgIUeuaVNo4O9yg6zyuobNbGbvS3CDIwCgYIKoZIzj0EAwIw
bjELMAkGA1UEBhMCQ04xCjAIBgNVBAgMAVoxCjAIBgNVBAcMAUgxDDAKBgNVBAoM
A09yZzEKMAgGA1UECwwBVTEWMBQGA1UEAwwNYS5leGFtcGxlLmNvbTEVMBMGCSqG
SIb3DQEJARYGYUBiLmNvMB4XDTI3MDEwMTA5NDU1MloXDTI3MDEzMTA5NDU1Mlow
bjELMAkGA1UEBhMCQ04xCjAIBgNVBAgMAVoxCjAIBgNVBAcMAUgxDDAKBgNVBAoM
A09yZzEKMAgGA1UECwwBVTEWMBQGA1UEAwwNYS5leGFtcGxlLmNvbTEVMBMGCSqG
SIb3DQEJARYGYUBiLmNvMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAERm+OB8Y5
0iFmMudPogd1c83M+aLqHZaOZaMcro7n1X7dW5O9bN8TVW5u4Zx/I4cXAOFVcr+t
4retVe5BYA+uLqOBwjCBvzAdBgNVHQ4EFgQUuLXM9SLpNQ9wfP9nFLbku/HaMG8w
HwYDVR0jBBgwFoAUuLXM9SLpNQ9wfP9nFLbku/HaMG8wDwYDVR0TAQH/BAUwAwEB
/zBABgNVHREEOTA3gg1hLmV4YW1wbGUuY29tggcqLmIuY29tgQV4QHkueocECgAA
AYcQIAENuAAAAAAAAAAAAAAAATALBgNVHQ8EBAMCAoQwHQYDVR0lBBYwFAYIKwYB
BQUHAwEGCCsGAQUFBwMCMAoGCCqGSM49BAMCA0gAMEUCIQCRh5GhZtqU80tdM1xd
z/cM3ryEOzeATaIWBJrqMwUGagIgeMo7ntvlkURdzrj5+RFsry1F7e2hrig2cEGD
WoBOdi4=
-----END CERTIFICATE-----
"""

private func indexOf(der: Array<Byte>, pattern: Array<Byte>): Int64 {
    for (i in 0..=der.size - pattern.size) {
        if (der[i..i + pattern.size] == pattern) {
            return i
        }
    }
    throw Exception("The certificate does not contain the pattern.")
}

@Test
class MalformedValidityInternalTest {
    // A validity date is a UTCTime field: tag 0x17, length 13, "yyMMddHHmmssZ".
    @TestCase
    func malformedValidityDateIsReportedAsX509Exception(): Unit {
        let der = X509Certificate.decodeFromPem(CERTIFICATE)[0].encodeToDer().body
        let date = indexOf(der, [0x17, 0x0d]) + 2
        for ((offset, value) in [(0, b'x'), (2, b'9'), (0, 0xffu8)]) {
            let malformed = der.clone()
            malformed[date + offset] = value
            @ExpectThrows[X509Exception](X509Certificate.decodeFromDer(DerBlob(malformed)))
        }
    }
}
