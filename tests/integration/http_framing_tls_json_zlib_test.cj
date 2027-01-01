/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Public API regression tests:
//   - HTTP/1.1 HttpResponseWriter Content-Length over-write rejection & short-write close
//   - HTTP/1.1 post-commit InputStream HttpException closes conn without appending HTTP 500
//   - HTTP/1.0 Transfer-Encoding rejection (request & response)
//   - HTTP/1.1 client rejects empty Content-Length header
//   - WebSocket upgrade rejects non-empty / chunked HTTP body
//   - TLS 1.3 session resumption & rejected offered session not falsely reported
//   - JSON float serialization/parsing locale-independent
//   - Zlib decompression ratio uses actual consumed input bytes (trailing bytes don't dilute)
//
// Usage: http_framing_tls_json_zlib_test <cert.pem> <key.pem>
import std.fs.*
import std.io.*
import std.net.*
import std.sync.*
import stdx.compress.zlib.*
import stdx.crypto.keys.*
import stdx.crypto.x509.*
import stdx.encoding.json.*
import stdx.encoding.json.stream.*
import stdx.log.*
import stdx.net.http.*
import stdx.net.tls.*
import stdx.net.tls.common.*

class ThrowingAfterFirstChunkStream <: InputStream {
    var calls = 0
    public func read(buf: Array<Byte>): Int64 {
        calls += 1
        if (calls == 1) {
            let chunk = "FIRST_CHUNK_BYTES".toArray()
            chunk.copyTo(buf, 0, 0, chunk.size)
            return chunk.size
        }
        throw HttpException("simulated body read failure after commit")
    }
}

class ThrowingLargeFixedStream <: InputStream {
    var calls = 0
    public func read(buf: Array<Byte>): Int64 {
        calls += 1
        if (calls == 1) {
            let n = min(buf.size, 65536)
            for (i in 0..n) {
                buf[i] = b'A'
            }
            return n
        }
        throw HttpException("simulated fixed-length body read failure after commit")
    }
}

func sendRawAndReadAll(port: UInt16, req: String): String {
    let sock = TcpSocket("127.0.0.1", port)
    sock.readTimeout = Duration.second * 3
    sock.writeTimeout = Duration.second * 3
    sock.connect()
    try {
        sock.write(req.toArray())
        let out = ByteBuffer()
        let buf = Array<Byte>(4096, repeat: 0)
        while (true) {
            let n = try {
                sock.read(buf)
            } catch (_: Exception) {
                0
            }
            if (n <= 0) {
                break
            }
            out.write(buf[..n])
        }
        return String.fromUtf8(out.bytes())
    } finally {
        sock.close()
    }
}

func readText(path: String): String {
    String.fromUtf8(File.readFrom(path))
}

func testHttp1Fixes(): Unit {
    let overWriteThrew = AtomicBool(false)

    let server = ServerBuilder()
        .addr("127.0.0.1")
        .port(0)
        .build()
    server.logger.level = LogLevel.OFF

    // Streaming writer over-write after combined first write
    server.distributor.register("/overwrite", { ctx =>
        ctx.responseBuilder.status(200).header("content-length", "5")
        let w = HttpResponseWriter(ctx)
        w.write("hello".toArray())
        try {
            w.write("EXTRA".toArray())
        } catch (_: HttpException) {
            overWriteThrew.store(true)
        }
    })

    // Streaming writer short-write (declares 10, writes 4)
    server.distributor.register("/shortwrite", { ctx =>
        ctx.responseBuilder.status(200).header("content-length", "10")
        let w = HttpResponseWriter(ctx)
        w.write("part".toArray())
    })

    // Chunked response body throws HttpException after head committed
    server.distributor.register("/chunked_throw", { ctx =>
        ctx.responseBuilder
            .status(200)
            .header("transfer-encoding", "chunked")
            .body(ThrowingAfterFirstChunkStream())
    })

    // Fixed-length streaming response (>64KB) throws HttpException after first block committed
    server.distributor.register("/fixed_throw", { ctx =>
        ctx.responseBuilder
            .status(200)
            .header("content-length", "131072")
            .body(ThrowingLargeFixedStream())
    })

    // Chunked response to HTTP/1.0 request
    server.distributor.register("/chunked_resp", { ctx =>
        ctx.responseBuilder
            .status(200)
            .header("transfer-encoding", "chunked")
            .body("hello")
    })

    server.distributor.register("/ok", { ctx =>
        ctx.responseBuilder.status(200).body("ok")
    })

    // WebSocket upgrade handler
    server.distributor.register("/ws", { ctx =>
        let ws = WebSocket.upgradeFromServer(ctx)
        ws.closeConn()
    })

    let bound = AtomicBool(false)
    server.afterBind({ => bound.store(true) })
    let fut = spawn { server.serve() }
    while (!bound.load()) {
        sleep(Duration.millisecond * 5)
    }
    let port = server.port

    try {
        // Over-write must throw and must NOT emit EXTRA on the wire
        let overwriteResponse = sendRawAndReadAll(port, "GET /overwrite HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        if (!overWriteThrew.load()) {
            throw Exception("FAIL second write past Content-Length did not throw")
        }
        if (!overwriteResponse.contains("hello") || overwriteResponse.contains("EXTRA")) {
            throw Exception("FAIL wire response corrupted: ${overwriteResponse}")
        }
        println("PASS http1_writer_overwrite_rejected")

        // Short-write must close the connection (not reuse keep-alive)
        let shortWriteSocket = TcpSocket("127.0.0.1", port)
        shortWriteSocket.readTimeout = Duration.second * 3
        shortWriteSocket.connect()
        try {
            shortWriteSocket.write("GET /shortwrite HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n".toArray())
            let out = ByteBuffer()
            let buf = Array<Byte>(4096, repeat: 0)
            while (true) {
                let n = shortWriteSocket.read(buf)
                if (n <= 0) {
                    break
                }
                out.write(buf[..n])
            }
            let shortWriteResponse = String.fromUtf8(out.bytes())
            if (!shortWriteResponse.contains("200 OK") || !shortWriteResponse.contains("part") || shortWriteResponse.contains("500 Internal Server Error")) {
                throw Exception("FAIL unexpected short-write output: ${shortWriteResponse}")
            }
        } finally {
            shortWriteSocket.close()
        }
        println("PASS http1_writer_shortwrite_closes_conn")

        // Chunked post-commit throw must NOT append HTTP/1.1 500
        let chunkedFailure = sendRawAndReadAll(port, "GET /chunked_throw HTTP/1.1\r\nHost: localhost\r\n\r\n")
        if (!chunkedFailure.contains("200 OK") || !chunkedFailure.contains("FIRST_CHUNK_BYTES")) {
            throw Exception("FAIL missing initial committed chunk: ${chunkedFailure}")
        }
        if (chunkedFailure.contains("HTTP/1.1 500") || chunkedFailure.contains("Internal Server Error")) {
            throw Exception("FAIL appended HTTP 500 to committed chunked response: ${chunkedFailure}")
        }
        println("PASS http1_chunked_post_commit_no_500")

        // Fixed-length streaming post-commit throw must NOT append HTTP/1.1 500
        let fixedFailure = sendRawAndReadAll(port, "GET /fixed_throw HTTP/1.1\r\nHost: localhost\r\n\r\n")
        if (!fixedFailure.startsWith("HTTP/1.1 200 ")) {
            throw Exception("FAIL expected 200 head")
        }
        if (fixedFailure.contains("HTTP/1.1 500") || fixedFailure.contains("Internal Server Error")) {
            throw Exception("FAIL appended HTTP 500 to committed fixed-length response")
        }
        println("PASS http1_fixed_post_commit_no_500")

        // HTTP/1.0 request must NOT receive chunked response
        let http10Response = sendRawAndReadAll(port, "GET /chunked_resp HTTP/1.0\r\n\r\n")
        if (http10Response.contains("transfer-encoding: chunked") || http10Response.contains("Transfer-Encoding: chunked")) {
            throw Exception("FAIL sent chunked response to HTTP/1.0 request: ${http10Response}")
        }
        if (!http10Response.startsWith("HTTP/1.1 500 ")) {
            throw Exception("FAIL expected 500 rejection for chunked response to HTTP/1.0: ${http10Response}")
        }
        println("PASS http10_response_chunked_rejected")

        // HTTP/1.0 request containing Transfer-Encoding must be rejected with 400
        let rejectedRequest = sendRawAndReadAll(port, "POST /ok HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
        if (!rejectedRequest.startsWith("HTTP/1.1 400 ")) {
            throw Exception("FAIL expected 400 for HTTP/1.0 request with Transfer-Encoding: ${rejectedRequest}")
        }
        println("PASS http10_request_te_rejected")

        // WebSocket upgrade with non-empty Content-Length or Transfer-Encoding must be rejected (400, not 101)
        let wsKey = "dGhlIHNhbXBsZSBub25jZQ=="
        let wsWithBody =
            "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Key: ${wsKey}\r\nSec-WebSocket-Version: 13\r\nContent-Length: 4\r\n\r\nABCD"
        let bodyUpgrade = sendRawAndReadAll(port, wsWithBody)
        if (!bodyUpgrade.startsWith("HTTP/1.1 400 ") || bodyUpgrade.contains("101 Switching")) {
            throw Exception("FAIL expected 400 for WS upgrade with Content-Length: 4, got: ${bodyUpgrade}")
        }
        let wsChunked =
            "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Key: ${wsKey}\r\nSec-WebSocket-Version: 13\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
        let chunkedUpgrade = sendRawAndReadAll(port, wsChunked)
        if (!chunkedUpgrade.startsWith("HTTP/1.1 400 ") || chunkedUpgrade.contains("101 Switching")) {
            throw Exception("FAIL expected 400 for WS upgrade with Transfer-Encoding, got: ${chunkedUpgrade}")
        }
        println("PASS websocket_upgrade_body_rejected")
    } finally {
        server.close()
        fut.get()
    }
}

func testHttp1ClientEmptyContentLength(): Unit {
    // Raw server sends 200 OK with empty Content-Length header; client must reject immediately.
    let srv = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", 0))
    srv.bind()
    let port = (srv.localAddress as IPSocketAddress).getOrThrow().port
    let acceptFut = spawn {
        let conn = srv.accept()
        try {
            let buf = Array<Byte>(1024, repeat: 0)
            let _ = conn.read(buf)
            conn.write("HTTP/1.1 200 OK\r\nContent-Length:\r\n\r\nhello".toArray())
            sleep(Duration.second * 2)
        } catch (_: Exception) {
        } finally {
            conn.close()
        }
    }

    let client = ClientBuilder().readTimeout(Duration.second * 1).build()
    var rejected = false
    try {
        let _ = client.get("http://127.0.0.1:${port}/emptycl")
    } catch (_: HttpException) {
        rejected = true
    } finally {
        client.close()
        srv.close()
        acceptFut.get()
    }
    if (!rejected) {
        throw Exception("FAIL client accepted response with empty Content-Length")
    }
    println("PASS http1_client_empty_content_length_rejected")
}

func testZlibDecompressionRatio(): Unit {
    // 8 MiB of zeros compressed (~8 KiB) + 16 KiB trailing junk bytes must STILL exceed 1000:1 ratio!
    let compressedBuf = ByteBuffer()
    let comp = CompressOutputStream(compressedBuf, wrap: DeflateFormat)
    let zeros = Array<Byte>(65536, repeat: 0u8)
    for (_ in 0..130) { // ~8.125 MiB of zeros
        comp.write(zeros)
    }
    comp.flush()
    comp.close()
    let compressed = compressedBuf.bytes()
    // Append 16 KiB of trailing junk bytes (unconsumed by raw DEFLATE)
    let padded = Array<Byte>(compressed.size + 16384, repeat: 0x5Au8)
    compressed.copyTo(padded, 0, 0, compressed.size)

    // Test DecompressInputStream
    var inputRejected = false
    let dis = DecompressInputStream(ByteBuffer(padded), wrap: DeflateFormat)
    let outBuf = Array<Byte>(65536, repeat: 0u8)
    try {
        while (dis.read(outBuf) > 0) {}
    } catch (e: ZlibException) {
        if (e.message.contains("ratio")) {
            inputRejected = true
        }
    } finally {
        dis.close()
    }
    if (!inputRejected) {
        throw Exception("FAIL DecompressInputStream allowed bomb diluted with trailing bytes")
    }

    // Test DecompressOutputStream
    var outputRejected = false
    let sink = ByteBuffer()
    let dos = DecompressOutputStream(sink, wrap: DeflateFormat)
    try {
        dos.write(padded)
        dos.flush()
        dos.close()
    } catch (e: ZlibException) {
        if (e.message.contains("ratio")) {
            outputRejected = true
        }
        try { dos.close() } catch (_: Exception) {}
    }
    if (!outputRejected) {
        throw Exception("FAIL DecompressOutputStream allowed bomb diluted with trailing bytes")
    }
    println("PASS zlib_decompression_ratio_trailing_bytes")
}

func testTlsSessionFixes(certPath: String, keyPath: String): Unit {
    let cert = X509Certificate.decodeFromPem(readText(certPath))
    let key = GeneralPrivateKey.decodeFromPem(readText(keyPath))

    var srvCfg = TlsServerConfig(cert, key)
    srvCfg.supportedVersions = [V1_3]
    let frozenSrvCfg = srvCfg
    let sessionA = TlsServerSession.fromName("server-A")
    let sessionB = TlsServerSession.fromName("server-B")

    let listener = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", 0))
    listener.bind()
    let port = (listener.localAddress as IPSocketAddress).getOrThrow().port

    // Server accepts 3 connections:
    //   conn 0: uses sessionA (issues ticket)
    //   conn 1: uses sessionA (resumes ticketA -> SSL_session_reused == 1!)
    //   conn 2: uses sessionB (rejects ticketA -> full handshake!)
    let srvFut = spawn {
        for (i in 0..3) {
            let raw = listener.accept()
            let sess = if (i < 2) { sessionA } else { sessionB }
            let tls = TlsSocket.server(raw, session: sess, serverConfig: frozenSrvCfg)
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

    // Conn 0: get a real TLS 1.3 session from server A
    var ticketA: ?TlsClientSession = None
    let c0 = TcpSocket("127.0.0.1", port)
    c0.connect()
    let t0 = TlsSocket.client(c0, clientConfig: cliCfg)
    try {
        let hr0 = t0.handshake()
        let buf = Array<Byte>(16, repeat: 0)
        let _ = t0.read(buf) // reads post-handshake NewSessionTicket + 1 byte
        t0.write([2u8])
        if (let Some(s) <- hr0.session) {
            ticketA = s as TlsClientSession
        }
    } finally {
        t0.close()
        c0.close()
    }
    let offered = ticketA ?? throw Exception("FAIL expected ticket from server A")

    // Conn 1: offer ticketA to server A (same TlsServerSession -> MUST resume immediately on handshake!)
    let c1 = TcpSocket("127.0.0.1", port)
    c1.connect()
    let t1 = TlsSocket.client(c1, session: offered, clientConfig: cliCfg)
    try {
        let hr1 = t1.handshake()
        if (hr1.session.isNone()) {
            throw Exception("FAIL confirmed resumed TLS 1.3 session was not reported")
        }
        let buf = Array<Byte>(16, repeat: 0)
        let _ = t1.read(buf)
        t1.write([2u8])
    } finally {
        t1.close()
        c1.close()
    }

    // Conn 2: offer ticketA to server B (different TlsServerSession -> server rejects ticket -> full handshake!)
    let c2 = TcpSocket("127.0.0.1", port)
    c2.connect()
    let t2 = TlsSocket.client(c2, session: offered, clientConfig: cliCfg)
    try {
        let hr2 = t2.handshake()
        // Immediately after a full handshake (before reading post-handshake tickets),
        // hr2.session MUST be None (must NOT expose the rejected offered session!).
        if (hr2.session.isSome()) {
            throw Exception("FAIL rejected offered TLS session was falsely reported as negotiated")
        }
        let buf = Array<Byte>(16, repeat: 0)
        let _ = t2.read(buf)
        t2.write([2u8])
    } finally {
        t2.close()
        c2.close()
    }
    srvFut.get()
    listener.close()
    println("PASS tls_rejected_session_not_reported_and_stateful_v13")
}

func testJsonFloatLocaleIndependence(): Unit {
    // Verify DOM + stream float serialization and parsing produce exact dot-decimal JSON.
    let arr = JsonArray([JsonFloat(1.5), JsonFloat(1e-7), JsonFloat(-0.0)])
    let s = arr.toString()
    if (!s.contains("1.5") || s.contains("1,5")) {
        throw Exception("FAIL unexpected DOM JSON float output: ${s}")
    }
    let parsed = JsonValue.fromStr("[1.5, 1e-7]")
    let pa = parsed.asArray()
    if (pa[0].asFloat().getValue() != 1.5) {
        throw Exception("FAIL unexpected DOM parsed float")
    }
    let buf = ByteBuffer()
    let w = JsonWriter(buf)
    w.startArray()
    w.writeValue(1.5)
    w.writeValue(1e-7)
    w.endArray()
    w.flush()
    let streamOut = String.fromUtf8(buf.bytes())
    if (streamOut != "[1.5,1e-07]" && streamOut != "[1.5,1e-7]") {
        throw Exception("FAIL unexpected stream JSON float output: ${streamOut}")
    }
    println("PASS json_float_roundtrip")
}

main(args: Array<String>): Int64 {
    testHttp1Fixes()
    testHttp1ClientEmptyContentLength()
    testZlibDecompressionRatio()
    testTlsSessionFixes(args[0], args[1])
    testJsonFloatLocaleIndependence()
    println("ALL PUBLIC REGRESSION TESTS PASSED")
    return 0
}
