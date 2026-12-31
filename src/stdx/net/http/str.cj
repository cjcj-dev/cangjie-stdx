/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

// RFC 9110 sections 5.5 and 5.6.2. A tchar is also allowed in field
// content. HTAB, SP and obs-text are permitted in values, never in names.
private const FIELD_VALUE = 1u8
private const FIELD_TOKEN = 2u8
private let fieldBytes = Array<Byte>(256, {i =>
    let b = Byte(i)
    if (b.isAsciiNumberOrLetter()) {
        return FIELD_VALUE | FIELD_TOKEN
    }
    match (b) {
        case b'!' | b'#' | b'$' | b'%' | b'&' | b'\'' | b'*' | b'+' | b'-' | b'.' | b'^' | b'_' | b'`' | b'|' | b'~' =>
            FIELD_VALUE | FIELD_TOKEN
        case _ => if ((b >= 0x20 && b != 0x7f) || b == b'\t') { FIELD_VALUE } else { 0u8 }
    }
})

func isHttpTokenByte(b: Byte): Bool {
    (fieldBytes[Int64(b)] & FIELD_TOKEN) != 0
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
        for (i in 0..size) {
            if (!isHttpTokenByte(raw[i])) {
                return false
            }
        }
        return true
    }

    func isValidHeaderValue(): Bool {
        for (i in 0..size) {
            if ((fieldBytes[Int64(raw[i])] & FIELD_VALUE) == 0) {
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

        for (i in 0..size) {
            let a = raw[i]
            let b = other.raw[i]
            if (a != b && toLower(a) != toLower(b)) {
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
        let id = headerCandidate(size, toLower(raw[0]))
        if (id < 0) {
            return HDR_CUSTOM
        }
        return if (this == Str(headerNames[id])) { id } else { HDR_CUSTOM }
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
    let id = headerCandidate(size, ptr.read(0).toAsciiLowerCase())
    if (id >= 0) {
        let name = Str(headerNames[id])
        var i = 0
        while (i < size && ptr.read(i).toAsciiLowerCase() == name[i]) {
            i++
        }
        if (i == size) {
            return (name, id)
        }
    }
    let key = Array<Byte>(size, repeat: 0)
    for (i in 0..size) {
        key[i] = ptr.read(i).toAsciiLowerCase()
    }
    return (Str(key), HDR_CUSTOM)
}

interface HeaderBuffer {
    func append(str: String): Unit
    func append(str: Str): Unit
}

extend StringBuilder <: HeaderBuffer {
    public func append(str: Str) {
        unsafe { appendFromUtf8Unchecked(str.raw) }
    }
}
