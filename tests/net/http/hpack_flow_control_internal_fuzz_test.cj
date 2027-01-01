/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Compile with cjc --test alongside src/stdx/net/http/*.cj on Linux.
// Internal HTTP/2 & HPACK property-based fuzzing and flow-control regressions:
// - HPACK 1,200-block randomized encoder/decoder round-trip with dynamic table swings (4096->0->256->8192)
// - HPACK 500+ malformed, truncated, and overflow wire inputs verifying clean HpackException
// - HTTP/2 server small initialWindowSize (no UInt32 underflow in sendWindowUpdate)
// - HTTP/2 server RST_STREAM & rejected DATA connection flow-control window replenishment
package stdx.net.http

import std.collection.*
import std.net.*
import std.sync.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private class HpackFuzzRng {
    var state: UInt64
    init(seed: UInt64) {
        this.state = if (seed == 0u64) { 0x9E37_79B9_7F4A_7C15u64 } else { seed }
    }
    @OverflowWrapping
    func nextU64(): UInt64 {
        var x = state
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        state = x
        return x
    }
    func nextInt(bound: Int64): Int64 {
        return Int64(nextU64() % UInt64(bound))
    }
}

private class HpackFuzzPipeSocket <: StreamingSocket {
    let inQ = ArrayList<UInt8>()
    let outQ = ArrayList<UInt8>()
    let mtx = Monitor()
    var closed = false

    public prop localAddress: SocketAddress { get() { IPSocketAddress("127.0.0.1", 8080) } }
    public prop remoteAddress: SocketAddress { get() { IPSocketAddress("127.0.0.1", 12345) } }
    public mut prop readTimeout: ?Duration { get() { None } set(_) {} }
    public mut prop writeTimeout: ?Duration { get() { None } set(_) {} }

    func feed(bytes: Array<UInt8>): Unit {
        synchronized(mtx) {
            inQ.add(all: bytes)
            mtx.notifyAll()
        }
    }

    func feedEof(): Unit {
        synchronized(mtx) {
            closed = true
            mtx.notifyAll()
        }
    }

    func waitWritten(minBytes: Int64, maxWaitMs!: Int64 = 1000): Unit {
        let deadline = MonoTime.now() + Duration.millisecond * maxWaitMs
        synchronized(mtx) {
            while (outQ.size < minBytes && !closed && MonoTime.now() < deadline) {
                mtx.wait(timeout: Duration.millisecond * 10)
            }
        }
    }

    func takeWritten(): Array<UInt8> {
        synchronized(mtx) {
            let res = outQ.toArray()
            outQ.clear()
            return res
        }
    }

    public func read(buf: Array<UInt8>): Int64 {
        synchronized(mtx) {
            while (inQ.isEmpty() && !closed) {
                mtx.wait(timeout: Duration.millisecond * 50)
            }
            if (inQ.isEmpty()) { return 0 }
            let n = min(buf.size, inQ.size)
            for (i in 0..n) { buf[i] = inQ[i] }
            inQ.remove(0..n)
            return n
        }
    }

    public func write(payload: Array<UInt8>): Unit {
        synchronized(mtx) {
            if (closed) { return }
            outQ.add(all: payload)
            mtx.notifyAll()
        }
    }

    public func close(): Unit {
        synchronized(mtx) { closed = true; mtx.notifyAll() }
    }

    public func isClosed(): Bool {
        synchronized(mtx) { closed }
    }

    public func toString(): String { "HpackFuzzPipeSocket" }
}

private func hpackFuzzEncodeBlock(encoder: Encoder, fields: FieldsList, blockSize!: Int64 = 16384): Array<Byte> {
    let sock = HpackFuzzPipeSocket()
    let bw = BufferedWriter(sock)
    let fw = FieldsWriter(bw)
    fw.blockSize = blockSize
    fw.buffer = Array<Byte>(blockSize, repeat: 0u8)
    fw.streamId = 1u32
    fw.streamEnd = true
    encoder.encodeTo(fields, fw)
    bw.flush()
    let raw = sock.takeWritten()
    let hpack = ArrayList<Byte>()
    var pos = 0
    while (pos + 9 <= raw.size) {
        let flen = (Int64(raw[pos]) << 16) | (Int64(raw[pos + 1]) << 8) | Int64(raw[pos + 2])
        pos += 9
        if (pos + flen <= raw.size) {
            hpack.add(all: raw[pos..(pos + flen)])
        }
        pos += flen
    }
    return hpack.toArray()
}

private func hpackFuzzMakeH2Frame(frameType: UInt8, flags: UInt8, streamId: UInt32, payload: Array<UInt8>): Array<UInt8> {
    let len = payload.size
    let out = Array<UInt8>(9 + len, repeat: 0u8)
    out[0] = UInt8((len >> 16) & 0xFF)
    out[1] = UInt8((len >> 8) & 0xFF)
    out[2] = UInt8(len & 0xFF)
    out[3] = frameType
    out[4] = flags
    out[5] = UInt8((streamId >> 24) & 0x7F)
    out[6] = UInt8((streamId >> 16) & 0xFF)
    out[7] = UInt8((streamId >> 8) & 0xFF)
    out[8] = UInt8(streamId & 0xFF)
    payload.copyTo(out, 0, 9, len)
    return out
}

private func hpackFuzzSumConnWindowUpdates(raw: Array<UInt8>): Int64 {
    var pos = 0
    var total: Int64 = 0
    while (pos + 9 <= raw.size) {
        let flen = (Int64(raw[pos]) << 16) | (Int64(raw[pos + 1]) << 8) | Int64(raw[pos + 2])
        let ftype = raw[pos + 3]
        let sid = ((UInt32(raw[pos + 5]) & 0x7Fu32) << 24) | (UInt32(raw[pos + 6]) << 16) | (UInt32(raw[pos + 7]) << 8) | UInt32(raw[pos + 8])
        pos += 9
        if (pos + flen > raw.size) { break }
        if (ftype == 0x08u8 && sid == 0u32 && flen == 4) {
            let inc = ((UInt32(raw[pos]) & 0x7Fu32) << 24) | (UInt32(raw[pos + 1]) << 16) | (UInt32(raw[pos + 2]) << 8) | UInt32(raw[pos + 3])
            total += Int64(inc)
        }
        pos += flen
    }
    return total
}

private func hpackFuzzHasGoawayError(raw: Array<UInt8>): Bool {
    var pos = 0
    while (pos + 9 <= raw.size) {
        let flen = (Int64(raw[pos]) << 16) | (Int64(raw[pos + 1]) << 8) | Int64(raw[pos + 2])
        let ftype = raw[pos + 3]
        pos += 9
        if (pos + flen > raw.size) { break }
        if (ftype == 0x07u8 && flen >= 8) {
            let errCode = (UInt32(raw[pos + 4]) << 24) | (UInt32(raw[pos + 5]) << 16) | (UInt32(raw[pos + 6]) << 8) | UInt32(raw[pos + 7])
            if (errCode != 0u32) { return true }
        }
        pos += flen
    }
    return false
}

private func hpackFuzzRandHeaderStr(rng: HpackFuzzRng, isName: Bool): String {
    let poolNames = [
        ":method", ":path", ":scheme", ":authority", ":status",
        "host", "content-type", "content-length", "user-agent", "accept",
        "cookie", "set-cookie", "authorization", "cache-control", "etag",
        "x-req-id", "x-trace", "x-custom-alpha", "x-custom-beta", "x-empty"
    ]
    let poolVals = [
        "", "GET", "POST", "200", "404", "/", "/index.html", "https", "http",
        "application/json", "text/plain; charset=utf-8", "keep-alive",
        "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~",
        "a=1; b=2; c=3; Path=/; HttpOnly; Secure",
        "Bearer 0123456789abcdef0123456789abcdef0123456789abcdef"
    ]
    let choice = rng.nextInt(10)
    if (isName && choice < 7) { return poolNames[rng.nextInt(poolNames.size)] }
    if (!isName && choice < 6) { return poolVals[rng.nextInt(poolVals.size)] }
    let len = if (isName) { 1 + rng.nextInt(24) } else { rng.nextInt(180) }
    let bytes = Array<UInt8>(len, repeat: 0u8)
    for (i in 0..len) {
        if (isName) {
            let k = rng.nextInt(28)
            bytes[i] = if (k < 26) { b'a' + UInt8(k) } else if (k == 26) { b'-' } else { b'0' + UInt8(rng.nextInt(10)) }
        } else {
            bytes[i] = UInt8(0x20 + rng.nextInt(95))
        }
    }
    return String.fromUtf8(bytes)
}

@Test
func testHpackRandomizedRoundTripAndTableSwings() {
    let rng = HpackFuzzRng(0xCAFE_BABE_1234_5678u64)
    let encoder = Encoder(name: "HpackFuzzEnc", _logger: mutexLogger())
    encoder.logger.level = LogLevel.OFF
    let decoder = Decoder(Encoder(name: "HpackFuzzPeer", _logger: mutexLogger()), name: "HpackFuzzDec", _logger: mutexLogger())
    decoder.logger.level = LogLevel.OFF
    encoder.setHeaderTableSizeLimit(8192)
    decoder.setHeaderTableSizeLimit(8192)
    decoder.maxHeaderListSize = 1024 * 1024

    let tableSizeSchedule = [4096, 0, 256, 8192, 0, 64, 4096, 32, 0, 512, 8192, 128, 4096]
    var schedIdx = 0

    for (block in 0..1200) {
        if ((block % 17) == 0) {
            let steps = 1 + rng.nextInt(3)
            for (_ in 0..steps) {
                encoder.receiveSettingsHeaderTableSize(tableSizeSchedule[schedIdx % tableSizeSchedule.size])
                schedIdx += 1
                decoder.setHeaderTableSizeLimit(8192)
            }
        } else if ((block % 53) == 0) {
            for (sz in [4096, 0, 256, 8192]) {
                encoder.receiveSettingsHeaderTableSize(sz)
            }
        }

        let numFields = 1 + rng.nextInt(25)
        let input = FieldsList()
        for (_ in 0..numFields) {
            let k = hpackFuzzRandHeaderStr(rng, true)
            let v = hpackFuzzRandHeaderStr(rng, false)
            input.add((k, v))
            if ((rng.nextU64() & 31u64) == 0u64) {
                encoder.setSensitive((k, v))
            }
        }

        let bsz = if ((block % 19) == 0) { 128 } else { 16384 }
        let encoded = hpackFuzzEncodeBlock(encoder, input, blockSize: bsz)
        let decoded = decoder.decode(encoded)
        @Assert(decoded.size, input.size)
        for (i in 0..input.size) {
            @Assert(decoded[i][0], input[i][0])
            @Assert(decoded[i][1], input[i][1])
        }
    }
}

@Test
func testHpackMalformedAndTruncatedInputs() {
    let rng = HpackFuzzRng(0xBAD0_F00D_DEAD_BEEFu64)
    let adversarial: Array<Array<UInt8>> = [
        [0x80u8],
        [0xFFu8, 0x7Fu8],
        [0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0x7Fu8],
        [0x7Fu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0x7Fu8],
        [0x3Fu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0x7Fu8],
        [0x3Fu8, 0xE1u8, 0xFFu8, 0x03u8],
        [0x82u8, 0x20u8],
        [0x40u8],
        [0x40u8, 0x05u8, b'a', b'b'],
        [0x40u8, 0x7Fu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8, 0x7Fu8],
        [0x40u8, 0x81u8, 0xFFu8],
        [0x40u8, 0x81u8, 0x00u8],
        [0x40u8, 0x84u8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8],
        [0x40u8, 0x81u8],
        [0x40u8, 0x01u8, b'a'],
        [0x40u8, 0x01u8, b'a', 0x05u8, b'x'],
        [0x40u8, 0x01u8, b'a', 0x81u8, 0xFFu8],
        [0x00u8, 0x01u8, b'a', 0x84u8, 0xFFu8, 0xFFu8, 0xFFu8, 0xFFu8],
        [0x10u8, 0x01u8, b'a', 0x82u8, 0x00u8, 0x00u8]
    ]
    for (idx in 0..adversarial.size) {
        let dec = Decoder(Encoder(name: "AdvE", _logger: mutexLogger()), name: "AdvD", _logger: mutexLogger())
        dec.logger.level = LogLevel.OFF
        dec.setHeaderTableSizeLimit(4096)
        dec.maxHeaderListSize = 8192
        var gotHpackEx = false
        try {
            let _ = dec.decode(adversarial[idx])
        } catch (_: HpackException) {
            gotHpackEx = true
        } catch (e: Exception) {
            @Fail("Adversarial HPACK[${idx}] threw non-HpackException: ${e}")
        }
        @Assert(gotHpackEx)
    }

    let enc = Encoder(name: "MutE", _logger: mutexLogger())
    enc.logger.level = LogLevel.OFF
    let validWire = hpackFuzzEncodeBlock(enc, FieldsList([(":method", "GET"), (":path", "/hello?x=1"), ("user-agent", "fuzz/1.0"), ("x-t", "~~~v~~~")]))
    for (cut in 1..validWire.size) {
        let dec = Decoder(Encoder(name: "CutE", _logger: mutexLogger()), name: "CutD", _logger: mutexLogger())
        dec.logger.level = LogLevel.OFF
        dec.setHeaderTableSizeLimit(4096); dec.maxHeaderListSize = 8192
        try { let _ = dec.decode(validWire[0..cut]) } catch (_: HpackException) {} catch (e: Exception) { @Fail("Truncated HPACK cut=${cut}: ${e}") }
    }
    for (trial in 0..500) {
        let buf = Array<UInt8>(1 + rng.nextInt(48), repeat: 0u8)
        for (i in 0..buf.size) { buf[i] = UInt8(rng.nextU64() & 0xFFu64) }
        let dec = Decoder(Encoder(name: "RandE", _logger: mutexLogger()), name: "RandD", _logger: mutexLogger())
        dec.logger.level = LogLevel.OFF
        dec.setHeaderTableSizeLimit(4096); dec.maxHeaderListSize = 4096
        try { let _ = dec.decode(buf) } catch (_: HpackException) {} catch (e: Exception) { @Fail("Random HPACK trial=${trial}: ${e}") }
    }
}

@Test
func testH2SmallInitialWindowSizeNoUnderflow() {
    let srv = ServerBuilder().addr("127.0.0.1").port(0).initialWindowSize(16384u32).build()
    srv.logger.level = LogLevel.OFF
    let done = SyncCounter(3)
    srv.distributor.register("/up", { ctx =>
        let buf = Array<UInt8>(4096, repeat: 0u8)
        while (ctx.request.body.read(buf) > 0) {}
        ctx.responseBuilder.status(200).body("ok")
        done.dec()
    })

    let pipe = HpackFuzzPipeSocket()
    let h2 = HttpServer2(pipe); h2.server = srv
    let f = spawn { h2.serve() }

    pipe.feed("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".toArray())
    pipe.feed(hpackFuzzMakeH2Frame(0x04u8, 0x00u8, 0u32, Array<UInt8>()))
    pipe.waitWritten(9)
    pipe.feed(hpackFuzzMakeH2Frame(0x04u8, 0x01u8, 0u32, Array<UInt8>()))

    let enc = Encoder(name: "H2Cli1", _logger: mutexLogger()); enc.logger.level = LogLevel.OFF
    let payload16k = Array<UInt8>(16384, repeat: b'A')
    for (i in 0..3) {
        let sid = UInt32(1 + i * 2)
        let hdr = hpackFuzzEncodeBlock(enc, FieldsList([(":method", "POST"), (":scheme", "https"), (":authority", "localhost"), (":path", "/up")]))
        pipe.feed(hpackFuzzMakeH2Frame(0x01u8, 0x04u8, sid, hdr))
        pipe.feed(hpackFuzzMakeH2Frame(0x00u8, 0x01u8, sid, payload16k))
    }

    done.waitUntilZero(timeout: Duration.second * 3)
    let ok = done.count == 0
    sleep(Duration.millisecond * 100)
    let wire = pipe.takeWritten()
    pipe.feedEof(); let _ = f.get(); srv.close()

    @Assert(ok)
    @Assert(!hpackFuzzHasGoawayError(wire))
    @Assert(hpackFuzzSumConnWindowUpdates(wire) >= 32768)
}

@Test
func testH2RstStreamReplenishesConnWindow() {
    let srv = ServerBuilder().addr("127.0.0.1").port(0).build()
    srv.logger.level = LogLevel.OFF
    let gate = SyncCounter(1)
    let probeDone = SyncCounter(1)
    srv.distributor.register("/stall", { ctx =>
        gate.waitUntilZero(timeout: Duration.second * 2)
        ctx.responseBuilder.status(200).body("stalled")
    })
    srv.distributor.register("/probe", { ctx =>
        let buf = Array<UInt8>(4096, repeat: 0u8)
        while (ctx.request.body.read(buf) > 0) {}
        ctx.responseBuilder.status(200).body("ok")
        probeDone.dec()
    })

    let pipe = HpackFuzzPipeSocket()
    let h2 = HttpServer2(pipe); h2.server = srv
    let f = spawn { h2.serve() }

    pipe.feed("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".toArray())
    pipe.feed(hpackFuzzMakeH2Frame(0x04u8, 0x00u8, 0u32, Array<UInt8>()))
    pipe.waitWritten(9)
    pipe.feed(hpackFuzzMakeH2Frame(0x04u8, 0x01u8, 0u32, Array<UInt8>()))

    let enc = Encoder(name: "H2Cli2", _logger: mutexLogger()); enc.logger.level = LogLevel.OFF
    let chunk16k = Array<UInt8>(16384, repeat: b'B')
    let rstCancel = [0x00u8, 0x00u8, 0x00u8, 0x08u8]
    for (i in 0..3) {
        let sid = UInt32(1 + i * 2)
        let hdr = hpackFuzzEncodeBlock(enc, FieldsList([(":method", "POST"), (":scheme", "https"), (":authority", "localhost"), (":path", "/stall")]))
        pipe.feed(hpackFuzzMakeH2Frame(0x01u8, 0x04u8, sid, hdr))
        pipe.feed(hpackFuzzMakeH2Frame(0x00u8, 0x00u8, sid, chunk16k))
        pipe.feed(hpackFuzzMakeH2Frame(0x03u8, 0x00u8, sid, rstCancel))
    }

    sleep(Duration.millisecond * 150)
    let hdr4 = hpackFuzzEncodeBlock(enc, FieldsList([(":method", "POST"), (":scheme", "https"), (":authority", "localhost"), (":path", "/probe")]))
    pipe.feed(hpackFuzzMakeH2Frame(0x01u8, 0x04u8, 7u32, hdr4))
    pipe.feed(hpackFuzzMakeH2Frame(0x00u8, 0x01u8, 7u32, chunk16k))

    probeDone.waitUntilZero(timeout: Duration.second * 3)
    let ok = probeDone.count == 0
    gate.dec()
    sleep(Duration.millisecond * 100)
    let wire = pipe.takeWritten()
    pipe.feedEof(); let _ = f.get(); srv.close()

    @Assert(ok)
    @Assert(!hpackFuzzHasGoawayError(wire))
    @Assert(hpackFuzzSumConnWindowUpdates(wire) >= 49152)
}

@Test
func testH2RejectedDataReplenishesConnWindow() {
    let srv = ServerBuilder().addr("127.0.0.1").port(0).build()
    srv.logger.level = LogLevel.OFF
    let probeDone = SyncCounter(1)
    srv.distributor.register("/probe", { ctx =>
        let buf = Array<UInt8>(4096, repeat: 0u8)
        while (ctx.request.body.read(buf) > 0) {}
        ctx.responseBuilder.status(200).body("ok")
        probeDone.dec()
    })

    let pipe = HpackFuzzPipeSocket()
    let h2 = HttpServer2(pipe); h2.server = srv
    let f = spawn { h2.serve() }

    pipe.feed("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".toArray())
    pipe.feed(hpackFuzzMakeH2Frame(0x04u8, 0x00u8, 0u32, Array<UInt8>()))
    pipe.waitWritten(9)
    pipe.feed(hpackFuzzMakeH2Frame(0x04u8, 0x01u8, 0u32, Array<UInt8>()))

    let enc = Encoder(name: "H2Cli3", _logger: mutexLogger()); enc.logger.level = LogLevel.OFF
    let chunk16k = Array<UInt8>(16384, repeat: b'C')
    for (i in 0..3) {
        let sid = UInt32(1 + i * 2)
        let hdr = hpackFuzzEncodeBlock(enc, FieldsList([(":method", "POST"), (":scheme", "https"), (":authority", "localhost"), (":path", "/probe"), ("content-length", "10")]))
        pipe.feed(hpackFuzzMakeH2Frame(0x01u8, 0x04u8, sid, hdr))
        pipe.feed(hpackFuzzMakeH2Frame(0x00u8, 0x01u8, sid, chunk16k))
    }

    sleep(Duration.millisecond * 150)
    let hdr4 = hpackFuzzEncodeBlock(enc, FieldsList([(":method", "POST"), (":scheme", "https"), (":authority", "localhost"), (":path", "/probe"), ("content-length", "16384")]))
    pipe.feed(hpackFuzzMakeH2Frame(0x01u8, 0x04u8, 7u32, hdr4))
    pipe.feed(hpackFuzzMakeH2Frame(0x00u8, 0x01u8, 7u32, chunk16k))

    probeDone.waitUntilZero(timeout: Duration.second * 3)
    let ok = probeDone.count == 0
    sleep(Duration.millisecond * 100)
    let wire = pipe.takeWritten()
    pipe.feedEof(); let _ = f.get(); srv.close()

    @Assert(ok)
    @Assert(!hpackFuzzHasGoawayError(wire))
    @Assert(hpackFuzzSumConnWindowUpdates(wire) >= 49152)
}
