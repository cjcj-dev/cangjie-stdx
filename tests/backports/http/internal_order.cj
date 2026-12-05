// Compiled in a private copy of the HTTP package by run_internal_order.sh.
package stdx.net.http

import std.collection.*
import std.net.*
import std.sync.*
import stdx.net.tls.TlsClientConfig
import stdx.net.tls.common.*

private let ORDER_TIMEOUT = 5 * Duration.second

private func expectOrder(condition: Bool, message: String): Unit {
    if (!condition) {
        throw Exception(message)
    }
}

private class OrderSocket <: StreamingSocket {
    OrderSocket(let onWrite: (Array<Byte>) -> Unit) {}

    public prop localAddress: SocketAddress { get() { throw Exception("no local address") } }
    public prop remoteAddress: SocketAddress { get() { throw Exception("no remote address") } }
    private var readLimit: ?Duration = None
    private var writeLimit: ?Duration = None
    public mut prop readTimeout: ?Duration {
        get() { readLimit }
        set(v) { readLimit = v }
    }
    public mut prop writeTimeout: ?Duration {
        get() { writeLimit }
        set(v) { writeLimit = v }
    }
    public func read(_: Array<Byte>): Int64 { 0 }
    public func write(bytes: Array<Byte>): Unit { onWrite(bytes) }
    public func close(): Unit {}
    public func isClosed(): Bool { false }
    public func toString(): String { "OrderSocket" }
}

private func newFieldsWriter(writer: BufferedWriter, id!: UInt32 = 1): FieldsWriter {
    let fields = FieldsWriter(writer)
    fields.blockSize = Int64(MIN_FRAME_SIZE)
    fields.buffer = Array<Byte>(fields.blockSize, repeat: 0)
    fields.streamId = id
    fields.streamEnd = true
    fields
}

private func goawayBeforeSubmission(): Unit {
    let assembled = SyncCounter(1)
    let proceed = SyncCounter(1)
    let opened = AtomicBool(false)
    let writes = AtomicInt64(0)
    let writer = BufferedWriter(OrderSocket({ _ => _ = writes.fetchAdd(1) }))
    let gate = ClientInitialWriteGate()
    let fields = newFieldsWriter(writer, id: 3)
    fields.submitInitial = Some({ bytes =>
        expectOrder(bytes == [0, 0, 1, 1, 5, 0, 0, 0, 3, 0x82], "initial HEADERS not fully serialized")
        assembled.dec()
        proceed.waitUntilZero(timeout: ORDER_TIMEOUT)
        gate.write(writer, bytes, { => true }, { => opened.store(true) })
    })
    let attempt = spawn {
        try {
            Encoder().encodeInitialTo([(":method", "GET")], fields)
            false
        } catch (_: UncommittedClientHeaders) {
            true
        }
    }
    try {
        assembled.waitUntilZero(timeout: ORDER_TIMEOUT)
        expectOrder(assembled.count == 0, "first frame did not reach submission")
        gate.stopAdmission()
        gate.settle({ => () })
    } finally {
        proceed.dec()
    }
    expectOrder(attempt.get() && !opened.load() && writes.load() == 0,
        "GOAWAY after serialization must refuse first transport submission")
}

private func goawayBeforeSocketWrite(): Unit {
    let dispatchEntered = SyncCounter(1)
    let allowEntry = SyncCounter(1)
    let receiveReturned = SyncCounter(1)
    let settled = SyncCounter(1)
    let opened = AtomicBool(false)
    let writes = AtomicInt64(0)
    let gate = ClientInitialWriteGate()
    let writer = BufferedWriter(OrderSocket({ _ => _ = writes.fetchAdd(1) }))
    let send = spawn {
        try {
            gate.write(writer, serializeInitialHeaders(3, STREAM_END | HEADERS_END, [0x82]), { =>
                // The connection's writer already owns dispatch. Pause the
                // last stream-state check before the call into the socket.
                dispatchEntered.dec()
                allowEntry.waitUntilZero(timeout: ORDER_TIMEOUT)
                true
            }, { => opened.store(true) })
            false
        } catch (_: UncommittedClientHeaders) {
            true
        }
    }
    try {
        dispatchEntered.waitUntilZero(timeout: ORDER_TIMEOUT)
        expectOrder(dispatchEntered.count == 0, "first frame did not enter dispatch")
        let receive = spawn {
            gate.stopAdmission()
            gate.settle({ => settled.dec() })
            receiveReturned.dec()
        }
        receiveReturned.waitUntilZero(timeout: ORDER_TIMEOUT / 2)
        expectOrder(receiveReturned.count == 0 && gate.isClosing(), "GOAWAY could not close admission during dispatch")
        expectOrder(writes.load() == 0 && !opened.load(), "first HEADERS reached transport before release")
        receive.get()
    } finally {
        allowEntry.dec()
    }
    let rejected = send.get()
    settled.waitUntilZero(timeout: ORDER_TIMEOUT)
    expectOrder(rejected && writes.load() == 0 && !opened.load(),
        "GOAWAY during dispatch must prevent the socket write")
    expectOrder(settled.count == 0, "GOAWAY did not settle after refusing the opening write")
}

private func goawayAfterSubmission(): Unit {
    let entered = SyncCounter(1)
    let unblockTransport = SyncCounter(1)
    let receiveReturned = SyncCounter(1)
    let settled = SyncCounter(1)
    let opened = AtomicBool(false)
    let sawOpen = AtomicBool(false)
    let writer = BufferedWriter(OrderSocket({ bytes =>
        expectOrder(bytes == [0, 0, 1, 1, 5, 0, 0, 0, 3, 0x82], "transport received an incomplete frame")
        entered.dec()
        unblockTransport.waitUntilZero(timeout: ORDER_TIMEOUT)
    }))
    let gate = ClientInitialWriteGate()
    let send = spawn {
        gate.write(writer, serializeInitialHeaders(3, STREAM_END | HEADERS_END, [0x82]),
            { => true }, { => opened.store(true) })
    }
    try {
        entered.waitUntilZero(timeout: ORDER_TIMEOUT)
        expectOrder(entered.count == 0, "transport did not enter the first socket write")
        let receive = spawn {
            gate.stopAdmission()
            gate.settle({ =>
                sawOpen.store(opened.load())
                settled.dec()
            })
            receiveReturned.dec()
        }
        receiveReturned.waitUntilZero(timeout: ORDER_TIMEOUT / 2)
        expectOrder(receiveReturned.count == 0 && gate.isClosing(), "GOAWAY blocked the receiver on an in-flight write")
        expectOrder(settled.count == 1 && !opened.load(), "GOAWAY settled before the in-flight write completed")
        receive.get()
    } finally {
        unblockTransport.dec()
    }
    send.get()
    settled.waitUntilZero(timeout: ORDER_TIMEOUT)
    expectOrder(settled.count == 0 && sawOpen.load(), "GOAWAY did not preserve the completed in-flight opening write")
}

private func sizeUpdates(frame: Array<Byte>): Array<Int64> {
    let bytes = ByteIterator(frame[9..].iterator(), remaining: frame.size - 9)
    let updates = ArrayList<Int64>()
    while (let Some(next) <- bytes.next()) {
        if ((next & 0xe0) != 0x20) {
            break
        }
        updates.add(decodeInt(next, 5, bytes))
    }
    updates.toArray()
}

private func probeFieldBlock(encoder: Encoder): Array<Byte> {
    let fields = newFieldsWriter(BufferedWriter(OrderSocket({ _ => throw Exception("unexpected write") })))
    let bytes = ArrayList<Byte>()
    fields.submitInitial = Some({ frame => bytes.add(all: frame); throw UncommittedClientHeaders() })
    try {
        encoder.encodeInitialTo([(":method", "GET")], fields)
        throw Exception("probe was not stopped at submission")
    } catch (_: UncommittedClientHeaders) {
        bytes.toArray()
    }
}

private func settingsAckOrder(): Unit {
    let encoder = Encoder()
    // Confirm and consume a reduction. A field already selected when the
    // increase ACK is queued must still fit the peer's confirmed limit.
    let fieldFrames = ArrayList<Array<Byte>>()
    let fieldWriter = newFieldsWriter(BufferedWriter(OrderSocket({ bytes => fieldFrames.add(bytes.clone()) })))
    let firstAck = BufferedWriter(OrderSocket({ _ => () }))
    writeClientGlobalFrame(SettingsFrame(tableSizeAfterAck: Some(96)), firstAck, encoder)
    encoder.encodeTo([(":method", "GET")], fieldWriter)
    expectOrder(sizeUpdates(fieldFrames[0]) == [96], "first acknowledged reduction missing")

    let pending = SPMCLevelQueue<Frame>(2)
    let alreadySelected = [(":method", "GET")]
    _ = pending.send(SettingsFrame(tableSizeAfterAck: Some(256)), CONTROL_PRIORITY)
    encoder.encodeTo(alreadySelected, fieldWriter)
    let peer = Decoder(Encoder())
    peer.setHeaderTableSizeLimit(96)
    expectOrder(peer.decode(fieldFrames[1][9..]).size == 1 && sizeUpdates(fieldFrames[1]).isEmpty(),
        "selected field used a size above the last acknowledged setting")

    // Probe a speculative field block at entry to the synchronous ACK
    // write, before that write has returned. The probe rolls back its state.
    let ackWriter = BufferedWriter(OrderSocket({ ack =>
        expectOrder(ack == [0, 0, 0, 4, 1, 0, 0, 0, 0], "SETTINGS ACK frame was not empty")
        expectOrder(sizeUpdates(probeFieldBlock(encoder)).isEmpty(), "HPACK growth visible before ACK write")
    }))
    writeClientGlobalFrame(pending.receive().getOrThrow(), ackWriter, encoder)
    encoder.encodeTo(alreadySelected, fieldWriter)
    peer.setHeaderTableSizeLimit(256)
    expectOrder(sizeUpdates(fieldFrames[2]) == [256] && peer.decode(fieldFrames[2][9..]).size == 1,
        "first field after ACK did not use acknowledged growth")
}

private func settingsAckRollback(): Unit {
    let encoder = Encoder()
    let discardAck = BufferedWriter(OrderSocket({ _ => () }))
    writeClientGlobalFrame(SettingsFrame(tableSizeAfterAck: Some(64)), discardAck, encoder)
    writeClientGlobalFrame(SettingsFrame(tableSizeAfterAck: Some(256)), discardAck, encoder)

    let frames = ArrayList<Array<Byte>>()
    let writer = newFieldsWriter(BufferedWriter(OrderSocket({ bytes => frames.add(bytes.clone()) })))
    let field = [("x-ordered-fixture", "sample")]
    writer.submitInitial = Some({ _ => throw UncommittedClientHeaders() })
    try {
        encoder.encodeInitialTo(field, writer)
        throw Exception("first fields unexpectedly submitted")
    } catch (_: UncommittedClientHeaders) {
        // The next committed field block belongs to a different, open stream.
    }
    expectOrder(frames.isEmpty(), "rejected fields reached transport")
    writer.streamId = 1
    encoder.encodeTo(field, writer)
    expectOrder(sizeUpdates(frames[0]) == [64, 256], "refused first block consumed acknowledged HPACK size changes")
    let peer = Decoder(Encoder())
    peer.setHeaderTableSizeLimit(256)
    let decoded = peer.decode(frames[0][9..])
    expectOrder(decoded.size == 1 && decoded[0] == field[0], "refused first block polluted the HPACK index")
}

private class PoolOrderSocket <: TlsConnection {
    var onConnect: () -> Unit = { => () }
    var onWrite: () -> Unit = { => () }
    var onClose: () -> Unit = { => () }
    let goaway = SyncCounter(1)
    let processed = SyncCounter(1)
    let closed = SyncCounter(1)
    private let input: Array<Byte> = [
        0, 0, 0, 4, 0, 0, 0, 0, 0, // SETTINGS
        0, 0, 8, 7, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 // GOAWAY(1, NO_ERROR)
    ]
    private var offset = 0

    public prop localAddress: SocketAddress { get() { throw Exception("no local address") } }
    public prop remoteAddress: SocketAddress { get() { throw Exception("no remote address") } }
    public mut prop readTimeout: ?Duration { get() { None } set(v) {} }
    public mut prop writeTimeout: ?Duration { get() { None } set(v) {} }
    public prop handshakeResult: ?TlsHandshakeResult { get() { None } }
    public func handshake(timeout!: ?Duration): TlsHandshakeResult { throw Exception("already connected") }
    public func write(_: Array<Byte>): Unit { onWrite() }
    public func close(): Unit { closed.dec(); onClose() }
    public func isClosed(): Bool { closed.count == 0 }
    public func toString(): String { "PoolOrderSocket" }
    public func read(bytes: Array<Byte>): Int64 {
        if (offset == input.size) {
            processed.dec()
            closed.waitUntilZero(timeout: ORDER_TIMEOUT)
            return 0
        }
        if (offset == 9) { goaway.waitUntilZero(timeout: ORDER_TIMEOUT) }
        let end = if (offset < 9) { 9 } else { input.size }
        let count = min(bytes.size, end - offset)
        for (i in 0..count) { bytes[i] = input[offset + i] }
        offset += count
        count
    }
}

// Inspect ownership from another task without waiting to acquire the mutex.
private func availableToPeer(lock: Mutex): Bool {
    let probe = spawn {
        if (lock.tryLock()) {
            lock.unlock()
            true
        } else {
            false
        }
    }
    probe.get(ORDER_TIMEOUT)
}

private func prefaceCleanupLock(reentrant!: Bool = false): Unit {
    let socket = PoolOrderSocket()
    let owner = ClientBuilder().noProxy().tlsConfig(TlsClientConfig()).connector({ _ =>
        socket.onConnect()
        socket
    }).build()
    let pool = HttpClient2(owner)
    let request = { => pool.request(HttpRequestBuilder().url("https://127.0.0.1").version(HTTP2_0).get().build()) }
    let first = AtomicBool(true)
    if (reentrant) {
        socket.onConnect = { =>
            if (first.compareAndSwap(true, false)) { request() }
        }
    }
    let failure = HttpException("fixture preface write")
    let closedOutside = AtomicBool(false)
    let closes = AtomicInt64(0)
    synchronized(pool.connectLock) {
        expectOrder(!availableToPeer(pool.connectLock), "probe must detect a held mutex")
    }
    socket.onWrite = { => throw failure }
    socket.onClose = { =>
        closes.fetchAdd(1)
        closedOutside.store(availableToPeer(pool.connectLock))
    }
    try {
        let original = try {
            request()
            false
        } catch (e: Exception) { refEq(e, failure) }
        expectOrder(original, "write failure identity changed")
        expectOrder(closes.load() == 1, "expected one transport close")
        println("reentrant=${reentrant} close.tryLock=${closedOutside.load()}")
        expectOrder(closedOutside.load(), "preface cleanup must release connectLock")
    } finally {
        pool.close()
    }
}

private func poolRetirementEviction(): Unit {
    let socket = PoolOrderSocket()
    let owner = ClientBuilder().noProxy().tlsConfig(TlsClientConfig()).connector({ _ => socket }).build()
    let pool = HttpClient2(owner)
    let key = ConnectMapKey(AddrPort("127.0.0.1", 443), None, "")
    let engine = pool.createEngine(key, false)
    let admitted = ClientStream(1, engine)
    admitted.markOpenedOnWire()
    engine.activeClientStreamNum.store(1)
    engine.streams.add(1, admitted)
    pool.closingEngines.getIfAbsent(key, ArrayList<HttpClientEngine2>()).add(engine)
    socket.goaway.dec()
    try {
        socket.processed.waitUntilZero(timeout: ORDER_TIMEOUT)
        expectOrder(socket.processed.count == 0 && engine.isClosing() && engine.activeStreamsSize() == 1,
            "GOAWAY must preserve the admitted stream before purge")
        engine.purgeStream(1)
        socket.closed.waitUntilZero(timeout: ORDER_TIMEOUT)
        expectOrder(socket.closed.count == 0, "retired transport did not close when its last stream drained")
        expectOrder(synchronized(pool.engineLock) { !pool.closingEngines.contains(key) },
            "pool still retains the stopped engine")
    } finally {
        pool.close()
    }
}

// Sample the real admission state on a nested cold miss without blocking a peer.
private func nestedColdRegistration(): Unit {
    let socket = PoolOrderSocket()
    let client = ClientBuilder().noProxy().tlsConfig(TlsClientConfig()).connector({ _ =>
        socket.onConnect()
        socket
    }).build()
    let pool = HttpClient2(client)
    let probe = HttpException("registration sampled")
    let depths = ArrayList<Int64>()
    let request = { port: Int64 => pool.request(HttpRequestBuilder().url("https://127.0.0.1:${port}")
        .version(HTTP2_0).get().build()) }
    socket.onConnect = { =>
        depths.add(synchronized(pool.connectLock) { pool.inFlightConnects.size })
        if (depths.size == 1) { request(444) }
        throw probe
    }
    try {
        try {
            request(443)
        } catch (e: Exception) {
            if (!refEq(e, probe)) { throw e }
        }
        expectOrder(depths.size == 2 && depths[0] == 1, "expected an outer owner and a nested connector")
        expectOrder(synchronized(pool.connectLock) { pool.inFlightConnects.size == 0 }, "outer registration survived")
        println("outer=${depths[0]} nested=${depths[1]}")
        expectOrder(depths[1] == 1, "nested cold miss registered a second key")
    } finally {
        pool.close()
    }
}

main(args: Array<String>): Int64 {
    if (args.size == 1 && args[0] == "--nested-cold-registration") {
        nestedColdRegistration()
        println("PASS nested-cold-registration")
        return 0
    }
    if (args.size == 1 && args[0] == "--reentrant-preface-lock") {
        prefaceCleanupLock(reentrant: true)
        println("PASS reentrant-preface-cleanup-lock")
        return 0
    }
    if (args.size == 1 && args[0] == "--preface-lock") {
        prefaceCleanupLock()
        println("PASS preface-cleanup-lock")
        return 0
    }
    if (args.size == 1 && args[0] == "--pool-eviction") {
        poolRetirementEviction()
        println("PASS pool-retirement-eviction")
        return 0
    }
    let cases: Array<(String, () -> Unit)> = [
        ("goaway-before-submission", goawayBeforeSubmission),
        ("goaway-before-socket-write", goawayBeforeSocketWrite),
        ("goaway-after-submission", goawayAfterSubmission),
        ("settings-ack-order", settingsAckOrder),
        ("settings-ack-rollback", settingsAckRollback)
    ]
    var failed = 0
    for ((name, run) in cases) {
        try {
            run()
            println("PASS ${name}")
        } catch (e: Exception) {
            failed++
            println("FAIL ${name}: ${e.message}")
        }
    }
    println("SUMMARY passed=${cases.size - failed} failed=${failed} total=${cases.size}")
    if (failed == 0) { 0 } else { 1 }
}
