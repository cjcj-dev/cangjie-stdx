/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Public end-to-end regression tests for Wave 5A/5B/6 + Codex C4 fixes:
// - H1-1: client does not pool connection with unread remainingData
// - H1-2: client does not pool connection whose declared request body was skipped
// - H1-3: server closes after latched chunked framing/trailer error even if handler catches it
// - H1-4: server honors its own Connection: close and refuses pipelined next request
// - Codex C4: ActorFuture.get(timeout) respects timeout without deadlocking on running closure
package default

import std.collection.ArrayList
import std.io.ByteBuffer
import std.net.*
import std.sync.*
import std.time.*
import stdx.actors.*
import stdx.net.http.*

private func assertEq<T>(actual: T, expected: T, label: String): Unit where T <: Equatable<T> & ToString {
    if (actual != expected) {
        throw Exception("FAIL ${label}: expected '${expected}', got '${actual}'")
    }
}

private func assertTrue(cond: Bool, label: String): Unit {
    if (!cond) {
        throw Exception("FAIL ${label}")
    }
}

private func readAllText(resp: HttpResponse): String {
    let out = ArrayList<Byte>()
    let buf = Array<Byte>(1024, repeat: 0)
    while (true) {
        let n = resp.body.read(buf)
        if (n <= 0) { break }
        out.add(all: buf[..n])
    }
    return String.fromUtf8(out.toArray())
}

private func readUntilHeadersEnd(sock: TcpSocket): String {
    let acc = ArrayList<Byte>()
    let buf = Array<Byte>(1024, repeat: 0)
    while (true) {
        let n = sock.read(buf)
        if (n <= 0) { break }
        acc.add(all: buf[..n])
        let s = String.fromUtf8(acc.toArray())
        if (s.contains("\r\n\r\n")) {
            return s
        }
    }
    return String.fromUtf8(acc.toArray())
}

// H1-1: Client must not pool a connection with unread trailing bytes (piggybacked response).
func testH1_1ClientRejectsResidueInPool(): Unit {
    let serverSock = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", 0))
    serverSock.bind()
    let port = (serverSock.localAddress as IPSocketAddress).getOrThrow().port
    let connCount = AtomicInt64(0)

    let serverFut = spawn {
        // Conn 1: send CL:0 response + smuggled EVIL response in a single write
        let c1 = serverSock.accept()
        connCount.fetchAdd(1)
        let _ = readUntilHeadersEnd(c1)
        let poisoned = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" +
            "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nEVIL"
        c1.write(poisoned.toArray())

        // Conn 2: if client properly discards conn1, /second arrives on a new connection
        let c2 = serverSock.accept(timeout: Duration.second * 3)
        connCount.fetchAdd(1)
        let _ = readUntilHeadersEnd(c2)
        c2.write("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nGOOD".toArray())
        c2.close()
        c1.close()
    }

    let client = ClientBuilder().build()
    try {
        let r1 = client.get("http://127.0.0.1:${port}/first")
        assertEq(r1.status, 200u16, "H1-1 r1 status")
        let r2 = client.get("http://127.0.0.1:${port}/second")
        assertEq(r2.status, 200u16, "H1-1 r2 status")
        let body2 = readAllText(r2)
        assertEq(body2, "GOOD", "H1-1 r2 must not receive poisoned EVIL response")
        assertEq(connCount.load(), 2, "H1-1 must open second connection")
    } finally {
        client.close()
        serverFut.get()
        serverSock.close()
    }
    println("PASS H1-1 client_rejects_residue_in_pool")
}

// H1-2: Client must not pool a connection whose declared request body was skipped (417 to Expect: 100-continue).
func testH1_2ClientClosesOnSkippedBody(): Unit {
    let serverSock = TcpServerSocket(bindAt: IPSocketAddress("127.0.0.1", 0))
    serverSock.bind()
    let port = (serverSock.localAddress as IPSocketAddress).getOrThrow().port
    let connCount = AtomicInt64(0)

    let serverFut = spawn {
        // Conn 1: receive POST with Expect: 100-continue, immediately reply 417 CL:0
        let c1 = serverSock.accept()
        connCount.fetchAdd(1)
        let _ = readUntilHeadersEnd(c1)
        c1.write("HTTP/1.1 417 Expectation Failed\r\nContent-Length: 0\r\n\r\n".toArray())

        // Conn 2: client must open a fresh connection for /second
        let c2 = serverSock.accept(timeout: Duration.second * 3)
        connCount.fetchAdd(1)
        let _ = readUntilHeadersEnd(c2)
        c2.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK".toArray())
        c2.close()
        c1.close()
    }

    let client = ClientBuilder().build()
    try {
        let req1 = HttpRequestBuilder()
            .post()
            .url("http://127.0.0.1:${port}/upload")
            .header("expect", "100-continue")
            .body("0123456789012345678901234567890123456789")
            .build()
        let r1 = client.send(req1)
        assertEq(r1.status, 417u16, "H1-2 r1 status")
        let r2 = client.get("http://127.0.0.1:${port}/second")
        assertEq(r2.status, 200u16, "H1-2 r2 status")
        assertEq(readAllText(r2), "OK", "H1-2 r2 body")
        assertEq(connCount.load(), 2, "H1-2 must open second connection after skipped body")
    } finally {
        client.close()
        serverFut.get()
        serverSock.close()
    }
    println("PASS H1-2 client_closes_on_skipped_body")
}

// H1-3: Server must close after chunked framing error (bad size & bad trailer) even when handler catches it.
func testH1_3ServerLatchesChunkedError(): Unit {
    let smuggledHits = AtomicInt64(0)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.distributor.register("/chunk") { ctx =>
        let buf = Array<Byte>(128, repeat: 0)
        try {
            while (ctx.request.body.read(buf) > 0) {}
            ctx.responseBuilder.status(200).body("ok")
        } catch (_: Exception) {
            // Handler catches framing error and tries to keep connection alive
            ctx.responseBuilder.status(400).header("connection", "keep-alive").body("caught")
        }
    }
    server.distributor.register("/smuggled") { ctx =>
        smuggledHits.fetchAdd(1)
        ctx.responseBuilder.status(200).body("SMUGGLED")
    }
    spawn { server.serve() }
    sleep(Duration.millisecond * 100)
    let port = server.port

    try {
        let payloads = [
            // Bad chunk size followed by valid terminator and smuggled request
            "POST /chunk HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" +
                "zz\r\n0\r\n\r\n" +
                "GET /smuggled HTTP/1.1\r\nHost: localhost\r\n\r\n",
            // Bad trailer followed by smuggled request
            "POST /chunk HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" +
                "0\r\nno colon here\r\n\r\n" +
                "GET /smuggled HTTP/1.1\r\nHost: localhost\r\n\r\n"
        ]
        for (p in payloads) {
            let sock = TcpSocket("127.0.0.1", port)
            sock.connect()
            sock.readTimeout = Duration.second * 2
            sock.write(p.toArray())
            let resp = ArrayList<Byte>()
            let buf = Array<Byte>(1024, repeat: 0)
            while (true) {
                try {
                    let n = sock.read(buf)
                    if (n <= 0) { break }
                    resp.add(all: buf[..n])
                } catch (_: Exception) {
                    break
                }
            }
            sock.close()
            let text = String.fromUtf8(resp.toArray())
            assertTrue(text.contains("400"), "H1-3 expected 400 response, got: ${text}")
            assertTrue(!text.contains("SMUGGLED"), "H1-3 smuggled request must never be served")
        }
        assertEq(smuggledHits.load(), 0, "H1-3 smuggled handler hit count")
    } finally {
        server.close()
    }
    println("PASS H1-3 server_latches_chunked_error")
}

// H1-4: Server must honor its own Connection: close header and refuse pipelined next request.
func testH1_4ServerHonorsResponseConnectionClose(): Unit {
    let secondHits = AtomicInt64(0)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.distributor.register("/close") { ctx =>
        ctx.responseBuilder.status(200).header("connection", "close").body("bye")
    }
    server.distributor.register("/second") { ctx =>
        secondHits.fetchAdd(1)
        ctx.responseBuilder.status(200).body("SECOND")
    }
    spawn { server.serve() }
    sleep(Duration.millisecond * 100)
    let port = server.port

    try {
        let sock = TcpSocket("127.0.0.1", port)
        sock.connect()
        sock.readTimeout = Duration.second * 2
        let pipelined = "GET /close HTTP/1.1\r\nHost: localhost\r\n\r\n" +
            "GET /second HTTP/1.1\r\nHost: localhost\r\n\r\n"
        sock.write(pipelined.toArray())
        let resp = ArrayList<Byte>()
        let buf = Array<Byte>(1024, repeat: 0)
        while (true) {
            try {
                let n = sock.read(buf)
                if (n <= 0) { break }
                resp.add(all: buf[..n])
            } catch (_: Exception) {
                break
            }
        }
        sock.close()
        let text = String.fromUtf8(resp.toArray())
        assertTrue(text.contains("bye"), "H1-4 expected /close body")
        assertTrue(!text.contains("SECOND"), "H1-4 /second must not be served after Connection: close")
        assertEq(secondHits.load(), 0, "H1-4 second handler hit count")
    } finally {
        server.close()
    }
    println("PASS H1-4 server_honors_response_connection_close")
}

// Codex C4: ActorFuture.get(timeout) must not deadlock when the actor closure waits for caller signal.
func testCodexC4ActorFutureTimedGetNoDeadlock(): Unit {
    let dispatcher = SequentialDispatcher()
    let started = AtomicBool(false)
    let release = AtomicBool(false)

    let fut = dispatcher.post<Int64>({ =>
        started.store(true)
        while (!release.load()) {
            sleep(Duration.millisecond * 5)
        }
        return 42
    })

    // Wait until worker is actively inside closure()
    while (!started.load()) {
        sleep(Duration.millisecond * 2)
    }

    // Previously this deadlocked forever because execute() held mtx while running closure()!
    let t0 = MonoTime.now()
    let timed = fut.get(Duration.millisecond * 40)
    let elapsed = MonoTime.now() - t0
    assertTrue(timed.isNone(), "C4 timed get should return None before signal")
    assertTrue(elapsed < Duration.second, "C4 timed get took too long: ${elapsed.toMilliseconds()}ms")

    // Now unblock closure and verify get() returns 42
    release.store(true)
    assertEq(fut.get(), 42, "C4 final ActorFuture.get()")
    println("PASS Codex-C4 actor_future_timed_get_no_deadlock")
}

main(): Int64 {
    testH1_1ClientRejectsResidueInPool()
    testH1_2ClientClosesOnSkippedBody()
    testH1_3ServerLatchesChunkedError()
    testH1_4ServerHonorsResponseConnectionClose()
    testCodexC4ActorFutureTimedGetNoDeadlock()
    println("ALL_WAVE5_6_PUBLIC_TESTS_PASS")
    return 0
}
