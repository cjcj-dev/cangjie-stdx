/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.*
import std.io.*
import std.convert.Parsable

let stringTable: HashMap<Str, String> = HashMap<Str, String>(
    [
        (Str("host"), "host"),
        (Str("connection"), "connection"),
        (Str("upgrade-insecure-requests"), "upgrade-insecure-requests"),
        (Str("user-agent"), "user-agent"),
        (Str("accept"), "accept"),
        (Str("accept-encoding"), "accept-encoding"),
        (Str("accept-language"), "accept-language"),
        (Str("authority"), "authority"),
        (Str("method"), "method"),
        (Str("path"), "path"),
        (Str("scheme"), "scheme"),
        (Str("status"), "status"),
        (Str("accept-charset"), "accept-charset"),
        (Str("accept-ranges"), "accept-ranges"),
        (Str("access-control-allow-origin"), "access-control-allow-origin"),
        (Str("age"), "age"),
        (Str("authorization"), "authorization"),
        (Str("cache-control"), "cache-control"),
        (Str("content-disposition"), "content-disposition"),
        (Str("content-encoding"), "content-encoding"),
        (Str("content-language"), "content-language"),
        (Str("content-length"), "content-length"),
        (Str("content-location"), "content-location"),
        (Str("content-range"), "content-range"),
        (Str("content-type"), "content-type"),
        (Str("cookie"), "cookie"),
        (Str("date"), "date"),
        (Str("etag"), "etag"),
        (Str("expect"), "expect"),
        (Str("expires"), "expires"),
        (Str("from"), "from"),
        (Str("if-match"), "if-match"),
        (Str("if-modified-since"), "if-modified-since"),
        (Str("if-none-match"), "if-none-match"),
        (Str("if-range"), "if-range"),
        (Str("if-unmodified-since"), "if-unmodified-since"),
        (Str("last-modified"), "last-modified"),
        (Str("link"), "link"),
        (Str("location"), "location"),
        (Str("max-forwards"), "max-forwards"),
        (Str("proxy-authenticate"), "proxy-authenticate"),
        (Str("proxy-authorization"), "proxy-authorization"),
        (Str("range"), "range"),
        (Str("referer"), "referer"),
        (Str("refresh"), "refresh"),
        (Str("retry-after"), "retry-after"),
        (Str("server"), "server"),
        (Str("set-cookie"), "set-cookie"),
        (Str("strict-transport-security"), "strict-transport-security"),
        (Str("transfer-encoding"), "transfer-encoding"),
        (Str("vary"), "vary"),
        (Str("via"), "via"),
        (Str("www-authenticate"), "www-authenticate")
    ]
)

func getString(str: Str): String {
    if (let Some(object) <- stringTable.get(str)) {
        return object
    }
    return str.toString()
}

// Validate and fold a caller-owned field name in one scan. Lowercase names
// borrow the immutable String. Only allocate after the first uppercase byte.
func toLowerCaseStr(str: String): Str {
    if (str == "Content-Type" || str == "content-type") {
        return Str("content-type")
    }
    var name = Str(str)
    if (name.isEmpty()) {
        throw HttpException("Invalid header name: '${str}'.")
    }
    var copied = false
    for (i in 0..name.size) {
        let b = name[i]
        if (!isHttpTokenByte(b)) {
            throw HttpException("Invalid header name: '${str}'.")
        }
        if (b.isAsciiUpperCase()) {
            if (!copied) {
                name = name.clone()
                copied = true
            }
            name.raw[i] = b + (b'a' - b'A')
        }
    }
    return name
}

extend String {
    /**
     * To determine whether values contains target.
     * Values is caseInsensitive, target should consist of lower cases.
     */
    func caseInsensitiveMatchOne(values: ArrayList<String>) {
        for (value in values) {
            if (value.toAsciiLower() == this) {
                return true
            }
        }
        return false
    }

    func caseInsensitiveMatchAll(values: ArrayList<String>) {
        if (values.isEmpty()) {
            return false
        }
        for (value in values) {
            if (value.toAsciiLower() != this) {
                return false
            }
        }
        return true
    }

    func matchAll(values: ArrayList<String>) {
        if (values.isEmpty()) {
            return false
        }
        for (value in values) {
            if (value != this) {
                return false
            }
        }
        return true
    }

    func ifEmpty(s: String): String {
        return if (this.isEmpty()) {
            s
        } else {
            this
        }
    }

    func hasUpper(): Bool {
        return Str(this).hasUpper()
    }
}

/* make sure duration >= zero */
func checkDuration(d: Duration): Duration {
    if (d < Duration.Zero) {
        return Duration.Zero
    } else {
        return d
    }
}

func sizeOf(inputStream: InputStream): ?Int64 {
    match (inputStream) {
        case s: Seekable =>
            if (s.length >= 0) {
                return s.length
            }
            return None
        case _ => return None
    }
}

func isTokenString(str: String): Bool {
    return Str(str).isValidToken()
}

func checkValueBytes(b: Byte): Bool {
    return (b >= 0x20u8 || b == 0x09u8) && b != 0x7fu8
}

func splitValuesByComma(values: Collection<String>): ArrayList<String> {
    let res = ArrayList<String>()
    for (value in values) {
        for (v in value.split(",")) {
            v.trimAscii() |> {
                s: String => if (!s.isEmpty()) {
                    res.add(s)
                }
            }
        }
    }
    return res
}

func min(a: Int64, b: Int64): Int64 {
    if (a < b) {
        return a
    }
    return b
}

// RFC 9110 8.6: Content-Length = 1*DIGIT. Int64.tryParse also accepts a sign and '_' separators.
private func isDecimalDigits(s: String): Bool {
    for (b in s) {
        if (b < b'0' || b > b'9') {
            return false
        }
    }
    return !s.isEmpty()
}

func checkCl(hv: HeaderValue, headers: HttpHeaders): Int64 {
    let clStr = checkFirstClStr(hv.single) ?? throw HttpException("Invalid content-length value.")
    let text = if (clStr.size == hv.single.size) { hv.single } else { clStr.toString() }
    if (!isDecimalDigits(text)) {
        throw HttpException("Invalid content-length value.")
    }
    if (text.size > 1 && text[0] == b'0') {
        throw HttpException("Invalid content-length: contains leading zeros.")
    }
    let cl = Int64.tryParse(text) ?? throw HttpException("Invalid content-length value.")
    for (i in 0..hv.extra.size) {
        checkOtherClStr(hv.extra[i], clStr)
    }
    if (!hv.isSingle() || text.size != hv.single.size) {
        headers.setKnown(HDR_CONTENT_LENGTH, text)
    }
    return cl
}

func checkCl(headers: HttpHeaders): ?Int64 {
    if (let Some(hv) <- headers.getInternal("content-length")) {
        return checkCl(hv, headers)
    }
    return None
}

func checkFirstClStr(cl: String): ?Str {
    let clStr = Str(cl)
    let first = clStr.splitFirst(SYMBOL_COMMA) ?? return None
    let trim = first.trim()
    if (first.size < cl.size) {
        checkOtherClStr(cl[first.size + 1..], trim)
    }
    return trim
}

func checkOtherClStr(cl: String, first: Str): Unit {
    if (!Str(cl).splitAllMatch(SYMBOL_COMMA, {v => v.trim() == first})) {
        throw HttpException("Invalid content-length: values are inconsistent.")
    }
}

func removeSensitiveHeaders(headers: HttpHeaders): Unit {
    headers.del("authorization")
    headers.del("proxy-authenticate")
    headers.del("proxy-authorization")
    headers.del("www-authenticate")
    headers.del("cookie2")
    headers.del("cookie")
}

func validateSend(req: HttpRequest, closed: Bool): Unit {
    if (closed) {
        throw HttpException("Client is already closed.")
    }
    // websocket can be upgraded only by using the upgradeFromClient method.
    if (req.headers.getFirst("upgrade").isSome()) {
        throw HttpException("Upgrade header requires using upgrade() or upgradeFromClient() method.")
    }
    if (req.method == "CONNECT") {
        throw HttpException("CONNECT request requires using connect() method.")
    }
    // a client must not send content in a TRACE request.
    // RFC 9110 9.3.8.
    if (req.method == "TRACE" && !(req.body is HttpEmptyBody)) {
        throw HttpException("TRACE request cannot contain content.")
    }
}
