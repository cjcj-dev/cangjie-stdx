/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import stdx.encoding.base64.toBase64String
import stdx.encoding.url.{URL, Form}
import stdx.net.tls.TlsClientConfig
import stdx.net.tls.common.{TlsConfig, TlsException}
import std.collection.*
import std.convert.Parsable
import std.fs.*
import std.io.*
import stdx.log.*
import std.process.*
import std.net.*
import std.time.*
import std.sync.*

const INT64_TO_HEX: String = "0123456789abcdef"
const MASK_I64: Int64 = 0x0f
const DEFAULT_LOG_LENTH: Int64 = 256
let shortDayOfWeekForm: Array<Str> = [Str("Sun"), Str("Mon"), Str("Tue"), Str("Wed"), Str("Thu"), Str("Fri"), Str("Sat")]
let shortMonthForm: Array<Str> = [Str("Jan"), Str("Feb"), Str("Mar"), Str("Apr"), Str("May"), Str("Jun"), Str("Jul"),
    Str("Aug"), Str("Sep"), Str("Oct"), Str("Nov"), Str("Dec")]
extend Int64 {
    func toHexString(): String {
        var num: Int64 = this
        var arrSize: Int64 = 0
        for (_ in 0..16) {
            if (num > 0) {
                arrSize++
                num = num >> 4
            } else {
                break
            }
        }

        let arr = Array<Byte>(arrSize, repeat: b'0')
        num = this
        for (i in arrSize - 1..-1 : -1) {
            if (num > 0) {
                let item = num & MASK_I64
                arr[i] = INT64_TO_HEX[Int64(item)]
                num = num >> 4
            } else {
                break
            }
        }
        return String.fromUtf8(arr)
    }

    static func fromHexStr(hexRaw: Str): Int64 {
        if (hexRaw.isEmpty()) {
            throw IllegalArgumentException("Invalid argument 'hexRaw': string is empty.")
        }
        // RFC 9112 7.1: chunk-size may have any number of leading zeros.
        var start = 0
        while (start < hexRaw.size && hexRaw[start] == b'0') {
            start++
        }
        let digits = hexRaw.size - start
        if (digits > 16 || (digits == 16 &&
            (fromHexByte(hexRaw[start]) ?? throw IllegalArgumentException(
            "Invalid argument 'hexRaw': '${hexRaw}' contains invalid hex character.")) > 7)) { // cjlint-ignore !G.EXP.03
            throw IllegalArgumentException("Invalid argument 'hexRaw': '${hexRaw}' is too large for Int64.")
        }
        var number: Int64 = 0
        for (i in start..hexRaw.size) {
            match (fromHexByte(hexRaw[i])) {
                case Some(v) =>
                    number <<= 4
                    number |= v
                case None => throw IllegalArgumentException(
                    "Invalid argument 'hexRaw': '${hexRaw}' contains invalid hex character.")
            }
        }
        return number
    }

    static func fromHexByte(h: Byte): ?Int64 {
        return match {
            case b'0' <= h && h <= b'9' => Int64(h - b'0')
            case b'a' <= h && h <= b'f' => Int64(h - b'a' + 10)
            case b'A' <= h && h <= b'F' => Int64(h - b'A' + 10)
            case _ => None
        }
    }
}

/* if status code of response is 3xx besides 304, client need do redirect */
let needRedirect = {code: UInt16 => code >= 300 && code < 400 && code != HttpStatusCode.STATUS_NOT_MODIFIED}

private func isCanonicalPath(raw: Array<Byte>): Bool {
    for (i in 1..raw.size) {
        if (raw[i - 1] != b'/') {
            continue
        }
        if (raw[i] == b'/') {
            return false
        }
        if (raw[i] == b'.') {
            var end = i + 1
            if (end < raw.size && raw[end] == b'.') {
                end++
            }
            if (end == raw.size || raw[end] == b'/') {
                return false
            }
        }
    }
    return true
}

/* remove . .. // in path */
func canonicalPath(path: String): String {
    if (path.isEmpty() || path == "/") {
        return path
    }
    let raw = unsafe { path.rawData() }
    if (raw[0] == b'/' && isCanonicalPath(raw)) {
        return path
    }
    let newPath = Array<Byte>(raw.size + 1, repeat: b'/')
    var partLeft = 0
    var writeIdx = 1
    while (partLeft < raw.size) {
        var partRight = partLeft
        while (partRight < raw.size && raw[partRight] != b'/') {
            partRight++
        }
        match (path[partLeft..partRight]) {
            case "" | "." => ()
            case ".." => writeIdx = findPrevSlash(newPath, writeIdx) + 1
            case _ =>
                raw.copyTo(newPath, partLeft, writeIdx, partRight - partLeft)
                writeIdx += partRight - partLeft
                if (partRight < raw.size) {
                    newPath[writeIdx] = b'/'
                    writeIdx++
                }
        }
        partLeft = partRight + 1
    }
    return unsafe { String.fromUtf8Unchecked(newPath[..writeIdx]) }
}

func findPrevSlash(path: Array<Byte>, curIdx: Int64): Int64 {
    // only start slash in path
    if (curIdx == 1) {
        return 0
    }
    // get back to prev slash
    var prev = curIdx - 2
    while (prev >= 0) {
        if (path[prev] == b'/') {
            break
        }
        prev--
    }
    return prev
}

extend<K, V> HashMapIterator<K, V> {
    func removeIf(condition: () -> Bool): Unit {
        if (condition()) {
            this.remove()
        }
    }
}

extend<K, V> HashMap<K, V> {
    func removeKeyIf(key: K, condition: () -> Bool): Unit {
        if (condition()) {
            this.remove(key)
        }
    }
}

/* map file extension to content-type */
let EXT_TYPE_MAP = HashMap<String, String>(
    [
        (".avif", "image/avif"),
        (".css", "text/css; charset=utf-8"),
        (".gif", "image/gif"),
        (".htm", "text/html; charset=utf-8"),
        (".html", "text/html; charset=utf-8"),
        (".jpeg", "image/jpeg"),
        (".jpg", "image/jpeg"),
        (".js", "text/javascript; charset=utf-8"),
        (".json", "application/json"),
        (".mjs", "text/javascript; charset=utf-8"),
        (".pdf", "application/pdf"),
        (".png", "image/png"),
        (".svg", "image/svg+xml"),
        (".wasm", "application/wasm"),
        (".webp", "image/webp"),
        (".xml", "text/xml; charset=utf-8")
    ]
)

func basicAuth(username: String, password: String): String {
    let auth = unsafe { "${username}:${password}".rawData() }
    return toBase64String(auth)
}

func parseProxyAuth(url: URL): ?String {
    var auth = None<String>
    if (!url.rawUserInfo.username().isEmpty()) {
        auth = "Basic ${basicAuth(url.rawUserInfo.username(), url.rawUserInfo.password() ?? "")}"
    }
    return auth
}

func resolveProxyAuth(request: HttpRequest, proxy: String): String {
    if (let Some(auth) <- parseProxyAuth(URL.parse(proxy))) {
        return auth
    }
    return request.headers.getFirst("Proxy-Authorization") ?? ""
}

// serialize a request for debug logging with sensitive credential fields
// masked, so that logs never contain caller-provided authentication values.
// the output structure matches HttpRequest.toString, only the values of
// sensitive header fields are replaced by "****"
func requestForLog(req: HttpRequest): String {
    let sensitiveLogHeaders: Array<String> = ["authorization", "proxy-authorization", "cookie"]
    let str = StringBuilder()
    if (req.method == "CONNECT") {
        let host = req.url.hostName
        let port = req.url.port
        if (!port.isEmpty()) {
            str.append("${req.method} ${host}:${port} ${req.version.toString()}")
        } else {
            str.append("${req.method} ${host} ${req.version.toString()}")
        }
    } else {
        str.append("${req.method} ${req.url.path} ${req.version.toString()}")
    }
    str.append("\r\n")
    let headersForLog = req.headers.clone()
    for (name in sensitiveLogHeaders) {
        if (headersForLog.getFirst(name).isSome()) {
            headersForLog.set(name, "****")
        }
    }
    str.append(headersForLog.toString())
    match (req.bodySize) {
        case Some(0) => ()
        case Some(s) => str.append("body size: ${s}\r\n")
        case None => str.append("unknown body size\r\n")
    }
    str.append(req._trailers?.toString() ?? "")
    return str.toString()
}

// Strip userinfo from a proxy URL before writing it into a log, so that embedded
// credentials (e.g. "http://user:pass@proxy:8080") are not persisted into logs.
// "host" keeps IPv6 brackets and omits the port when absent.
func safeProxyUrl(proxy: String): String {
    try {
        let url = URL.parse(proxy)
        return "${url.scheme}://${url.host}"
    } catch (_) {
        return "<proxy>"
    }
}

/*
 * Prepare a TLS client config for a handshake that targets `hostName`.
 *
 * When the user has not configured `serverName` for the client config,
 * derive a per-connection config that verifies the server certificate
 * against `hostName` (also used as SNI). The user config is never mutated
 * because `TlsClientConfig` is a value type.
 *
 * Fail closed: an empty host name cannot be used for certificate
 * verification (and SNI). Silently falling back here would skip hostname
 * verification entirely, so reject it the same way `setHostNameForVerify`
 * rejects invalid names.
 *
 * @throws TlsException if `hostName` is an empty string.
 */
func withTlsServerNameFallback(config: TlsConfig, hostName: String): TlsConfig {
    if (hostName.isEmpty()) {
        throw TlsException("Failed to set hostname for verification: host name is empty.")
    }
    let clientConfig = config as TlsClientConfig ?? return config // cjlint-ignore !G.EXP.03
    if (clientConfig.serverName.isSome()) {
        return config
    }
    var effective = clientConfig
    effective.serverName = Some(hostName)
    return effective
}

// rules of boundary  rfc2046#section-5.1.1
func checkBoundary(boundary: String): Bool {
    if (boundary.size < 1 || boundary.size > 70) {
        return false
    }
    if (boundary.endsWith(" ")) {
        return false
    }
    for (c in boundary) {
        if (c.isAsciiNumberOrLetter()) {
            continue
        }
        match (c) {
            case ' ' | '\'' | '(' | ')' | '+' | '_' | ',' | '-' | '.' | '/' | ':' | '=' | '?' => continue
            case _ => return false
        }
    }
    return true
}

/*
 * Connection timeout handle backed by the shared 2-tier hierarchical HttpTimeoutWheel.
 * Steady-state arm and cancel reuse dense slots with zero heap allocations.
 */
class HttpTimer {
    private var slot: Int32 = -1
    private var gen: UInt64 = 0u64

    static let empty: HttpTimer = HttpTimer()

    private init() {}

    init(start!: Duration, task!: () -> Unit) {
        if (start != Duration.Max) {
            let (s, g) = httpTimeoutWheel.arm(start, task)
            slot = s
            gen = g
        }
    }

    func cancel(): Unit {
        let s = slot
        if (s >= 0) {
            slot = -1
            httpTimeoutWheel.cancel(s, gen)
        }
    }
}

private const DATE_LINE_LEN: Int64 = 37
private let DATE_DAY_BYTES = "SunMonTueWedThuFriSat".toArray()
private let DATE_MONTH_BYTES = "JanFebMarAprMayJunJulAugSepOctNovDec".toArray()
private let DATE_GMT_CRLF = " GMT\r\n".toArray()

// Format an exact 37-byte RFC 9110 Date header line into dst[offset..offset + 37]:
// "Date: Day, DD Mon YYYY HH:MM:SS GMT\r\n" (or lowercase "date: ..." when lowercase is true).
func writeRfc9110DateLine(dst: Array<Byte>, offset: Int64, unixSecond: Int64, lowercase!: Bool = false): Unit {
    var days = unixSecond / 86400
    var rem = unixSecond % 86400
    if (rem < 0) {
        rem += 86400
        days -= 1
    }
    let hour = rem / 3600
    let remMin = rem % 3600
    let minute = remMin / 60
    let second = remMin % 60
    var dow = (days + 4) % 7
    if (dow < 0) {
        dow += 7
    }
    // Howard Hinnant's civil-from-days algorithm (exact for all proleptic Gregorian dates).
    let z = days + 719468
    let era = if (z >= 0) { z / 146097 } else { (z - 146096) / 146097 }
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let y = yoe + era * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let day = doy - (153 * mp + 2) / 5 + 1
    let month = if (mp < 10) { mp + 3 } else { mp - 9 }
    let year = if (month <= 2) { y + 1 } else { y }

    dst[offset] = if (lowercase) { b'd' } else { b'D' }
    dst[offset + 1] = b'a'
    dst[offset + 2] = b't'
    dst[offset + 3] = b'e'
    dst[offset + 4] = b':'
    dst[offset + 5] = b' '
    let dowOff = dow * 3
    dst[offset + 6] = DATE_DAY_BYTES[dowOff]
    dst[offset + 7] = DATE_DAY_BYTES[dowOff + 1]
    dst[offset + 8] = DATE_DAY_BYTES[dowOff + 2]
    dst[offset + 9] = b','
    dst[offset + 10] = b' '
    dst[offset + 11] = UInt8(day / 10) + b'0'
    dst[offset + 12] = UInt8(day % 10) + b'0'
    dst[offset + 13] = b' '
    let monOff = (month - 1) * 3
    dst[offset + 14] = DATE_MONTH_BYTES[monOff]
    dst[offset + 15] = DATE_MONTH_BYTES[monOff + 1]
    dst[offset + 16] = DATE_MONTH_BYTES[monOff + 2]
    dst[offset + 17] = b' '
    let yClamped = if (year < 0) { 0 } else if (year > 9999) { 9999 } else { year }
    dst[offset + 18] = UInt8((yClamped / 1000) % 10) + b'0'
    dst[offset + 19] = UInt8((yClamped / 100) % 10) + b'0'
    dst[offset + 20] = UInt8((yClamped / 10) % 10) + b'0'
    dst[offset + 21] = UInt8(yClamped % 10) + b'0'
    dst[offset + 22] = b' '
    dst[offset + 23] = UInt8(hour / 10) + b'0'
    dst[offset + 24] = UInt8(hour % 10) + b'0'
    dst[offset + 25] = b':'
    dst[offset + 26] = UInt8(minute / 10) + b'0'
    dst[offset + 27] = UInt8(minute % 10) + b'0'
    dst[offset + 28] = b':'
    dst[offset + 29] = UInt8(second / 10) + b'0'
    dst[offset + 30] = UInt8(second % 10) + b'0'
    DATE_GMT_CRLF.copyTo(dst, 0, offset + 31, 6)
}

func formatRfc9110DateLine(unixSecond: Int64, lowercase!: Bool = false): Array<Byte> {
    let buf = Array<Byte>(DATE_LINE_LEN, repeat: 0)
    writeRfc9110DateLine(buf, 0, unixSecond, lowercase: lowercase)
    return buf
}

// Per-second cached immutable snapshot holding the exact 37-byte RFC 9110 Date header line
// ("Date: Day, DD Mon YYYY HH:MM:SS GMT\r\n"), lowercase wire variant, and 29-byte value slice.
// Refreshed atomically only when the unix second advances (zero allocations per request).
class CachedHttpDate {
    let epochSecond: Int64
    let dateHeaderLine: Array<Byte>
    let wireDateLine: Array<Byte>
    let dateHeaderLineStr: Str
    let wireDateLineStr: Str
    let headerBytes: Array<Byte>
    let headerStr: String
    let expires: MonoTime

    init() {
        let now = DateTime.nowUTC()
        expires = MonoTime.now() + (Duration.second - Duration.nanosecond * now.nanosecond)
        epochSecond = now.toUnixTimeStamp().toSeconds()
        dateHeaderLine = formatRfc9110DateLine(epochSecond, lowercase: false)
        wireDateLine = dateHeaderLine.clone()
        wireDateLine[0] = b'd'
        dateHeaderLineStr = Str(dateHeaderLine)
        wireDateLineStr = Str(wireDateLine)
        headerBytes = wireDateLine[6..35]
        headerStr = unsafe { String.withRawData(headerBytes) }
    }
}

private let httpDate = AtomicReference<CachedHttpDate>(CachedHttpDate())
private let refreshingDate = AtomicBool(false)

func currentHttpDate(): CachedHttpDate {
    let cached = httpDate.load()
    if (MonoTime.now() < cached.expires) {
        return cached
    }
    if (!refreshingDate.compareAndSwap(false, true)) {
        let latest = httpDate.load()
        if (MonoTime.now() < latest.expires) {
            return latest
        }
        return CachedHttpDate()
    }
    try {
        // Another writer may have completed between the load and the CAS.
        let latest = httpDate.load()
        if (MonoTime.now() < latest.expires) {
            return latest
        }
        let next = CachedHttpDate()
        httpDate.store(next)
        return next
    } finally {
        refreshingDate.store(false)
    }
}

func getRFC1123String(_: Array<Byte>): Str {
    Str(currentHttpDate().headerBytes)
}

func getRFC1123String(dateArr: Array<Byte>, t!: DateTime): Str {
    writeTwoNum(dateArr, t.second, 41)
    writeTwoNum(dateArr, t.minute, 38)
    writeTwoNum(dateArr, t.hour, 35)
    let i = writeYear(dateArr, t.year)
    dateArr[i] = b' '
    shortMonthForm[t.month.toInteger() - 1].raw.copyTo(dateArr, 0, i - 3, 3)
    dateArr[i - 4] = b' '
    writeTwoNum(dateArr, t.dayOfMonth, i - 6)
    dateArr[i - 7] = b' '
    dateArr[i - 8] = b','
    shortDayOfWeekForm[t.dayOfWeek.toInteger()].raw.copyTo(dateArr, 0, i - 11, 3)
    return Str(dateArr[i - 11..])
}

func writeTwoNum(dateArr: Array<Byte>, n: Int64, idx: Int64): Unit {
    if (n < 0 || n > 99) {
        throw IllegalArgumentException("Invalid argument 'n': expected 0-99, got '${n}'.")
    }
    dateArr[idx] = UInt8(n / 10) + b'0'
    dateArr[idx + 1] = UInt8(n % 10) + b'0'
}

func writeYear(dateArr: Array<Byte>, year: Int64): Int64 {
    var y = UInt64(year)
    var i = 33
    while (y > 0) {
        dateArr[i] = UInt8(y % 10) + b'0'
        y /= 10
        i--
    }
    return i
}

func parseAndCheckResponseLine(line: Str): (String, UInt16) {
    let version = line.splitFirst(WS)?.toString() ?? throw HttpException("Invalid response status line: '${line}'.")
    if (version != "HTTP/1.0" && version != "HTTP/1.1") {
        throw HttpException("Invalid response status line: '${line}'.")
    }

    /**
     * The status code start from index 9.
     *
     * 0123456789abcde
     * ---------------
     * HTTP/1.1 200 OK
     */
    let status = line.splitFirst(WS, 9)?.toString() ?? throw HttpException("Invalid response status line: '${line}'.")
    let statusCode = match (UInt16.tryParse(status)) {
        case Some(v) =>
            if (v < 100 || v > 599) {
                throw HttpException("Invalid response status code: '${v}'.")
            }
            v
        case None => throw HttpException("Invalid response status line: '${line}'.")
    }
    return (version, statusCode)
}

// The request owns the complete line for HttpRequest.toString(). Slice
// that immutable copy and keep common method names as literals.
func parseAndCheckRequestLine(line: String): (String, String, Protocol) {
    if (line.isEmpty()) {
        throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request line.")
    }
    let first = line.indexOf(WS) ?? line.size
    let method = match (line[..first]) {
        case "GET" => "GET"
        case "POST" => "POST"
        case "PUT" => "PUT"
        case "DELETE" => "DELETE"
        case "HEAD" => "HEAD"
        case other =>
            if (other.isEmpty() || !isTokenString(other)) {
                throw HttpStatusException(HttpStatusCode.STATUS_METHOD_NOT_ALLOWED, "Invalid request method: '${other}'.")
            }
            if (first > MAX_METHOD_SIZE) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request method: '${other}'.")
            }
            other
    }
    if (first + 1 >= line.size) {
        throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request target, request line: '${line}'.")
    }
    let second = line.indexOf(WS, first + 1) ?? line.size
    if (second == first + 1 || second + 1 >= line.size) {
        throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request line: '${line}'.")
    }
    let version = match (line[second + 1..]) {
        case "HTTP/1.1" => http11
        case "HTTP/1.0" => http10
        case other =>
            if (other.indexOf(WS).isSome()) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST,
                    "Invalid request line, more than three elements: '${line}'.")
            }
            throw HttpStatusException(HttpStatusCode.STATUS_HTTP_VERSION_NOT_SUPPORTED,
                "Invalid request version: '${other}'.")
    }
    return (method, line[first + 1..second], version)
}

func parseAndCheckHeaderLine(line: Str, isReq: Bool): (Str, String) {
    let (name, _, value) = parseHeaderField(line, isReq)
    return (name, value.toString())
}

func parseHeaderField(line: Str, isReq: Bool): (Str, Int64, Str) {
    var colon = 0
    while (colon < line.size && isHttpTokenByte(line[colon])) {
        colon++
    }
    if (colon == 0 || colon == line.size || line[colon] != SYMBOL_COLON) {
        throw chooseException("Invalid header field line: '${line}'.", isReq)
    }

    // Validate before trimming so only SP and HTAB can be discarded as OWS.
    let value = line.slice(colon + 1)
    if (!value.isValidHeaderValue()) {
        throw chooseException("Invalid header field line: '${line}'.", isReq)
    }
    // Never keep a slice of the socket's reusable read buffer in a message.
    let name = line.slice(0, end: colon)
    let id = name.headerId()
    let key = if (id >= 0) {
        Str(headerNames[id])
    } else if (let Some(known) <- stringTable.get(name)) {
        Str(known)
    } else {
        let lower = name.raw.clone()
        for (i in 0..lower.size where lower[i].isAsciiUpperCase()) {
            lower[i] += b'a' - b'A'
        }
        Str(lower)
    }
    return (key, id, value.trim())
}

func chooseException(msg: String, isReq: Bool): Exception {
    return if (isReq) {
        HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, msg)
    } else {
        HttpException(msg)
    }
}

func checkClAndTe(headers: HttpHeaders, isReq!: Bool = false): (?Int64, Bool) {
    var isChunked = false
    if (let Some(teHv) <- headers.slot(HDR_TRANSFER_ENCODING)) {
        checkTe(teHv, isReq: isReq)
        isChunked = true
    }

    var contentLength: ?Int64 = None
    if (let Some(clHv) <- headers.slot(HDR_CONTENT_LENGTH)) {
        if (isChunked) {
            throw HttpException("Both content-length and transfer-encoding are present.")
        }
        let cl = checkCl(clHv, headers)
        contentLength = cl
    }
    return (contentLength, isChunked)
}

func checkTe(hv: HeaderValue, isReq!: Bool = false): Unit {
    if (hv.isSingle()) {
        checkLastTeStr(hv.single, isReq: isReq)
    } else {
        checkLastTeStr(hv.extra[hv.extra.size - 1], isReq: isReq)
        for (i in 0..hv.extra.size - 1) {
            checkOtherTeStr(hv.extra[i], isReq: isReq)
        }
        checkOtherTeStr(hv.single, isReq: isReq)
    }
}

func checkLastTeStr(te: String, isReq!: Bool = false): Unit {
    let teStr = Str(te)
    let v = teStr.splitLast(SYMBOL_COMMA)
    if (v.trim() != Str("chunked")) {
        throw HttpException("Invalid transfer-encoding: last value must be 'chunked'.")
    }
    if (v.size < te.size) {
        // Strip the trailing comma before validating preceding codings.
        checkOtherTeStr(te[..te.size - v.size - 1], isReq: isReq)
    }
}

func checkOtherTeStr(te: String, isReq!: Bool = false): Unit {
    let teStr = Str(te)
    if (!teStr.splitAllMatch(SYMBOL_COMMA, {v => v.trim() != Str("chunked")})) {
        throw HttpException("Invalid transfer-encoding: 'chunked' appears more than once.")
    }
    if (!teStr.splitAllMatch(SYMBOL_COMMA, {v => v.trim().isEmpty()})) {
        if (isReq) {
            throw HttpStatusException(HttpStatusCode.STATUS_NOT_IMPLEMENTED,
                "Unsupported transfer-encoding coding.")
        }
        throw HttpException("Unsupported transfer-encoding coding.")
    }
}

func checkConnection(headers: HttpHeaders): Unit {
    if (!headers.hasAny(HOP_FIELDS)) {
        headers.setKnown(HDR_CONNECTION, "keep-alive")
        return
    }
    // if some value in header names and hopByHop list, but not in connection values, add it to connection values
    for (i in 0..HopByHopHeaders.size where !headers.getInternal(HopByHopHeaders[i]).isNone()) {
        if (let Some(hv) <- headers.slot(HDR_CONNECTION)) {
            if (hv.splitAnyMatch(SYMBOL_COMMA, HopByHopHeaders[i])) {
                continue
            }
        }
        headers.addKnown(HDR_CONNECTION, HopByHopHeaders[i])
    }

    // if there is not "close", "keep-alive", "upgrade" in connection values, add "keep-alive" to connection values
    match (headers.slot(HDR_CONNECTION)) {
        case Some(hv) =>
            if (hv.splitAnyMatch(SYMBOL_COMMA, "close") || hv.splitAnyMatch(SYMBOL_COMMA, "keep-alive") || // cjlint-ignore !G.EXP.03
                hv.splitAnyMatch(SYMBOL_COMMA, "upgrade")) { // cjlint-ignore !G.EXP.03
                return
            }
        case _ => ()
    }
    headers.addKnown(HDR_CONNECTION, "keep-alive")
}

func checkTrailerInHeader(headers: HttpHeaders, isReq: Bool): Unit {
    if (let Some(hv) <- headers.slot(HDR_TRAILER)) {
        let ret = hv.splitAllMatch(SYMBOL_COMMA, {v => !trailerNameForbidden(v.trim())})
        if (!ret) {
            throw chooseException("Invalid trailer header: contains forbidden field.", isReq)
        }
    }
}

func checkTrailer(response: HttpResponse): Unit {
    if (let Some(tr) <- response._trailers) {
        if (let Some(hv) <- response.headers.slot(HDR_TRAILER)) {
            checkTrailer(tr, hv)
        } else {
            response._trailers = None
        }
    }
}

func checkTrailer(responseBuilder: HttpResponseBuilder): Unit {
    if (let Some(tr) <- responseBuilder._trailers) {
        if (let Some(hv) <- responseBuilder.headers.slot(HDR_TRAILER)) {
            checkTrailer(tr, hv)
        } else {
            responseBuilder._trailers = None
        }
    }
}

// whether a trailer field name is already declared in the "Trailer" header
// (case-insensitive)
func trailerNameDeclared(hv: HeaderValue, n: Str): Bool {
    let values = splitValuesByComma([hv.toString()])
    for (v in values) {
        if (n.equals(Str(v))) {
            return true
        }
    }
    return false
}

// whether a trailer field name matches the forbidden list
// (case-insensitive, per RFC 9110 6.5.1)
func trailerNameForbidden(n: Str): Bool {
    for (ex in TRAILER_EXCLUDE_LIST) {
        if (n.equals(ex, sensitive: false)) {
            return true
        }
    }
    return false
}

// sender-side fail-fast validation for user-set request trailers:
// forbidden field names (RFC 9110 6.5.1) throw instead of being sent or
// silently dropped; shared by the H1 and H2 client send paths.
//
// @throws HttpException if a trailer field name is forbidden
func checkUserTrailersForSend(request: HttpRequest): Unit {
    if (let Some(tr) <- request._trailers) {
        for ((n, _) in tr.map) {
            if (trailerNameForbidden(n)) {
                throw HttpException("Invalid trailer field: '${n}' is forbidden in trailers.")
            }
        }
    }
}

func dropForbiddenTrailers(trailers: HttpHeaders): Unit {
    let toRemove = ArrayList<Str>()
    for ((n, _) in trailers.map) {
        if (trailerNameForbidden(n)) {
            toRemove.add(n)
        }
    }
    for (n in toRemove) {
        trailers.remove(n)
    }
}

func checkTrailer(request: HttpRequest): Unit {
    if (let Some(tr) <- request._trailers) {
        // forbidden fields are always dropped, regardless of any "Trailer"
        // declaration (receiver-side policy: ignore per RFC 9110); this
        // function serves both the client send path and the H2 server
        // receive path; sender-side fail-fast validation lives in checkRequest.
        // The "Trailer" declaration is an optional hint (RFC 9110 6.5.1) and
        // is NOT enforced: undeclared (non-forbidden) entries are kept.
        dropForbiddenTrailers(tr)
    }
}

func checkTrailer(trailer: HttpHeaders, header: HeaderValue) {
    let toRemove = ArrayList<Str>()
    for ((n, _) in trailer.map) {
        if (!header.splitAnyMatch(SYMBOL_COMMA, n)) {
            toRemove.add(n)
        }
    }
    for (n in toRemove) {
        trailer.remove(n)
    }
}

func checkExpect(request: HttpRequest): Unit {
    if (let Some(hv) <- request.headers.slot(HDR_EXPECT)) {
        if (!hv.splitAllMatch(SYMBOL_COMMA, {str => str == Str("100-continue")})) {
            throw HttpException("Invalid expect header: only '100-continue' is supported.")
        }
        if (request.body is HttpEmptyBody) {
            throw HttpException("Invalid expect header: cannot set '100-continue' in a request with no body content.")
        }
        request.expectContinuation = true
    }
}

func expected100Continue(headers: HttpHeaders): Bool {
    let hv = headers.slot(HDR_EXPECT) ?? return false
    if (!hv.splitAllMatch(SYMBOL_COMMA, {v => v == Str("100-continue")})) {
        throw HttpStatusException(HttpStatusCode.STATUS_EXPECTATION_FAILED, "Invalid expect header value.")
    }
    return true
}

// for client only
func checkUserAgent(version: Protocol, headers: HttpHeaders): Unit {
    if (headers.slot(HDR_USER_AGENT).isNone()) {
        match (version) {
            case HTTP1_1 | HTTP1_0 => headers.set("user-agent", "CANGJIEUSERAGENT_1_1")
            case HTTP2_0 => headers.set("user-agent", "CANGJIEUSERAGENT_2_0")
            case _ => throw HttpException("Unknown protocol: '${version}'.")
        }
    }
}

/**
 * ThreadContext provides convenience static methods to get/set ThreadLocal variables.
 */
class ThreadContext {
    private static let _connId = ThreadLocal<UInt64>()

    static mut prop connId: ?UInt64 {
        get() {
            _connId.get()
        }
        set(v) {
            _connId.set(v)
        }
    }
}

func max(a: UInt32, b: UInt32): UInt32 {
    if (a > b) {
        return a
    }
    return b
}

// builds the message for a failed proxy CONNECT handshake: carries the
// proxy's status code, reason phrase, and all Proxy-Authenticate challenges
// (RFC 7235) when present, so callers can diagnose proxy failures or retry
// with credentials; also closes the response to release its underlying
// connection (the close error is logged and swallowed so it never overrides
// the target exception).
// shared by the H1 and H2 httpsProxy tunnel paths.
func proxyConnectErrorMessage(resp: HttpResponse, logger: Logger): String {
    let msg = StringBuilder()
    msg.append("proxy CONNECT failed: ${resp.status}")
    if (let Some(reason) <- STATUS_TEXT.get(resp.status)) {
        msg.append(" ${reason}")
    }
    if (!resp.headers.get("proxy-authenticate").isEmpty()) {
        msg.append(", proxy-authenticate: ")
        msg.append(String.join(resp.headers.get("proxy-authenticate").toArray(), delimiter: ", "))
    }
    try {
        resp.close()
    } catch (e: Exception) {
        httpLogWarn(logger, "[proxyConnectErrorMessage] failed to close the CONNECT error response: ${e}")
    }
    return msg.toString()
}

func sanitizeForLog(data: Array<UInt8>, maxLen!: Int64 = DEFAULT_LOG_LENTH): String {
    let result = StringBuilder()
    let len = min(data.size, maxLen)
    for (i in 0..len) {
        let b = data[i]
        if (b >= 0x20 && b != 0x7F) { // 0x20=SPACE (space character), 0x7F=DEL (delete character)
            result.append(Rune(b))
        } else {
            result.append('.')
        }
    }
    let sanitized = result.toString()
    if (data.size > maxLen) {
        return "${sanitized}... (truncated, ${data.size} bytes total)"
    }
    return sanitized
}
