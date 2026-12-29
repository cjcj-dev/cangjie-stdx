/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

// Verifies Server.serve() C1M blocker fixes:
// - Removal of 20k hard cap (>30,000 simultaneous live connections)
// - Default direct-spawn dispatch without CoroutinePool/workersMutex bottleneck
// - Exact preservation of explicit custom ServicePoolConfig behavior
// - Blocking listener.accept() without 100ms timeout churn and prompt close()/closeGracefully()

import std.collection.*
import std.net.*
import std.sync.*
import std.time.*
import stdx.log.*
import stdx.net.http.*

var totalChecks: Int64 = 0
var failedChecks: Int64 = 0

func expect(cond: Bool, label: String): Unit {
    totalChecks++
    if (!cond) {
        failedChecks++
        println("FAIL: ${label}")
    }
}

func waitUntil(timeoutMs: Int64, pred: () -> Bool): Bool {
    let deadline = MonoTime.now() + Duration.millisecond * timeoutMs
    while (!pred()) {
        if (MonoTime.now() >= deadline) {
            return false
        }
        sleep(Duration.millisecond)
    }
    return true
}

class MockConn <: StreamingSocket {
    private let closed = AtomicBool(false)
    private let closeMutex = Mutex()
    private let closeCond: Condition
    private var rt: ?Duration = None
    private var wt: ?Duration = None
    let onCloseCallback: ?(() -> Unit)

    init(onClose!: ?(() -> Unit) = None) {
        this.closeCond = synchronized(closeMutex) { closeMutex.condition() }
        this.onCloseCallback = onClose
    }

    public prop localAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 8080) }
    }
    public prop remoteAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 12345) }
    }
    public mut prop readTimeout: ?Duration {
        get() { rt }
        set(v) { rt = v }
    }
    public mut prop writeTimeout: ?Duration {
        get() { wt }
        set(v) { wt = v }
    }
    public func read(_: Array<Byte>): Int64 { 0 }
    public func write(_: Array<Byte>): Unit {}
    public func isClosed(): Bool { closed.load() }
    public func close(): Unit {
        if (closed.compareAndSwap(false, true)) {
            if (let Some(cb) <- onCloseCallback) {
                cb()
            }
            synchronized(closeMutex) {
                closeCond.notifyAll()
            }
        }
    }
    public func waitClosed(timeoutMs: Int64): Bool {
        let deadline = MonoTime.now() + Duration.millisecond * timeoutMs
        synchronized(closeMutex) {
            while (!closed.load()) {
                let rem = deadline - MonoTime.now()
                if (rem <= Duration.Zero) {
                    return false
                }
                closeCond.wait(timeout: rem)
            }
        }
        return true
    }
    public func toString(): String { "MockConn" }
}

// Blocking ServerSocket that tracks accept() vs accept(timeout:) calls and wakes immediately on close().
class TrackingListener <: ServerSocket {
    private let mutex = Mutex()
    private let cond: Condition
    private let queue = ArrayList<StreamingSocket>()
    private var headIdx: Int64 = 0
    private let closed = AtomicBool(false)

    let acceptNoTimeoutCalls = AtomicInt64(0)
    let acceptWithTimeoutCalls = AtomicInt64(0)
    let acceptedCount = AtomicInt64(0)

    init() {
        this.cond = synchronized(mutex) { mutex.condition() }
    }

    public prop localAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 8080) }
    }
    public func bind(): Unit {}

    public func pushMany(count: Int64, factory: () -> StreamingSocket): Unit {
        synchronized(mutex) {
            for (_ in 0..count) {
                queue.add(factory())
            }
            cond.notifyAll()
        }
    }

    public func accept(): StreamingSocket {
        acceptNoTimeoutCalls.fetchAdd(1)
        return acceptInternal(None)
    }

    public func accept(timeout!: ?Duration): StreamingSocket {
        if (timeout.isSome()) {
            acceptWithTimeoutCalls.fetchAdd(1)
        } else {
            acceptNoTimeoutCalls.fetchAdd(1)
        }
        return acceptInternal(timeout)
    }

    private func acceptInternal(timeout: ?Duration): StreamingSocket {
        let deadline: ?MonoTime = match (timeout) {
            case Some(d) => Some(MonoTime.now() + d)
            case None => None
        }
        synchronized(mutex) {
            while (headIdx >= queue.size) {
                if (closed.load()) {
                    throw SocketException("TrackingListener closed")
                }
                match (deadline) {
                    case Some(dl) =>
                        let rem = dl - MonoTime.now()
                        if (rem <= Duration.Zero) {
                            throw SocketTimeoutException("TrackingListener timeout")
                        }
                        cond.wait(timeout: rem)
                    case None =>
                        cond.wait()
                }
            }
            let conn = queue[headIdx]
            headIdx++
            if (headIdx == queue.size && headIdx > 1024) {
                queue.clear()
                headIdx = 0
            }
            acceptedCount.fetchAdd(1)
            return conn
        }
    }

    public func isClosed(): Bool { closed.load() }
    public func close(): Unit {
        if (closed.compareAndSwap(false, true)) {
            synchronized(mutex) {
                cond.notifyAll()
            }
        }
    }
    public func toString(): String { "TrackingListener" }
}

// Fast-path listener that yields N connections without per-connection lock wakeup overhead.
class BurstListener <: ServerSocket {
    private let remaining: AtomicInt64
    private let mutex = Mutex()
    private let cond: Condition
    private let closed = AtomicBool(false)
    let acceptedCount = AtomicInt64(0)

    init(total: Int64) {
        this.remaining = AtomicInt64(total)
        this.cond = synchronized(mutex) { mutex.condition() }
    }

    public prop localAddress: SocketAddress {
        get() { IPSocketAddress("127.0.0.1", 8081) }
    }
    public func bind(): Unit {}
    public func accept(): StreamingSocket {
        if (closed.load()) {
            throw SocketException("BurstListener closed")
        }
        let prev = remaining.fetchSub(1)
        if (prev > 0) {
            acceptedCount.fetchAdd(1)
            return MockConn()
        }
        // All connections handed out; block cleanly until closed.
        synchronized(mutex) {
            while (!closed.load()) {
                cond.wait()
            }
        }
        throw SocketException("BurstListener closed")
    }
    public func accept(timeout!: ?Duration): StreamingSocket {
        let _ = timeout
        return accept()
    }
    public func isClosed(): Bool { closed.load() }
    public func close(): Unit {
        if (closed.compareAndSwap(false, true)) {
            synchronized(mutex) {
                cond.notifyAll()
            }
        }
    }
    public func toString(): String { "BurstListener" }
}

class HoldService <: ProtocolService {
    private let conn: StreamingSocket
    private let activeCount: AtomicInt64
    private let peakCount: AtomicInt64
    private let closeCalls: AtomicInt64
    private let gracefulCalls: AtomicInt64
    private let gracefulDone: AtomicInt64
    private let gracefulDelayMs: Int64
    private let releaseBarrier: AtomicBool
    private let mutex = Mutex()
    private let cond: Condition
    private let done = AtomicBool(false)

    init(
        conn: StreamingSocket,
        activeCount: AtomicInt64,
        peakCount: AtomicInt64,
        closeCalls: AtomicInt64,
        gracefulCalls: AtomicInt64,
        gracefulDone: AtomicInt64,
        gracefulDelayMs: Int64,
        releaseBarrier: AtomicBool
    ) {
        this.conn = conn
        this.activeCount = activeCount
        this.peakCount = peakCount
        this.closeCalls = closeCalls
        this.gracefulCalls = gracefulCalls
        this.gracefulDone = gracefulDone
        this.gracefulDelayMs = gracefulDelayMs
        this.releaseBarrier = releaseBarrier
        this.cond = synchronized(mutex) { mutex.condition() }
    }

    private func updatePeak(cur: Int64): Unit {
        while (true) {
            let p = peakCount.load()
            if (cur <= p) {
                return
            }
            if (peakCount.compareAndSwap(p, cur)) {
                return
            }
        }
    }

    protected func serve(): Unit {
        let cur = activeCount.fetchAdd(1) + 1
        updatePeak(cur)
        synchronized(mutex) {
            while (!done.load() && !releaseBarrier.load()) {
                cond.wait(timeout: Duration.millisecond * 20)
            }
        }
        activeCount.fetchSub(1)
        conn.close()
    }

    protected func close(): Unit {
        closeCalls.fetchAdd(1)
        if (done.compareAndSwap(false, true)) {
            synchronized(mutex) {
                cond.notifyAll()
            }
        }
        conn.close()
    }

    protected func closeGracefully(): Unit {
        gracefulCalls.fetchAdd(1)
        if (gracefulDelayMs > 0) {
            sleep(Duration.millisecond * gracefulDelayMs)
        }
        if (done.compareAndSwap(false, true)) {
            synchronized(mutex) {
                cond.notifyAll()
            }
        }
        conn.close()
        gracefulDone.fetchAdd(1)
    }
}

class HoldFactory <: ProtocolServiceFactory {
    let activeCount = AtomicInt64(0)
    let peakCount = AtomicInt64(0)
    let closeCalls = AtomicInt64(0)
    let gracefulCalls = AtomicInt64(0)
    let gracefulDone = AtomicInt64(0)
    let createEntered = AtomicInt64(0)
    let releaseBarrier = AtomicBool(false)
    let gracefulDelayMs: Int64
    let blockInCreate: Bool

    init(gracefulDelayMs!: Int64 = 0, blockInCreate!: Bool = false) {
        this.gracefulDelayMs = gracefulDelayMs
        this.blockInCreate = blockInCreate
    }

    public func create(_: Protocol, socket: StreamingSocket): ProtocolService {
        createEntered.fetchAdd(1)
        if (blockInCreate) {
            if (let Some(mc) <- (socket as MockConn)) {
                let _ = mc.waitClosed(5000)
            }
            throw SocketException("handshake aborted by close")
        }
        return HoldService(
            socket, activeCount, peakCount, closeCalls, gracefulCalls,
            gracefulDone, gracefulDelayMs, releaseBarrier
        )
    }
}

// Minimal ultra-lightweight ProtocolService for 30k+ simultaneous connection verification.
class LightHoldService <: ProtocolService {
    private let conn: StreamingSocket
    private let activeCount: AtomicInt64
    private let closeCalls: AtomicInt64
    private let target: Int64
    private let gateMutex: Mutex
    private let gateCond: Condition
    private let myClosed = AtomicBool(false)

    init(
        conn: StreamingSocket,
        activeCount: AtomicInt64,
        closeCalls: AtomicInt64,
        target: Int64,
        gateMutex: Mutex,
        gateCond: Condition
    ) {
        this.conn = conn
        this.activeCount = activeCount
        this.closeCalls = closeCalls
        this.target = target
        this.gateMutex = gateMutex
        this.gateCond = gateCond
    }

    protected func serve(): Unit {
        activeCount.fetchAdd(1)
        synchronized(gateMutex) {
            while (!myClosed.load()) {
                gateCond.wait()
            }
        }
        activeCount.fetchSub(1)
        conn.close()
    }

    protected func close(): Unit {
        if (myClosed.compareAndSwap(false, true)) {
            let n = closeCalls.fetchAdd(1) + 1
            if (n == target) {
                synchronized(gateMutex) {
                    gateCond.notifyAll()
                }
            }
        }
        conn.close()
    }
}

class LightHoldFactory <: ProtocolServiceFactory {
    let activeCount = AtomicInt64(0)
    let closeCalls = AtomicInt64(0)
    let target: Int64
    let gateMutex = Mutex()
    let gateCond: Condition

    init(target: Int64) {
        this.target = target
        this.gateCond = synchronized(gateMutex) { gateMutex.condition() }
    }

    public func create(_: Protocol, socket: StreamingSocket): ProtocolService {
        return LightHoldService(socket, activeCount, closeCalls, target, gateMutex, gateCond)
    }

    public func wakeAll(): Unit {
        synchronized(gateMutex) {
            gateCond.notifyAll()
        }
    }
}

func testServicePoolConfigDefaultsAndValidation(): Unit {
    let defCfg = ServicePoolConfig()
    expect(defCfg.capacity >= 2_000_000, "default_capacity_ge_2m")
    expect(defCfg.queueCapacity >= 2_000_000, "default_queue_capacity_ge_2m")
    expect(defCfg.preheat == 0, "default_preheat_zero")

    let srv = ServerBuilder().addr("127.0.0.1").port(0).build()
    expect(srv.servicePoolConfig.capacity == defCfg.capacity, "server_prop_default_capacity")
    expect(srv.servicePoolConfig.queueCapacity == defCfg.queueCapacity, "server_prop_default_queue_capacity")
    expect(srv.servicePoolConfig.preheat == 0, "server_prop_default_preheat")
    srv.close()

    var caughtZeroCap = false
    try {
        let _ = ServerBuilder().addr("127.0.0.1").port(0)
            .servicePoolConfig(ServicePoolConfig(capacity: 0, queueCapacity: 10)).build()
    } catch (_: IllegalArgumentException) {
        caughtZeroCap = true
    }
    expect(caughtZeroCap, "invalid_capacity_zero_throws")

    var caughtNegQueue = false
    try {
        let _ = ServerBuilder().addr("127.0.0.1").port(0)
            .servicePoolConfig(ServicePoolConfig(capacity: 10, queueCapacity: -1)).build()
    } catch (_: IllegalArgumentException) {
        caughtNegQueue = true
    }
    expect(caughtNegQueue, "invalid_queue_neg_throws")

    var caughtBadPreheat = false
    try {
        let _ = ServerBuilder().addr("127.0.0.1").port(0)
            .servicePoolConfig(ServicePoolConfig(capacity: 10, queueCapacity: 10, preheat: 11)).build()
    } catch (_: IllegalArgumentException) {
        caughtBadPreheat = true
    }
    expect(caughtBadPreheat, "invalid_preheat_gt_cap_throws")

    // Overflow safety: Int64.Max + Int64.Max must not throw OverflowException in serve()
    let listener = TrackingListener()
    let maxSrv = ServerBuilder().listener(listener)
        .servicePoolConfig(ServicePoolConfig(capacity: Int64.Max, queueCapacity: Int64.Max))
        .build()
    maxSrv.logger.level = LogLevel.OFF
    let f = spawn { maxSrv.serve() }
    expect(waitUntil(1000, { => listener.acceptNoTimeoutCalls.load() >= 1 }), "max_cfg_accept_started")
    maxSrv.close()
    f.get()
    expect(true, "max_cfg_no_overflow")
}

func testZeroAcceptTimeoutChurn(): Unit {
    // 1. Default direct-spawn mode
    let l1 = TrackingListener()
    let s1 = ServerBuilder().listener(l1).build()
    s1.logger.level = LogLevel.OFF
    let f1 = spawn { s1.serve() }
    expect(waitUntil(1000, { => l1.acceptNoTimeoutCalls.load() >= 1 }), "direct_accept_entered")
    sleep(Duration.millisecond * 350)
    expect(l1.acceptWithTimeoutCalls.load() == 0, "direct_zero_timeout_accept_calls")
    expect(l1.acceptNoTimeoutCalls.load() == 1, "direct_no_idle_poll_churn")
    let t0 = MonoTime.now()
    s1.close()
    f1.get()
    let wakeMs1 = (MonoTime.now() - t0).toMilliseconds()
    expect(wakeMs1 < 50, "direct_prompt_close_wakeup_${wakeMs1}ms")

    // 2. Custom ServicePoolConfig mode
    let l2 = TrackingListener()
    let s2 = ServerBuilder().listener(l2)
        .servicePoolConfig(ServicePoolConfig(capacity: 4, queueCapacity: 4, preheat: 1))
        .build()
    s2.logger.level = LogLevel.OFF
    let f2 = spawn { s2.serve() }
    expect(waitUntil(1000, { => l2.acceptNoTimeoutCalls.load() >= 1 }), "pooled_accept_entered")
    sleep(Duration.millisecond * 350)
    expect(l2.acceptWithTimeoutCalls.load() == 0, "pooled_zero_timeout_accept_calls")
    expect(l2.acceptNoTimeoutCalls.load() == 1, "pooled_no_idle_poll_churn")
    let t1 = MonoTime.now()
    s2.close()
    f2.get()
    let wakeMs2 = (MonoTime.now() - t1).toMilliseconds()
    expect(wakeMs2 < 50, "pooled_prompt_close_wakeup_${wakeMs2}ms")
}

func testDirectStartupHttpAndPromptShutdown(): Unit {
    // Test close() before serve() returns cleanly
    let preClosed = ServerBuilder().addr("127.0.0.1").port(0).build()
    preClosed.logger.level = LogLevel.OFF
    preClosed.close()
    preClosed.serve()
    expect(true, "close_before_serve_clean")

    // Real TCP server: startup, HTTP/1.1 keep-alive, shutdown callbacks, prompt close()
    let afterBindCount = AtomicInt64(0)
    let onShutdownCount = AtomicInt64(0)
    let boundPort = AtomicInt64(0)

    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.distributor.register("/ping", { ctx =>
        ctx.responseBuilder.body("pong")
    })
    server.afterBind({ =>
        afterBindCount.fetchAdd(1)
        boundPort.store(Int64(server.port))
    })
    server.onShutdown({ =>
        onShutdownCount.fetchAdd(1)
    })

    let sf = spawn { server.serve() }
    expect(waitUntil(2000, { => afterBindCount.load() == 1 }), "real_tcp_after_bind")
    let port = UInt16(boundPort.load())
    expect(port > 0, "real_tcp_port_nonzero")
    expect(server.addr == "127.0.0.1", "real_tcp_addr")

    // Raw TCP keep-alive requests on a single connection
    let sock = TcpSocket("127.0.0.1", port)
    sock.connect()
    let req = "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n".toArray()
    let buf = Array<Byte>(1024, repeat: 0)
    var okResp = 0
    for (_ in 0..5) {
        sock.write(req)
        let n = sock.read(buf)
        let s = String.fromUtf8(buf[0..n])
        if (s.contains("200 OK") && s.contains("pong")) {
            okResp++
        }
    }
    expect(okResp == 5, "real_tcp_keepalive_5_requests")

    // Prompt close() while keep-alive socket is still open
    let t0 = MonoTime.now()
    server.close()
    sf.get()
    let closeMs = (MonoTime.now() - t0).toMilliseconds()
    expect(closeMs < 80, "real_tcp_prompt_close_${closeMs}ms")

    // Double close() and closeGracefully() must NOT re-invoke onShutdown
    server.close()
    server.closeGracefully()
    expect(onShutdownCount.load() == 1, "on_shutdown_called_once")
    sock.close()

    // Test closeGracefully() on real TCP server with idle keep-alive client
    let bound2 = AtomicBool(false)
    let shut2 = AtomicInt64(0)
    let srv2 = ServerBuilder().addr("127.0.0.1").port(0).build()
    srv2.logger.level = LogLevel.OFF
    srv2.distributor.register("/ok", { ctx => ctx.responseBuilder.body("ok") })
    srv2.afterBind({ => bound2.store(true) })
    srv2.onShutdown({ => shut2.fetchAdd(1) })
    let sf2 = spawn { srv2.serve() }
    expect(waitUntil(2000, { => bound2.load() }), "real_tcp_graceful_bound")

    let sock2 = TcpSocket("127.0.0.1", srv2.port)
    sock2.connect()
    sock2.write("GET /ok HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".toArray())
    let n2 = sock2.read(buf)
    expect(String.fromUtf8(buf[0..n2]).contains("200 OK"), "real_tcp_graceful_req_ok")

    let tg0 = MonoTime.now()
    srv2.closeGracefully()
    sf2.get()
    let gCloseMs = (MonoTime.now() - tg0).toMilliseconds()
    expect(gCloseMs < 80, "real_tcp_prompt_close_gracefully_${gCloseMs}ms")
    expect(shut2.load() == 1, "real_tcp_graceful_shutdown_once")
    sock2.close()
}

func testDirectCloseAndCloseGracefullyActiveConns(): Unit {
    // 1. Force close() on 200 active connections
    let l1 = TrackingListener()
    let f1 = HoldFactory()
    let s1 = ServerBuilder().listener(l1).protocolServiceFactory(f1).build()
    s1.logger.level = LogLevel.OFF
    let sf1 = spawn { s1.serve() }
    l1.pushMany(200, { => MockConn() })
    expect(waitUntil(3000, { => f1.activeCount.load() == 200 }), "direct_200_active")
    s1.close()
    sf1.get()
    expect(waitUntil(3000, { => f1.activeCount.load() == 0 }), "direct_200_drained_on_close")
    expect(f1.closeCalls.load() == 200, "direct_200_close_calls")

    // 2. closeGracefully() on 100 active connections with 40ms drain delay
    let l2 = TrackingListener()
    let f2 = HoldFactory(gracefulDelayMs: 40)
    let s2 = ServerBuilder().listener(l2).protocolServiceFactory(f2).build()
    s2.logger.level = LogLevel.OFF
    let sf2 = spawn { s2.serve() }
    l2.pushMany(100, { => MockConn() })
    expect(waitUntil(3000, { => f2.activeCount.load() == 100 }), "direct_100_graceful_active")
    let tg0 = MonoTime.now()
    s2.closeGracefully()
    let elapsedMs = (MonoTime.now() - tg0).toMilliseconds()
    sf2.get()
    expect(f2.gracefulCalls.load() == 100, "direct_100_graceful_calls")
    expect(f2.gracefulDone.load() == 100, "direct_100_graceful_waited_all")
    expect(elapsedMs >= 30, "direct_graceful_waited_drain_${elapsedMs}ms")
    expect(waitUntil(2000, { => f2.activeCount.load() == 0 }), "direct_100_graceful_all_exited")

    // 3. Close while connections are blocked inside protocolServiceFactory.create() (simulates TLS handshake)
    let l3 = TrackingListener()
    let f3 = HoldFactory(blockInCreate: true)
    let connClosedCount = AtomicInt64(0)
    let s3 = ServerBuilder().listener(l3).protocolServiceFactory(f3).build()
    s3.logger.level = LogLevel.OFF
    let sf3 = spawn { s3.serve() }
    l3.pushMany(20, { => MockConn(onClose: { => connClosedCount.fetchAdd(1) }) })
    expect(waitUntil(2000, { => f3.createEntered.load() == 20 }), "direct_handshake_20_entered")
    s3.close()
    sf3.get()
    expect(waitUntil(2000, { => connClosedCount.load() == 20 }), "direct_handshake_20_aborted_by_close")
}

func testCustomServicePoolConfigBehavior(): Unit {
    // Explicit low limit: capacity=2, queueCapacity=1, preheat=1 => maxConns=3
    let listener = TrackingListener()
    let factory = HoldFactory()
    let cfg = ServicePoolConfig(capacity: 2, queueCapacity: 1, preheat: 1)
    let server = ServerBuilder()
        .listener(listener)
        .protocolServiceFactory(factory)
        .servicePoolConfig(cfg)
        .build()
    server.logger.level = LogLevel.OFF
    expect(server.servicePoolConfig.capacity == 2, "custom_pool_prop_cap")
    expect(server.servicePoolConfig.queueCapacity == 1, "custom_pool_prop_queue")
    expect(server.servicePoolConfig.preheat == 1, "custom_pool_prop_preheat")

    let sf = spawn { server.serve() }
    // First fill both workers (capacity=2), wait until both are actively running so the
    // 1-slot taskQueue is empty, then push #3 (fills queue -> activeConns == maxConns == 3)
    // and #4 (must pause in servePooled until a slot frees up).
    listener.pushMany(2, { => MockConn() })
    expect(waitUntil(2000, { => factory.activeCount.load() == 2 }), "custom_pool_fills_2_workers")
    listener.pushMany(2, { => MockConn() })
    expect(waitUntil(2000, { => factory.activeCount.load() == 2 && listener.acceptedCount.load() == 3 }),
        "custom_pool_enforces_cap2_queue1")
    sleep(Duration.millisecond * 80)
    expect(listener.acceptedCount.load() == 3, "custom_pool_pauses_4th_conn")
    expect(factory.peakCount.load() == 2, "custom_pool_peak_is_2")

    // Release active connections -> 3rd and 4th should now run and finish
    factory.releaseBarrier.store(true)
    expect(waitUntil(2000, { => listener.acceptedCount.load() == 4 }), "custom_pool_accepts_4th_after_release")
    expect(waitUntil(2000, { => factory.activeCount.load() == 0 }), "custom_pool_all_4_done")

    server.close()
    sf.get()
    expect(true, "custom_pool_close_clean")

    // Custom pool closeGracefully() closes active connections cleanly
    let l2 = TrackingListener()
    let f2 = HoldFactory(gracefulDelayMs: 30)
    let s2 = ServerBuilder()
        .listener(l2)
        .protocolServiceFactory(f2)
        .servicePoolConfig(ServicePoolConfig(capacity: 8, queueCapacity: 8, preheat: 2))
        .build()
    s2.logger.level = LogLevel.OFF
    let sf2 = spawn { s2.serve() }
    l2.pushMany(6, { => MockConn() })
    expect(waitUntil(2000, { => f2.activeCount.load() == 6 }), "custom_pool_graceful_6_active")
    s2.closeGracefully()
    sf2.get()
    expect(f2.gracefulDone.load() == 6, "custom_pool_graceful_6_done")
}

func testExceed20kSimultaneousConnections(): Unit {
    // Previously hard-capped at 10_000 + 10_000 = 20_000 connections!
    // Verify 30,000 SIMULTANEOUS live connections on default Server.serve().
    let targetConns: Int64 = 30_000
    let listener = BurstListener(targetConns)
    let factory = LightHoldFactory(targetConns)
    let server = ServerBuilder().listener(listener).protocolServiceFactory(factory).build()
    server.logger.level = LogLevel.OFF

    let t0 = MonoTime.now()
    let sf = spawn { server.serve() }
    let reached = waitUntil(20_000, { => factory.activeCount.load() == targetConns })
    let acceptMs = (MonoTime.now() - t0).toMilliseconds()
    expect(reached, "simultaneous_30k_reached_active=${factory.activeCount.load()}_in_${acceptMs}ms")
    expect(listener.acceptedCount.load() == targetConns, "simultaneous_30k_accepted")

    let tc0 = MonoTime.now()
    server.close()
    sf.get()
    factory.wakeAll()
    let closeMs = (MonoTime.now() - tc0).toMilliseconds()
    let drained = waitUntil(10_000, { => factory.activeCount.load() == 0 })
    expect(drained, "simultaneous_30k_all_drained_closeMs=${closeMs}")
    expect(factory.closeCalls.load() == targetConns, "simultaneous_30k_close_calls=${factory.closeCalls.load()}")
}

func testRealTcpHighConcurrencyBurst(): Unit {
    let bound = AtomicBool(false)
    let server = ServerBuilder().addr("127.0.0.1").port(0).build()
    server.logger.level = LogLevel.OFF
    server.distributor.register("/hello", { ctx =>
        ctx.responseBuilder.body("world")
    })
    server.afterBind({ => bound.store(true) })
    let sf = spawn { server.serve() }
    expect(waitUntil(2000, { => bound.load() }), "tcp_burst_bound")
    let port = server.port

    let numClients: Int64 = 256
    let reqsPerClient: Int64 = 4
    let okReqs = AtomicInt64(0)
    let futures = ArrayList<Future<Unit>>()
    let reqBytes = "GET /hello HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n".toArray()

    for (_ in 0..numClients) {
        futures.add(spawn {
            let s = TcpSocket("127.0.0.1", port)
            try {
                s.connect()
                let buf = Array<Byte>(512, repeat: 0)
                for (_ in 0..reqsPerClient) {
                    s.write(reqBytes)
                    let n = s.read(buf)
                    if (n > 0 && String.fromUtf8(buf[0..n]).contains("world")) {
                        okReqs.fetchAdd(1)
                    }
                }
            } finally {
                try { s.close() } catch (_: Exception) {}
            }
        })
    }
    for (f in futures) {
        f.get()
    }
    expect(okReqs.load() == numClients * reqsPerClient, "tcp_burst_1024_reqs_ok=${okReqs.load()}")
    server.close()
    sf.get()
}

main(): Int64 {
    testServicePoolConfigDefaultsAndValidation()
    testZeroAcceptTimeoutChurn()
    testDirectStartupHttpAndPromptShutdown()
    testDirectCloseAndCloseGracefullyActiveConns()
    testCustomServicePoolConfigBehavior()
    testExceed20kSimultaneousConnections()
    testRealTcpHighConcurrencyBurst()

    println("server_c1m_test: passed=${totalChecks - failedChecks}/${totalChecks} failed=${failedChecks}")
    if (failedChecks > 0) {
        return 1
    }
    return 0
}
