/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/**
 * @file The file declares the top level function.
 */
package stdx.encoding.url

import std.collection.*

let HEX_BYTE_ARR = "0123456789ABCDEF".toArray()

func buildUrlHexDecodeTable(): Array<UInt8> {
    let table = Array<UInt8>(256, repeat: 0xFFu8)
    for (b in Int64(b'0')..=Int64(b'9')) {
        table[b] = UInt8(b - Int64(b'0'))
    }
    for (b in Int64(b'a')..=Int64(b'f')) {
        table[b] = UInt8(b - Int64(b'a') + 10)
    }
    for (b in Int64(b'A')..=Int64(b'F')) {
        table[b] = UInt8(b - Int64(b'A') + 10)
    }
    return table
}

let URL_HEX_DECODE_TABLE = buildUrlHexDecodeTable()

/*
 * a-z
 */
let LOW_ALPHA = highAsciiToBitSet(r'a', r'z')

/*
 * A-Z
 */
let UP_ALPHA = highAsciiToBitSet(r'A', r'Z')

/*
 * 0-9
 */
let DIGIT = (lowAsciiToBitSet(r'0', r'9'), 0)

/*
 * a-z | A-Z
 */
let ALPHA = (0, LOW_ALPHA | UP_ALPHA)

/*
 * unreserved = ALPHA / DIGIT / "-" / "." / "_" / "~"
 */
let UNRESERVED = mergeCharSet([ALPHA, DIGIT, strToCharSet("-._~")])

/*
 * sub-delims = "!" / "$" / "&" / "'" / "(" / ")" / "*" / "+" / "," / ";" / "="
 */
let SUB_DELIMS = strToCharSet("!$&'()*+,;=")

/*
 * pct-encoded
 */
let ENCODED = strToCharSet("%")

/*
 * userinfo = *( unreserved / pct-encoded / sub-delims / ":" )
 */
let USERINFO = mergeCharSet([UNRESERVED, SUB_DELIMS, ENCODED, strToCharSet(":")])
let ENCODE_USERINFO = mergeCharSet([UNRESERVED, SUB_DELIMS, ENCODED])

/*
 * scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )
 */
let SCHEME = mergeCharSet([ALPHA, DIGIT, strToCharSet("+-.")])

/*
 * IPv4address = dec-octet "." dec-octet "." dec-octet "." dec-octet
 * dec-octet   = DIGIT                 ; 0-9
 *             / %x31-39 DIGIT         ; 10-99
 *             / "1" 2DIGIT            ; 100-199
 *             / "2" %x30-34 DIGIT     ; 200-249
 *             / "25" %x30-35          ; 250-255
 */
let IPV4 = mergeCharSet([DIGIT, strToCharSet(".:")])

/*
 * ZoneID = 1*( unreserved / pct-encoded )
 */
let ZONE = mergeCharSet([UNRESERVED, ENCODED])

/*
 * IPv6addrz = IPv6address "%25" Zone
 * IP-literal = "[" ( IPv6address / IPvFuture) "]"
 * IPv6address = 6( h16 ":" ) ls32 ...
 * ls32 = ( h16 ":" h16 ) / IPv4address; least-significant 32 bits of address
 * h16 = 1*4HEXDIG; 16 bits of address represented in hexadecimal
 */
let IPV6 = mergeCharSet([IPV4, strToCharSet("[]ABCDEFabcdef")])

/*
 * reg-name    = *( unreserved / pct-encoded / sub-delims )
 */
let REG_NAME = mergeCharSet([UNRESERVED, SUB_DELIMS, ENCODED, strToCharSet(":")])

/*
 * host = IP-literal / IPv4address / reg-name
 */
let HOST = mergeCharSet([IPV4, IPV6, REG_NAME, ZONE])

/*
 * pchar = unreserved / pct-encoded / sub-delims / ":" / "@"
 */
let PCHAR = mergeCharSet([UNRESERVED, SUB_DELIMS, ENCODED, strToCharSet(":@")])
let PATH = mergeCharSet([PCHAR, strToCharSet("/")])

/*
 * query = *( pchar / "/" / "?" )
 */
let QUERY = mergeCharSet([PATH, strToCharSet("/?")])

/*
 * fragment    = *( pchar / "/" / "?" )
 */
let FRAGMENT = mergeCharSet([PCHAR, strToCharSet("/?")])

let SPECIAL_CHAR = strToCharSet("!'-.*()_~")

let COMPONENT_CHAR = strToCharSet("#$&+,/:;=?@")

let ENCODE_URL_COMPONENT_CHAR = mergeCharSet([ALPHA, DIGIT, SPECIAL_CHAR])

let ENCODE_URL_CHAR = mergeCharSet([ENCODE_URL_COMPONENT_CHAR, COMPONENT_CHAR])

// Derive the byte tables from the same masks used by the component encoders.
// Validation accepts raw UTF-8, whereas encoding escapes every non-ASCII byte.
func urlByteTable(mask: (Int64, Int64), allowUtf8!: Bool = false): Array<Bool> {
    Array<Bool>(256, {i => (allowUtf8 && i >= 128) || isByteInSet(Byte(i), mask)})
}

let VALID_PATH = urlByteTable(PATH, allowUtf8: true)
let VALID_QUERY = urlByteTable(QUERY, allowUtf8: true)
let VALID_REG_NAME = urlByteTable(REG_NAME, allowUtf8: true)
let VALID_USERINFO = urlByteTable(USERINFO, allowUtf8: true)
let VALID_FRAGMENT = urlByteTable(FRAGMENT, allowUtf8: true)
let VALID_IPV6 = urlByteTable(IPV6, allowUtf8: true)
let VALID_ZONE = urlByteTable(ZONE, allowUtf8: true)
let URL_SAFE = urlByteTable(ENCODE_URL_CHAR)
let COMPONENT_SAFE = urlByteTable(ENCODE_URL_COMPONENT_CHAR)
let FORM_SAFE = urlByteTable(UNRESERVED)
let RESERVED_COMPONENT = urlByteTable(COMPONENT_CHAR)

func strToCharSet(s: String): (Int64, Int64) {
    return (lowAsciiToBitSet(s), highAsciiToBitSet(s))
}

func mergeCharSet(tupleList: Array<(Int64, Int64)>): (Int64, Int64) {
    var t = (0, 0)
    for (i in tupleList) {
        t = (t[0] | i[0], t[1] | i[1])
    }
    return t
}

func lowAsciiToBitSet(s: String): Int64 {
    var mask = 0
    for (i in s) {
        if (i < b'@') {
            mask |= (1 << Int64(i))
        }
    }
    return mask
}

func lowAsciiToBitSet(start: Rune, end: Rune): Int64 {
    var mask = 0
    for (i in UInt32(start)..=UInt32(end)) {
        mask |= 1 << i
    }
    return mask
}

func highAsciiToBitSet(s: String): Int64 {
    var mask = 0
    for (i in s) {
        if (i >= b'@' && i <= 127) {
            mask |= (1 << (Int64(i) - 64))
        }
    }
    return mask
}

func highAsciiToBitSet(start: Rune, end: Rune): Int64 {
    var mask = 0
    for (i in UInt32(start) - 64..UInt32(end) - 63) {
        mask |= 1 << i
    }
    return mask
}

func isByteInSet(c: Byte, maskTuple: (Int64, Int64)): Bool {
    /* 0 doesn't have a slot in the mask. So it never isCharInSet. */
    if (c == 0) {
        return false
    }
    if (c < 64) {
        return ((1 << c) & maskTuple[0]) != 0
    }
    if (c <= 127) {
        return ((1 << (c - 64)) & maskTuple[1]) != 0
    }
    return false
}

func firstUrlEscapeIndex(raw: Array<Byte>, componentMaskTuple: (Int64, Int64), isQuery: Bool): Int64 {
    for (i in 0..raw.size) {
        let byte = raw[i]
        if ((byte == b' ' && isQuery) || byte == b'%' || byte > 128 || !isByteInSet(byte, componentMaskTuple)) {
            return i
        }
    }
    return -1
}

func encodeEscapedBytes(raw: Array<Byte>, firstEsc: Int64, componentMaskTuple: (Int64, Int64), isQuery: Bool): (Array<Byte>, Int64) {
    let buf = Array<Byte>(raw.size * 3, repeat: 0)
    if (firstEsc > 0) {
        raw.copyTo(buf, 0, 0, firstEsc)
    }
    var idx = firstEsc
    for (i in firstEsc..raw.size) {
        let byte = raw[i]
        if (byte == b' ' && isQuery) {
            buf[idx] = b'+'
            idx++
        } else if (byte == b'%' || byte > 128 || !isByteInSet(byte, componentMaskTuple)) {
            buf[idx] = b'%'
            buf[idx + 1] = HEX_BYTE_ARR[Int64(byte >> 4)]
            buf[idx + 2] = HEX_BYTE_ARR[Int64(byte & 0xF)]
            idx += 3
        } else {
            buf[idx] = byte
            idx++
        }
    }
    return (buf, idx)
}

func encode(component: String, componentMaskTuple: (Int64, Int64), isQuery!: Bool = false): String {
    if (component.size <= 0) {
        return String.empty
    }
    let raw = unsafe { component.rawData() }
    let firstEsc = firstUrlEscapeIndex(raw, componentMaskTuple, isQuery)
    if (firstEsc < 0) {
        return component
    }
    let (buf, idx) = encodeEscapedBytes(raw, firstEsc, componentMaskTuple, isQuery)
    return unsafe { String.withRawData(buf[..idx]) }
}

func encode(component: String, componentMaskTuple: (Int64, Int64), encoded: StringBuilder, isQuery!: Bool = false): Unit {
    if (component.size <= 0) {
        return
    }
    let raw = unsafe { component.rawData() }
    let firstEsc = firstUrlEscapeIndex(raw, componentMaskTuple, isQuery)
    if (firstEsc < 0) {
        encoded.append(component)
        return
    }
    let (buf, idx) = encodeEscapedBytes(raw, firstEsc, componentMaskTuple, isQuery)
    unsafe { encoded.appendFromUtf8Unchecked(buf[..idx]) }
}

func validateEscapeUtf8Span(out: Array<Byte>, escStart: Int64, escEnd: Int64, escNonAscii: Bool): Unit {
    if (escStart >= 0 && escNonAscii && !String.checkUtf8Encoding(out[escStart..escEnd])) {
        throw IllegalArgumentException("Invalid utf8 byte sequence.")
    }
}

func checkInvalidPercentUtf8(raw: Array<Byte>, pctIdx: Int64): Unit {
    let n = raw.size
    if (pctIdx + 1 < n) {
        let b1 = raw[pctIdx + 1]
        var nextIdx = pctIdx + 2
        if (b1 >= 0x80u8) {
            let (_, w1) = Rune.fromUtf8(raw, pctIdx + 1)
            nextIdx = pctIdx + 1 + w1
        }
        if (nextIdx < n && raw[nextIdx] >= 0x80u8) {
            let _ = Rune.fromUtf8(raw, nextIdx)
        }
    }
}

/**
 * converting each 3 char encoded substring of the form "%AB" into the
 * hex-decoded byte 0xAB. It also converts r'+' into r' ' (space).
 *
 * @param The query component
 *
 * @return The decoded query component
 *
 * @throws UrlSyntaxException if get an invalid URL escape
 * @throws IllegalArgumentException if there is an invalid utf8 leading code in 'str'
 */
func decode(str: String, isQuery!: Bool = false): String {
    let raw = unsafe { str.rawData() }
    let n = raw.size
    if (n == 0) {
        return String.empty
    }

    var firstSpecial = -1
    var hasNonAscii = false
    for (i in 0..n) {
        let b = raw[i]
        if (b == b'%' || (isQuery && b == b'+')) {
            firstSpecial = i
            break
        }
        if (b >= 0x80u8) {
            hasNonAscii = true
        }
    }
    if (firstSpecial < 0) {
        if (hasNonAscii && !String.checkUtf8Encoding(raw)) {
            throw IllegalArgumentException("Invalid utf8 byte sequence.")
        }
        return str
    }
    if (hasNonAscii && !String.checkUtf8Encoding(raw[0..firstSpecial])) {
        throw IllegalArgumentException("Invalid utf8 byte sequence.")
    }

    let hex = URL_HEX_DECODE_TABLE
    let out = Array<Byte>(n, repeat: 0)
    if (firstSpecial > 0) {
        raw.copyTo(out, 0, 0, firstSpecial)
    }
    var idx = firstSpecial
    var outIdx = firstSpecial
    var escStart = -1
    var escNonAscii = false

    while (idx < n) {
        let b = raw[idx]
        if (b == b'%') {
            if (idx + 2 >= n) {
                checkInvalidPercentUtf8(raw, idx)
                throw UrlSyntaxException(str, "Invalid URL escape.")
            }
            let b1 = raw[idx + 1]
            let b2 = raw[idx + 2]
            let h1 = hex[Int64(b1)]
            let h2 = hex[Int64(b2)]
            if (((h1 | h2) & 0xF0u8) != 0) {
                checkInvalidPercentUtf8(raw, idx)
                throw UrlSyntaxException(str, "Invalid URL escape.")
            }
            let decodedByte = (h1 << 4) | h2
            if (escStart < 0) {
                escStart = outIdx
                escNonAscii = false
            }
            if (decodedByte >= 0x80u8) {
                escNonAscii = true
            }
            out[outIdx] = decodedByte
            outIdx++
            idx += 3
        } else if (isQuery && b == b'+') {
            validateEscapeUtf8Span(out, escStart, outIdx, escNonAscii)
            escStart = -1
            out[outIdx] = b' '
            outIdx++
            idx++
        } else if (b < 0x80u8) {
            validateEscapeUtf8Span(out, escStart, outIdx, escNonAscii)
            escStart = -1
            out[outIdx] = b
            outIdx++
            idx++
        } else {
            let (_, width) = Rune.fromUtf8(raw, idx)
            validateEscapeUtf8Span(out, escStart, outIdx, escNonAscii)
            escStart = -1
            var k = 0
            while (k < width) {
                out[outIdx + k] = raw[idx + k]
                k++
            }
            outIdx += width
            idx += width
        }
    }
    validateEscapeUtf8Span(out, escStart, outIdx, escNonAscii)
    let slice = if (outIdx == n) { out } else { out[0..outIdx] }
    return unsafe { String.withRawData(slice) }
}

/**
 * Hexadecimal characters are converted into decimal numbers of the UInt8 type.
 */
func hexToDec(c: Rune): UInt8 {
    match {
        case r'0' <= c && c <= r'9' => UInt8(UInt32(c) - UInt32(r'0'))
        case r'a' <= c && c <= r'f' => UInt8(UInt32(c) - UInt32(r'a') + UInt32(10))
        case r'A' <= c && c <= r'F' => UInt8(UInt32(c) - UInt32(r'A') + UInt32(10))
        case _ => UInt8(0)
    }
}

func hexToDec(b: Byte): UInt8 {
    match {
        case b'0' <= b && b <= b'9' => b - b'0'
        case b'a' <= b && b <= b'f' => b - b'a' + 10
        case b'A' <= b && b <= b'F' => b - b'A' + 10
        case _ => UInt8(0)
    }
}

extend<T> ArrayList<T> {
    func toArrayWithoutCopy(): Array<T> {
        unsafe { this.getRawArray()[..size] }
    }
}

/**
 * RFC 3986 Section 5.2.4 remove_dot_segments, preserving empty segments.
 */
func removeDotSegments(input: String): String {
    if (input.isEmpty()) {
        return String.empty
    }
    let output = ArrayList<String>()
    var pos = 0
    let n = input.size
    let bytes = unsafe { input.rawData() }
    while (pos < n) {
        let rem = n - pos
        // A: If input begins with "../" or "./", remove that prefix.
        if (rem >= 3 && bytes[pos] == b'.' && bytes[pos + 1] == b'.' && bytes[pos + 2] == b'/') {
            pos += 3
        } else if (rem >= 2 && bytes[pos] == b'.' && bytes[pos + 1] == b'/') {
            pos += 2
        // B: If input begins with "/./" or is "/.", replace with "/".
        } else if (rem >= 3 && bytes[pos] == b'/' && bytes[pos + 1] == b'.' && bytes[pos + 2] == b'/') {
            pos += 2
        } else if (rem == 2 && bytes[pos] == b'/' && bytes[pos + 1] == b'.') {
            // Remaining becomes "/"
            output.add("/")
            pos = n
        // C: If input begins with "/../" or is "/..", replace with "/" and pop last output segment.
        } else if (rem >= 4 && bytes[pos] == b'/' && bytes[pos + 1] == b'.' && bytes[pos + 2] == b'.' && bytes[pos + 3] == b'/') {
            if (!output.isEmpty()) {
                output.remove(at: output.size - 1)
            }
            pos += 3
        } else if (rem == 3 && bytes[pos] == b'/' && bytes[pos + 1] == b'.' && bytes[pos + 2] == b'.') {
            if (!output.isEmpty()) {
                output.remove(at: output.size - 1)
            }
            output.add("/")
            pos = n
        // D: If input is "." or "..", remove it.
        } else if ((rem == 1 && bytes[pos] == b'.') || (rem == 2 && bytes[pos] == b'.' && bytes[pos + 1] == b'.')) {
            pos = n
        // E: Move first path segment (including initial '/' if any) up to next '/' or end.
        } else {
            let start = pos
            if (bytes[pos] == b'/') {
                pos++
            }
            while (pos < n && bytes[pos] != b'/') {
                pos++
            }
            output.add(input[start..pos])
        }
    }
    if (output.isEmpty()) {
        return String.empty
    }
    let sb = StringBuilder(n)
    for (seg in output) {
        sb.append(seg)
    }
    return sb.toString()
}

const SOCK_ADDR_IPV4_LEN = 4
const SOCK_ADDR_IPV6_LEN = 16

/**
 * returned value: ip, err
 */
func parseIPv4(address: String): (Array<UInt8>, Bool) {
    if (address.size < 7 || address.size > 15) {
        return (Array<Byte>(), true)
    }

    var current = 0

    let ip = Array<UInt8>(SOCK_ADDR_IPV4_LEN, repeat: 0)
    for (index in 0..SOCK_ADDR_IPV4_LEN) {
        (ip[index], current) = parseIpv4Number(address, current) ?? return (Array(), true)
    }
    if (current != address.size) {
        return (Array(), true)
    }
    return (ip, false)
}

func parseIpv4Number(address: String, current: Int64): ?(UInt8, Int64) {
    var number = 0
    var index = current

    // here we have a custom UInt8.tryParse implementation
    // the reason why we have it here is that the default implementation
    // does String.replace("_", "") and String.charAt that is usually acceptable
    // but under stress tests these functions slowdown parsing a lot.
    // the first replacement is not needed actually as IP address should never allow
    // underscores and the second function introduces O(n^2) that is even on small strings
    // may cause slowdown under high load
    while (index < address.size) {
        let b = address[index]
        if (b.isAsciiNumber()) {
            number = number * 10 + Int64(b - b'0')
            if (number > 0xff) {
                return None
            }
            index++
        } else if (b == b'.') {
            break
        } else {
            return None
        }
    }

    // we either got dot or end of string
    if (index == current) {
        return None
    } // dot without number or premature end
    if (index == address.size - 1) {
        return None
    } // not eof but trailing dot
    if (index < address.size) {
        index++ // just dot
    }

    return (UInt8(number), index)
}

@OverflowWrapping
func parseIPv6(src: String): (Array<UInt8>, String, Bool) {
    var offset = 0
    var zone = ""
    var s = src
    match (src.indexOf(b'%')) {
        case Some(v) =>
            zone = s[v + 1..]
            s = s[..v]
            if (zone.size == 0) {
                throw UrlSyntaxException(s, "Zone is empty.")
            }
        case _ => ()
    }

    if (s.size < 2) {
        throw UrlSyntaxException(src, "Invalid IPv6 address.")
    }
    if (s[0] == b':' && s[1] != b':') {
        throw UrlSyntaxException(src, "Each colon-separated field must have at least one digit.", s[offset..])
    }

    var ellipsis: ?Int64 = None

    if (s.size >= 2 && s[0] == b':') {
        if (s[1] == b':') {
            ellipsis = 0
            offset += 2
            if (s[offset..].size == 0) {
                return (Array<UInt8>(SOCK_ADDR_IPV6_LEN, repeat: 0), zone, false)
            }
        } else {
            throw UrlSyntaxException(src, "Unexpected character, expected colon.", s[1..])
        }
    }
    let (ok, o, i, e, ip) = innerParseIPv6(s, src, offset, ellipsis)
    if (!ok) {
        return (Array(), "", true)
    }
    offset = o
    ellipsis = e
    if (offset < s.size) {
        throw UrlSyntaxException(src, "Address contains invalid characters.", s[offset..])
    }
    if (i == 16 && ellipsis.isSome()) {
        throw UrlSyntaxException(src, "Address does not contain a valid network address.", s[offset..])
    }
    if (i < 16) {
        if (let Some(ellipsis_index) <- ellipsis) {
            let nb_zeros = 16 - i
            for (index in i - 1..=ellipsis_index : -1) {
                ip[index + nb_zeros] = ip[index]
            }
            for (index in ellipsis_index + nb_zeros - 1..=ellipsis_index : -1) {
                ip[index] = 0
            }
        } else {
            throw UrlSyntaxException(src, "Address string is too short.", s)
        }
    }
    return (ip, zone, false)
}

@OverflowWrapping
func innerParseIPv6(s: String, src: String, begin: Int64, e: ?Int64) {
    var ip = Array<UInt8>(SOCK_ADDR_IPV6_LEN, repeat: 0)
    var offset = begin
    var i = 0
    var ellipsis = e
    while (offset < s.size) {
        let (bytes_read, hextet) = readHextet(s[offset..])
        if (hextet > UInt32(UInt16.Max)) {
            throw UrlSyntaxException(src, "IPv6 field value exceeds 65535.", s[offset..])
        }
        if (bytes_read == 0) {
            if (s[offset] != b':') {
                throw UrlSyntaxException(src, "Each colon-separated field must have at least one digit.", s[offset..])
            }
            if (ellipsis.isSome()) {
                throw UrlSyntaxException(src, "IPv6 address can only have one ellipsis.", s[offset..])
            }
            ellipsis = i
            offset += 1
            continue
        }
        ip[i] = UInt8(hextet >> 8)
        ip[i + 1] = UInt8(hextet)

        offset += bytes_read
        i += 2
        if (i == 16 || offset == s.size) {
            break
        }
        match (s[offset]) {
            case ':' =>
                if (offset + 1 == s.size) {
                    throw UrlSyntaxException(src, "Trailing colon in IPv6 address.", s[offset..])
                }
                offset += 1
            case '.' =>
                if (ellipsis.isNone() && i != 14) {
                    throw UrlSyntaxException(src, "Embedded IPv4 address must replace the final 2 fields.", s[offset..])
                }
                if (i + 2 > 16) {
                    throw UrlSyntaxException(src, "Too many hex fields to fit an embedded IPv4.", s[offset..])
                }
                var (arr, err) = parseIPv4(s[(offset - bytes_read)..])
                if (err) {
                    return (false, offset, i, ellipsis, ip)
                }
                arr.copyTo(ip, 0, i - 2, arr.size)
                i += 2
                offset += s.size - offset + bytes_read
                break
            case _ => throw UrlSyntaxException(src, "Contains invalid character.", s[offset..])
        }
    }
    return (true, offset, i, ellipsis, ip)
}

func readHextet(buffer: String): (Int64, UInt32) {
    var count = 0
    let digits = Array<Byte>(4, repeat: 0)
    for (b in buffer) {
        if (b.isAsciiHex()) {
            if (count >= digits.size) {
                throw UrlSyntaxException(buffer, "IPv6 hextet is too long.")
            }
            digits[count] = hexToDec(b)
            count++
        } else {
            break
        }
    }
    if (count == 0) {
        return (0, 0)
    }

    var shift = (count - 1) * 4
    var res = 0u32
    for (digit in digits) {
        res += UInt32(digit) << shift
        if (shift >= 4) {
            shift -= 4
        } else {
            break
        }
    }
    return (count, res)
}

extend String {
    func ensureAsciiLower(): String {
        for (i in 0..this.size where this[i] >= b'A' && this[i] <= b'Z') {
            return this.toAsciiLower()
        }
        return this
    }
}
