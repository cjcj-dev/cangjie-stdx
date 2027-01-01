/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/crypto/x509/*.cj.
package stdx.crypto.x509

import std.unittest.*
import std.unittest.testmacro.*
import stdx.crypto.keys.*

private let COMMON_NAME: Array<Byte> = [0x55, 4, 3]
private let EMAIL_ADDRESS: Array<Byte> = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 9, 1]
private let UNIQUE_IDENTIFIER: Array<Byte> = [0x55, 4, 45]

private func field(tag: Byte, body: Array<Byte>): Array<Byte> {
    let header: Array<Byte> = [tag, UInt8(body.size)]
    return header.concat(body)
}

private func attribute(oid: Array<Byte>, tag: Byte, value: Array<Byte>): Array<Byte> {
    return field(0x30, field(0x06, oid).concat(field(tag, value)))
}

/* Builds a name with a single relative distinguished name, which holds the attributes. */
private func nameOf(attributes: Array<Byte>): X509Name {
    var parser = DerParser(field(0x30, field(0x31, attributes)))
    return X509Name(X500Principal(parser.parseNextDerField(0)))
}

private func commonNameOf(tag: Byte, value: Array<Byte>): ?String {
    return nameOf(attribute(COMMON_NAME, tag, value)).commonName
}

/* Issues a certificate and returns its DNS names, email addresses and the number of its IP addresses. */
private func issue(dnsNames: Array<String>, emails: Array<String>): (Array<String>, Array<String>, Int64) {
    let key = ECDSAPrivateKey(Curve.P256)
    let parent = X509Certificate.decodeFromPem(IP_IN_DNS_SAN)[0]
    let info = X509CertificateInfo(subject: X509Name(commonName: "a"), dnsNames: dnsNames, emailAddresses: emails)
    let cert = X509Certificate(info, parent: parent, publicKey: ECDSAPublicKey(key), privateKey: key)
    return (cert.dnsNames, cert.emailAddresses, cert.IPAddresses.size)
}

private func request(dnsNames: Array<String>, emails: Array<String>): X509CertificateRequest {
    let info = X509CertificateRequestInfo(subject: X509Name(commonName: "a"), dnsNames: dnsNames, emailAddresses: emails)
    return X509CertificateRequest(ECDSAPrivateKey(Curve.P256), certificateRequestInfo: info)
}

@Test
class Wave40X509InternalTest {
    @TestCase
    func alternativeNamesAreIssuedAsGiven(): Unit {
        let (dnsNames, emails, ipCount) = issue(["a.example", "*.b.example"], ["x@a.example", "y@b.example"])
        @Expect(dnsNames, ["a.example", "*.b.example"])
        @Expect(emails, ["x@a.example", "y@b.example"])
        @Expect(ipCount, 0)
    }

    // One name must not add further names to the signed certificate.
    @TestCase
    func alternativeNameCannotAddOtherNames(): Unit {
        @ExpectThrows[X509Exception](issue(["a.example, IP:6.6.6.6"], []))
        @ExpectThrows[X509Exception](issue(["a.example,DNS:evil.example"], []))
        @ExpectThrows[X509Exception](issue([], ["x@a.example, DNS:evil.example"]))
        // The OpenSSL list parser stops at a line break and merges the following names into this one.
        @ExpectThrows[X509Exception](issue(["a.example\n", "b.example"], []))
        @ExpectThrows[X509Exception](issue(["a.example\r", "b.example"], []))
    }

    // "a.example\0.evil.example" must not become a certificate for "a.example".
    @TestCase
    func nameWithNulIsNotTruncated(): Unit {
        let name = "a.example\u{0}.evil.example"
        @ExpectThrows[X509Exception](issue([name], []))
        @ExpectThrows[X509Exception](request([name], []))
        @ExpectThrows[X509Exception](request([], [name]))
        @ExpectThrows[X509Exception](X509Name(commonName: name))
    }

    @TestCase
    func nameIsDecodedByItsStringType(): Unit {
        @Expect(commonNameOf(0x0c, [0x41, 0xc3, 0xa9]), "Aé")
        @Expect(commonNameOf(0x13, [0x41]), "A")
        // TeletexString, which is Latin-1 in practice.
        @Expect(commonNameOf(0x14, [0x41, 0xe9]), "Aé")
        // UniversalString and BMPString.
        @Expect(commonNameOf(0x1c, [0, 1, 0xf6, 0]), "\u{1f600}")
        @Expect(commonNameOf(0x1e, [0, 0x41, 0x4e, 0x2d]), "A中")
    }

    @TestCase
    func malformedNameIsReportedAsX509Exception(): Unit {
        @ExpectThrows[X509Exception](commonNameOf(0x0c, [0xff, 0xfe]))
        @ExpectThrows[X509Exception](commonNameOf(0x1e, [0]))
        @ExpectThrows[X509Exception](commonNameOf(0x1e, [0xd8, 0]))
        @ExpectThrows[X509Exception](commonNameOf(0x1c, [0, 0x11, 0, 0]))
        @ExpectThrows[X509Exception](nameOf(attribute(COMMON_NAME, 0x0c, [0xff])).toString())
    }

    // toString leaves out the attributes that it does not know, so their values must not matter.
    @TestCase
    func unknownAttributeDoesNotBreakToString(): Unit {
        let attributes = attribute(UNIQUE_IDENTIFIER, 0x03, [0, 0xff]).concat(attribute(COMMON_NAME, 0x0c, [0x41]))
        @Expect(nameOf(attributes).toString(), "cn=A")
    }

    // RFC 5280 section 4.1.2.4: a relative distinguished name is a set of attributes.
    @TestCase
    func allAttributesOfMultiValuedNameAreFound(): Unit {
        let name = nameOf(attribute(COMMON_NAME, 0x0c, [0x41]).concat(attribute(EMAIL_ADDRESS, 0x16, [0x42])))
        @Expect(name.commonName, "A")
        @Expect(name.email, "B")
        @Expect(name.toString(), "cn=A,email=B")
    }
}
