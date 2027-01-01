/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/crypto/x509/*.cj and link der_allocation_failure_fixture.c.
package stdx.crypto.x509

import std.unittest.*
import std.unittest.testmacro.*

foreign func CJ_TestDerFailMalloc(fail: Bool): Unit

// No extended key usage.
let EKU_ABSENT = """
-----BEGIN CERTIFICATE-----
MIIBCDCBr6ADAgECAgEBMAoGCCqGSM49BAMCMA4xDDAKBgNVBAMMA2VrdTAeFw0y
NjAxMDEwMDAwMDBaFw0zNjAxMDEwMDAwMDBaMA4xDDAKBgNVBAMMA2VrdTBZMBMG
ByqGSM49AgEGCCqGSM49AwEHA0IABIfEXY3ID4QK0y5V2JCzNItGy8aOqU4LhPF4
ZhLMazohZ8f9l4DSShPO34EmAvLptG4E6zuj8D7/nO0tQB+erdwwCgYIKoZIzj0E
AwIDSAAwRQIgPYuQ6lBx5mgPREw+H159ReAOlx0kUQdNZOqrcjIUNu8CIQDYJUfC
kqWE9kJguSto3bKHSFqkLNQ0yu7YowpQUOivIA==
-----END CERTIFICATE-----
"""

// serverAuth.
let EKU_SERVER_AUTH = """
-----BEGIN CERTIFICATE-----
MIIBITCByKADAgECAgECMAoGCCqGSM49BAMCMA4xDDAKBgNVBAMMA2VrdTAeFw0y
NjAxMDEwMDAwMDBaFw0zNjAxMDEwMDAwMDBaMA4xDDAKBgNVBAMMA2VrdTBZMBMG
ByqGSM49AgEGCCqGSM49AwEHA0IABIfEXY3ID4QK0y5V2JCzNItGy8aOqU4LhPF4
ZhLMazohZ8f9l4DSShPO34EmAvLptG4E6zuj8D7/nO0tQB+erdyjFzAVMBMGA1Ud
JQQMMAoGCCsGAQUFBwMBMAoGCCqGSM49BAMCA0gAMEUCIA5AofehsEQi4UYMykyr
a7lCUPg4e94uGj2w8gKkDPWkAiEA6wtJsxJz+3fy4xsLk2f2i0QE3L4NHN5fbp2V
bo64wG4=
-----END CERTIFICATE-----
"""

// Only the unregistered purpose 1.2.3.
let EKU_UNKNOWN = """
-----BEGIN CERTIFICATE-----
MIIBGjCBwqADAgECAgEDMAoGCCqGSM49BAMCMA4xDDAKBgNVBAMMA2VrdTAeFw0y
NjAxMDEwMDAwMDBaFw0zNjAxMDEwMDAwMDBaMA4xDDAKBgNVBAMMA2VrdTBZMBMG
ByqGSM49AgEGCCqGSM49AwEHA0IABIfEXY3ID4QK0y5V2JCzNItGy8aOqU4LhPF4
ZhLMazohZ8f9l4DSShPO34EmAvLptG4E6zuj8D7/nO0tQB+erdyjETAPMA0GA1Ud
JQQGMAQGAioDMAoGCCqGSM49BAMCA0cAMEQCIBaEpDelCYLVE4kJ1PTNxC6ARc8N
zuBr9Vw3qpjSEau9AiBNRBjZqcTV1asOCTGTwHtgBJr+wgM/mnQwHlzfJqwy+Q==
-----END CERTIFICATE-----
"""

// The extension holds NULL instead of a SEQUENCE.
let EKU_MALFORMED = """
-----BEGIN CERTIFICATE-----
MIIBFzCBvqADAgECAgEEMAoGCCqGSM49BAMCMA4xDDAKBgNVBAMMA2VrdTAeFw0y
NjAxMDEwMDAwMDBaFw0zNjAxMDEwMDAwMDBaMA4xDDAKBgNVBAMMA2VrdTBZMBMG
ByqGSM49AgEGCCqGSM49AwEHA0IABIfEXY3ID4QK0y5V2JCzNItGy8aOqU4LhPF4
ZhLMazohZ8f9l4DSShPO34EmAvLptG4E6zuj8D7/nO0tQB+erdyjDTALMAkGA1Ud
JQQCBQAwCgYIKoZIzj0EAwIDSAAwRQIhAJc2S3zKB5qnAy1KJCP/CuHvzy1ONgpa
MMzxgKQud6NvAiAkUF2jKmqj5CSoDtafjRgRPwHlip1KNYsLaBc9Xwr5/A==
-----END CERTIFICATE-----
"""

// The extension holds an empty SEQUENCE.
let EKU_EMPTY = """
-----BEGIN CERTIFICATE-----
MIIBFzCBvqADAgECAgEFMAoGCCqGSM49BAMCMA4xDDAKBgNVBAMMA2VrdTAeFw0y
NjAxMDEwMDAwMDBaFw0zNjAxMDEwMDAwMDBaMA4xDDAKBgNVBAMMA2VrdTBZMBMG
ByqGSM49AgEGCCqGSM49AwEHA0IABIfEXY3ID4QK0y5V2JCzNItGy8aOqU4LhPF4
ZhLMazohZ8f9l4DSShPO34EmAvLptG4E6zuj8D7/nO0tQB+erdyjDTALMAkGA1Ud
JQQCMAAwCgYIKoZIzj0EAwIDSAAwRQIhAKvndhUYTaHFqf1zr7jmyeeR8Ox2+c8c
KxwUGoz6bz4qAiBjVXzpmDHHJJXNDWXbepte5+QHQc//s3ORAZ/ZBKACwg==
-----END CERTIFICATE-----
"""

// Two extensions: serverAuth, then clientAuth.
let EKU_REPEATED = """
-----BEGIN CERTIFICATE-----
MIIBNzCB3aADAgECAgEGMAoGCCqGSM49BAMCMA4xDDAKBgNVBAMMA2VrdTAeFw0y
NjAxMDEwMDAwMDBaFw0zNjAxMDEwMDAwMDBaMA4xDDAKBgNVBAMMA2VrdTBZMBMG
ByqGSM49AgEGCCqGSM49AwEHA0IABIfEXY3ID4QK0y5V2JCzNItGy8aOqU4LhPF4
ZhLMazohZ8f9l4DSShPO34EmAvLptG4E6zuj8D7/nO0tQB+erdyjLDAqMBMGA1Ud
JQQMMAoGCCsGAQUFBwMBMBMGA1UdJQQMMAoGCCsGAQUFBwMCMAoGCCqGSM49BAMC
A0kAMEYCIQC8CidKxTvVql9AES3ddTrqOYKkQOAoc2muY3gzG6fsggIhAOy/hfL2
ps0F3yYmffadwqo3TxVN/jxb53q/BJpRqEgY
-----END CERTIFICATE-----
"""

func ekuOf(pem: String): String {
    X509Certificate.decodeFromPem(pem)[0].extKeyUsage.toString()
}

func ekuWithoutMemory(pem: String): String {
    let cert = X509Certificate.decodeFromPem(pem)[0]
    unsafe { CJ_TestDerFailMalloc(true) }
    try {
        cert.extKeyUsage.toString()
    } finally {
        unsafe { CJ_TestDerFailMalloc(false) }
    }
}

func parseType(body: Array<Byte>): DerType {
    var parser = DerParser(body)
    parser.parseDerType()
}

func parseObjId(body: Array<Byte>): String {
    var parser = DerParser(body)
    parser.parseDerObjId().toString()
}

@Test
class ExtendedKeyUsageDerInternalTest {
    @TestCase
    func extKeyUsageOfValidCertificates(): Unit {
        @Expect(ekuOf(EKU_ABSENT), "")
        @Expect(ekuOf(EKU_SERVER_AUTH), "ServerAuth")
        @Expect(ekuOf(EKU_UNKNOWN), "Unknown")
    }

    @TestCase
    func malformedExtKeyUsageIsRejected(): Unit {
        @ExpectThrows[X509Exception](ekuOf(EKU_MALFORMED))
    }

    @TestCase
    func emptyExtKeyUsageIsRejected(): Unit {
        @ExpectThrows[X509Exception](ekuOf(EKU_EMPTY))
    }

    @TestCase
    func repeatedExtKeyUsageIsRejected(): Unit {
        @ExpectThrows[X509Exception](ekuOf(EKU_REPEATED))
    }

    @TestCase
    func extKeyUsageAllocationFailureIsReported(): Unit {
        @Expect(ekuWithoutMemory(EKU_ABSENT), "")
        @ExpectThrows[X509Exception](ekuWithoutMemory(EKU_SERVER_AUTH))
    }

    @TestCase
    func unknownExtKeyUsageAllocationFailureIsReported(): Unit {
        @ExpectThrows[X509Exception](ekuWithoutMemory(EKU_UNKNOWN))
    }

    @TestCase
    func highTagFormIsRejectedForShortTags(): Unit {
        for (tag in 0u8..31u8) {
            @ExpectThrows[X509Exception](parseType([0x5f, tag]))
        }
        @Expect(parseType([0x45]), DerType(Application, 5, primitive: true))
        @Expect(parseType([0x5f, 0x1f]), DerType(Application, 31, primitive: true))
        @Expect(parseType([0x5f, 0x81, 0x00]), DerType(Application, 128, primitive: true))
    }

    @TestCase
    func paddedTagNumberIsRejected(): Unit {
        // Tag number 31, so only the padding is wrong.
        @ExpectThrows[X509Exception](parseType([0x5f, 0x80, 0x1f]))
    }

    @TestCase
    func paddedObjectIdentifierIsRejected(): Unit {
        @ExpectThrows[X509Exception](parseObjId([0x2a, 0x80, 0x01]))
        @ExpectThrows[X509Exception](parseObjId([0x80, 0x2a, 0x01]))
        @Expect(parseObjId([0x2a, 0x01]), "1.2.1")
        // 0x80 is valid after the first octet.
        @Expect(parseObjId([0x2a, 0x81, 0x80, 0x00]), "1.2.16384")
    }
}
