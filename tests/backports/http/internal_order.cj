// Compiled in a private copy of the HTTP package by run_internal_order.sh.
package stdx.net.http

import std.collection.*
import std.net.*
import std.sync.*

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
    let closed = AtomicBool(false)
    let opened = AtomicBool(false)
    let writes = AtomicInt64(0)
    let writer = BufferedWriter(OrderSocket({ _ => _ = writes.fetchAdd(1) }))
    let gate = ClientInitialWriteGate()
    let fields = newFieldsWriter(writer, id: 3)
    fields.submitInitial = Some({ bytes =>
        expectOrder(bytes == [0, 0, 1, 1, 5, 0, 0, 0, 3, 0x82], "initial HEADERS not fully serialized")
        assembled.dec()
        proceed.waitUntilZero(timeout: ORDER_TIMEOUT)
        gate.submit(writer, bytes, { => !closed.load() }, { => opened.store(true) })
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
        _ = gate.closeAdmissions({ => closed.store(true); UInt32(3) })
    } finally {
        proceed.dec()
    }
    expectOrder(attempt.get() && !opened.load() && writes.load() == 0,
        "GOAWAY after serialization must refuse first transport submission")
}

private func goawayAfterSubmission(): Unit {
    let entered = SyncCounter(1)
    let unblockTransport = SyncCounter(1)
    let closed = SyncCounter(1)
    let opened = AtomicBool(false)
    let writer = BufferedWriter(OrderSocket({ bytes =>
        expectOrder(bytes == [0, 0, 1, 1, 5, 0, 0, 0, 3, 0x82], "transport received an incomplete frame")
        entered.dec()
        unblockTransport.waitUntilZero(timeout: ORDER_TIMEOUT)
    }))
    let gate = ClientInitialWriteGate()
    let send = spawn {
        gate.submit(writer, serializeInitialHeaders(3, STREAM_END | HEADERS_END, [0x82]),
            { => true }, { => opened.store(true) })
    }
    try {
        entered.waitUntilZero(timeout: ORDER_TIMEOUT)
        expectOrder(entered.count == 0, "transport did not accept complete first frame")
        let receive = spawn {
            _ = gate.closeAdmissions({ =>
                expectOrder(opened.load(), "submitted HEADERS was not marked open")
                closed.dec()
                UInt32(3)
            })
        }
        closed.waitUntilZero(timeout: ORDER_TIMEOUT / 2)
        expectOrder(closed.count == 0, "GOAWAY processing waited for a submitted transport write")
        receive.get()
    } finally {
        unblockTransport.dec()
    }
    send.get()
}

private func sizeUpdates(frame: Array<Byte>): Array<Int64> {
    let bytes = ByteIterator(frame[9..].iterator())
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

main(): Int64 {
    let cases: Array<(String, () -> Unit)> = [
        ("goaway-before-submission", goawayBeforeSubmission),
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
