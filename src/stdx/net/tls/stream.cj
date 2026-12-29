/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.tls

import std.io.IOStream
import std.sync.*
import stdx.net.tls.common.TlsException

class TlsRawSocket <: IOStream & Resource & ToString {
    // Leave room for TLS framing so a full-size record never forces a
    // second transport write just for the tag.
    private static const WRITE_SIZE = 2 * 16384
    private static const BUFFER_SIZE = WRITE_SIZE + 1024
    private static let DEFAULT_CLOSE_TIMEOUT = Duration.second

    private let incoming = TransportBuffer()
    private let outgoing = TransportBuffer()
    // The two BIO regions share the allocation containing the counters.
    // All native pointer access, including disposal, is serialized by sslLock.
    private let input: CPointer<Byte>
    private let output: CPointer<Byte>
    private var inputStart = 0
    private var inputEnd = 0
    private var outputEnd = 0
    private var eof: Int32 = 0

    // touch only under sslLock {{{
    private let ssl: CPointer<Ssl>
    private let context: CPointer<Ctx>
    private var disposed = false
    private var shutdownStarted = false
    private var pendingRead = false
    /* Whether the first record of this connection has been type-checked. */
    private var firstRecordChecked = false
    private let exceptionData: CPointer<ExceptionData>

    private let bytesProcessed: CPointer<UIntNative> // data bytes read/written
    private let bytesConsumed: CPointer<UIntNative> // raw input bytes consumed
    private let bytesProduced: CPointer<UIntNative> // raw output bytes produced

    // }}} touch only under sslLock
    // the following locks are defined in the hierarchy order so lock in the declaration order
    // otherwise deadlock may occur
    // do not reorder the following lock declarations
    private let readLock = Mutex()
    private let writeLock = Mutex()
    private let fillLock = Mutex()
    private let flushLock = Mutex()
    private let sslLock = Mutex()

    // this should be accessed/used WITHOUT sslLock but possibly with other locks, e.g. flushLock
    private let socket: IOStream
    private let server: Bool

    init(
        ssl: CPointer<Ssl>,
        context: CPointer<Ctx>,
        socket: IOStream,
        server!: Bool
    ) {
        if (ssl.isNull() || context.isNull()) {
            throw IllegalArgumentException("Invalid argument: ssl or context is null.")
        }

        let exceptionData = ExceptionData.create()
        this.exceptionData = exceptionData
        unsafe {
            let words = 2 * BUFFER_SIZE / Int64(sizeOf<UIntNative>())
            let counters = LibC.malloc<UIntNative>(count: 3 + words)
            if (counters.isNull()) {
                ExceptionData.free(exceptionData)
                throw IllegalMemoryException("Failed to allocate memory.")
            }
            this.bytesProcessed = counters
            this.bytesConsumed = counters + 1
            this.bytesProduced = counters + 2
            this.bytesProcessed.write(0)
            this.bytesConsumed.write(0)
            this.bytesProduced.write(0)
            this.input = CPointer<Byte>(counters + 3)
            this.output = input + BUFFER_SIZE
        }

        this.ssl = ssl
        this.context = context
        this.socket = socket
        this.server = server
    }

    func createBridge(
        tlsSocket: TlsSocket,
        sessionStore!: ?SessionStore,
        keylogCallback!: ?KeylogCallbackFunction,
        certificateVerifyCallback!: ?CertificateVerifyCallbackFunction
    ): Bridge {
        Bridge(tlsSocket, ssl, context, sessionStore, keylogCallback, certificateVerifyCallback, server)
    }

    /**
     * Read at least one byte to the buffer or fail if already closed. Returns 0 when EOF reached.
     *
     * Bypass exceptions from the underlying buffer.
     * Note that due to the TLS protocol nature, this may both read and write with the underlying socket.
     * In particular it means that TlsRawSocket.read() function may invoke socket.write() that is legal.
     *
     * This is concurrent safe but invoking close() during read() may cause exception thrown from read() in some cases
     * Because the TLS steam is a composed stream based on another socket, the particular kind of exception could
     * be different depending on where exactly close error has been detected: it may be either
     * SocketException or TlsException.
     *
     * @throws TlsException if closed (especially concurrently) or the TLS stream is corrupted
     * @throws SocketException or other from the underlying socket, including concurrent close
     */
    public override func read(buffer: Array<Byte>): Int64 {
        synchronized(readLock) {
            var bytesRead = 0

            while (bytesRead == 0) {
                let result = tryRead(buffer)
                if (result == CJTLS_EOF) {
                    return 0
                }

                if (result > 0) {
                    bytesRead += Int64(result)
                }
            }

            return bytesRead
        }
    }

    /**
     * Write all the bytes from buffer or fail if already closed or shutdown.
     *
     * Bypass exceptions from the underlying buffer.
     * Note that due to the TLS protocol nature, this may both read and write with the underlying socket.
     * In particular it means that TlsRawSocket.write() function may invoke socket.read() that is legal.
     *
     * This is concurrent safe but invoking close() during write() may cause exception thrown from write()
     * if observed in the middle of write operation.
     *
     * @throws TlsException if closed/shutdown or the TLS stream is corrupted
     * @throws SocketException or other from the underlying socket
     */
    public override func write(buffer: Array<Byte>): Unit {
        synchronized(writeLock) {
            var written = 0
            var current = buffer

            while (written < buffer.size) {
                let bytesWritten = tryWrite(current)
                if (bytesWritten > 0) {
                    written += Int64(bytesWritten)
                    current = buffer[written..]
                }
            }
        }
    }

    /**
     * Does negotiation or renegotiation.
     *
     * This is concurrent safe but invoking close() during handshake() may cause exception thrown from handshake().
     *
     * @throws TlsException if already closed or shutdown
     * @throws TlsException if handshake fails
     * @throws SocketException or other types from the underlying socket
     */
    func handshake(): Unit {
        synchronized(readLock) {
            synchronized(writeLock) {
                try {
                    while (!tryHandshake()) {
                        flush()
                        fill()
                        checkFirstRecordType()
                    }
                } catch (e: Exception) {
                    try {
                        flush()
                    } catch (_) { /*Nothing to do, just catch Exception*/ }
                    throw e
                }
                // we may still have remaining bytes from handshake that
                // are expected by the peer so it's important to flush flush
                flush()
            }
        }
    }

    /**
     * This is useful to implement property accessors that don't require I/O.
     * This is concurrent-safe and can be invoked with any other functions.
     *
     * @throws TlsException if already closed or shutdown
     */
    func otherNonIO<R>(block: (CPointer<Ssl>, CPointer<ExceptionData>) -> R): R {
        synchronized(sslLock) {
            if (disposed || shutdownStarted) {
                throwClosedException()
            }

            block(ssl, exceptionData)
        }
    }

    /**
     * Flush pending outgoing bytes to the underlying socket.
     *
     * This is concurrent-safe and can be invoked with any other functions but close() that may abort
     * writing to the underlying socket.
     *
     * @throws TlsException when already closed
     * @throws Exception or SocketException from the underlying socket
     */
    public override func flush(): Unit {
        synchronized(sslLock) {
            if (disposed) {
                throwClosedException()
            }
            if (shutdownStarted) {
                return
            }
        }

        // if we are lucky enough it's ok to proceed to do flush() during close()
        // unless the underlying socket is already closed due to close-timeout.
        flushSilent()
    }

    /**
     * Checks whether is has been closed explicitly by close()
     */
    public override func isClosed(): Bool {
        synchronized(sslLock) {
            return disposed
        }
    }

    /**
     * Terminates TLS connection, trying to shutdown it properly if possible.
     * If invoked concurrently with read(), write(), handshake(), shutdown() or flush() - these operations
     * may be aborted with exception
     *
     * This is reentrant and concurrent-safe.
     *
     * @throws SocketException or other exceptions from the underlying socket
     */
    public override func close(): Unit {
        if (!tryStartClose()) {
            return
        }

        // this is usually safe to invoke close() twice but generally we have to avoid it
        let resourceClosed = AtomicBool(false)

        func tryCloseSocket() {
            if (resourceClosed.compareAndSwap(false, true)) {
                // this does close the socket and all concurrently running operations on it should/may fail
                closeUnderlyingSocket()
            }
        }

        // if we are not writing anything right now then let's terminate TLS properly
        // otherwise we are trying to abort operation
        if (writeLock.tryLock()) {
            try {
                shutdownWithTimeout(timeout: DEFAULT_CLOSE_TIMEOUT, onTimeout: tryCloseSocket)
            } finally {
                writeLock.unlock()
            }
        }
        if (readLock.tryLock()) {
            try {
                shutdownWithTimeout(timeout: DEFAULT_CLOSE_TIMEOUT, onTimeout: tryCloseSocket)
            } finally {
                readLock.unlock()
            }
        }

        closeImpl()
        tryCloseSocket()
    }

    public override func toString(): String {
        match (socket) {
            case s: ToString => s.toString()
            case _ => "socket"
        }
    }

    private func tryRead(buffer: Array<Byte>): Int32 {
        let result: Int32
        var exception: ?TlsException = None
        let needFlush: Bool
        synchronized(sslLock) {
            if (disposed) {
                throwClosedException()
            }

            result = tryReadImpl(buffer)
            needFlush = outputEnd != 0

            if (result == CJTLS_FAIL) {
                exception = unsafe { exceptionData.read().getException(fallback: "Failed to read data.") }
            }

            if (result == CJTLS_NEED_READ) {
                pendingRead = true
            }
        }

        if (let Some(e) <- exception) {
            try {
                flushSilent()
            } catch (_) { /*Noting to do with this exception*/ }
            throw e
        }

        if (needFlush) {
            flushSilent()
        }
        if (result == CJTLS_NEED_READ) {
            fill()
        }

        return result
    }

    // returns: bytesRead | CJTLS_FAIL | CJTLS_EOF | CJTLS_NEED_XXX
    private func tryReadImpl(dataBuffer: Array<Byte>): Int32 {
        let size = Int32(min(dataBuffer.size, Int64(Int32.Max)))
        let result = unsafe {
            let data = acquireArrayRawData(dataBuffer)
            try {
                CJ_TLS_SslRead(ssl, data.pointer, size, input + inputStart, UIntNative(inputEnd - inputStart),
                    eof, output + outputEnd, UIntNative(BUFFER_SIZE - outputEnd),
                    bytesProcessed, bytesConsumed, bytesProduced, exceptionData)
            } finally {
                releaseArrayRawData(data)
            }
        }
        commitIO()
        if (result == CJTLS_OK) {
            return unsafe { Int32(bytesProcessed.read()) }
        }
        result
    }

    private func tryWrite(data: Array<Byte>): Int32 {
        let result: Int32
        var exception: ?TlsException = None
        synchronized(sslLock) {
            if (disposed || shutdownStarted) {
                throwClosedException()
            }

            result = tryWriteImpl(data)
            if (result == CJTLS_FAIL) {
                exception = unsafe { exceptionData.read().getException(fallback: "Failed to write data.") }
            }
            if (result == CJTLS_NEED_READ) {
                pendingRead = true
            }
        }

        if (let Some(e) <- exception) {
            try {
                flush()
            } catch (_) { /*Noting to do with this exception*/ }
            throw e
        }

        flushSilent()
        if (result == CJTLS_NEED_READ) {
            fill()
        }

        return result
    }

    private func tryWriteImpl(dataBuffer: Array<Byte>): Int32 {
        let size = Int32(min(dataBuffer.size, WRITE_SIZE))
        let result = unsafe {
            let data = acquireArrayRawData(dataBuffer)
            try {
                CJ_TLS_SslWrite(ssl, data.pointer, size, input + inputStart, UIntNative(inputEnd - inputStart),
                    eof, output + outputEnd, UIntNative(BUFFER_SIZE - outputEnd),
                    bytesProcessed, bytesConsumed, bytesProduced, exceptionData)
            } finally {
                releaseArrayRawData(data)
            }
        }
        commitIO()
        if (result == CJTLS_OK) {
            return unsafe { Int32(bytesProcessed.read()) }
        }
        result
    }

    private func tryHandshake(): Bool {
        synchronized(sslLock) {
            if (disposed || shutdownStarted) {
                throwClosedException()
            }
            let result = tryHandshakeImpl()
            match {
                case result == CJTLS_FAIL =>
                    let fallbackMessage = if (server) {
                        "Server handshake failed."
                    } else {
                        "Client handshake failed."
                    }
                    unsafe { exceptionData.read() }.throwException(fallback: fallbackMessage)
                case result == CJTLS_OK => return true
                case result == CJTLS_NEED_READ => pendingRead = true
                case _ => ()
            }

            return false
        }
    }

    private func tryHandshakeImpl(): Int32 {
        let result = unsafe {
            CJ_TLS_SslHandshake(ssl, input + inputStart, UIntNative(inputEnd - inputStart), eof,
                output + outputEnd, UIntNative(BUFFER_SIZE - outputEnd), bytesConsumed, bytesProduced,
                exceptionData)
        }
        commitIO()
        result
    }

    /**
     * Rejects a first record whose content type is not one of the four defined
     * by TLS (change_cipher_spec 20, alert 21, handshake 22, application_data 23).
     *
     * Without this check such a record is handed to the native layer, which then
     * cannot see a record at all: a first byte with the high bit set makes it look
     * like a two-byte SSLv2 length, so the library waits for a body that will never
     * arrive and neither alerts nor closes. RFC 8446 5.2 requires
     * unexpected_message followed by connection termination.
     */
    private func checkFirstRecordType(): Unit {
        if (firstRecordChecked) {
            return
        }
        let first = synchronized(sslLock) {
            if (disposed || inputStart == inputEnd) {
                return
            }
            unsafe { input.read(inputStart) }
        }
        firstRecordChecked = true
        // Only a value with the high bit set is mishandled by the native layer:
        // it is then misread as a two-byte SSLv2 record length, so the handshake
        // waits for a body that never arrives and neither alerts nor closes.
        // Every other unknown type follows the normal record path and is already
        // rejected there with unexpected_message, and plaintext traffic on this
        // port gets its own specific handshake error, both of which callers rely
        // on -- leave those cases untouched.
        if (first < 0x80) {
            return
        }
        // The record layer was never established, so the alert goes out in plaintext.
        try {
            let alert: Array<Byte> = [21, 3, 3, 0, 2, 2, 10]
            socket.write(alert)
            socket.flush()
        } catch (_: Exception) {
            ()
        }
        throw TlsException("Invalid TLS record content type '${first}' in the first record.")
    }

    private func fill(): Unit {
        synchronized(fillLock) {
            synchronized(sslLock) {
                if (disposed) {
                    throwClosedException()
                }
                // BIO_read reports WANT_READ only after consuming all input.
                // Another thread may already have fulfilled this request.
                if (!pendingRead || inputStart != inputEnd || eof != 0) {
                    return
                }
            }
            let buffer = incoming.view(BUFFER_SIZE)
            let result = socket.read(buffer)
            synchronized(sslLock) {
                if (disposed) {
                    throwClosedException()
                }
                pendingRead = false
                if (result <= 0) {
                    eof = 1
                    return
                }
                if (result > buffer.size) {
                    throw TlsException("Invalid transport read size.")
                }
                unsafe {
                    let handle = acquireArrayRawData(buffer)
                    memcpy(input, handle.pointer, UIntNative(result))
                    releaseArrayRawData(handle)
                }
                inputStart = 0
                inputEnd = result
            }
        }
    }

    /**
     * Unlike regular flush() it doesn't fail if this is already closed
     * this is why it's "silent"
     * It however still may fail if the underlying socket is closed
     * This does ignore shutdownStarted as well is it is used as part of the shutdown sequence
     */
    private func flushSilent(): Unit {
        synchronized(flushLock) {
            unsafe {
                var batches = 0
                while (let Some(batch) <- getOutgoingBatch()) {
                    socketWrite(batch)
                    batches++
                }
                if (batches > 0) {
                    socket.flush()
                }
            }
        }
    }

    private func socketWrite(batch: Array<Byte>): Unit {
        try {
            socket.write(batch)
        } catch (e: Exception) {
            // even when it's invoked from close() it is still safe
            closeImpl()
            closeUnderlyingSocket()
            throw e
        }
    }

    // Detach the batch under sslLock. The next SSL operation may immediately
    // reuse the native bytes, while flushLock preserves transport ordering.
    private func getOutgoingBatch(): ?Array<Byte> {
        synchronized(sslLock) {
            if (disposed || outputEnd == 0) {
                return None
            }
            let batch = outgoing.view(outputEnd)
            copy(source: output, destination: batch, count: UIntNative(outputEnd))
            outputEnd = 0
            return batch
        }
    }

    private func shutdownImpl(): Unit {
        unsafe {
            while (!tryShutdown()) {
                flushSilent()
                fill()
            }
            flushSilent()
        }
    }

    private unsafe func tryShutdown(): Bool {
        synchronized(sslLock) {
            if (disposed) {
                return true
            }

            let result = tryShutdownImpl()
            match {
                case result == CJTLS_FAIL => exceptionData.read().throwException(fallback: "Failed to shutdown.")
                case result == CJTLS_NEED_WRITE => false
                case result == CJTLS_NEED_READ =>
                    pendingRead = true
                    false
                case result == CJTLS_OK => true
                case _ => true // other states mean we don't care
            }
        }
    }

    private func tryShutdownImpl(): Int32 {
        let result = unsafe {
            CJ_TLS_SslShutdown(ssl, input + inputStart, UIntNative(inputEnd - inputStart), eof,
                output + outputEnd, UIntNative(BUFFER_SIZE - outputEnd), bytesConsumed, bytesProduced,
                exceptionData)
        }
        commitIO()
        result
    }

    // Reset counters after committing so any early native validation failure
    // before BIO mapping cannot replay stale values.
    private func commitIO() {
        unsafe {
            inputStart += Int64(bytesConsumed.read())
            outputEnd += Int64(bytesProduced.read())
            bytesConsumed.write(0)
            bytesProduced.write(0)
        }
    }

    private func tryStartClose(): Bool {
        synchronized(sslLock) {
            if (disposed || shutdownStarted) {
                return false
            }

            shutdownStarted = true
            return true
        }
    }

    private func shutdownWithTimeout(timeout!: Duration, onTimeout!: () -> Unit) {
        // we are trying to shutdown it gracefully by doing TLS shutdown
        // this is very similar to socket linger
        // if the subsequent shutdown() is unable to complete in time (unable to send close notify frame),
        // we do close the underlying socket
        let timer = Timer.after(timeout) {
            =>
            onTimeout()
            None
        }

        try {
            shutdownImpl()
        } catch (_) {
        // ignore as we don't care during close()
        } finally {
            timer.cancel()
        }
    }

    private func closeImpl(): Unit {
        synchronized(sslLock) {
            if (disposed) {
                return
            }

            disposed = true
            pendingRead = false
            shutdownStarted = true

            unsafe {
                ExceptionData.free(exceptionData)
                CJ_TLS_FreeSsl(ssl)
                LibC.free(bytesProcessed) // bytesConsumed and bytesProduced are also released here
            }
        }
    }

    private func closeUnderlyingSocket() {
        if (let Some(resource) <- (socket as Resource)) {
            resource.close()
        }
    }

    private static func throwClosedException(): Nothing {
        throw TlsException("SSL is closed.")
    }
}

foreign {
    func CJ_TLS_DYN_SslHandshake(ssl: CPointer<Ssl>, rawInput: CPointer<Byte>, rawInputSize: UIntNative,
        rawInputLast: Int32, rawOutput: CPointer<Byte>, rawOutputSize: UIntNative,
        rawBytesConsumed: CPointer<UIntNative>, rawBytesProduced: CPointer<UIntNative>,
        exception: CPointer<ExceptionData>, dynMsg: CPointer<DynMsg>): Int32

    func CJ_TLS_DYN_SslRead(ssl: CPointer<Ssl>, dataBuffer: CPointer<Byte>, dataBufferSize: Int32,
        rawInput: CPointer<Byte>, rawInputSize: UIntNative, rawInputLast: Int32, rawOutput: CPointer<Byte>,
        rawOutputSize: UIntNative, dataBytesRead: CPointer<UIntNative>, rawBytesConsumed: CPointer<UIntNative>,
        rawBytesProduced: CPointer<UIntNative>, exception: CPointer<ExceptionData>, dynMsg: CPointer<DynMsg>): Int32

    func CJ_TLS_DYN_SslWrite(ssl: CPointer<Ssl>, dataBuffer: CPointer<Byte>, dataBufferSize: Int32,
        rawInput: CPointer<Byte>, rawInputSize: UIntNative, rawInputLast: Int32, rawOutput: CPointer<Byte>,
        rawOutputSize: UIntNative, dataBytesWritten: CPointer<UIntNative>, rawBytesConsumed: CPointer<UIntNative>,
        rawBytesProduced: CPointer<UIntNative>, exception: CPointer<ExceptionData>, dynMsg: CPointer<DynMsg>): Int32

    func CJ_TLS_DYN_SslShutdown(ssl: CPointer<Ssl>, rawInput: CPointer<Byte>, rawInputSize: UIntNative,
        rawInputLast: Int32, rawOutput: CPointer<Byte>, rawOutputSize: UIntNative,
        rawBytesConsumed: CPointer<UIntNative>, rawBytesProduced: CPointer<UIntNative>,
        exception: CPointer<ExceptionData>, dynMsg: CPointer<DynMsg>): Int32
}

func CJ_TLS_SslHandshake(ssl: CPointer<Ssl>, rawInput: CPointer<Byte>, rawInputSize: UIntNative, rawInputLast: Int32,
    rawOutput: CPointer<Byte>, rawOutputSize: UIntNative, rawBytesConsumed: CPointer<UIntNative>,
    rawBytesProduced: CPointer<UIntNative>, exception: CPointer<ExceptionData>): Int32 {
    unsafe {
        var dynMsg = DynMsg()
        let res = CJ_TLS_DYN_SslHandshake(ssl, rawInput, rawInputSize, rawInputLast, rawOutput, rawOutputSize,
            rawBytesConsumed, rawBytesProduced, exception, inout dynMsg)
        checkDynMsg(dynMsg)
        return res
    }
}

func CJ_TLS_SslRead(ssl: CPointer<Ssl>, dataBuffer: CPointer<Byte>, dataBufferSize: Int32, rawInput: CPointer<Byte>,
    rawInputSize: UIntNative, rawInputLast: Int32, rawOutput: CPointer<Byte>, rawOutputSize: UIntNative,
    dataBytesRead: CPointer<UIntNative>, rawBytesConsumed: CPointer<UIntNative>, rawBytesProduced: CPointer<UIntNative>,
    exception: CPointer<ExceptionData>): Int32 {
    unsafe {
        var dynMsg = DynMsg()
        let res = CJ_TLS_DYN_SslRead(ssl, dataBuffer, dataBufferSize, rawInput, rawInputSize, rawInputLast, rawOutput,
            rawOutputSize, dataBytesRead, rawBytesConsumed, rawBytesProduced, exception, inout dynMsg)
        checkDynMsg(dynMsg)
        return res
    }
}

func CJ_TLS_SslWrite(ssl: CPointer<Ssl>, dataBuffer: CPointer<Byte>, dataBufferSize: Int32, rawInput: CPointer<Byte>,
    rawInputSize: UIntNative, rawInputLast: Int32, rawOutput: CPointer<Byte>, rawOutputSize: UIntNative,
    dataBytesWritten: CPointer<UIntNative>, rawBytesConsumed: CPointer<UIntNative>,
    rawBytesProduced: CPointer<UIntNative>, exception: CPointer<ExceptionData>): Int32 {
    unsafe {
        var dynMsg = DynMsg()
        let res = CJ_TLS_DYN_SslWrite(ssl, dataBuffer, dataBufferSize, rawInput, rawInputSize, rawInputLast, rawOutput,
            rawOutputSize, dataBytesWritten, rawBytesConsumed, rawBytesProduced, exception, inout dynMsg)
        checkDynMsg(dynMsg)
        return res
    }
}

func CJ_TLS_SslShutdown(ssl: CPointer<Ssl>, rawInput: CPointer<Byte>, rawInputSize: UIntNative, rawInputLast: Int32,
    rawOutput: CPointer<Byte>, rawOutputSize: UIntNative, rawBytesConsumed: CPointer<UIntNative>,
    rawBytesProduced: CPointer<UIntNative>, exception: CPointer<ExceptionData>): Int32 {
    unsafe {
        var dynMsg = DynMsg()
        let res = CJ_TLS_DYN_SslShutdown(ssl, rawInput, rawInputSize, rawInputLast, rawOutput, rawOutputSize,
            rawBytesConsumed, rawBytesProduced, exception, inout dynMsg)
        checkDynMsg(dynMsg)
        return res
    }
}
