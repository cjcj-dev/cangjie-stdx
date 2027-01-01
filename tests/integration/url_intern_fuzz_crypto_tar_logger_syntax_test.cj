/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

import std.ast.*
import std.collection.*
import std.env.*
import std.fs.*
import std.io.*
import std.time.*
import stdx.compress.tar.*
import stdx.crypto.common.*
import stdx.crypto.crypto.*
import stdx.crypto.digest.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.encoding.url.*
import stdx.fuzz.*
import stdx.log.*
import stdx.logger.*
import stdx.string_intern.*
import stdx.syntax.*

var passed = 0
var failed = 0

func runCheck(name: String, body: () -> Unit): Unit {
    try {
        body()
        passed++
        println("[PASS] ${name}")
    } catch (e: Exception) {
        failed++
        println("[FAIL] ${name}: ${e}")
    } catch (e: Error) {
        failed++
        println("[FAIL] ${name}: ${e}")
    }
}

func assertTrue(cond: Bool, msg: String): Unit {
    if (!cond) {
        throw Exception(msg)
    }
}

class ChunkedInputStream <: InputStream {
    private let data: Array<Byte>
    private let chunkSize: Int64
    private var pos: Int64 = 0

    init(data: Array<Byte>, chunkSize: Int64) {
        this.data = data
        this.chunkSize = chunkSize
    }

    public func read(buffer: Array<Byte>): Int64 {
        if (pos >= data.size || buffer.size == 0) {
            return 0
        }
        let rem = data.size - pos
        var n = if (rem < chunkSize) { rem } else { chunkSize }
        if (n > buffer.size) {
            n = buffer.size
        }
        data.copyTo(buffer, pos, 0, n)
        pos += n
        return n
    }
}

func testUrlFixes(): Unit {
    runCheck("url_parseIPv6_short_no_oob") {
        for (bad in ["http://[:]/", "http://[%25a]/", "http://[:%25a]/"]) {
            var gotSyntax = false
            try {
                let _ = URL.parse(bad)
            } catch (_: UrlSyntaxException) {
                gotSyntax = true
            }
            assertTrue(gotSyntax, "expected UrlSyntaxException for ${bad}")
        }
    }

    runCheck("url_parseIPv6_uncompressed_ipv4_embedded") {
        let u = URL.parse("http://[0:0:0:0:0:ffff:192.0.2.128]/")
        assertTrue(u.hostName == "0:0:0:0:0:ffff:192.0.2.128", "unexpected hostName: ${u.hostName}")
    }

    runCheck("url_parseIPv6_trailing_colon_rejected") {
        var threw = false
        try {
            let _ = URL.parse("http://[::1:]/")
        } catch (_: UrlSyntaxException) {
            threw = true
        }
        assertTrue(threw, "expected UrlSyntaxException for http://[::1:]/")
    }

    runCheck("url_replace_hostname_no_mutation_and_hostType_sync") {
        let u1 = URL.parse("http://example.com:80/")
        let u2 = u1.replace(hostName: "::1")
        assertTrue(u1.host == "example.com:80", "u1 mutated: ${u1.host}")
        assertTrue(u2.host == "[::1]:80", "u2 host stale: ${u2.host}")
        let u3 = URL.parse("http://[::1]:80/").replace(hostName: "example.com")
        assertTrue(u3.host == "example.com:80", "u3 host stale: ${u3.host}")
    }

    runCheck("url_control_bytes_0x01_0x02_rejected_and_encoded") {
        var rejected02 = false
        try {
            let _ = URL.parse("http://example.com/a\u{0002}b")
        } catch (_: UrlSyntaxException) {
            rejected02 = true
        }
        assertTrue(rejected02, "expected 0x02 rejected in URL.parse")

        var rejected01 = false
        try {
            let _ = URL.parse("http://[::1%25\u{0001}]/")
        } catch (_: UrlSyntaxException) {
            rejected01 = true
        }
        assertTrue(rejected01, "expected 0x01 rejected in IPv6 zone")

        let encoded = URL(scheme: "http", hostName: "a", path: "/\u{0002}").toString()
        assertTrue(encoded == "http://a/%02", "expected %02 encoding, got: ${encoded}")
    }

    runCheck("url_sentinel_literal_question_and_hash") {
        let u1 = URL.parse("http://example.com/??")
        assertTrue(u1.rawQuery == Some("?"), "rawQuery got: ${u1.rawQuery}")
        assertTrue(u1.query == Some("?"), "query got: ${u1.query}")
        assertTrue(u1.toString() == "http://example.com/??", "toString got: ${u1.toString()}")

        let u2 = URL.parse("http://example.com/#%23")
        assertTrue(u2.fragment == Some("#"), "fragment got: ${u2.fragment}")

        let uEmpty = URL.parse("http://example.com/?#")
        assertTrue(uEmpty.rawQuery == Some("") && uEmpty.query == Some(""), "empty query broken")
        assertTrue(uEmpty.rawFragment == Some("") && uEmpty.fragment == Some(""), "empty frag broken")
        assertTrue(uEmpty.toString() == "http://example.com/?#", "empty toString got: ${uEmpty.toString()}")
    }

    runCheck("url_preserve_empty_segments_rfc3986") {
        let p1 = URL.parse("http://example.com/a//b").path
        assertTrue(p1 == "/a//b", "expected /a//b, got ${p1}")
        let p2 = URL.parse("http://example.com/a/b//..").path
        assertTrue(p2 == "/a/b/", "expected /a/b/, got ${p2}")
    }

    runCheck("url_toString_protocol_relative_and_password_only_userinfo") {
        let s1 = URL.parse("//example.com:8080/p").toString()
        assertTrue(s1 == "//example.com:8080/p", "protocol-relative got: ${s1}")
        let s2 = URL.parse("http://:secret@example.com/").toString()
        assertTrue(s2 == "http://:secret@example.com/", "password-only userinfo got: ${s2}")
    }

    runCheck("url_resolveURL_protocol_relative_dots_and_path_sync") {
        let base = URL.parse("http://a.com/x")
        let r1 = base.resolveURL(URL.parse("//b.com/p/../q"))
        assertTrue(r1.toString() == "http://b.com/q", "resolveURL //b.com got: ${r1.toString()}")
        assertTrue(r1.path == "/q", "resolveURL //b.com path got: ${r1.path}")
        let r2 = base.resolveURL(URL.parse("http://b.com/p/../q"))
        assertTrue(r2.path == "/q" && r2.rawPath == "/q", "resolveURL abs path got: ${r2.path}")
    }
}

func testStringInternFixes(): Unit {
    runCheck("string_intern_hash_collision_Aa_BB") {
        String.configInternPool(capacity: 1024, strMaxLength: 128)
        let a = String.intern("Aa")
        let b = String.intern("BB")
        assertTrue(a == "Aa", "expected Aa, got ${a}")
        assertTrue(b == "BB", "expected BB, got ${b}")
        assertTrue(a != b, "collision returned identical string")
        let bBytes = String.intern("BB".toArray())
        assertTrue(bBytes == "BB", "byte array intern collision got ${bBytes}")
    }
}

func testFuzzFixes(): Unit {
    runCheck("fuzz_consumeAllAsAscii_masks_bytes") {
        let raw: Array<Byte> = [0xFFu8, 0xFEu8, 0x80u8, 0x41u8]
        let dp = FuzzDataProvider.withCangjieData(raw)
        let s = dp.consumeAllAsAscii()
        let out = s.toArray()
        assertTrue(out.size == 4 && out[0] == 0x7Fu8 && out[1] == 0x7Eu8 && out[2] == 0x00u8 && out[3] == 0x41u8,
            "unexpected ascii bytes: ${out}")
        assertTrue(raw[0] == 0xFFu8, "original array mutated")
    }

    runCheck("fuzz_consumeAllAsString_single_cursor_advance") {
        let dp = FuzzDataProvider.withCangjieData("abc".toArray())
        let s = dp.consumeAllAsString()
        assertTrue(s == "abc", "expected abc, got ${s}")
        let rest = dp.consumeAll()
        assertTrue(rest.size == 0, "expected empty rest, got ${rest.size}")
    }

    runCheck("fuzz_consumeInt64s_bounds_before_alloc") {
        let dp = FuzzDataProvider.withCangjieData([1u8, 2u8, 3u8])
        var gotExhausted = false
        try {
            let _ = dp.consumeUInt64s(1_000_000_000)
        } catch (_: ExhaustedException) {
            gotExhausted = true
        }
        assertTrue(gotExhausted, "expected ExhaustedException before alloc")
    }
}

func testCryptoFixes(): Unit {
    runCheck("sm4_gcm_short_input_throws_crypto_exception") {
        let sm4 = SM4(OperationMode.GCM, Array<Byte>(16, repeat: 1u8), iv: Array<Byte>(12, repeat: 2u8))
        var gotCrypto = false
        try {
            let _ = sm4.decrypt(Array<Byte>(5, repeat: 0u8))
        } catch (_: CryptoException) {
            gotCrypto = true
        }
        assertTrue(gotCrypto, "expected CryptoException on short GCM input")
    }

    runCheck("sm4_gcm_chunked_stream_decrypt") {
        let key = Array<Byte>(16, repeat: 0x33u8)
        let iv = Array<Byte>(12, repeat: 0x44u8)
        let aad = "header-aad".toArray()
        let sm4 = SM4(OperationMode.GCM, key, iv: iv, aad: aad)
        let plain = Array<Byte>(100, {i => Byte((i * 13 + 7) % 256)})
        let cipher = sm4.encrypt(plain)

        for (chunk in [1, 3, 7, 15, 16, 17]) {
            let inStream = ChunkedInputStream(cipher, chunk)
            let outStream = ByteBuffer()
            sm4.decrypt(inStream, outStream)
            let got = outStream.bytes()
            assertTrue(got == plain, "SM4 GCM chunk=${chunk} mismatch")
        }
    }

    runCheck("sm2_encodeToPem_encrypted_label") {
        let pri = SM2PrivateKey()
        let pub = SM2PublicKey(pri)
        let pem = pri.encodeToPem(password: "secret")
        assertTrue(pem.label == PemEntry.LABEL_ENCRYPTED_PRIVATE_KEY, "got label: ${pem.label}")
        let msg = "sm2-roundtrip-message".toArray()
        let sig = pri.sign(msg)
        assertTrue(pub.verify(msg, sig), "SM2 sign/verify failed")
        let ct = pub.encrypt(msg)
        let pt = pri.decrypt(ct)
        assertTrue(pt == msg, "SM2 encrypt/decrypt failed")
    }

    runCheck("sm3_digest_roundtrip") {
        let sm3 = SM3()
        sm3.write("abc".toArray())
        let digest = sm3.finish()
        assertTrue(digest.size == 32, "SM3 digest size got ${digest.size}")
    }

    runCheck("x509_csr_without_san_valid") {
        let key = ECDSAPrivateKey(Curve.P256)
        let csr = X509CertificateRequest(key, certificateRequestInfo: X509CertificateRequestInfo(subject: X509Name(commonName: "no-san")))
        let parsed = X509CertificateRequest.decodeFromPem(csr.encodeToPem().encode())[0]
        assertTrue(parsed.dnsNames.isEmpty(), "expected no SANs")
    }

    runCheck("pem_decode_multi_colon_header") {
        let pem = Pem.decode("-----BEGIN TEST-----\nURI: https://example.com\n\nAAAA\n-----END TEST-----\n")
        assertTrue(pem.size == 1, "expected 1 entry")
        var found = ""
        for (entry in pem) {
            for (v in entry.header("URI")) {
                found = v
            }
        }
        assertTrue(found == "https://example.com", "header value got: ${found}")
    }

    runCheck("rsa_chunked_stream_decrypt") {
        let pri = RSAPrivateKey(2048)
        let pub = RSAPublicKey(pri)
        let plain = "chunked-rsa-payload".toArray()

        let encBuf1 = ByteBuffer()
        pub.encrypt(ByteBuffer(plain), encBuf1, padType: PadOption.PKCS1)
        let decBuf1 = ByteBuffer()
        pri.decrypt(ChunkedInputStream(encBuf1.bytes(), 13), decBuf1, padType: PadOption.PKCS1)
        assertTrue(decBuf1.bytes() == plain, "RSA PKCS1 chunked decrypt mismatch")

        let encBuf2 = ByteBuffer()
        pub.encrypt(ByteBuffer(plain), encBuf2, padType: PadOption.OAEP(OAEPOption(SHA256(), SHA256())))
        let decBuf2 = ByteBuffer()
        pri.decrypt(ChunkedInputStream(encBuf2.bytes(), 13), decBuf2, padType: PadOption.OAEP(OAEPOption(SHA256(), SHA256())))
        assertTrue(decBuf2.bytes() == plain, "RSA OAEP chunked decrypt mismatch")
    }

    runCheck("x509_verify_historical_time_and_wildcard_and_anykey_and_trailing_der") {
        let caKeyPem = """
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIDvHP/xG/v9LvJmGstHphNhOpq43cP53yWPuCoqPvm4ooAoGCCqGSM49
AwEHoUQDQgAEZFoFHWFElFPnCmPWZPRtQbgJYnuj+2KPL6Jj+yVQK5mJGqsIQtD3
hLgCEIOoxD9V72xuWAiDw6hdWkYu30GCxQ==
-----END EC PRIVATE KEY-----
"""
        let caCertPem = """
-----BEGIN CERTIFICATE-----
MIIBuDCCAV+gAwIBAgIUeiHVjgHAtxtFk4Cpm9QPwkDqF40wCgYIKoZIzj0EAwIw
MTELMAkGA1UEBhMCQ04xDzANBgNVBAoMBlRlc3RDQTERMA8GA1UEAwwIVGVzdFJv
b3QwIBcNMjYxMjI5MDI0NDAzWhgPMjEyNjEyMDUwMjQ0MDNaMDExCzAJBgNVBAYT
AkNOMQ8wDQYDVQQKDAZUZXN0Q0ExETAPBgNVBAMMCFRlc3RSb290MFkwEwYHKoZI
zj0CAQYIKoZIzj0DAQcDQgAEZFoFHWFElFPnCmPWZPRtQbgJYnuj+2KPL6Jj+yVQ
K5mJGqsIQtD3hLgCEIOoxD9V72xuWAiDw6hdWkYu30GCxaNTMFEwHQYDVR0OBBYE
FCdUhyfhzpMQAQByVF6U651WykeXMB8GA1UdIwQYMBaAFCdUhyfhzpMQAQByVF6U
651WykeXMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDRwAwRAIgY4ERdqIA
hz0IUX6gXMyxsHzCcOiQJSD/eppwEGr9bG0CIFCJLwJ6sl3P8RXcMwK3yFzb7UWJ
4yLAytYexyeXzI73
-----END CERTIFICATE-----
"""
        let caCert = X509Certificate.decodeFromPem(caCertPem)[0]
        let caKey = ECDSAPrivateKey.decodeFromPem(caKeyPem)
        let leafKey = ECDSAPrivateKey(Curve.P256)
        let leafPub = ECDSAPublicKey(leafKey)
        let name = X509Name(countryName: "CN", organizationName: "TestOrg", commonName: "hist.example.com")

        // Verify halfway through the leaf's one-hour validity interval.
        let nb = caCert.notBefore.addHours(1)
        let na = nb.addHours(1)
        let certInfo = X509CertificateInfo(
            serialNumber: SerialNumber(length: 8),
            notBefore: nb,
            notAfter: na,
            subject: name,
            dnsNames: ["*.com", "*.example.com"],
            extKeyUsage: ExtKeyUsage([ExtKeyUsage.AnyKey, ExtKeyUsage.ServerAuth])
        )
        let cert = X509Certificate(
            certInfo,
            parent: caCert,
            publicKey: leafPub,
            privateKey: caKey,
            signatureAlgorithm: SignatureAlgorithm.ECDSAWithSHA256
        )

        var opt = VerifyOption()
        opt.roots = [caCert]
        opt.time = nb.addMinutes(30)
        assertTrue(cert.verify(opt), "historical opt.time verification failed")

        opt.dnsName = "google.com"
        assertTrue(!cert.verify(opt), "*.com wildcard should be rejected")

        opt.dnsName = ".example.com"
        assertTrue(!cert.verify(opt), "empty label .example.com should be rejected")

        opt.dnsName = "sub.example.com"
        assertTrue(cert.verify(opt), "sub.example.com should match *.example.com")

        // Trailing DER garbage must be rejected
        let der = cert.encodeToDer().body
        let withTrailing = Array<Byte>(der.size + 2, repeat: 0)
        der.copyTo(withTrailing, 0, 0, der.size)
        withTrailing[der.size] = 0x05u8
        withTrailing[der.size + 1] = 0x00u8
        var rejectedTrailing = false
        try {
            let _ = X509Certificate.decodeFromDer(DerBlob(withTrailing))
        } catch (_: X509Exception) {
            rejectedTrailing = true
        }
        assertTrue(rejectedTrailing, "trailing DER bytes were accepted")
    }
}

func makeTarHeaderWithChecksum(name: String, size: Int64, entryType: Byte, mtimeBytes: Array<Byte>): Array<Byte> {
    let blk = Array<Byte>(512, repeat: 0u8)
    let nameBytes = name.toArray()
    nameBytes.copyTo(blk, 0, 0, nameBytes.size)
    // mode "0000644\0"
    "0000644".toArray().copyTo(blk, 0, 100, 7)
    // uid/gid "0000000\0"
    "0000000".toArray().copyTo(blk, 0, 108, 7)
    "0000000".toArray().copyTo(blk, 0, 116, 7)
    // size in octal (11 digits)
    var s = size
    for (i in 10..=0 : -1) {
        blk[124 + i] = UInt8(Int64(b'0') + (s % 8))
        s /= 8
    }
    // mtime (12 bytes at 136)
    mtimeBytes.copyTo(blk, 0, 136, mtimeBytes.size)
    // checksum spaces at 148..156
    for (i in 148..156) {
        blk[i] = b' '
    }
    // typeflag at 156
    blk[156] = entryType
    // ustar magic + version
    "ustar\0".toArray().copyTo(blk, 0, 257, 6)
    "00".toArray().copyTo(blk, 0, 263, 2)
    // uname/gname with trailing NULs
    "alice".toArray().copyTo(blk, 0, 265, 5)
    "staff".toArray().copyTo(blk, 0, 297, 5)
    var sum: Int64 = 0
    for (b in blk) {
        sum += Int64(b)
    }
    var c = sum
    for (i in 5..=0 : -1) {
        blk[148 + i] = UInt8(Int64(b'0') + (c % 8))
        c /= 8
    }
    blk[154] = 0u8
    blk[155] = b' '
    return blk
}

func testTarFixes(): Unit {
    runCheck("tar_gnu_long_name_no_trailing_nul_and_uname_gname_trimmed") {
        let longName = "dir_" + String(Array<Rune>(110, repeat: r'a')) + ".txt"
        let buf = ByteBuffer()
        let root = Directory.createTemp(getVariable("TMPDIR") ?? "/tmp")
        try {
            let tmpFile = root.join("source.txt")
            File.writeTo(tmpFile, "hello-tar".toArray())
            let writer = TarWriter(buf, TarEntryFormat.Gnu)
            writer.write(tmpFile, entryName: longName)
            writer.finish()
        } finally {
            remove(root, recursive: true)
        }

        let reader = TarReader(buf)
        var gotName = ""
        var gotUname = ""
        var gotGname = ""
        for (entry in reader) {
            gotName = entry.name
            if (let Some(pe) <- (entry as PosixTarEntry)) {
                gotUname = pe.userName
                gotGname = pe.groupName
            }
        }
        assertTrue(gotName == longName, "longName mismatch: size=${gotName.size} expected=${longName.size} endsWithNul=${gotName.endsWith("\0")}")
        assertTrue(!gotUname.contains("\0"), "userName contains NUL: len=${gotUname.size}")
        assertTrue(!gotGname.contains("\0"), "groupName contains NUL: len=${gotGname.size}")
    }

    runCheck("tar_gnu_base256_negative_mtime_no_overshift") {
        // 12-byte base-256 encoding of -10 (all 0xFF except last byte 0xF6)
        let negMtime = Array<Byte>(12, repeat: 0xFFu8)
        negMtime[11] = 0xF6u8
        let hdr = makeTarHeaderWithChecksum("neg.txt", 0, b'0', negMtime)
        let archive = ByteBuffer()
        archive.write(hdr)
        archive.write(Array<Byte>(1024, repeat: 0u8))
        let reader = TarReader(archive)
        var found = false
        for (entry in reader) {
            found = true
            assertTrue(entry.name == "neg.txt", "unexpected name: ${entry.name}")
            assertTrue(entry.modificationTime.toUnixTimeStamp() == -10 * Duration.second,
                "unexpected mtime: ${entry.modificationTime}")
        }
        assertTrue(found, "no entry read")
    }

    runCheck("tar_skipped_gnu_entry_drains_data_block") {
        let zeroMtime = "00000000000\0".toArray()
        let volHdr = makeTarHeaderWithChecksum("vol", 10, b'V', zeroMtime)
        let volData = Array<Byte>(512, repeat: b'x')
        let fileHdr = makeTarHeaderWithChecksum("after.txt", 3, b'0', zeroMtime)
        let fileData = Array<Byte>(512, repeat: 0u8)
        "abc".toArray().copyTo(fileData, 0, 0, 3)

        let archive = ByteBuffer()
        archive.write(volHdr)
        archive.write(volData)
        archive.write(fileHdr)
        archive.write(fileData)
        archive.write(Array<Byte>(1024, repeat: 0u8))

        let reader = TarReader(archive)
        var names = ArrayList<String>()
        for (entry in reader) {
            names.add(entry.name)
        }
        assertTrue(names.size == 1 && names[0] == "after.txt", "expected [after.txt], got ${names}")
    }

    runCheck("tar_symlink_escape_via_intermediate_symlink_rejected") {
        let zeroMtime = "00000000000\0".toArray()
        let makeSymlinkHdr = { name: String, target: String =>
            let blk = Array<Byte>(512, repeat: 0u8)
            let nb = name.toArray()
            nb.copyTo(blk, 0, 0, nb.size)
            "0000777".toArray().copyTo(blk, 0, 100, 7)
            "0000000".toArray().copyTo(blk, 0, 108, 7)
            "0000000".toArray().copyTo(blk, 0, 116, 7)
            "00000000000".toArray().copyTo(blk, 0, 124, 11)
            zeroMtime.copyTo(blk, 0, 136, zeroMtime.size)
            for (i in 148..156) { blk[i] = b' ' }
            blk[156] = b'2'
            let tb = target.toArray()
            tb.copyTo(blk, 0, 157, tb.size)
            "ustar\0".toArray().copyTo(blk, 0, 257, 6)
            "00".toArray().copyTo(blk, 0, 263, 2)
            var sum: Int64 = 0
            for (b in blk) { sum += Int64(b) }
            var c = sum
            for (i in 5..=0 : -1) { blk[148 + i] = UInt8(Int64(b'0') + (c % 8)); c /= 8 }
            blk[154] = 0u8
            blk[155] = b' '
            blk
        }
        let archive = ByteBuffer()
        archive.write(makeSymlinkHdr("a/b/c", "../.."))
        archive.write(makeSymlinkHdr("a/b/c/escape", ".."))
        archive.write(Array<Byte>(1024, repeat: 0u8))

        let root = Directory.createTemp(getVariable("TMPDIR") ?? "/tmp")
        var rejected = false
        try {
            Tar.extract(fromStream: archive, destDir: root.join("extract"), overwrite: true)
        } catch (_: TarException) {
            rejected = true
        } finally {
            remove(root, recursive: true)
        }
        assertTrue(rejected, "intermediate symlink escape was not rejected")
    }
}

func testLoggerFixes(): Unit {
    runCheck("logger_close_propagates_to_withAttrs_and_blocks_log") {
        let out = ByteBuffer()
        let parent = TextLogger(out)
        let child = parent.withAttrs([("k", "v")])
        parent.close()
        assertTrue(parent.isClosed(), "parent should be closed")
        assertTrue(child.isClosed(), "child should be closed when parent closes")
        parent.error("should-not-write-parent")
        child.error("should-not-write-child")
        assertTrue(out.bytes().isEmpty(), "closed logger wrote ${out.bytes().size} bytes")
    }

    runCheck("log_global_logger_holder_sync") {
        let out = ByteBuffer()
        let logger = TextLogger(out)
        setGlobalLogger(logger)
        let g = getGlobalLogger([("svc", "logger")])
        g.error("global-ok")
        assertTrue(String.fromUtf8(out.bytes()).contains("global-ok"), "global logger failed to write")
    }
}

func testSyntaxFixes(): Unit {
    runCheck("syntax_parseText_leading_space_utf8") {
        let res = parseText(" 变量 = 1")
        assertTrue(res.node.isSome(), "parseText returned None")
    }

    runCheck("syntax_parseTokens_reuse_no_stale_counter") {
        for (_ in 0..8) {
            try {
                let _ = parseTokens(quote(let a = 1; let b = 2))
            } catch (_: UnsupportedException) {}
            let res = parseTokens(quote(let a = 1))
            assertTrue(res.node.isSome(), "valid single-node parseTokens returned None")
        }
    }
}

main(): Int64 {
    testUrlFixes()
    testStringInternFixes()
    testFuzzFixes()
    testCryptoFixes()
    testTarFixes()
    testLoggerFixes()
    testSyntaxFixes()
    println("SUMMARY: passed=${passed} failed=${failed}")
    return if (failed == 0) { 0 } else { 1 }
}
