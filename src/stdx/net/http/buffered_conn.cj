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
import stdx.log.*

// A parked HTTP/1 server keeps only a small first-read window, its
// native receive region (on Linux TCP), and a small response window.
const INITIAL_WINDOW = 256

// Ownership is scoped to the synchronous socket operation. In particular,
// a concurrent timeout may close the socket but must never free memory
// still in use by the runtime. No pointer escapes, even on EOF or error.
@When[os == "Linux"]
private func nativeBuffer(size: Int64): CPointer<Byte> {
    let ptr = LibC.malloc<Byte>(count: size)
    if (ptr.isNull()) {
        throw IllegalMemoryException("Cannot allocate HTTP socket buffer.")
    }
    ptr
}

@When[os != "Linux"]
private func readSocket(socket: StreamingSocket, dst: Array<Byte>): Int64 {
    socket.read(dst)
}

@When[os == "Linux"]
private func readSocket(socket: StreamingSocket, dst: Array<Byte>): Int64 {
    if (let tcp: TcpSocket <- socket) {
        // readFull can supply an entire HTTP/2 frame or WebSocket message.
        let capacity = min(dst.size, 64 * 1024)
        let ptr = nativeBuffer(capacity)
        try {
            unsafe {
                let n = tcp.readRaw(ptr, capacity)
                for (i in 0..n) {
                    dst[i] = ptr.read(i)
                }
                return n
            }
        } finally {
            unsafe { LibC.free(ptr) }
        }
    }
    socket.read(dst)
}

@When[os == "Linux"]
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

@When[os != "Linux"]
private func writeSocket(socket: StreamingSocket, data: Array<Byte>, body!: Array<Byte> = Str.empty.raw): Unit {
    socket.write(data)
    if (!body.isEmpty()) {
        socket.write(body)
    }
}

@When[os == "Linux"]
private func writeSocket(socket: StreamingSocket, data: Array<Byte>, body!: Array<Byte> = Str.empty.raw): Unit {
    if (let tcp: TcpSocket <- socket && !data.isEmpty()) {
        let ptr = nativeBuffer(data.size + body.size)
        try {
            unsafe {
                copyNative(ptr, data)
                if (body.isEmpty()) {
                    tcp.writeRaw(ptr, data.size)
                } else {
                    let second = ptr + data.size
                    copyNative(second, body)
                    tcp.writev(ptr, data.size, second, body.size)
                }
            }
        } finally {
            unsafe { LibC.free(ptr) }
        }
        return
    }
    socket.write(data)
    if (!body.isEmpty()) {
        socket.write(body)
    }
}

/**
 * BufferedReader - Used to represent the conn(e.g. a tcp socket connection) message
 */
class BufferedReader {
    private let initial: Array<Byte>
    var buf: Array<Byte>
    let socket: StreamingSocket

    // starting point for reading data out from this BufferedReader
    var curRead: Int64 = 0
    // starting point for writing data into this BufferedReader
    var curWrite: Int64 = 0

    var _logger: ?Logger = None

    init(socket: StreamingSocket, initialSize: Int64) {
        this.socket = socket
        initial = Array<Byte>(initialSize, repeat: 0)
        buf = initial
    }

    func idle(): Unit {
        if (remainingData == 0) {
            reset()
            if (buf.size > initial.size) {
                buf = initial
            }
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

    // boundary of both reading and writing out from or into this BufferedReader
    prop end: Int64 {
        get() {
            return buf.size
        }
    }

    prop remainingData: Int64 {
        get() {
            return curWrite - curRead
        }
    }

    prop remainingCap: Int64 {
        get() {
            return end - curWrite
        }
    }

    func fill(): Int64 {
        let readBytes = readSocket(socket, getWriteBuffer())
        if (readBytes == 0) {
            if (logger.enabled(LogLevel.TRACE)) {
                httpLogTrace(logger, "[BufferedReader#fill] prepare to close socket")
            }
            socket.close() // make sure the socket is closed
            throw ConnectionException("Socket is closed.")
        }
        curWrite += readBytes
        return readBytes
    }

    private func getWriteBuffer(): Array<Byte> {
        if (curRead > 0 && curRead == curWrite) { // data has been read
            reset()
            if (buf.size < READ_CHUNK_SIZE) {
                buf = Array<Byte>(READ_CHUNK_SIZE, repeat: 0)
            }
        }
        return buf.slice(curWrite, remainingCap)
    }

    func tryReadLine(): Str {
        let beg = curRead
        let limit = curWrite
        var pos = beg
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
        if (remainingData <= 0) { // no data to read
            return 0
        }
        let beg = curRead
        let len = min(buf.size, curWrite - beg)
        this.buf.copyTo(buf, beg, 0, len)
        curRead = beg + len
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

    func idle(): Unit {
        if (curWrite == 0 && !storage.isEmpty()) {
            storage = Str.empty.raw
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
            writeSocket(socket, data)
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
        writeSocket(socket, buf[..curWrite])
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
            writeSocket(socket, buffer)
        }
    }

    func writeResponse(head: Array<Byte>, body: Array<Byte>): Unit {
        writeSocket(socket, head, body: body)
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
