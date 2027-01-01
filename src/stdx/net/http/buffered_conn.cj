/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.io.*
import std.math.leadingZeros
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
                buf.acquireFromPool()
                return buf
            }
        }
        return NativeBuf(capacity)
    }

    func put(buf: NativeBuf): Unit {
        if (!buf.returnToPool()) {
            return
        }
        let start = (Thread.currentThread.id & 63) * width
        for (i in start..start + width) {
            if (slots[i].compareAndSwap(None, Some(buf))) {
                return
            }
        }
        buf.disposePooled()
    }

    func drain(): Unit {
        for (slot in slots) {
            if (let Some(buf) <- slot.swap(None)) {
                buf.disposePooled()
            }
        }
    }
}

let httpWindows = NativeBufPool(READ_CHUNK_SIZE, 4)
let httpBodies = NativeBufPool(BODY_WINDOW, 1)

class NativeBuf {
    // Account only on allocation and eviction, never on a pool hit.
    static let liveBytes = AtomicInt64(0)
    // Exclusive ownership transfers through the pool slots. Only the owner
    // can use the pointer, and only an eviction can free a pooled window.
    private static const LIVE = 0
    private static const POOLED = 1
    private static const FREED = 2
    private let state = AtomicInt64(LIVE)
    private var memory: CPointer<Byte>

    prop ptr: CPointer<Byte> {
        get() {
            if (state.load() != LIVE) {
                throw IllegalMemoryException("Released HTTP socket buffer.")
            }
            memory
        }
    }

    NativeBuf(let size: Int64) {
        memory = LibC.malloc<Byte>(count: size)
        if (memory.isNull()) {
            throw IllegalMemoryException("Cannot allocate HTTP socket buffer.")
        }
        liveBytes.fetchAdd(size)
    }

    func returnToPool(): Bool {
        state.compareAndSwap(LIVE, POOLED)
    }

    func acquireFromPool(): Unit {
        if (!state.compareAndSwap(POOLED, LIVE)) {
            throw IllegalMemoryException("Invalid HTTP socket buffer ownership.")
        }
    }

    func disposePooled(): Unit {
        freeOnce(POOLED)
    }

    func dispose(): Unit {
        freeOnce(LIVE)
    }

    private func freeOnce(owner: Int64): Unit {
        if (state.compareAndSwap(owner, FREED)) {
            let p = memory
            memory = CPointer<Byte>()
            unsafe { LibC.free(p) }
            liveBytes.fetchSub(size)
        }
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
        let src = ptr
        let larger = takeWindow(max(size * 2, required))
        let dst = larger.ptr
        unsafe {
            for (i in 0..used) {
                dst.write(i, src.read(i))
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

    func copyFromNative(offset: Int64, src: NativeBuf, srcOffset: Int64, len: Int64): Unit {
        if (offset < 0 || srcOffset < 0 || len < 0 || len > size - offset || len > src.size - srcOffset) {
            throw IndexOutOfBoundsException()
        }
        let baseDst = ptr
        let baseSrc = src.ptr
        var i = 0
        unsafe {
            let dstPtr = baseDst + offset
            let srcPtr = baseSrc + srcOffset
            while (i <= len - 8) {
                let b0 = srcPtr.read(i)
                let b1 = srcPtr.read(i + 1)
                let b2 = srcPtr.read(i + 2)
                let b3 = srcPtr.read(i + 3)
                let b4 = srcPtr.read(i + 4)
                let b5 = srcPtr.read(i + 5)
                let b6 = srcPtr.read(i + 6)
                let b7 = srcPtr.read(i + 7)
                dstPtr.write(i, b0)
                dstPtr.write(i + 1, b1)
                dstPtr.write(i + 2, b2)
                dstPtr.write(i + 3, b3)
                dstPtr.write(i + 4, b4)
                dstPtr.write(i + 5, b5)
                dstPtr.write(i + 6, b6)
                dstPtr.write(i + 7, b7)
                i += 8
            }
            while (i < len) {
                dstPtr.write(i, srcPtr.read(i))
                i++
            }
        }
    }

    // Only the fresh array becomes part of the String. After publication
    // no reader, pool or refill has a writable reference to it.
    func ownedText(start: Int64, end: Int64, validated: Bool): ?String {
        if (start == end) {
            return ""
        }
        let bytes = Array<Byte>(end - start, repeat: 0)
        copyTo(start, bytes)
        if (!validated && !String.checkUtf8Encoding(bytes)) {
            return None
        }
        unsafe { String.withRawData(bytes) }
    }

    func copyTo(offset: Int64, dst: Array<Byte>): Unit {
        if (offset < 0 || dst.size > size - offset) {
            throw IndexOutOfBoundsException()
        }
        let src = ptr
        unsafe {
            for (i in 0..dst.size) {
                dst[i] = src.read(offset + i)
            }
        }
    }
}

private func takeWindow(size: Int64): NativeBuf {
    if (size < 0) {
        throw IndexOutOfBoundsException()
    }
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

// Zero-copy parsed HTTP/1.1 request head summary produced in a single byte-slice scan.
struct ParsedRequestHead {
    ParsedRequestHead(
        let start: Int64,
        let headEnd: Int64,
        let firstSp: Int64,
        let secondSp: Int64,
        let method: String,
        let version: Protocol,
        let fieldCount: Int64,
        let headerMask: UInt64,
        let ascii: Bool,
        let simpleOrigin: Bool
    ) {}
}

// Single-pass zero-copy HTTP/1.1 request-line and header scanner over a byte slice.
// Validates RFC 9112 strict CRLF, token names, field values, max header size, and max count,
// while tracking 64-bit headerMask and per-field known slot IDs in one pass.
@OverflowWrapping
func parseRequestHeadBytes(buf: Array<Byte>, startOffset: Int64, endOffset: Int64,
    maxHeaderSize: Int64, spans: Array<FieldSpan>): ?ParsedRequestHead {
    let lut = HTTP_CHAR_LUT
    var start = startOffset
    if (start + 2 <= endOffset && buf[start] == CR && buf[start + 1] == LF) {
        start += 2
    }
    let lineLimit = min(endOffset, start + MAX_LINE_SIZE)
    if (start >= lineLimit) {
        return None
    }
    // Fast-path common HTTP/1.1 methods with direct byte checks.
    var first = start
    var methodLit = ""
    let rem = lineLimit - start
    if (rem >= 4) {
        let b0 = buf[start]
        let b1 = buf[start + 1]
        let b2 = buf[start + 2]
        let b3 = buf[start + 3]
        if (b0 == b'G' && b1 == b'E' && b2 == b'T' && b3 == WS) {
            first = start + 3
            methodLit = "GET"
        } else if (b0 == b'P' && b1 == b'O' && b2 == b'S' && b3 == b'T' && rem >= 5 && buf[start + 4] == WS) {
            first = start + 4
            methodLit = "POST"
        } else if (b0 == b'P' && b1 == b'U' && b2 == b'T' && b3 == WS) {
            first = start + 3
            methodLit = "PUT"
        } else if (b0 == b'H' && b1 == b'E' && b2 == b'A' && b3 == b'D' && rem >= 5 && buf[start + 4] == WS) {
            first = start + 4
            methodLit = "HEAD"
        } else if (b0 == b'D' && b1 == b'E' && b2 == b'L' && b3 == b'E' && rem >= 7 &&
            buf[start + 4] == b'T' && buf[start + 5] == b'E' && buf[start + 6] == WS) {
            first = start + 6
            methodLit = "DELETE"
        } else if (b0 == b'P' && b1 == b'A' && b2 == b'T' && b3 == b'C' && rem >= 6 &&
            buf[start + 4] == b'H' && buf[start + 5] == WS) {
            first = start + 5
            methodLit = "PATCH"
        } else if (b0 == b'O' && b1 == b'P' && b2 == b'T' && b3 == b'I' && rem >= 8 &&
            buf[start + 4] == b'O' && buf[start + 5] == b'N' && buf[start + 6] == b'S' && buf[start + 7] == WS) {
            first = start + 7
            methodLit = "OPTIONS"
        }
    }
    if (first == start) {
        while (first < lineLimit && (lut[Int64(buf[first])] & CHAR_TOKEN) != 0) {
            first++
        }
        if (first == start || first - start > MAX_METHOD_SIZE || first >= lineLimit || buf[first] != WS) {
            return None
        }
    }
    var second = first + 1
    var ascii = true
    var simpleOrigin = (!methodLit.isEmpty() && second < lineLimit && buf[second] == b'/')
    if (second < lineLimit && buf[second] == b'/') {
        var prev: Byte = b'/'
        second++
        while (second < lineLimit) {
            let b = buf[second]
            let flags = lut[Int64(b)]
            if ((flags & CHAR_TARGET_ASCII) != 0) {
                if (simpleOrigin && (flags & CHAR_SIMPLE_PATH) == 0) {
                    if ((b != b'/' && b != b'.') || prev == b'/') {
                        simpleOrigin = false
                    }
                }
                prev = b
                second++
                continue
            }
            if (b == WS) {
                break
            }
            if (b >= 0x80) {
                ascii = false
                simpleOrigin = false
                prev = b
                second++
                continue
            }
            return None
        }
    } else {
        simpleOrigin = false
        while (second < lineLimit) {
            let b = buf[second]
            let flags = lut[Int64(b)]
            if ((flags & CHAR_TARGET_ASCII) != 0) {
                second++
                continue
            }
            if (b == WS) {
                break
            }
            if (b >= 0x80) {
                ascii = false
                second++
                continue
            }
            return None
        }
    }
    if (second == first + 1 || second + 11 > lineLimit ||
        buf[second + 1] != b'H' || buf[second + 2] != b'T' || buf[second + 3] != b'T' ||
        buf[second + 4] != b'P' || buf[second + 5] != b'/' || buf[second + 6] != b'1' ||
        buf[second + 7] != b'.' || buf[second + 9] != CR || buf[second + 10] != LF) {
        return None
    }
    let version = match (buf[second + 8]) {
        case b'1' => http11
        case b'0' => http10
        case _ => return None
    }
    var pos = second + 11
    var total = 0
    var count = 0
    var mask: UInt64 = 0u64
    while (true) {
        let fLimit = min(endOffset, pos + MAX_LINE_SIZE)
        if (pos + 2 > fLimit) {
            return None
        }
        if (buf[pos] == CR && buf[pos + 1] == LF) {
            pos += 2
            break
        }
        var colon = pos
        while (colon < fLimit && (lut[Int64(buf[colon])] & CHAR_TOKEN) != 0) {
            colon++
        }
        if (colon == pos || colon >= fLimit || buf[colon] != SYMBOL_COLON) {
            return None
        }
        let (id, maskBit) = identifyHeaderSlice(buf, pos, colon - pos)
        var beg = colon + 1
        while (beg < fLimit && (lut[Int64(buf[beg])] & CHAR_OWS) != 0) {
            beg++
        }
        var end = beg
        while (end < fLimit) {
            let flags = lut[Int64(buf[end])]
            if ((flags & CHAR_ASCII_VALUE) != 0) {
                end++
                continue
            }
            if ((flags & CHAR_FIELD_VALUE) != 0) {
                ascii = false
                end++
                continue
            }
            break
        }
        if (end + 2 > fLimit || buf[end] != CR || buf[end + 1] != LF) {
            return None
        }
        var last = end
        while (last > beg && (lut[Int64(buf[last - 1])] & CHAR_OWS) != 0) {
            last--
        }
        total += (colon - pos) + 1 + (last - beg)
        if (count == spans.size || (maxHeaderSize != 0 && total >= maxHeaderSize)) {
            return None
        }
        if (id == HDR_HOST && (mask & HDR_MASK_HOST) != 0u64) {
            mask |= HDR_MASK_DUPLICATE_HOST
        }
        mask |= maskBit
        spans[count] = FieldSpan.of(start, colon, beg, last, end, id) ?? return None
        count++
        pos = end + 2
    }
    return Some(ParsedRequestHead(start, pos, first, second, methodLit, version, count, mask, ascii, simpleOrigin))
}

class BufferedReader {
    let socket: StreamingSocket
    private var buf: Array<Byte>
    private var window: ?NativeBuf = None
    private var spans: ?Array<FieldSpan> = None
    var tcp: ?TcpSocket = None
    var curRead: Int64 = 0
    var curWrite: Int64 = 0
    var lastHeaderMask: UInt64 = 0u64
    var lastSimpleOrigin: Bool = false
    var lastMethod: String = ""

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
                probedOffset = -1
                curRead = 0
            } else {
                buf = Str.empty.raw
                reset()
            }
            window = None
            spans = None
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
            let w = window ?? takeWindow(READ_CHUNK_SIZE)
            window = w
            curWrite = receive(sock, w, READ_CHUNK_SIZE)
        } else {
            if (buf.size < READ_CHUNK_SIZE) {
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
    @OverflowWrapping
    private func scanRequestLine(p: CPointer<Byte>, start: Int64): ?(Int64, Int64, String, Protocol, Bool, Bool) {
        let lut = HTTP_CHAR_LUT
        let limit = min(curWrite, start + MAX_LINE_SIZE)
        if (start >= limit) {
            return None
        }
        var first = start
        var methodLit = ""
        var ascii = true
        unsafe {
            let rem = limit - start
            if (rem >= 4) {
                let b0 = p.read(start)
                let b1 = p.read(start + 1)
                let b2 = p.read(start + 2)
                let b3 = p.read(start + 3)
                if (b0 == b'G' && b1 == b'E' && b2 == b'T' && b3 == WS) {
                    first = start + 3
                    methodLit = "GET"
                } else if (b0 == b'P' && b1 == b'O' && b2 == b'S' && b3 == b'T' && rem >= 5 && p.read(start + 4) == WS) {
                    first = start + 4
                    methodLit = "POST"
                } else if (b0 == b'P' && b1 == b'U' && b2 == b'T' && b3 == WS) {
                    first = start + 3
                    methodLit = "PUT"
                } else if (b0 == b'H' && b1 == b'E' && b2 == b'A' && b3 == b'D' && rem >= 5 && p.read(start + 4) == WS) {
                    first = start + 4
                    methodLit = "HEAD"
                } else if (b0 == b'D' && b1 == b'E' && b2 == b'L' && b3 == b'E' && rem >= 7 &&
                    p.read(start + 4) == b'T' && p.read(start + 5) == b'E' && p.read(start + 6) == WS) {
                    first = start + 6
                    methodLit = "DELETE"
                } else if (b0 == b'P' && b1 == b'A' && b2 == b'T' && b3 == b'C' && rem >= 6 &&
                    p.read(start + 4) == b'H' && p.read(start + 5) == WS) {
                    first = start + 5
                    methodLit = "PATCH"
                } else if (b0 == b'O' && b1 == b'P' && b2 == b'T' && b3 == b'I' && rem >= 8 &&
                    p.read(start + 4) == b'O' && p.read(start + 5) == b'N' && p.read(start + 6) == b'S' &&
                    p.read(start + 7) == WS) {
                    first = start + 7
                    methodLit = "OPTIONS"
                }
            }
            if (first == start) {
                while (first < limit && (lut[Int64(p.read(first))] & CHAR_TOKEN) != 0) {
                    first++
                }
                if (first == start || first - start > MAX_METHOD_SIZE || first >= limit || p.read(first) != WS) {
                    return None
                }
            }
            var second = first + 1
            var simpleOrigin = (!methodLit.isEmpty() && second < limit && p.read(second) == b'/')
            if (second < limit && p.read(second) == b'/') {
                var prev: Byte = b'/'
                second++
                while (second < limit) {
                    let b = p.read(second)
                    let flags = lut[Int64(b)]
                    if ((flags & CHAR_TARGET_ASCII) != 0) {
                        if (simpleOrigin && (flags & CHAR_SIMPLE_PATH) == 0) {
                            if ((b != b'/' && b != b'.') || prev == b'/') {
                                simpleOrigin = false
                            }
                        }
                        prev = b
                        second++
                        continue
                    }
                    if (b == WS) {
                        break
                    }
                    if (b >= 0x80) {
                        ascii = false
                        simpleOrigin = false
                        prev = b
                        second++
                        continue
                    }
                    return None
                }
            } else {
                simpleOrigin = false
                while (second < limit) {
                    let b = p.read(second)
                    let flags = lut[Int64(b)]
                    if ((flags & CHAR_TARGET_ASCII) != 0) {
                        second++
                        continue
                    }
                    if (b == WS) {
                        break
                    }
                    if (b >= 0x80) {
                        ascii = false
                        second++
                        continue
                    }
                    return None
                }
            }
            // SP, eight version bytes ("HTTP/1.x") and CRLF must all be in this window.
            if (second == first + 1 || second + 11 > limit ||
                p.read(second + 1) != b'H' || p.read(second + 2) != b'T' || p.read(second + 3) != b'T' ||
                p.read(second + 4) != b'P' || p.read(second + 5) != b'/' || p.read(second + 6) != b'1' ||
                p.read(second + 7) != b'.' || p.read(second + 9) != CR || p.read(second + 10) != LF) {
                return None
            }
            let version = match (p.read(second + 8)) {
                case b'1' => http11
                case b'0' => http10
                case _ => return None
            }
            return (first, second, methodLit, version, ascii, simpleOrigin)
        }
    }

    func tryRequestLine(): ?(String, String, String, Protocol) {
        let w = window ?? return None
        let start = curRead
        let (first, second, methodLit, version, ascii, _) = scanRequestLine(w.ptr, start) ?? return None
        let text = w.ownedText(start, second + 9, ascii) ?? return None
        curRead = second + 11
        let method = if (!methodLit.isEmpty()) { methodLit } else { text[..first - start] }
        return (text, method, text[first + 1 - start..second - start], version)
    }

    // Return colon, trimmed value bounds, CR offset, ascii flag, known header id, and 64-bit mask bit.
    // An empty line has all offsets equal to start. No continuation line is a token.
    @OverflowWrapping
    private func scanField(p: CPointer<Byte>, start: Int64): ?(Int64, Int64, Int64, Int64, Bool, Int64, UInt64) {
        let lut = HTTP_CHAR_LUT
        let limit = min(curWrite, start + MAX_LINE_SIZE)
        if (start + 2 > limit) {
            return None
        }
        unsafe {
            if (p.read(start) == CR && p.read(start + 1) == LF) {
                return (start, start, start, start, true, HDR_CUSTOM, 0u64)
            }
            var colon = start
            while (colon < limit && (lut[Int64(p.read(colon))] & CHAR_TOKEN) != 0) {
                colon++
            }
            if (colon == start || colon >= limit || p.read(colon) != SYMBOL_COLON) {
                return None
            }
            let (id, maskBit) = identifyHeaderRaw(p, start, colon - start)
            var beg = colon + 1
            while (beg < limit && (lut[Int64(p.read(beg))] & CHAR_OWS) != 0) {
                beg++
            }
            var end = beg
            var ascii = true
            while (end < limit) {
                let flags = lut[Int64(p.read(end))]
                if ((flags & CHAR_ASCII_VALUE) != 0) {
                    end++
                    continue
                }
                if ((flags & CHAR_FIELD_VALUE) != 0) {
                    ascii = false
                    end++
                    continue
                }
                break
            }
            if (end + 2 > limit || p.read(end) != CR || p.read(end + 1) != LF) {
                return None
            }
            var last = end
            while (last > beg && (lut[Int64(p.read(last - 1))] & CHAR_OWS) != 0) {
                last--
            }
            return (colon, beg, last, end, ascii, id, maskBit)
        }
    }

    func tryHeaderField(debug: Bool): ?(Str, Int64, String, String) {
        let w = window ?? return None
        let start = curRead
        let p = w.ptr
        let (colon, beg, last, end, ascii, id, _) = scanField(p, start) ?? return None
        if (end == start) {
            curRead += 2
            return (Str.empty, HDR_CUSTOM, "", "")
        }
        unsafe {
            // DEBUG needs the exact input (including whitespace and case).
            // Slice the owned diagnostic text instead of copying twice.
            let offset = if (debug) { start } else { beg }
            let text = w.ownedText(offset, if (debug) { end } else { last }, ascii) ?? return None
            let value = if (debug) { text[beg - start..last - start] } else { text }
            let name = if (id >= 0) {
                Str(headerNames[id])
            } else {
                let lower = ASCII_LOWER_LUT
                let nameLen = colon - start
                let key = Array<Byte>(nameLen, repeat: 0)
                for (i in 0..nameLen) {
                    key[i] = lower[Int64(p.read(start + i))]
                }
                Str(key)
            }
            curRead = end + 2
            return (name, id, value, text)
        }
    }

    // Fast zero-alloc scan checking whether at least one complete HTTP/1.1
    // request head (terminated by CRLFCRLF) is already buffered in memory.
    // Used to coalesce pipelined responses safely without risking deadlock on
    // partial second requests.
    func hasCompleteBufferedHead(): Bool {
        if (curRead != probedOffset) {
            completeHead = scanBufferedHead()
            probedOffset = curRead
        }
        return completeHead
    }

    private var probedOffset = -1
    private var completeHead = false

    private func scanBufferedHead(): Bool {
        let rem = remainingData
        if (rem < 16) {
            return false
        }
        var start = curRead
        let limit = curWrite
        if (let Some(w) <- window) {
            let p = w.ptr
            unsafe {
                if (start + 2 <= limit && p.read(start) == CR && p.read(start + 1) == LF) {
                    start += 2
                }
                var i = start
                let end = limit - 3
                while (i < end) {
                    if (p.read(i) == CR && p.read(i + 1) == LF && p.read(i + 2) == CR && p.read(i + 3) == LF) {
                        return true
                    }
                    i++
                }
            }
            return false
        }
        if (start + 2 <= limit && buf[start] == CR && buf[start + 1] == LF) {
            start += 2
        }
        var i = start
        let end = limit - 3
        while (i < end) {
            if (buf[i] == CR && buf[i + 1] == LF && buf[i + 2] == CR && buf[i + 3] == LF) {
                return true
            }
            i++
        }
        return false
    }

    // Probe the whole head before publishing any slices, logging or moving
    // curRead. A retained slice keeps at most one read window of owned text.
    func tryRequestHead(maxSize: Int64): ?(String, Int64, Int64, Protocol, Array<FieldSpan>) {
        if (let Some(w) <- window) {
            let p = w.ptr
            var start = curRead
            // The line reader tolerates exactly one leading empty line.
            if (start + 2 <= curWrite && unsafe { p.read(start) == CR && p.read(start + 1) == LF }) {
                start += 2
            }
            let (first, second, methodLit, version, lineAscii, simpleOrigin) = scanRequestLine(p, start) ?? return None
            let fields = spans ?? Array<FieldSpan>(DEFAULT_MAX_HEADER_COUNT, repeat: FieldSpan(0, 0, 0, 0, Int8(HDR_CUSTOM)))
            spans = fields
            var ascii = lineAscii
            var pos = second + 11
            var total = 0
            var count = 0
            var mask: UInt64 = 0u64
            while (true) {
                let (colon, beg, last, end, fieldAscii, id, maskBit) = scanField(p, pos) ?? return None
                if (end == pos) {
                    pos += 2
                    break
                }
                total += colon - pos + 1 + (last - beg)
                if (count == fields.size || (maxSize != 0 && total >= maxSize)) {
                    return None
                }
                if (id == HDR_HOST && (mask & HDR_MASK_HOST) != 0u64) {
                    mask |= HDR_MASK_DUPLICATE_HOST
                }
                mask |= maskBit
                fields[count] = FieldSpan.of(start, colon, beg, last, end, id) ?? return None
                count++
                ascii = ascii && fieldAscii
                pos = end + 2
            }
            if (!ascii) {
                // ASCII delimiters force a code point boundary at every slice.
                let utf8 = Utf8Validator()
                for (i in start..pos) {
                    if (!utf8.feed(unsafe { p.read(i) })) {
                        return None
                    }
                }
                if (!utf8.isComplete()) {
                    return None
                }
            }
            // Already validated in place, so ownedText can skip its UTF-8 pass.
            let text = w.ownedText(start, pos, true) ?? return None
            curRead = pos
            lastHeaderMask = mask
            lastSimpleOrigin = simpleOrigin
            lastMethod = methodLit
            return (text, first - start, second - start, version, fields[..count])
        }
        // Non-TCP / managed-array fast path (TLS, custom StreamingSocket, woken idle conn).
        if (remainingData == 0) {
            return None
        }
        let fields = spans ?? Array<FieldSpan>(DEFAULT_MAX_HEADER_COUNT, repeat: FieldSpan(0, 0, 0, 0, Int8(HDR_CUSTOM)))
        spans = fields
        let parsed = parseRequestHeadBytes(buf, curRead, curWrite, maxSize, fields) ?? return None
        if (!parsed.ascii) {
            let utf8 = Utf8Validator()
            for (i in parsed.start..parsed.headEnd) {
                if (!utf8.feed(buf[i])) {
                    return None
                }
            }
            if (!utf8.isComplete()) {
                return None
            }
        }
        let len = parsed.headEnd - parsed.start
        let owned = Array<Byte>(len, repeat: 0)
        buf.copyTo(owned, parsed.start, 0, len)
        let text = unsafe { String.withRawData(owned) }
        curRead = parsed.headEnd
        lastHeaderMask = parsed.headerMask
        lastSimpleOrigin = parsed.simpleOrigin
        lastMethod = parsed.method
        return (text, parsed.firstSp - parsed.start, parsed.secondSp - parsed.start, parsed.version,
            fields[..parsed.fieldCount])
    }

    // Commit only a complete, plain HEXDIG line. Up to 15 digits always fit
    // Int64. Extensions, split reads and longer sizes use the full parser.
    func tryChunkSize(): ?Int64 {
        let start = curRead
        let end = min(curWrite - 1, start + 16)
        let ptr = if (let Some(w) <- window) { w.ptr } else { CPointer<Byte>() }
        var size = 0
        for (i in start..end) {
            let b = if (ptr.isNull()) { buf[i] } else { unsafe { ptr.read(i) } }
            if (b == CR && i > start) {
                let next = if (ptr.isNull()) { buf[i + 1] } else { unsafe { ptr.read(i + 1) } }
                if (next == LF) {
                    curRead = i + 2
                    return size
                }
                return None
            }
            let digit = Int64.fromHexByte(b) ?? return None
            size = (size << 4) | digit
        }
        return None
    }

    func tryReadLine(): Str {
        let beg = curRead
        let limit = curWrite
        var pos = beg
        if (let Some(w) <- window) {
            // Str requires a managed array. Materialize only the current
            // line, never a second copy of the entire receive window.
            let p = w.ptr
            unsafe {
                while (pos < limit) {
                    pos++
                    if (p.read(pos - 1) == LF) {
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
        probedOffset = -1
        curRead = 0
        curWrite = 0
    }
}

// Positive chunk sizes need at most 16 digits and a CRLF. The caller owns
// the destination and reserves all 18 bytes before starting the prefix.
func putChunkPrefix(bytes: Array<Byte>, offset: Int64, size: Int64): Int64 {
    var shift = (63 - leadingZeros(size)) & !3
    var pos = offset
    while (shift >= 0) {
        bytes[pos] = INT64_TO_HEX[(size >> shift) & MASK_I64]
        pos++
        shift -= 4
    }
    bytes[pos] = CR
    bytes[pos + 1] = LF
    return pos + 2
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
    private var stageWindow: ?NativeBuf = None
    private var stageArr: Array<Byte> = Str.empty.raw
    var stagedLen: Int64 = 0

    prop hasStaged: Bool {
        get() { stagedLen > 0 }
    }

    func releaseWindows(): Unit {
        if (let Some(w) <- window) {
            window = None
            w.release()
        }
        if (let Some(w) <- bodyWindow) {
            bodyWindow = None
            w.release()
        }
        if (let Some(w) <- stageWindow) {
            stageWindow = None
            w.release()
        }
        stageArr = Str.empty.raw
        stagedLen = 0
        if (curWrite == 0) {
            storage = Str.empty.raw
        }
    }

    func headerWindow(): NativeBuf {
        let w = window ?? takeWindow(WRITE_CHUNK_SIZE)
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

    private func pipelineWindow(): NativeBuf {
        let w = stageWindow ?? takeWindow(BODY_WINDOW)
        stageWindow = w
        return w
    }

    private func ensureStageArr(required: Int64): Array<Byte> {
        if (stageArr.size >= required) {
            return stageArr
        }
        let cap = min(BODY_WINDOW, max(4096i64, max(stageArr.size * 2, required)))
        let grown = Array<Byte>(cap, repeat: 0)
        if (stagedLen > 0) {
            stageArr.copyTo(grown, 0, 0, stagedLen)
        }
        stageArr = grown
        return grown
    }

    func flushStaged(): Unit {
        let n = stagedLen
        if (n == 0) {
            return
        }
        stagedLen = 0
        if (let Some(sock) <- tcp) {
            if (let Some(w) <- stageWindow) {
                sendNative(sock, w, n)
            }
        } else {
            send(stageArr[..n])
        }
    }

    func sendResponse(head: NativeBuf, len: Int64, body: Array<Byte>, deferFlush!: Bool = false): Unit {
        let sock = tcp.getOrThrow()
        let total = len + body.size
        if (deferFlush && total <= BODY_WINDOW) {
            if (stagedLen + total > BODY_WINDOW) {
                flushStaged()
            }
            let sw = pipelineWindow()
            sw.copyFromNative(stagedLen, head, 0, len)
            if (!body.isEmpty()) {
                sw.copyFrom(stagedLen + len, body)
            }
            stagedLen += total
            return
        }
        if (stagedLen > 0) {
            if (stagedLen + total <= BODY_WINDOW) {
                let sw = pipelineWindow()
                sw.copyFromNative(stagedLen, head, 0, len)
                if (!body.isEmpty()) {
                    sw.copyFrom(stagedLen + len, body)
                }
                stagedLen += total
                flushStaged()
                return
            }
            flushStaged()
        }
        if (body.size <= head.size - len) {
            if (!body.isEmpty()) {
                head.copyFrom(len, body)
            }
            sendNative(sock, head, total)
        } else if (total <= BODY_WINDOW) {
            // Coalesce medium responses (up to 16 KiB) into the connection's
            // reusable body window for a single contiguous writeRaw syscall.
            let joined = largeWindow(total)
            joined.copyFromNative(0, head, 0, len)
            joined.copyFrom(len, body)
            sendNative(sock, joined, total)
        } else {
            // HttpRawBody is movable. Stage it once in a separate reusable
            // region so neither iovec needs a GC pin during a blocked send.
            let second = largeWindow(body.size)
            second.copyFrom(0, body)
            sendNative(sock, head, len, second: second, count: body.size)
        }
    }

    // Coalesced response writeout for non-TCP transports (TLS / custom sockets).
    func sendResponseBytes(headData: Array<Byte>, len: Int64, body: Array<Byte>, deferFlush!: Bool = false): Unit {
        let total = len + body.size
        if (deferFlush && total <= BODY_WINDOW) {
            if (stagedLen + total > BODY_WINDOW) {
                flushStaged()
            }
            let dst = ensureStageArr(stagedLen + total)
            headData.copyTo(dst, 0, stagedLen, len)
            if (!body.isEmpty()) {
                body.copyTo(dst, 0, stagedLen + len, body.size)
            }
            stagedLen += total
            return
        }
        if (stagedLen > 0) {
            if (stagedLen + total <= BODY_WINDOW) {
                let dst = ensureStageArr(stagedLen + total)
                headData.copyTo(dst, 0, stagedLen, len)
                if (!body.isEmpty()) {
                    body.copyTo(dst, 0, stagedLen + len, body.size)
                }
                stagedLen += total
                flushStaged()
                return
            }
            flushStaged()
        }
        if (body.isEmpty()) {
            send(headData[..len])
        } else if (total <= headData.size) {
            body.copyTo(headData, 0, len, body.size)
            send(headData[..total])
        } else if (total <= BODY_WINDOW) {
            let dst = ensureStageArr(total)
            headData.copyTo(dst, 0, 0, len)
            body.copyTo(dst, 0, len, body.size)
            send(dst[..total])
        } else {
            send(headData[..len])
            send(body)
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

    // Write a positive chunk size directly into the connection's scratch space.
    func writeChunkPrefix(size: Int64): Unit {
        if (WRITE_CHUNK_SIZE - curWrite < 18) {
            flush()
        }
        curWrite = putChunkPrefix(buf, curWrite, size)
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

    func flushPendingResponses(): Unit {
        bufferedWriter.flushStaged()
    }

    func fill() {
        bufferedWriter.flushStaged()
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
        bufferedWriter.flushStaged()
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
        bufferedWriter.flushStaged()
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
        if (bufferedReader.remainingData != 0) {
            return
        }
        bufferedWriter.flushStaged()
        if (bufferedReader.tcp.isNone()) {
            bufferedWriter.releaseWindows()
            fill()
            return
        }
        if (bufferedWriter.curWrite != 0) {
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
        bufferedWriter.flushStaged()
        if (data.isEmpty()) {
            return // a zero chunk-size would end the body
        }
        try {
            bufferedWriter.writeChunkPrefix(data.size)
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
