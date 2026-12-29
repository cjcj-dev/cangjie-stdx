/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Public-API regression tests for stdx soundness batch 1 (Bugs #2, #3, #4, #10, #11, #14).
import std.collection.ArrayList
import std.io.ByteBuffer
import std.net.TcpSocket
import std.sync.*
import std.time.*
import stdx.compress.zlib.*
import stdx.encoding.json.*
import stdx.log.LogLevel
import stdx.net.http.*
import stdx.serialization.serialization.*

var failures: Int64 = 0

func check(cond: Bool, msg: String): Unit {
    if (!cond) {
        println("FAIL: ${msg}")
        failures += 1
    }
}

func makeMaskedWsTextFrame(payload: String): Array<Byte> {
    let data = payload.toArray()
    let mask: Array<Byte> = [0x12u8, 0x34u8, 0x56u8, 0x78u8]
    let out = Array<Byte>(2 + 4 + data.size, repeat: 0u8)
    out[0] = 0x81u8 // FIN + Text
    out[1] = 0x80u8 | UInt8(data.size) // MASK + len (<126)
    for (i in 0..4) {
        out[2 + i] = mask[i]
    }
    for (i in 0..data.size) {
        out[6 + i] = data[i] ^ mask[i & 3]
    }
    return out
}

func readHttpHead(sock: TcpSocket): (String, Array<Byte>) {
    let buf = Array<Byte>(4096, repeat: 0u8)
    var used = 0
    while (used < buf.size) {
        let n = sock.read(buf[used..])
        if (n <= 0) {
            break
        }
        used += n
        let s = String.fromUtf8(buf[..used])
        if (let Some(idx) <- s.indexOf("\r\n\r\n")) {
            let headEnd = idx + 4
            return (String.fromUtf8(buf[..headEnd]), buf[headEnd..used])
        }
    }
    return (String.fromUtf8(buf[..used]), Array<Byte>())
}

// Bug #2: WebSocket upgrade must detach server windows preserving read-ahead bytes
// and must not release live native storage when handler returns while WebSocket is active.
func testBug2WebSocketHandoff(): Unit {
    let ready = AtomicBool(false)
    let wsDone = AtomicBool(false)
    let wsReadResult = Box<String>("")
    let wsErr = Box<String>("")
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })

    server.distributor.register("/ws", { ctx =>
        let ws = WebSocket.upgradeFromServer(ctx)
        // Spawn reader/writer that outlives the HTTP handler so HttpServer1.serve()
        // runs its finally block while WebSocket still owns the socket!
        spawn {
            try {
                // Give HttpServer1.serve() time to unwind and run its finally block.
                sleep(Duration.millisecond * 80)
                let frame = ws.read()
                wsReadResult.value = String.fromUtf8(frame.payload)
                ws.write(TextWebFrame, "ack:${wsReadResult.value}".toArray())
                ws.closeConn()
            } catch (e: Exception) {
                wsErr.value = e.toString()
            } finally {
                wsDone.store(true)
            }
        }
    })

    let srvFut = spawn { server.serve() }
    try {
        for (_ in 0..500 where !ready.load()) {
            sleep(Duration.millisecond * 5)
        }
        check(ready.load(), "Bug #2: server bind")

        try (sock = TcpSocket("127.0.0.1", server.port)) {
            sock.connect(timeout: Duration.second * 3)
            sock.readTimeout = Duration.second * 3
            let reqStr = "GET /ws HTTP/1.1\r\n" +
                "Host: localhost\r\n" +
                "Upgrade: websocket\r\n" +
                "Connection: Upgrade\r\n" +
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
                "Sec-WebSocket-Version: 13\r\n\r\n"
            let reqBytes = reqStr.toArray()
            let frameBytes = makeMaskedWsTextFrame("hello-pipelined")
            let combined = Array<Byte>(reqBytes.size + frameBytes.size, repeat: 0u8)
            reqBytes.copyTo(combined, 0, 0, reqBytes.size)
            frameBytes.copyTo(combined, 0, reqBytes.size, frameBytes.size)
            // Send upgrade handshake + first WebSocket frame in one TCP segment!
            sock.write(combined)

            let (head, rest) = readHttpHead(sock)
            check(head.startsWith("HTTP/1.1 101 "), "Bug #2: expected 101 Switching Protocols, got '${head}'")

            // Read server's unmasked text frame reply
            let replyBuf = Array<Byte>(128, repeat: 0u8)
            var got = 0
            if (rest.size > 0) {
                rest.copyTo(replyBuf, 0, 0, rest.size)
                got = rest.size
            }
            while (got < 2 + "ack:hello-pipelined".size) {
                let n = try {
                    sock.read(replyBuf[got..])
                } catch (_: Exception) {
                    0
                }
                if (n <= 0) {
                    break
                }
                got += n
            }
            var replyPayload = ""
            if (got >= 2) {
                let plen = Int64(replyBuf[1] & 0x7Fu8)
                if (got >= 2 + plen) {
                    replyPayload = String.fromUtf8(replyBuf[2..2 + plen])
                }
            }
            check(replyPayload == "ack:hello-pipelined", "Bug #2: expected 'ack:hello-pipelined', got '${replyPayload}' (wsRead='${wsReadResult.value}', wsErr='${wsErr.value}')")
        }

        for (_ in 0..400 where !wsDone.load()) {
            sleep(Duration.millisecond * 5)
        }
        check(wsErr.value.isEmpty(), "Bug #2: unexpected ws worker error: ${wsErr.value}")
    } finally {
        server.close()
        srvFut.get()
    }
}

// Bug #3: Failed zlib close must set closed = true and guard null stream pointer.
func testBug3ZlibCloseThenRead(): Unit {
    let input = ByteBuffer()
    input.write("abc".toArray())
    let cis = CompressInputStream(input, wrap: GzipFormat)
    let one = Array<Byte>(1, repeat: 0u8)
    let n1 = cis.read(one)
    check(n1 == 1, "Bug #3: initial read expected 1 byte, got ${n1}")

    var closeThrew = false
    try {
        cis.close()
    } catch (_: ZlibException) {
        closeThrew = true
    }
    check(closeThrew, "Bug #3: premature gzip close expected ZlibException(Z_DATA_ERROR)")

    // Subsequent read must return 0 cleanly and NOT dereference null z_stream!
    let n2 = cis.read(one)
    check(n2 == 0, "Bug #3: read after failed close expected 0, got ${n2}")
    // Second close must also be safe no-op
    cis.close()
}

// Bug #4: Graceful shutdown must close persistent keep-alive sockets even if worker exits
// during _onShutdown before closeDirectConns drains the shard.
func testBug4GracefulShutdownClosesKeepAlive(): Unit {
    let ready = AtomicBool(false)
    let inShutdown = AtomicBool(false)
    let releaseShutdown = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    server.onShutdown({ =>
        inShutdown.store(true)
        // Pause graceful shutdown until worker has finished response and exited serve()
        let deadline = MonoTime.now() + Duration.second * 2
        while (!releaseShutdown.load() && MonoTime.now() < deadline) {
            sleep(Duration.millisecond * 10)
        }
    })
    server.distributor.register("/ka", { ctx =>
        // Trigger closeGracefully() while request is in flight so server.quit becomes true
        spawn { server.closeGracefully() }
        let deadline = MonoTime.now() + Duration.second * 2
        while (!inShutdown.load() && MonoTime.now() < deadline) {
            sleep(Duration.millisecond * 5)
        }
        ctx.responseBuilder.body("bye")
    })

    let srvFut = spawn { server.serve() }
    try {
        for (_ in 0..500 where !ready.load()) {
            sleep(Duration.millisecond * 5)
        }
        check(ready.load(), "Bug #4: server bind")

        try (sock = TcpSocket("127.0.0.1", server.port)) {
            sock.connect(timeout: Duration.second * 3)
            sock.readTimeout = Duration.second * 1
            sock.write("GET /ka HTTP/1.1\r\nHost: localhost\r\n\r\n".toArray())
            let (head, rest) = readHttpHead(sock)
            check(head.startsWith("HTTP/1.1 200 OK"), "Bug #4: expected 200 OK, got '${head}'")
            // Ensure body "bye" is read
            var bodyCount = rest.size
            let b = Array<Byte>(64, repeat: 0u8)
            while (bodyCount < 3) {
                let n = sock.read(b)
                if (n <= 0) { break }
                bodyCount += n
            }
            check(bodyCount == 3, "Bug #4: expected 3-byte body, got ${bodyCount}")

            // Give HttpServer1 worker time to finish process() -> exit loop -> unregister from shard!
            sleep(Duration.millisecond * 100)
            // Now let closeGracefully() finish draining shards.
            releaseShutdown.store(true)

            // Client MUST observe EOF (0) on the keep-alive socket, NOT a timeout!
            var eofObserved = false
            try {
                let n = sock.read(b)
                eofObserved = (n == 0)
            } catch (_: Exception) {
                eofObserved = false
            }
            check(eofObserved, "Bug #4: keep-alive socket was not closed during graceful shutdown!")
        }
    } finally {
        releaseShutdown.store(true)
        server.close()
        srvFut.get()
    }
}

// Bug #10: Bare HTTP/1.0 GET must not advertise Connection: keep-alive before closing.
func testBug10Http10Persistence(): Unit {
    let ready = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.afterBind({ => ready.store(true) })
    server.distributor.register("/simple", { ctx =>
        ctx.responseBuilder.body("ok")
    })
    server.distributor.register("/custom", { ctx =>
        ctx.responseBuilder.header("X-Test", "1").body("ok")
    })

    let srvFut = spawn { server.serve() }
    try {
        for (_ in 0..500 where !ready.load()) {
            sleep(Duration.millisecond * 5)
        }
        check(ready.load(), "Bug #10: server bind")

        // 1. Bare HTTP/1.0 GET on fast simple response path -> must say connection: close and close
        try (sock = TcpSocket("127.0.0.1", server.port)) {
            sock.connect(timeout: Duration.second * 3)
            sock.readTimeout = Duration.second * 3
            sock.write("GET /simple HTTP/1.0\r\nHost: localhost\r\n\r\n".toArray())
            let (head, rest) = readHttpHead(sock)
            let lower = head.toAsciiLower()
            check(!lower.contains("connection: keep-alive"), "Bug #10 fast path: bare HTTP/1.0 advertised keep-alive: ${head}")
            check(lower.contains("connection: close"), "Bug #10 fast path: bare HTTP/1.0 missing connection: close: ${head}")
            // Verify body + EOF
            var got = rest.size
            let tmp = Array<Byte>(64, repeat: 0u8)
            while (got < 2) {
                let n = sock.read(tmp)
                if (n <= 0) { break }
                got += n
            }
            check(sock.read(tmp) == 0, "Bug #10 fast path: server should close after bare HTTP/1.0")
        }

        // 2. Bare HTTP/1.0 GET on slow response path (custom header) -> must say connection: close
        try (sock = TcpSocket("127.0.0.1", server.port)) {
            sock.connect(timeout: Duration.second * 3)
            sock.readTimeout = Duration.second * 3
            sock.write("GET /custom HTTP/1.0\r\nHost: localhost\r\n\r\n".toArray())
            let (head, _) = readHttpHead(sock)
            let lower = head.toAsciiLower()
            check(!lower.contains("connection: keep-alive"), "Bug #10 slow path: bare HTTP/1.0 advertised keep-alive: ${head}")
            check(lower.contains("connection: close"), "Bug #10 slow path: bare HTTP/1.0 missing connection: close: ${head}")
        }

        // 3. Explicit HTTP/1.0 Connection: keep-alive -> must advertise keep-alive AND stay open
        try (sock = TcpSocket("127.0.0.1", server.port)) {
            sock.connect(timeout: Duration.second * 3)
            sock.readTimeout = Duration.second * 3
            sock.write("GET /simple HTTP/1.0\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n".toArray())
            let (head1, rest1) = readHttpHead(sock)
            check(head1.toAsciiLower().contains("connection: keep-alive"), "Bug #10 opt-in keep-alive: ${head1}")
            var got1 = rest1.size
            let tmp = Array<Byte>(64, repeat: 0u8)
            while (got1 < 2) {
                let n = sock.read(tmp)
                if (n <= 0) { break }
                got1 += n
            }
            // Send second request on the SAME persistent socket!
            sock.write("GET /simple HTTP/1.0\r\nHost: localhost\r\n\r\n".toArray())
            let (head2, _) = readHttpHead(sock)
            check(head2.startsWith("HTTP/1.1 200 OK"), "Bug #10 second request on keep-alive failed: ${head2}")
            check(head2.toAsciiLower().contains("connection: close"), "Bug #10 second bare HTTP/1.0 missing close: ${head2}")
        }
    } finally {
        server.close()
        srvFut.get()
    }
}

// Bug #11: DataModelStruct field index invalidation when getFields() is mutated in place.
func testBug11DataModelStructStaleIndex(): Unit {
    let dms = DataModelStruct()
    for (i in 0..9) {
        dms.add(Field("f${i}", DataModelInt(i)))
    }
    // Warm the index (> INDEX_THRESHOLD = 8)
    let warmed = (dms.get("f0") as DataModelInt)?.getValue() ?? -1
    check(warmed == 0, "Bug #11: warmup lookup failed")

    // Mutate element 0 in place without changing fields.size
    let list = dms.getFields()
    list[0] = Field("renamed", DataModelInt(42))

    // Lookup of new name must succeed, old name must return DataModelNull
    let gotNew = dms.get("renamed")
    check(gotNew is DataModelInt, "Bug #11: get(\"renamed\") returned non-int after in-place replace")
    if (let Some(v) <- (gotNew as DataModelInt)) {
        check(v.getValue() == 42, "Bug #11: get(\"renamed\") expected 42, got ${v.getValue()}")
    }
    check(dms.get("f0") is DataModelNull, "Bug #11: get(\"f0\") should return DataModelNull after rename")

    // Adding "renamed" must update slot 0, NOT append a duplicate 10th element
    dms.add(Field("renamed", DataModelInt(99)))
    check(dms.getFields().size == 9, "Bug #11: add(\"renamed\") appended duplicate, size=${dms.getFields().size}")
    let gotUpdated = (dms.get("renamed") as DataModelInt)?.getValue() ?? -1
    check(gotUpdated == 99, "Bug #11: updated value expected 99, got ${gotUpdated}")

    // Also test DataModelStruct(externalList) mutated via original reference
    let ext = ArrayList<Field>()
    for (i in 0..9) {
        ext.add(Field("k${i}", DataModelInt(i)))
    }
    let dms2 = DataModelStruct(ext)
    let _ = dms2.get("k0")
    ext[0] = Field("ext_renamed", DataModelInt(77))
    let gotExt = (dms2.get("ext_renamed") as DataModelInt)?.getValue() ?? -1
    check(gotExt == 77, "Bug #11: init(list) external mutation expected 77, got ${gotExt}")
}

// Bug #14: JsonFloat small values (1e-7) must not round to 0; integers like 10.0 must not corrupt.
func testBug14JsonFloatSmallValues(): Unit {
    let obj = JsonObject()
    obj.put("small", JsonFloat(1e-7))
    obj.put("negSmall", JsonFloat(-1e-7))
    obj.put("tiny", JsonFloat(1e-100))
    obj.put("minDenorm", JsonFloat(Float64.MinDenormal))
    obj.put("ten", JsonFloat(10.0))
    obj.put("one", JsonFloat(1.0))
    obj.put("prec", JsonFloat(1.23456789))
    obj.put("big", JsonFloat(1e300))

    let text = obj.toString()
    let parsed = JsonValue.fromStr(text).asObject()
    check(parsed["small"].asFloat().getValue() == 1e-7, "Bug #14: nested 1e-7 roundtrip failed (text=${text})")
    check(parsed["negSmall"].asFloat().getValue() == -1e-7, "Bug #14: nested -1e-7 roundtrip failed (text=${text})")
    check(parsed["tiny"].asFloat().getValue() == 1e-100, "Bug #14: nested 1e-100 roundtrip failed")
    check(parsed["minDenorm"].asFloat().getValue() == Float64.MinDenormal, "Bug #14: MinDenormal roundtrip failed")
    check(parsed["ten"].asFloat().getValue() == 10.0, "Bug #14: 10.0 corrupted (text=${text})")
    check(parsed["one"].asFloat().getValue() == 1.0, "Bug #14: 1.0 corrupted (text=${text})")
    check(parsed["prec"].asFloat().getValue() == 1.23456789, "Bug #14: 1.23456789 lost precision (text=${text})")
    check(parsed["big"].asFloat().getValue() == 1e300, "Bug #14: 1e300 roundtrip failed")

    // Also check pretty-printed form and top-level JsonFloat(1e-7)
    let pretty = obj.toJsonString()
    let parsedPretty = JsonValue.fromStr(pretty).asObject()
    check(parsedPretty["small"].asFloat().getValue() == 1e-7, "Bug #14: pretty 1e-7 roundtrip failed")

    let topStr = JsonFloat(1e-7).toString()
    let topVal = JsonValue.fromStr(topStr).asFloat().getValue()
    check(topVal == 1e-7, "Bug #14: top-level JsonFloat(1e-7).toString()='${topStr}' parsed as ${topVal}")
}

main(args: Array<String>): Int64 {
    let target = if (args.size > 0) { args[0] } else { "all" }
    if (target == "all" || target == "2") { testBug2WebSocketHandoff() }
    if (target == "all" || target == "3") { testBug3ZlibCloseThenRead() }
    if (target == "all" || target == "4") { testBug4GracefulShutdownClosesKeepAlive() }
    if (target == "all" || target == "10") { testBug10Http10Persistence() }
    if (target == "all" || target == "11") { testBug11DataModelStructStaleIndex() }
    if (target == "all" || target == "14") { testBug14JsonFloatSmallValues() }

    if (failures == 0) {
        println("STDX_SOUNDNESS_BATCH1_PUBLIC_PASS (${target})")
        return 0
    }
    println("STDX_SOUNDNESS_BATCH1_PUBLIC_FAIL (${target}): ${failures} failures")
    return 1
}
