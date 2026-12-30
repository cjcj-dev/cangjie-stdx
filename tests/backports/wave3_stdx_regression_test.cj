/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

import std.collection.*
import std.env.*
import std.fs.*
import std.io.*
import std.net.*
import stdx.compress.tar.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.net.tls.*
import stdx.net.tls.common.*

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

func makeSymlinkTarHeader(name: String, target: String): Array<Byte> {
    let blk = Array<Byte>(512, repeat: 0u8)
    let nb = name.toArray()
    nb.copyTo(blk, 0, 0, nb.size)
    "0000777".toArray().copyTo(blk, 0, 100, 7)
    "0000000".toArray().copyTo(blk, 0, 108, 7)
    "0000000".toArray().copyTo(blk, 0, 116, 7)
    "00000000000".toArray().copyTo(blk, 0, 124, 11)
    "00000000000".toArray().copyTo(blk, 0, 136, 11)
    for (i in 148..156) { blk[i] = b' ' }
    blk[156] = b'2'
    let tb = target.toArray()
    tb.copyTo(blk, 0, 157, tb.size)
    "ustar\0".toArray().copyTo(blk, 0, 257, 6)
    "00".toArray().copyTo(blk, 0, 263, 2)
    var sum: Int64 = 0
    for (b in blk) { sum += Int64(b) }
    var c = sum
    for (i in 5..=0 : -1) {
        blk[148 + i] = UInt8(Int64(b'0') + (c % 8))
        c /= 8
    }
    blk[154] = 0u8
    blk[155] = b' '
    return blk
}

func testTarChainedSymlinkEscape(): Unit {
    runCheck("tar_chained_symlink_escape_rejected") {
        // Pre-existing symlink inside destDir pointing to parent, followed by a tar symlink
        // targeting through it ("prelink/outside" has no "..", so lexical normalize passes!).
        let archive = ByteBuffer()
        archive.write(makeSymlinkTarHeader("escape", "prelink/outside"))
        archive.write(Array<Byte>(1024, repeat: 0u8))

        let dest = "/tmp/w3_tar_chained_escape"
        if (exists(dest)) { remove(dest, recursive: true) }
        Directory.create(dest, recursive: true)
        SymbolicLink.create(Path(dest).join("prelink"), to: Path(".."))
        var rejected = false
        try {
            Tar.extract(fromStream: archive, destDir: dest, overwrite: true)
        } catch (_: TarException) {
            rejected = true
        } finally {
            if (exists(dest)) { remove(dest, recursive: true) }
        }
        assertTrue(rejected, "chained symlink escape (escape -> prelink/outside) was not rejected")
    }

    runCheck("tar_nested_symlink_parent_escape_rejected") {
        // Entry 1: a/b/up -> ../.. (resolves to destDir, allowed)
        // Entry 2: a/b/up/sub/escape -> ../.. (canonical parent is destDir/sub, ../.. escapes destDir!)
        let archive = ByteBuffer()
        archive.write(makeSymlinkTarHeader("a/b/up", "../.."))
        archive.write(makeSymlinkTarHeader("a/b/up/sub/escape", "../.."))
        archive.write(Array<Byte>(1024, repeat: 0u8))

        let dest = "/tmp/w3_tar_nested_parent_escape"
        if (exists(dest)) { remove(dest, recursive: true) }
        var rejected = false
        try {
            Tar.extract(fromStream: archive, destDir: dest, overwrite: true)
        } catch (_: TarException) {
            rejected = true
        } finally {
            if (exists(dest)) { remove(dest, recursive: true) }
        }
        assertTrue(rejected, "nested symlink parent escape was not rejected")
    }

    runCheck("tar_symlink_loop_rejected") {
        let archive = ByteBuffer()
        archive.write(makeSymlinkTarHeader("loop1", "loop2"))
        archive.write(makeSymlinkTarHeader("loop2", "loop1"))
        archive.write(makeSymlinkTarHeader("trigger", "loop1/foo"))
        archive.write(Array<Byte>(1024, repeat: 0u8))

        let dest = "/tmp/w3_tar_symlink_loop"
        if (exists(dest)) { remove(dest, recursive: true) }
        var rejected = false
        try {
            Tar.extract(fromStream: archive, destDir: dest, overwrite: true)
        } catch (_: TarException) {
            rejected = true
        } finally {
            if (exists(dest)) { remove(dest, recursive: true) }
        }
        assertTrue(rejected, "symlink loop was not rejected")
    }

    runCheck("tar_safe_nested_symlink_still_allowed") {
        let archive = ByteBuffer()
        archive.write(makeSymlinkTarHeader("a/b/up", "../.."))
        archive.write(makeSymlinkTarHeader("oklink", "a/b/up/inside.txt"))
        archive.write(Array<Byte>(1024, repeat: 0u8))

        let dest = "/tmp/w3_tar_safe_symlink"
        if (exists(dest)) { remove(dest, recursive: true) }
        try {
            Tar.extract(fromStream: archive, destDir: dest, overwrite: true)
            assertTrue(FileInfo(Path(dest).join("oklink")).isSymbolicLink(), "safe symlink not created")
        } finally {
            if (exists(dest)) { remove(dest, recursive: true) }
        }
    }
}

func testTls13DistinctClientSessions(certPath: String, keyPath: String): Unit {
    runCheck("tls13_distinct_client_sessions_not_equal") {
        let certPem = String.fromUtf8(File.readFrom(certPath))
        let keyPem = String.fromUtf8(File.readFrom(keyPath))
        let certs = X509Certificate.decodeFromPem(certPem)
        let key = GeneralPrivateKey.decodeFromPem(keyPem)

        var srvCfg = TlsServerConfig(certs, key)
        srvCfg.supportedVersions = [V1_3]
        let frozenSrvCfg = srvCfg
        let srvSess = TlsServerSession.fromName("w3-tls13-distinct")

        let listener = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", 0))
        listener.bind()
        let port = (listener.localAddress as IPSocketAddress).getOrThrow().port

        let srvFut = spawn {
            for (_ in 0..2) {
                let raw = listener.accept()
                let tls = TlsSocket.server(raw, serverConfig: frozenSrvCfg)
                try {
                    let _ = tls.handshake()
                    tls.write([1u8])
                    let buf = Array<Byte>(16, repeat: 0)
                    let _ = tls.read(buf)
                } finally {
                    tls.close()
                    raw.close()
                }
            }
        }

        var cliCfg = TlsClientConfig()
        cliCfg.verifyMode = TrustAll
        cliCfg.supportedVersions = [V1_3]

        let sessions = ArrayList<TlsClientSession>()
        for (_ in 0..2) {
            let c = TcpSocket("127.0.0.1", port)
            c.connect()
            let t = TlsSocket.client(c, clientConfig: cliCfg)
            try {
                let _ = t.handshake()
                let buf = Array<Byte>(16, repeat: 0)
                let _ = t.read(buf)
                t.write([2u8])
                if (let Some(hr) <- t.handshakeResult) {
                    if (let Some(s) <- hr.session) {
                        if (let Some(cs) <- (s as TlsClientSession)) {
                            sessions.add(cs)
                        }
                    }
                }
            } finally {
                t.close()
                c.close()
            }
        }
        srvFut.get()
        listener.close()

        assertTrue(sessions.size == 2, "expected 2 TLS 1.3 client sessions, got ${sessions.size}")
        let s1 = sessions[0]
        let s2 = sessions[1]
        assertTrue(s1 == s1, "s1 == s1 must be true")
        assertTrue(s1 != s2, "distinct TLS 1.3 client sessions must compare unequal (s1 != s2)")
        assertTrue(!(s1 == s2), "distinct TLS 1.3 client sessions must not compare equal (s1 == s2)")
    }
}

main(): Int64 {
    let args = getCommandLine()
    testTarChainedSymlinkEscape()
    if (args.size >= 3) {
        testTls13DistinctClientSessions(args[1], args[2])
    }
    println("SUMMARY: passed=${passed} failed=${failed}")
    return if (failed == 0) { 0 } else { 1 }
}
