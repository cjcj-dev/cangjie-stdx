/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */


// Compile with cjc --test alongside src/stdx/net/http/*.cj.
package stdx.net.http

import std.collection.ArrayList
import std.io.InputStream
import std.net.*
import std.sync.*
import std.unittest.*
import std.unittest.testmacro.*
import stdx.log.getGlobalLogger

/* An HTTP/2 peer driven by the test: feed() is what the client reads, sent is what it wrote. */
private class WindowPeer <: StreamingSocket {
    private let lock = Monitor()
    private let input = ArrayList<Byte>()
    private let sent = ArrayList<Byte>()
    private var closed = false

    public prop localAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 1) }
    }
    public prop remoteAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 443) }
    }
    public mut prop readTimeout: ?Duration {
        get() { None }
        set(_) {}
    }
    public mut prop writeTimeout: ?Duration {
        get() { None }
        set(_) {}
    }
    public func read(buf: Array<Byte>): Int64 {
        synchronized(lock) {
            while (input.isEmpty() && !closed) {
                lock.wait()
            }
            let n = min(buf.size, input.size)
            for (i in 0..n) {
                buf[i] = input[i]
            }
            input.remove(0..n)
            return n
        }
    }
    public func write(buf: Array<Byte>): Unit {
        synchronized(lock) {
            sent.add(all: buf)
            lock.notifyAll()
        }
    }
    public func isClosed(): Bool {
        synchronized(lock) { closed }
    }
    public func close(): Unit {
        synchronized(lock) {
            closed = true
            lock.notifyAll()
        }
    }
    public func toString(): String { "WindowPeer" }

    func feed(bytes: Array<Byte>): Unit {
        synchronized(lock) {
            input.add(all: bytes)
            lock.notifyAll()
        }
    }

    /* DATA payload sizes written so far */
    func dataSizes(): ArrayList<Int64> {
        let sizes = ArrayList<Int64>()
        synchronized(lock) {
            var at = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".size
            while (at + 9 <= sent.size) {
                let len = (Int64(sent[at]) << 16) | (Int64(sent[at + 1]) << 8) | Int64(sent[at + 2])
                if (sent[at + 3] == 0 && len > 0) {
                    sizes.add(len)
                }
                at += 9 + len
            }
        }
        return sizes
    }

    func dataTotal(): Int64 {
        var total = 0
        for (size in dataSizes()) {
            total += size
        }
        return total
    }
}

private func sendWindowSettings(window: Byte): Array<Byte> {
    return [0, 0, 6, 4, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0, window]
}

private func sendWindowEventually(condition: () -> Bool): Bool {
    for (_ in 0..500) {
        if (condition()) {
            return true
        }
        sleep(Duration.millisecond * 10)
    }
    return condition()
}

/* Gives four bytes per read; before the read number shrinkAt it waits until the window is lowered. */
private class WindowBody <: InputStream {
    private var reads = 0
    WindowBody(let shrinkAt: Int64, let total: Int64, let shrink: () -> Unit) {}
    public func read(buf: Array<Byte>): Int64 {
        reads++
        if (reads == shrinkAt) {
            shrink()
        }
        let n = min(min(4, buf.size), total - given)
        for (i in 0..n) {
            buf[i] = b'x'
        }
        given += n
        return n
    }
    private var given = 0
}

/* Returns the DATA bytes sent before and after the peer reopened a window that SETTINGS made negative. */
private func sendWindowUpload(shrinkAt: Int64): (Int64, Int64) {
    let peer = WindowPeer()
    peer.feed(sendWindowSettings(16))
    let engine = HttpClientEngine2(peer, initializeSettings(), getGlobalLogger([]), Duration.second * 10,
        Duration.second * 10, false)
    try {
        @Assert(sendWindowEventually({=> engine.remoteSettings[SettingsInitialWindowSize.code] == 16}))
        let body = WindowBody(shrinkAt, 12, {=>
            peer.feed(sendWindowSettings(0))
            sendWindowEventually({=> engine.remoteSettings[SettingsInitialWindowSize.code] == 0})
        })
        let req = HttpRequestBuilder().url("https://127.0.0.1/").version(HTTP2_0).method("POST").header("host",
            "127.0.0.1:443").body(body).build()
        let reply = spawn {=> engine.request(req)}
        @Assert(sendWindowEventually({=> engine.remoteSettings[SettingsInitialWindowSize.code] == 0}))
        // long enough for a client that ignores the window to send the rest
        sleep(Duration.millisecond * 200)
        let before = peer.dataTotal()
        peer.feed([0, 0, 4, 8, 0, 0, 0, 0, 1, 0, 0, 0, 100])
        sendWindowEventually({=> peer.dataTotal() == 12 || reply.tryGet().isSome()})
        let after = peer.dataTotal()
        peer.feed([0, 0, 1, 1, 5, 0, 0, 0, 1, 0x88])
        let response = reply.get(Duration.second * 5)
        @Expect(response.getOrThrow().status, 200u16)
        return (before, after)
    } finally {
        engine.shutdown()
    }
}

@Test
class Http2NegativeSendWindowInternalTest {
    /* RFC 9113 6.9.2: a lowered initial window can make a stream window negative; the sender has to wait. */
    @TestCase
    func streamedBodyWaitsWhenWindowTurnsNegative(): Unit {
        // the third read happens after eight bytes were sent, so the window drops to -8
        let (before, after) = sendWindowUpload(3)
        @Expect(before, 8)
        @Expect(after, 12)
    }

    @TestCase
    func firstChunkWaitsWhenWindowTurnsNegativeBeforeIt(): Unit {
        let (before, after) = sendWindowUpload(1)
        @Expect(before, 0)
        @Expect(after, 12)
    }
}
