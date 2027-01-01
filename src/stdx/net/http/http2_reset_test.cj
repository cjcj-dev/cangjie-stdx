/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.*

private func makeResetServer(): HttpServer2 {
    let srv = HttpServer2(Http2Peer())
    srv._server = ServerBuilder().addr("127.0.0.1").port(0).build()
    srv.localSettings.add(SettingsInitialWindowSize.code, DEFAULT_WINDOW_SIZE)
    srv.remoteSettings.add(SettingsInitialWindowSize.code, DEFAULT_WINDOW_SIZE)
    srv.remoteSettings.add(SettingsMaxFrameSize.code, MIN_FRAME_SIZE)
    return srv
}

// Client sendRequestFrames case None must only transmit RST_STREAM for
// server-pushed (even) streams, never for absent odd client streams.
@Test
func testClientRstFallbackPushStreamsOnly() {
    // Empty server SETTINGS frame (9 bytes: len=0, type=4, flags=0, streamId=0)
    let serverSettings: Array<Byte> = [0u8, 0u8, 0u8, 4u8, 0u8, 0u8, 0u8, 0u8, 0u8]
    let sock = Http2Peer()
    sock.feed(serverSettings)
    let engine = HttpClientEngine2(sock, initializeSettings(), getGlobalLogger([]), Duration.second * 5,
        Duration.second * 5, false)
    try {
        // Simulate stream 1 (odd client stream, allocated then aborted/discarded) and
        // stream 2 (even push stream, advertised then refused) both absent from `streams`
        engine.lastStreamId.store(1u32)
        engine.lastPPStreamId.store(2u32)
        // Enqueue RST_STREAM for absent odd client stream 1 (MUST be dropped)
        engine.outputQueue.send(RstStreamFrame(1u32, Cancel.code), CONTROL_PRIORITY)
        // Enqueue RST_STREAM for absent even push stream 2 (MUST be transmitted)
        engine.outputQueue.send(RstStreamFrame(2u32, RefusedStream.code), CONTROL_PRIORITY)
        @Assert(awaitHttp2Condition({=> sock.streamIds(3, 0).contains(2u32)}))
        @Expect(!sock.streamIds(3, 0).contains(1u32))
    } finally {
        engine.quit.store(true)
        engine.outputQueue.close()
        sock.close()
    }
}

// writePush failing before PUSH_PROMISE is sent must NOT enqueue RST_STREAM
// for an idle stream, and must still purge the push stream and release handlerActive.
@Test
func testWritePushInvalidTrailerNoIdleRst() {
    let srv = makeResetServer()
    let parent = Stream()
    parent.reset(srv, 1u32)
    let engine = HttpEngineConn2(parent)

    let badHeaders = HttpHeaders()
    // "host" is forbidden in Trailer per RFC 9110 -> checkTrailerInHeader throws HttpException
    badHeaders.add("trailer", "host")

    @AssertThrows[HttpException](engine.writePush("/pushed", "GET", badHeaders))
    @Assert(srv.activeStreamNumIsZero())
    @Assert(srv.responseQueue.size.load(), 0)
}

// closeStreamForTimeout must verify stream ownership in this.streams[id]
// so a delayed timer from srv1 cannot close a Stream recycled into srv2.
@Test
func testCloseStreamForTimeoutOwnershipCheck() {
    let srv1 = makeResetServer()
    let srv2 = makeResetServer()
    let stream = Stream()
    stream.reset(srv2, 1u32)
    let gen = stream.generation.load()
    // Stream is registered on srv2 (not srv1), e.g., after recycling across connections.
    // Even if srv1 fires with the exact same (stream, id, gen), srv1 must ignore it.
    srv1.closeStreamForTimeout(stream, 1u32, gen, ProtocolError, "stale timer from srv1")
    @Assert(stream.isClosed(), false)
    @Assert(srv1.responseQueue.size.load(), 0)
    @Assert(srv2.responseQueue.size.load(), 0)

    // Positive control: a stream legitimately registered in srv2's streams map IS closed by srv2.
    let realPush = srv2.createPushStream()
    let pushGen = realPush.generation.load()
    let pushId = realPush.streamId
    // Wrong server srv1 still cannot close realPush
    srv1.closeStreamForTimeout(realPush, pushId, pushGen, ProtocolError, "wrong server")
    @Assert(realPush.isClosed(), false)
    // Owning server srv2 with matching (realPush, pushId, pushGen) DOES close it
    srv2.closeStreamForTimeout(realPush, pushId, pushGen, ProtocolError, "owning server timeout")
    @Assert(realPush.isClosed(), true)
}

// HttpEngineConn2.close() on a peer-RST'd upgraded CONNECT stream must
// settle isRstCounted/activeClientRstStreamNum and be idempotent on repeated close().
@Test
func testEngineConnCloseSettlesRstCounter() {
    let srv = makeResetServer()
    let stream = Stream()
    stream.reset(srv, 1u32)
    stream.handlerActive.store(true)

    let engine = HttpEngineConn2(stream)
    engine.connectUpgraded = true
    stream.engineConn = engine

    // Simulate peer RST_STREAM arriving while upgraded handler is still open
    stream.isRst.store(true)
    @Assert(stream.isRstCounted.load(), false)

    // Closing the upgraded HttpEngineConn2 must call releaseHandler -> settle RST counter
    engine.close()
    @Assert(stream.handlerActive.load(), false)
    @Assert(stream.isRstCounted.load(), true)

    // Second close() must be a no-op (idempotent via quit CAS)
    engine.close()
    @Assert(srv.responseQueue.size.load(), 1)
}
