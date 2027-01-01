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

@Test
class ExtendedKeyUsageDerTest {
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
    func extKeyUsageInitPreservesUnknownAndDoesNotMutateCaller(): Unit {
        let input: Array<UInt16> = [ExtKeyUsage.ServerAuth, 99u16, ExtKeyUsage.UnknownKey]
        let eku = ExtKeyUsage(input)
        // Caller array must not be mutated in-place.
        @Expect(input[1], 99u16)
        // Unknown values must never be coerced to AnyKey (0).
        @Expect(eku.toString(), "ServerAuth, Unknown, Unknown")
        @Expect(eku.toString().contains("AnyKey"), false)
    }
}
