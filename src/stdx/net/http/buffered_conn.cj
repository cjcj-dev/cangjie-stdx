/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.io.*
import std.net.*
import std.sync.{AtomicInt64, AtomicOptionReference}
import std.time.MonoTime
import stdx.log.*

private let idleBufsReleaseDelay = Duration.millisecond * 50
private const BODY_WINDOW = 16 * 1024

// A slot owns its pointer until an atomic exchange transfers ownership to
// exactly one caller. No linked-list ABA, unbounded queue or GC finalizer.
// At most 256 4 KiB windows and 64 16 KiB body windows survive a burst.
class NativeBufPool {
    private let slots: Array<AtomicOptionReference<NativeBuf>>

    NativeBufPool(let capacity: Int64, let width: Int64) {
        slots = Array(64 * width, {_ => AtomicOptionReference<NativeBuf>()})
    }

    func take(): NativeBuf {
        let start = (Thread.currentThread.id & 63) * width
        for (i in start..start + width) {
            if (let Some(buf) <- slots[i].swap(None)) {
                return buf
            }
        }
        return NativeBuf(capacity)
    }

    func put(buf: NativeBuf): Unit {
        let start = (Thread.currentThread.id & 63) * width
        for (i in start..start + width) {
            if (slots[i].compareAndSwap(None, Some(buf))) {
                return
            }
        }
        buf.dispose()
    }

    func drain(): Unit {
        for (slot in slots) {
            if (let Some(buf) <- slot.swap(None)) {
                buf.dispose()
            }
        }
    }
}

let httpWindows = NativeBufPool(READ_CHUNK_SIZE, 4)
let httpBodies = NativeBufPool(BODY_WINDOW, 1)

class NativeBuf {
    // Account only on allocation and eviction, never on a pool hit.
    static let liveBytes = AtomicInt64(0)
    let ptr: CPointer<Byte>

    NativeBuf(let size: Int64) {
        ptr = LibC.malloc<Byte>(count: size)
        if (ptr.isNull()) {
            throw IllegalMemoryException("Cannot allocate HTTP socket buffer.")
        }
        liveBytes.fetchAdd(size)
    }

    func dispose(): Unit {
        unsafe { LibC.free(ptr) }
        liveBytes.fetchSub(size)
    }

    func release(): Unit {
        match {
            case size == READ_CHUNK_SIZE => httpWindows.put(this)
            case size == BODY_WINDOW => httpBodies.put(this)
            case _ => dispose()
        }
    }

    // Grow an uncommitted head without staging it in a managed array.
    // Ownership of the result passes to the caller, even for pooled sizes.
    func grow(used: Int64, required: Int64): NativeBuf {
        if (used < 0 || used > size || required <= size) {
            throw IndexOutOfBoundsException()
        }
        let larger = takeWindow(max(size * 2, required))
        unsafe {
            for (i in 0..used) {
                larger.ptr.write(i, ptr.read(i))
            }
        }
        return larger
    }

    func copyFrom(offset: Int64, src: Array<Byte>): Unit {
        if (offset < 0 || src.size > size - offset) {
            throw IndexOutOfBoundsException()
        }
        unsafe { copyNative(ptr + offset, src) }
    }

    // Only the fresh array becomes part of the String. After publication
    // no reader, pool or refill has a writable reference to it.
    func ownedText(start: Int64, end: Int64, ascii: Bool): ?String {
        if (start == end) {
            return ""
        }
        let bytes = Array<Byte>(end - start, repeat: 0)
        copyTo(start, bytes)
        if (!ascii && !String.checkUtf8Encoding(bytes)) {
            return None
        }
        unsafe { String.withRawData(bytes) }
    }

    func copyTo(offset: Int64, dst: Array<Byte>): Unit {
        if (offset < 0 || dst.size > size - offset) {
            throw IndexOutOfBoundsException()
        }
        unsafe {
            for (i in 0..dst.size) {
                dst[i] = ptr.read(offset + i)
            }
        }
    }
}

private func takeWindow(size: Int64): NativeBuf {
    if (size <= WRITE_CHUNK_SIZE) {
        return httpWindows.take()
    }
    if (size <= BODY_WINDOW) {
        return httpBodies.take()
    }
    return NativeBuf(size)
}

@When[os == "Linux"]
private func rawTcp(socket: StreamingSocket): ?TcpSocket {
    socket as TcpSocket
}

@When[os != "Linux"]
private func rawTcp(_: StreamingSocket): ?TcpSocket {
    None
}

@When[os == "Linux"]
private func receive(tcp: TcpSocket, buf: NativeBuf, len: Int64): Int64 {
    unsafe { tcp.readRaw(buf.ptr, min(buf.size, len)) }
}

@When[os != "Linux"]
private func receive(_: TcpSocket, _: NativeBuf, _: Int64): Int64 {
    throw UnsupportedException()
}

@When[os == "Linux"]
private func sendNative(tcp: TcpSocket, buf: NativeBuf, len: Int64, second!: ?NativeBuf = None,
    count!: Int64 = 0): Unit {
    if (len < 0 || len > buf.size || count < 0 || count > (second?.size ?? 0)) {
        throw IndexOutOfBoundsException()
    }
    unsafe {
        if (let Some(body) <- second) {
            tcp.writev(buf.ptr, len, body.ptr, count)
        } else {
            tcp.writeRaw(buf.ptr, len)
        }
    }
}

@When[os != "Linux"]
private func sendNative(_: TcpSocket, _: NativeBuf, _: Int64, second!: ?NativeBuf = None,
    count!: Int64 = 0): Unit {
    throw UnsupportedException()
}

// Clients and upgraded connections may outlive the HTTP service. Borrow
// only for the duration of their synchronous operation.
private func readSocket(socket: StreamingSocket, dst: Array<Byte>): Int64 {
    if (let Some(tcp) <- rawTcp(socket)) {
        let buf = takeWindow(min(dst.size, BODY_WINDOW))
        try {
            let n = receive(tcp, buf, dst.size)
            buf.copyTo(0, dst[..n])
            return n
        } finally {
            buf.release()
        }
    }
    socket.read(dst)
}

private unsafe func copyNative(dst: CPointer<Byte>, data: Array<Byte>): Unit {
    // Keep the input movable even for large bodies. Copy in groups of
    // eight without assuming alignment of the second iovec.
    var i = 0
    while (i <= data.size - 8) {
        let (b0, b1, b2, b3) = (data[i], data[i + 1], data[i + 2], data[i + 3])
        let (b4, b5, b6, b7) = (data[i + 4], data[i + 5], data[i + 6], data[i + 7])
        dst.write(i, b0)
        dst.write(i + 1, b1)
        dst.write(i + 2, b2)
        dst.write(i + 3, b3)
        dst.write(i + 4, b4)
        dst.write(i + 5, b5)
        dst.write(i + 6, b6)
        dst.write(i + 7, b7)
        i += 8
    }
    while (i < data.size) {
        dst.write(i, data[i])
        i++
    }
}

class BufferedReader {
    let socket: StreamingSocket
    private var buf: Array<Byte>
    private var window: ?NativeBuf = None
    var tcp: ?TcpSocket = None
    var curRead: Int64 = 0
    var curWrite: Int64 = 0

    var _logger: ?Logger = None

    init(socket: StreamingSocket, initialSize: Int64) {
        this.socket = socket
        buf = if (initialSize == 0) { Str.empty.raw } else { Array<Byte>(initialSize, repeat: 0) }
    }

    // Only the serving coroutine releases windows. A concurrent timeout
    // or shutdown may close the socket while readRaw is still using one.
    func releaseWindow(preserve!: Bool = false): Unit {
        if (let Some(w) <- window) {
            if (preserve && remainingData > 0) {
                // An upgrade transfers any read-ahead to the new owner.
                buf = Array<Byte>(remainingData, repeat: 0)
                w.copyTo(curRead, buf)
                curWrite = buf.size
                curRead = 0
            } else {
                buf = Str.empty.raw
                reset()
            }
            window = None
            w.release()
        }
    }

    mut prop logger: Logger {
        get() {
            _logger ?? throw HttpException("Logger is not set for BufferedReader.")
        }
        set(v) {
            _logger = v
        }
    }

    prop remainingData: Int64 {
        get() {
            return curWrite - curRead
        }
    }

    func fill(): Int64 {
        reset()
        if (let Some(sock) <- tcp) {
            let w = window ?? httpWindows.take()
            window = w
            curWrite = receive(sock, w, READ_CHUNK_SIZE)
        } else {
            if (buf.isEmpty()) {
                buf = Array<Byte>(256, repeat: 0)
            } else if (buf.size < READ_CHUNK_SIZE) {
                buf = Array<Byte>(READ_CHUNK_SIZE, repeat: 0)
            }
            curWrite = readSocket(socket, buf)
        }
        checkEof()
        return curWrite
    }

    private func checkEof(): Unit {
        if (curWrite == 0) {
            if (logger.enabled(LogLevel.TRACE)) {
                httpLogTrace(logger, "[BufferedReader#fill] prepare to close socket")
            }
            socket.close()
            throw ConnectionException("Socket is closed.")
        }
    }

    func idle(): Unit {
        if (remainingData == 0) {
            reset()
            buf = Str.empty.raw
        }
    }

    func waitForByte(): Unit {
        reset()
        buf = Array<Byte>(1, repeat: 0)
        // TcpSocket.read releases its temporary array handle before parking.
        curWrite = socket.read(buf)
        checkEof()
    }

    // These probes never publish a pointer or move curRead on failure.
    // Incomplete lines, non-TCP transports and invalid input go through
    // readLine for accumulation, size limits and the original diagnostics.
    func tryRequestLine(): ?(String, String, String, Protocol) {
        let w = window ?? return None
        let start = curRead
        let limit = min(curWrite, start + MAX_LINE_SIZE)
        var first = start
        var ascii = true
        unsafe {
            while (first < limit && isHttpTokenByte(w.ptr.read(first))) {
                first++
            }
            if (first == start || first - start > MAX_METHOD_SIZE || first >= limit || w.ptr.read(first) != WS) {
                return None
            }
            var second = first + 1
            while (second < limit) {
                let b = w.ptr.read(second)
                if (b == WS) {
                    break
                }
                if (b == CR || b == LF) {
                    return None
                }
                ascii = ascii && b < 128
                second++
            }
            // SP, eight version bytes and CRLF must all be in this window.
            if (second == first + 1 || second + 11 > limit ||
                w.ptr.read(second + 9) != CR || w.ptr.read(second + 10) != LF) {
                return None
            }
            let prefix = Str("HTTP/1.")
            for (i in 0..prefix.size where w.ptr.read(second + 1 + i) != prefix[i]) {
                return None
            }
            let version = match (w.ptr.read(second + 8)) {
                case b'0' => http10
                case b'1' => http11
                case _ => return None
            }
            // HttpRequest.toString needs the original target even after URL
            // parsing. Both slices share that one immutable allocation.
            let text = w.ownedText(start, second + 9, ascii) ?? return None
            curRead = second + 11
            return (text, text[..first - start], text[first + 1 - start..second - start], version)
        }
    }

    func tryHeaderField(debug: Bool): ?(Str, Int64, String, String) {
        let w = window ?? return None
        let start = curRead
        let limit = min(curWrite, start + MAX_LINE_SIZE)
        if (start + 2 > limit) {
            return None
        }
        unsafe {
            if (w.ptr.read(start) == CR && w.ptr.read(start + 1) == LF) {
                curRead += 2
                return (Str.empty, HDR_CUSTOM, "", "")
            }
            var colon = start
            while (colon < limit && isHttpTokenByte(w.ptr.read(colon))) {
                colon++
            }
            if (colon == start || colon >= limit || w.ptr.read(colon) != SYMBOL_COLON) {
                return None
            }
            var beg = colon + 1
            while (beg < limit && (w.ptr.read(beg) == WS || w.ptr.read(beg) == b'\t')) {
                beg++
            }
            var end = beg
            var ascii = true
            while (end < limit) {
                let b = w.ptr.read(end)
                if (!checkValueBytes(b)) {
                    break
                }
                ascii = ascii && b < 128
                end++
            }
            if (end + 2 > limit || w.ptr.read(end) != CR || w.ptr.read(end + 1) != LF) {
                return None
            }
            var last = end
            while (last > beg && (w.ptr.read(last - 1) == WS || w.ptr.read(last - 1) == b'\t')) {
                last--
            }
            // DEBUG needs the exact input (including whitespace and case).
            // Slice the owned diagnostic text instead of copying twice.
            let offset = if (debug) { start } else { beg }
            let text = w.ownedText(offset, if (debug) { end } else { last }, ascii) ?? return None
            let value = if (debug) { text[beg - start..last - start] } else { text }
            let (name, id) = nativeHeaderName(w.ptr + start, colon - start)
            curRead = end + 2
            return (name, id, value, text)
        }
    }

    func tryReadLine(): Str {
        let beg = curRead
        let limit = curWrite
        var pos = beg
        if (let Some(w) <- window) {
            // Str requires a managed array. Materialize only the current
            // line, never a second copy of the entire receive window.
            unsafe {
                while (pos < limit) {
                    pos++
                    if (w.ptr.read(pos - 1) == LF) {
                        break
                    }
                }
            }
            let len = pos - beg
            if (buf.size < len) {
                buf = Array<Byte>(max(256i64, len), repeat: 0)
            }
            let line = buf[..len]
            w.copyTo(beg, line)
            curRead = pos
            return Str(line)
        }
        while (pos < limit) {
            let b = buf[pos]
            pos++
            if (b == LF) {
                break
            }
        }
        curRead = pos
        return Str(buf[beg..pos])
    }

    func read(buf: Array<Byte>): Int64 {
        let len = min(buf.size, remainingData)
        if (let Some(w) <- window) {
            w.copyTo(curRead, buf[..len])
        } else {
            this.buf.copyTo(buf, curRead, 0, len)
        }
        curRead += len
        return len
    }

    func reset(): Unit {
        curRead = 0
        curWrite = 0
    }
}

class BufferedWriter {
    let socket: StreamingSocket
    private var storage = Str.empty.raw
    private prop buf: Array<Byte> {
        get() {
            if (storage.isEmpty()) {
                storage = Array<Byte>(WRITE_CHUNK_SIZE, repeat: 0)
            }
            storage
        }
    }

    var tcp: ?TcpSocket = None
    private var window: ?NativeBuf = None
    private var bodyWindow: ?NativeBuf = None

    func releaseWindows(): Unit {
        if (let Some(w) <- window) {
            window = None
            w.release()
        }
        if (let Some(w) <- bodyWindow) {
            bodyWindow = None
            w.release()
        }
        if (curWrite == 0) {
            storage = Str.empty.raw
        }
    }

    func headerWindow(): NativeBuf {
        let w = window ?? httpWindows.take()
        window = w
        return w
    }

    private func largeWindow(size: Int64): NativeBuf {
        if (let Some(w) <- bodyWindow) {
            if (w.size >= size) {
                return w
            }
            bodyWindow = None
            w.release()
        }
        let w = takeWindow(size)
        bodyWindow = w
        return w
    }

    func sendResponse(head: NativeBuf, len: Int64, body: Array<Byte>): Unit {
        let sock = tcp.getOrThrow()
        if (body.size <= head.size - len) {
            if (!body.isEmpty()) {
                head.copyFrom(len, body)
            }
            sendNative(sock, head, len + body.size)
        } else if (body.size <= WRITE_CHUNK_SIZE) {
            let joined = head.grow(len, len + body.size)
            try {
                joined.copyFrom(len, body)
                sendNative(sock, joined, len + body.size)
            } finally {
                joined.release()
            }
        } else {
            // HttpRawBody is movable. Stage it once in a separate reusable
            // region so neither iovec needs a GC pin during a blocked send.
            let second = largeWindow(body.size)
            second.copyFrom(0, body)
            sendNative(sock, head, len, second: second, count: body.size)
        }
    }

    func send(data: Array<Byte>): Unit {
        if (let Some(sock) <- tcp) {
            let w = if (data.size <= WRITE_CHUNK_SIZE) { headerWindow() } else { largeWindow(data.size) }
            w.copyFrom(0, data)
            sendNative(sock, w, data.size)
        } else if (let Some(sock) <- rawTcp(socket)) {
            let w = takeWindow(data.size)
            try {
                w.copyFrom(0, data)
                sendNative(sock, w, data.size)
            } finally {
                w.release()
            }
        } else {
            socket.write(data)
        }
    }

    var curWrite = 0

    var _logger: ?Logger = None

    init(socket: StreamingSocket) {
        this.socket = socket
    }

    mut prop logger: Logger {
        get() {
            _logger ?? throw HttpException("Logger is not set for BufferedWriter.")
        }
        set(v) {
            _logger = v
        }
    }

    func write(data: Array<Byte>): Unit {
        if ((WRITE_CHUNK_SIZE - curWrite) < data.size) {
            flush()
            send(data)
            return
        }
        data.copyTo(buf, 0, curWrite, data.size)
        curWrite += data.size
        if (curWrite == WRITE_CHUNK_SIZE) {
            flush()
        }
    }

    func write(b: UInt8): Unit {
        buf[curWrite] = b
        curWrite++
        if (curWrite == WRITE_CHUNK_SIZE) {
            flush()
        }
    }

    @OverflowWrapping
    func writeUInt16(num: UInt16): Unit {
        if (num < 255) {
            write(0)
            write(UInt8(num))
            return
        }
        write(UInt8(num >> 8))
        write(UInt8(num))
    }

    @OverflowWrapping
    func writeUInt32(num: UInt32): Unit {
        if (num < 255) {
            write(0)
            write(0)
            write(0)
            write(UInt8(num))
            return
        }
        write(UInt8(num >> 24))
        write(UInt8(num >> 16))
        write(UInt8(num >> 8))
        write(UInt8(num))
    }

    // payLoadLength takes only 3 bytes
    @OverflowWrapping
    func writePayloadLen(num: UInt32): Unit {
        if (num < 255) {
            write(0)
            write(0)
            write(UInt8(num))
            return
        }
        write(UInt8(num >> 16))
        write(UInt8(num >> 8))
        write(UInt8(num))
    }

    func flush(): Unit {
        send(buf[..curWrite])
        curWrite = 0
    }
}

/**
 * BufferedConn - The built-in chunk is used to cache the conn message, reducing syscalls to read faster.
 */
class BufferedConn <: StreamingSocket {
    let socket: StreamingSocket
    let bufferedReader: BufferedReader
    let bufferedWriter: BufferedWriter

    var _logger: ?Logger = None

    init(socket: StreamingSocket, initialSize!: Int64 = READ_CHUNK_SIZE) {
        this.socket = socket
        this.bufferedReader = BufferedReader(socket, initialSize)
        this.bufferedWriter = BufferedWriter(socket)
    }

    mut prop logger: Logger {
        get() {
            _logger ?? throw HttpException("Logger is not set for BufferedConn.")
        }
        set(v) {
            _logger = v
            bufferedReader.logger = v
            bufferedWriter.logger = v
        }
    }

    // strictCrlf: reject bare-LF (LF without CR) line terminators, e.g. for
    // the server-side request parsing to prevent header smuggling
    func readLine(strictCrlf!: Bool = false): Str {
        if (bufferedReader.remainingData == 0) {
            fill() // lazy to read the first chunk
        }

        var line = bufferedReader.tryReadLine() // the size of line must less than MAX_LINE_SIZE
        if (line.size > MAX_LINE_SIZE) {
            throw HttpException("ReadLine size ${line.size} exceeds limit ${MAX_LINE_SIZE}.")
        }
        if (line.endWith(LF)) {
            return stripTerminator(line, strictCrlf)
        }

        var sb = StringBuilder()
        sb.append(line)

        do {
            fill() // need more data

            line = bufferedReader.tryReadLine()
            sb.append(line)

            if (sb.size > MAX_LINE_SIZE) {
                throw HttpException("ReadLine size ${sb.size} exceeds limit ${MAX_LINE_SIZE}.")
            }
        } while (!line.endWith(LF)) // read to r'\n'

        return stripTerminator(Str(sb.toString()), strictCrlf)
    }

    // Called only after finding LF, including when CR and LF span reads.
    private func stripTerminator(line: Str, strictCrlf: Bool): Str {
        if (line.size >= 2 && line[line.size - 2] == CR) {
            return Str(line.raw[..line.size - 2])
        }
        if (strictCrlf) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST,
                "Invalid line: bare LF is not allowed as a line terminator.")
        }
        return Str(line.raw[..line.size - 1])
    }

    // read util the buf is full
    func readFull(buf: Array<Byte>): Int64 {
        var readLen = 0
        var len = bufferedReader.read(buf[readLen..buf.size])
        readLen += len
        while (readLen < buf.size) {
            // read from socket
            len = readSocket(socket, buf[readLen..buf.size])
            if (len == 0) {
                throw ConnectionException("Socket is closed.")
            }
            readLen += len
        }
        return readLen
    }

    func fill() {
        bufferedReader.fill()
    }

    public func read(buffer: Array<Byte>): Int64 {
        // need more data
        if (bufferedReader.remainingData == 0) {
            fill()
        }
        return bufferedReader.read(buffer)
    }

    func read(buffer: Array<Byte>, maxLen: Int64): Int64 {
        // need more data
        if (bufferedReader.remainingData == 0) {
            fill()
        }
        let readSize = min(buffer.size, maxLen)
        return bufferedReader.read(buffer[..readSize])
    }

    func write(data: String) {
        write(unsafe { data.rawData() })
    }

    public func write(buffer: Array<Byte>): Unit {
        if (buffer.size > 0) {
            bufferedWriter.send(buffer)
        }
    }

    func enableServerWindows(): Unit {
        let tcp = rawTcp(socket)
        bufferedReader.tcp = tcp
        bufferedWriter.tcp = tcp
    }

    func detachServerWindows(upgrading!: Bool = false): Unit {
        if (bufferedReader.tcp.isNone() && bufferedWriter.tcp.isNone()) {
            return
        }
        bufferedReader.releaseWindow(preserve: upgrading)
        bufferedWriter.releaseWindows()
        bufferedReader.tcp = None
        bufferedWriter.tcp = None
    }

    // Called before the first request too, so silent new peers cannot
    // hold a receive window indefinitely. Never discard a pipelined byte.
    func waitForRequest(): Unit {
        if (bufferedReader.tcp.isNone()) {
            bufferedReader.idle()
            bufferedWriter.releaseWindows()
            return
        }
        if (bufferedReader.remainingData != 0 || bufferedWriter.curWrite != 0) {
            return
        }
        let original = socket.readTimeout
        if (let Some(limit) <- original && limit <= idleBufsReleaseDelay) {
            fill()
            return
        }
        let start: ?MonoTime = if (original.isSome()) { Some(MonoTime.now()) } else { None }
        try {
            socket.readTimeout = idleBufsReleaseDelay
            try {
                fill()
                return
            } catch (e: SocketTimeoutException) {
                if (let Some(limit) <- original) {
                    let left = limit - (MonoTime.now() - start.getOrThrow())
                    if (left <= Duration.Zero) {
                        throw e
                    }
                    socket.readTimeout = left
                } else {
                    socket.readTimeout = None
                }
            }
            bufferedReader.releaseWindow()
            bufferedWriter.releaseWindows()
            bufferedReader.waitForByte()
        } finally {
            if (!socket.isClosed()) {
                socket.readTimeout = original
            }
        }
    }

    // chunk = chunk-size CRLF chunk-data CRLF, RFC 9112 7.1.
    // A chunk that fits into the write buffer is sent with a single socket write.
    func writeChunk(data: Array<Byte>): Unit {
        if (data.isEmpty()) {
            return // a zero chunk-size would end the body
        }
        try {
            bufferedWriter.write(unsafe { data.size.toHexString().rawData() })
            bufferedWriter.write(CR)
            bufferedWriter.write(LF)
            bufferedWriter.write(data)
            bufferedWriter.write(CR)
            bufferedWriter.write(LF)
            bufferedWriter.flush()
        } finally {
            bufferedWriter.curWrite = 0 // drop the bytes left by a failed write
        }
    }

    public func close(): Unit {
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[BufferedConn#close] prepare to close socket")
        }
        socket.close()
    }

    public func isClosed(): Bool {
        return socket.isClosed()
    }

    public override prop remoteAddress: SocketAddress {
        get() {
            socket.remoteAddress
        }
    }

    public override prop localAddress: SocketAddress {
        get() {
            socket.localAddress
        }
    }

    public override mut prop readTimeout: ?Duration {
        get() {
            socket.readTimeout
        }
        set(timeout) {
            socket.readTimeout = timeout
        }
    }

    public override mut prop writeTimeout: ?Duration {
        get() {
            socket.writeTimeout
        }
        set(timeout) {
            socket.writeTimeout = timeout
        }
    }

    public override func toString(): String {
        "BufferedConn(${socket.toString()})"
    }
}
