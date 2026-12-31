/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

// RFC 9110 sections 5.5, 5.6.2 and RFC 3986 host/path character classes in a single 256-byte LUT.
const CHAR_FIELD_VALUE: UInt8 = 1u8
const CHAR_TOKEN: UInt8 = 2u8
const CHAR_OWS: UInt8 = 4u8
const CHAR_HOST: UInt8 = 8u8
const CHAR_TARGET_ASCII: UInt8 = 16u8
const CHAR_SIMPLE_PATH: UInt8 = 32u8
const CHAR_ASCII_VALUE: UInt8 = 64u8
const CHAR_ASCII_UPPER: UInt8 = 128u8

// 64-bit header presence mask bits tracked in a single pass during HTTP/1.1 head parsing.
const HDR_MASK_HOST: UInt64 = 1u64 << 0
const HDR_MASK_CONNECTION: UInt64 = 1u64 << 1
const HDR_MASK_CONTENT_LENGTH: UInt64 = 1u64 << 2
const HDR_MASK_TRANSFER_ENCODING: UInt64 = 1u64 << 3
const HDR_MASK_CONTENT_TYPE: UInt64 = 1u64 << 4
const HDR_MASK_ACCEPT: UInt64 = 1u64 << 5
const HDR_MASK_DATE: UInt64 = 1u64 << 6
const HDR_MASK_USER_AGENT: UInt64 = 1u64 << 7
const HDR_MASK_EXPECT: UInt64 = 1u64 << 8
const HDR_MASK_TRAILER: UInt64 = 1u64 << 9
const HDR_MASK_UPGRADE: UInt64 = 1u64 << 10
const HDR_MASK_KEEP_ALIVE: UInt64 = 1u64 << 11
const HDR_MASK_COOKIE: UInt64 = 1u64 << 12
const HDR_MASK_AUTHORIZATION: UInt64 = 1u64 << 13
const HDR_MASK_PROXY_CONNECTION: UInt64 = 1u64 << 14
const HDR_MASK_TE: UInt64 = 1u64 << 15
const HDR_MASK_ACCEPT_ENCODING: UInt64 = 1u64 << 16
const HDR_MASK_IF_NONE_MATCH: UInt64 = 1u64 << 17
const HDR_MASK_IF_MODIFIED_SINCE: UInt64 = 1u64 << 18
const HDR_MASK_RANGE: UInt64 = 1u64 << 19
const HDR_MASK_IF_RANGE: UInt64 = 1u64 << 20
const HDR_MASK_DUPLICATE_HOST: UInt64 = 1u64 << 62
const HDR_MASK_CUSTOM: UInt64 = 1u64 << 63

let HTTP_CHAR_LUT: Array<UInt8> = Array<UInt8>(256, {i =>
    let b = Byte(i)
    var flags: UInt8 = 0u8
    if ((b >= 0x20 && b != 0x7f) || b == b'\t') {
        flags |= CHAR_FIELD_VALUE
        if (b < 0x80) {
            flags |= CHAR_ASCII_VALUE
        }
    }
    if (b == b' ' || b == b'\t') {
        flags |= CHAR_OWS
    }
    if (b >= 0x21 && b <= 0x7e) {
        flags |= CHAR_TARGET_ASCII
    }
    if (b >= b'A' && b <= b'Z') {
        flags |= CHAR_ASCII_UPPER
    }
    if (b.isAsciiNumberOrLetter()) {
        flags |= CHAR_TOKEN | CHAR_HOST | CHAR_SIMPLE_PATH
    } else {
        match (b) {
            case b'!' | b'$' | b'&' | b'\'' | b'*' | b'+' | b'-' | b'.' | b'_' | b'~' =>
                flags |= CHAR_TOKEN | CHAR_HOST
            case b'#' | b'^' | b'`' | b'|' =>
                flags |= CHAR_TOKEN
            case b'%' =>
                flags |= CHAR_TOKEN | CHAR_HOST
            case b'(' | b')' | b',' | b';' | b'=' | b':' | b'[' | b']' =>
                flags |= CHAR_HOST
            case _ => ()
        }
        if (b == b'-' || b == b'_' || b == b'~') {
            flags |= CHAR_SIMPLE_PATH
        }
    }
    flags
})

let ASCII_LOWER_LUT: Array<UInt8> = Array<UInt8>(256, {i =>
    let b = Byte(i)
    if (b >= b'A' && b <= b'Z') { b + (b'a' - b'A') } else { b }
})

func isHttpTokenByte(b: Byte): Bool {
    (HTTP_CHAR_LUT[Int64(b)] & CHAR_TOKEN) != 0
}

func isValidHostByte(b: Byte): Bool {
    (HTTP_CHAR_LUT[Int64(b)] & CHAR_HOST) != 0
}

// Fast ASCII case-insensitive byte comparison against a lowercase target byte array.
@OverflowWrapping
func eqAsciiLowerSlice(buf: Array<Byte>, start: Int64, target: Array<Byte>): Bool {
    let lower = ASCII_LOWER_LUT
    let n = target.size
    var i = 0
    while (i < n) {
        if (lower[Int64(buf[start + i])] != target[i]) {
            return false
        }
        i++
    }
    return true
}

@OverflowWrapping
unsafe func eqAsciiLowerRaw(ptr: CPointer<Byte>, start: Int64, target: Array<Byte>): Bool {
    let lower = ASCII_LOWER_LUT
    let n = target.size
    var i = 0
    while (i < n) {
        if (lower[Int64(ptr.read(start + i))] != target[i]) {
            return false
        }
        i++
    }
    return true
}

private let HDR_BYTES_ACCEPT_ENCODING = "accept-encoding".toArray()
private let HDR_BYTES_IF_NONE_MATCH = "if-none-match".toArray()
private let HDR_BYTES_IF_MODIFIED_SINCE = "if-modified-since".toArray()
private let HDR_BYTES_RANGE = "range".toArray()
private let HDR_BYTES_IF_RANGE = "if-range".toArray()

// Identify known slot ID (0..15 or HDR_CUSTOM) and 64-bit headerMask bit in a single pass.
@OverflowWrapping
func identifyHeaderSlice(buf: Array<Byte>, start: Int64, size: Int64): (Int64, UInt64) {
    if (size < 2 || size > 17) {
        return (HDR_CUSTOM, HDR_MASK_CUSTOM)
    }
    let first = ASCII_LOWER_LUT[Int64(buf[start])]
    let id = headerCandidate(size, first)
    if (id >= 0) {
        let target = unsafe { headerNames[id].rawData() }
        if (eqAsciiLowerSlice(buf, start, target)) {
            return (id, 1u64 << UInt64(id))
        }
    }
    // Check additional common request headers tracked in headerMask bits 16..20.
    match (size) {
        case 5 where first == b'r' =>
            if (eqAsciiLowerSlice(buf, start, HDR_BYTES_RANGE)) { return (HDR_CUSTOM, HDR_MASK_RANGE | HDR_MASK_CUSTOM) }
        case 8 where first == b'i' =>
            if (eqAsciiLowerSlice(buf, start, HDR_BYTES_IF_RANGE)) { return (HDR_CUSTOM, HDR_MASK_IF_RANGE | HDR_MASK_CUSTOM) }
        case 13 where first == b'i' =>
            if (eqAsciiLowerSlice(buf, start, HDR_BYTES_IF_NONE_MATCH)) { return (HDR_CUSTOM, HDR_MASK_IF_NONE_MATCH | HDR_MASK_CUSTOM) }
        case 15 where first == b'a' =>
            if (eqAsciiLowerSlice(buf, start, HDR_BYTES_ACCEPT_ENCODING)) { return (HDR_CUSTOM, HDR_MASK_ACCEPT_ENCODING | HDR_MASK_CUSTOM) }
        case 17 where first == b'i' =>
            if (eqAsciiLowerSlice(buf, start, HDR_BYTES_IF_MODIFIED_SINCE)) { return (HDR_CUSTOM, HDR_MASK_IF_MODIFIED_SINCE | HDR_MASK_CUSTOM) }
        case _ => ()
    }
    return (HDR_CUSTOM, HDR_MASK_CUSTOM)
}

@OverflowWrapping
unsafe func identifyHeaderRaw(ptr: CPointer<Byte>, start: Int64, size: Int64): (Int64, UInt64) {
    if (size < 2 || size > 17) {
        return (HDR_CUSTOM, HDR_MASK_CUSTOM)
    }
    let first = ASCII_LOWER_LUT[Int64(ptr.read(start))]
    let id = headerCandidate(size, first)
    if (id >= 0) {
        let target = headerNames[id].rawData()
        if (eqAsciiLowerRaw(ptr, start, target)) {
            return (id, 1u64 << UInt64(id))
        }
    }
    match (size) {
        case 5 where first == b'r' =>
            if (eqAsciiLowerRaw(ptr, start, HDR_BYTES_RANGE)) { return (HDR_CUSTOM, HDR_MASK_RANGE | HDR_MASK_CUSTOM) }
        case 8 where first == b'i' =>
            if (eqAsciiLowerRaw(ptr, start, HDR_BYTES_IF_RANGE)) { return (HDR_CUSTOM, HDR_MASK_IF_RANGE | HDR_MASK_CUSTOM) }
        case 13 where first == b'i' =>
            if (eqAsciiLowerRaw(ptr, start, HDR_BYTES_IF_NONE_MATCH)) { return (HDR_CUSTOM, HDR_MASK_IF_NONE_MATCH | HDR_MASK_CUSTOM) }
        case 15 where first == b'a' =>
            if (eqAsciiLowerRaw(ptr, start, HDR_BYTES_ACCEPT_ENCODING)) { return (HDR_CUSTOM, HDR_MASK_ACCEPT_ENCODING | HDR_MASK_CUSTOM) }
        case 17 where first == b'i' =>
            if (eqAsciiLowerRaw(ptr, start, HDR_BYTES_IF_MODIFIED_SINCE)) { return (HDR_CUSTOM, HDR_MASK_IF_MODIFIED_SINCE | HDR_MASK_CUSTOM) }
        case _ => ()
    }
    return (HDR_CUSTOM, HDR_MASK_CUSTOM)
}

/**
 * Str is a slice of the origin String.
 */
struct Str <: ToString & Equatable<Str> & Hashable {
    let raw: Array<Byte>

    static let empty = Str(Array<Byte>())

    init(data: Array<Byte>) {
        this.raw = data
    }

    init(str: String) {
        this(unsafe { str.rawData() })
    }

    prop size: Int64 {
        get() {
            raw.size
        }
    }

    func byteMatches(fn: (Byte) -> Bool): Bool {
        for (i in 0..size where !fn(raw[i])) {
            return false
        }
        return true
    }

    func isValidToken(): Bool {
        let lut = HTTP_CHAR_LUT
        for (i in 0..size) {
            if ((lut[Int64(raw[i])] & CHAR_TOKEN) == 0) {
                return false
            }
        }
        return true
    }

    func isValidHeaderValue(): Bool {
        let lut = HTTP_CHAR_LUT
        for (i in 0..size) {
            if ((lut[Int64(raw[i])] & CHAR_FIELD_VALUE) == 0) {
                return false
            }
        }
        return true
    }

    func splitFirst(b: Byte): ?Str {
        return splitFirst(b, 0)
    }

    func splitFirst(b: Byte, beg: Int64): ?Str {
        if (beg >= size) {
            return None
        }

        var end = beg
        while (end < size && raw[end] != b) {
            end++
        }
        return Str(raw[beg..end])
    }

    func splitLast(b: Byte): Str {
        for (i in (size - 1)..=0 : -1 where raw[i] == b) {
            return slice(i + 1)
        }
        return this
    }

    func splitAllMatch(b: Byte, check: (Str) -> Bool): Bool {
        if (size == 0) {
            return check(Str.empty)
        }
        var beg = 0
        while (let Some(sub) <- splitFirst(b, beg)) {
            if (!check(sub)) {
                return false
            }
            beg += (sub.size + 1) // ignore b
        }
        if (raw[size - 1] == b) {
            return check(Str.empty)
        }
        return true
    }

    func splitAnyMatch(b: Byte, sub: Str): Bool {
        var beg = 0
        while (let Some(part) <- splitFirst(b, beg)) {
            if (part.trim() == sub) {
                return true
            }
            beg += part.size + 1
        }
        return false
    }

    func contains(b: Byte): Bool {
        for (i in 0..size where raw[i] == b) {
            return true
        }
        return false
    }

    func trim(): Str {
        var beg = 0
        var end = size - 1

        while (beg <= end && isBlank(raw[beg])) { // cjlint-ignore !G.EXP.03
            beg++ /* trim left */ }
        while (beg <= end && isBlank(raw[end])) { // cjlint-ignore !G.EXP.03
            end-- /* trim right */ }

        if (beg > end) {
            return empty
        }
        if (beg == 0 && end == size - 1) {
            return this
        }
        return Str(raw.slice(beg, end - beg + 1))
    }

    func slice(beg: Int64, end!: Int64 = size): Str {
        if (beg >= end || end > size) {
            return empty
        }
        return Str(raw[beg..end])
    }

    func equals(other: Str, sensitive!: Bool = false): Bool {
        if (this.size != other.size) {
            return false
        }

        if (sensitive) {
            for (i in 0..size where raw[i] != other.raw[i]) {
                return false
            }
            return true
        }

        let lower = ASCII_LOWER_LUT
        for (i in 0..size) {
            let a = raw[i]
            let b = other.raw[i]
            if (a != b && lower[Int64(a)] != lower[Int64(b)]) {
                return false
            }
        }
        return true
    }

    func endWith(b: Byte): Bool {
        return size != 0 && raw[size - 1] == b
    }

    func startWith(b: Byte): Bool {
        return size != 0 && raw[0] == b
    }

    func removeLast(b: Byte): Str {
        match (endWith(b)) {
            case true => return slice(0, end: size - 1) // remove last byte
            case false => return this
        }
    }

    // The dispatch only selects a candidate. Compare every byte, including
    // punctuation, before treating a caller's name as a validated token.
    func headerId(): Int64 {
        if (size == 0) {
            return HDR_CUSTOM
        }
        let id = headerCandidate(size, ASCII_LOWER_LUT[Int64(raw[0])])
        if (id < 0) {
            return HDR_CUSTOM
        }
        let target = unsafe { headerNames[id].rawData() }
        return if (eqAsciiLowerSlice(raw, 0, target)) { id } else { HDR_CUSTOM }
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        var h: UInt32 = 5381
        for (i in 0..size) {
            h = (h << 5) + h + UInt32(toLower(raw[i]))
        } // strip the highest bit
        h = h & !(UInt32(1) << 31)
        return Int64(h)
    }

    func isEmpty(): Bool {
        return size == 0
    }

    public func toString(): String {
        return String.fromUtf8(raw)
    }

    public operator func ==(other: Str): Bool {
        return equals(other)
    }

    public operator func !=(other: Str): Bool {
        return !equals(other)
    }

    public operator func [](idx: Int64): Byte {
        return raw[idx]
    }

    func isBlank(b: Byte): Bool {
        return b == b' ' || (0X0009 <= b && b <= 0X000D) // HT(09) LF(0A) VT(0B) FF(0C) CR(0D)
    }

    func hasUpper(): Bool {
        for (i in 0..size where raw[i].isAsciiUpperCase()) {
            return true
        }
        return false
    }

    private func toLower(b: Byte): Byte {
        const DIFF: Byte = 122 - 90 // b'z' - b'Z'
        return if (b.isAsciiUpperCase()) {
            b + DIFF
        } else {
            b
        }
    }

    func clone(): Str {
        return Str(raw.clone())
    }
}

// Both managed and native readers verify the entire candidate before using its slot.
func headerCandidate(size: Int64, first: Byte): Int64 {
    if (size < 2 || size > 17) {
        return HDR_CUSTOM
    }
    return match (size) {
        case 2 => HDR_TE
        case 4 => if (first == b'h') { HDR_HOST } else { HDR_DATE }
        case 6 => match (first) {
            case b'a' => HDR_ACCEPT
            case b'c' => HDR_COOKIE
            case _ => HDR_EXPECT
        }
        case 7 => if (first == b't') { HDR_TRAILER } else { HDR_UPGRADE }
        case 10 => match (first) {
            case b'c' => HDR_CONNECTION
            case b'u' => HDR_USER_AGENT
            case _ => HDR_KEEP_ALIVE
        }
        case 12 => HDR_CONTENT_TYPE
        case 13 => HDR_AUTHORIZATION
        case 14 => HDR_CONTENT_LENGTH
        case 16 => HDR_PROXY_CONNECTION
        case 17 => HDR_TRANSFER_ENCODING
        case _ => return HDR_CUSTOM
    }
}

// The caller has checked every byte of this nonempty token and owns the
// window until return. Extension names get their own lowercase storage.
unsafe func nativeHeaderName(ptr: CPointer<Byte>, size: Int64): (Str, Int64) {
    let lower = ASCII_LOWER_LUT
    let id = headerCandidate(size, lower[Int64(ptr.read(0))])
    if (id >= 0) {
        let target = headerNames[id].rawData()
        if (eqAsciiLowerRaw(ptr, 0, target)) {
            return (Str(headerNames[id]), id)
        }
    }
    let key = Array<Byte>(size, repeat: 0)
    for (i in 0..size) {
        key[i] = lower[Int64(ptr.read(i))]
    }
    return (Str(key), HDR_CUSTOM)
}

interface HeaderBuffer {
    func appendLength(length: Int64): Unit {
        append(WIRE_CONTENT_LENGTH_PREFIX)
        append(length.toString())
        append(WIRE_CRLF)
    }

    func append(str: String): Unit
    func append(str: Str): Unit
}

extend StringBuilder <: HeaderBuffer {
    public func append(str: Str) {
        unsafe { appendFromUtf8Unchecked(str.raw) }
    }
}
