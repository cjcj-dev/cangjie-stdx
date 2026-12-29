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
import std.sync.AtomicOptionReference

const HDR_HOST = 0
const HDR_CONNECTION = 1
const HDR_CONTENT_LENGTH = 2
const HDR_TRANSFER_ENCODING = 3
const HDR_CONTENT_TYPE = 4
const HDR_ACCEPT = 5
const HDR_DATE = 6
const HDR_USER_AGENT = 7
const HDR_EXPECT = 8
const HDR_TRAILER = 9
const HDR_UPGRADE = 10
const HDR_KEEP_ALIVE = 11
const HDR_COOKIE = 12
const HDR_AUTHORIZATION = 13
const HDR_PROXY_CONNECTION = 14
const HDR_TE = 15
const HDR_CUSTOM = -1
let headerNames = [
    "host", "connection", "content-length", "transfer-encoding", "content-type", "accept", "date",
    "user-agent", "expect", "trailer", "upgrade", "keep-alive", "cookie", "authorization", "proxy-connection", "te"
]

/**
 * HttpHeaders indicates all key-value pairs in the HTTP message field-line.
 *
 * Field line. RFC 9110 says:
 * HTTP uses fields to provide data in the form of extensible name/value pairs with a registered name namespace.
 * For Example, this section:
 * Example-Field: Foo, Bar
 * key: Example-Field, value: Foo, Bar
 * field-name = token
 *              token = 1*tchar
 *              tchar = "!" / "#" / "$" / "%" / "&" / "'" / "*"
 *                      / "+" / "-" / "." / "^" / "_" / "`" / "|" / "~"
 *                      / DIGIT / ALPHA
 *                      ; any VCHAR, except delimiters (DQUOTE and "(),/:;<=>?@[\]{}")
 *
 * A field value does not include leading or trailing whitespace.
 * In any production that uses the list construct, a sender MUST NOT generate empty list elements.
 */
let SET_COOKIE_STR = Str("set-cookie")

public class HttpHeaders <: Iterable<(String, Collection<String>)> {
    var map = HashMap<Str, HeaderValue>(DEFAULT_HEADER_CAPACITY)

    func reset(): Unit {
        map.clear()
    }

    /**
     * Adds a specified key-value pair to the HttpHeaders.
     * If value is an empty String or contains only space elements, it will not be added.
     *
     * @param name the field name.
     * @param value the field value.
     *
     * @throws HttpException, if field name or value invalid.
     */
    public func add(name: String, value: String): Unit {
        let id = Str(name).headerId()
        let key = if (id >= 0) { Str(headerNames[id]) } else { toLowerCaseStr(name) }
        let trimmed = checkFieldValue(value)
        if (!trimmed.isEmpty()) {
            add(key, trimmed)
        }
    }

    // Internal callers supply validated, lowercase names with stable storage.
    func add(name: Str, value: String): Unit {
        if (let Some(hv) <- map.get(name)) {
            hv.add(value)
        } else {
            set(name, value)
        }
    }

    func set(name: Str, value: String): Unit {
        map.add(name, HeaderValue(value))
    }

    /**
     * Sets the specified key-value pair to the HttpHeaders.
     * If the specified headers contains the name in this headers fieldMap, the key-value pair in this headers fieldMap is overwritten.
     * If value is an empty String or contains only space elements, it will not be added.
     *
     * @param name the field name.
     * @param value the field value.
     *
     * @throws HttpException if field name or value invalid.
     */
    public func set(name: String, value: String): Unit {
        let id = Str(name).headerId()
        let key = if (id >= 0) { Str(headerNames[id]) } else { toLowerCaseStr(name) }
        let trimmed = checkFieldValue(value)
        if (!trimmed.isEmpty()) {
            set(key, trimmed)
        }
    }

    /**
     * Gets the collection of values to the specified key.
     *
     * @param name the field name, case insensitive.
     *
     * @return collection of values to the specified key, if the specified key does not exist, return empty collection.
     */
    public func get(name: String): Collection<String> {
        map.get(Str(name)) ?? ArrayList<String>(0)
    }

    /**
     * Gets the first value of the specified key.
     *
     * @param name the field name, case insensitive.
     *
     * @return first value to the specified key, if the specified key does not exist, return None.
     */
    @Frozen
    public func getFirst(name: String): ?String {
        map.get(Str(name))?.single
    }

    /**
     * Deletes the specified key-value pair.
     *
     * @param name the field name, case insensitive.
     */
    public func del(name: String): Unit {
        map.remove(Str(name))
    }

    /**
     * Traverse all elements in the header.
     *
     * @return Iterator of key value pairs.
     */
    public func iterator(): Iterator<(String, Collection<String>)> {
        HttpHeadersIterator(map.iterator())
    }

    /**
     * Whether the header is empty.
     *
     * @return whether the header is empty.
     */
    @Frozen
    public func isEmpty(): Bool {
        return map.isEmpty()
    }

    func toString(): String {
        var buf = StringBuilder()
        writeTo(buf)
        return buf.toString()
    }

    // Older optimized SDK consumers call the concrete overload directly.
    func writeTo(buf: StringBuilder): Unit {
        writeTo<StringBuilder>(buf)
    }

    func writeTo<T>(buf: T): Unit where T <: HeaderBuffer {
        writeTo(buf, "")
    }

    func writeTo(buf: StringBuilder, exclude: String): Unit {
        writeTo<StringBuilder>(buf, exclude)
    }

    // serialize headers while skipping the excluded field name
    // (case insensitive), leaving the headers object itself untouched
    func writeTo<T>(buf: T, exclude: String): Unit where T <: HeaderBuffer {
        let hasExclude = !exclude.isEmpty()
        let excludeStr = if (hasExclude) { Str(exclude) } else { Str.empty }
        for ((n, v) in map) {
            if (hasExclude && n == excludeStr) {
                continue
            }
            if (n == SET_COOKIE_STR) {
                buf.append("set-cookie: ")
                buf.append(v.single)
                buf.append("\r\n")
                for (i in 0..v.extra.size) {
                    buf.append(n)
                    buf.append(": ")
                    buf.append(v.extra[i])
                    buf.append("\r\n")
                }
            } else {
                buf.append(n)
                buf.append(": ")
                v.writeTo(buf)
                buf.append("\r\n")
            }
        }
        buf.append("\r\n")
    }

    func getInternal(name: String): ?HeaderValue {
        map.get(Str(name))
    }

    func addAll(headers: HttpHeaders): Unit {
        for ((n, hv) in headers.map) {
            for (v in hv) {
                add(n, v)
            }
        }
    }

    func clone(): HttpHeaders {
        let headers = HttpHeaders()
        for ((n, v) in map) {
            headers.map.add(n, v.clone())
        }
        return headers
    }

    func clear(): Unit {
        map.clear()
    }

    // Retain the entry point called by clients optimized against the SDK.
    func checkField(name: String, value: String): Bool {
        if (name.isEmpty() || !Str(name).isValidToken()) {
            throw HttpException("Invalid header name: '${name}'.")
        }
        if (!Str(value).isValidHeaderValue()) {
            throw HttpException("Invalid header value: '${value}'.")
        }
        return !value.isEmpty()
    }

    private func checkFieldValue(value: String): String {
        let trimmed = value.trimAscii()
        if (!Str(trimmed).isValidHeaderValue()) {
            throw HttpException("Invalid header value: '${trimmed}'.")
        }
        return trimmed
    }
}

class HttpHeadersIterator <: Iterator<(String, Collection<String>)> {
    HttpHeadersIterator(let iter: HashMapIterator<Str, HeaderValue>) {}

    public func next(): Option<(String, Collection<String>)> {
        return match (iter.next()) {
            case Some((k, v)) => (getString(k), v)
            case None => None
        }
    }
}

let emptyList = ArrayList<String>(0)

class HeaderValue <: Collection<String> {
    var _single: String
    var _extra: ArrayList<String> = emptyList

    init(s: String) {
        _single = s
    }

    prop single: String {
        get() {
            _single
        }
    }

    prop extra: ArrayList<String> {
        get() {
            _extra
        }
    }

    func isSingle(): Bool {
        _extra.isEmpty()
    }

    func add(v: String): Unit {
        if (_extra.isEmpty()) {
            _extra = ArrayList<String>(1)
        }
        _extra.add(v)
    }

    func splitAnyMatch(b: Byte, v: String): Bool {
        splitAnyMatch(b, Str(v))
    }

    func splitAnyMatch(b: Byte, v: Str): Bool {
        if (Str(_single).splitAnyMatch(b, v)) {
            return true
        }
        for (i in 0.._extra.size where Str(_extra[i]).splitAnyMatch(b, v)) {
            return true
        }
        return false
    }

    func splitAllMatch(b: Byte, fn: (Str) -> Bool): Bool {
        if (!Str(_single).splitAllMatch(b, fn)) {
            return false
        }
        for (i in 0.._extra.size where !Str(_extra[i]).splitAllMatch(b, fn)) {
            return false
        }
        return true
    }

    func toString(): String {
        var buf = StringBuilder()
        writeTo(buf)
        return buf.toString()
    }

    // Older optimized SDK consumers call the concrete overload directly.
    func writeTo(buf: StringBuilder): Unit {
        writeTo<StringBuilder>(buf)
    }

    func writeTo<T>(buf: T): Unit where T <: HeaderBuffer {
        buf.append(_single)
        for (i in 0.._extra.size) {
            buf.append(",")
            buf.append(_extra[i])
        }
    }

    func clone(): HeaderValue {
        var hv = HeaderValue(_single)
        if (!_extra.isEmpty()) {
            hv._extra = _extra.clone()
        }
        return hv
    }

    public prop size: Int64 {
        get() {
            _extra.size + 1
        }
    }

    public func isEmpty(): Bool {
        _single.isEmpty()
    }

    public func iterator(): Iterator<String> {
        HeaderValueIterator(this)
    }

    public func removeLastValue(): Unit {
        if (!_extra.isEmpty()) {
            // remove from extra
            let lastValues = _extra[_extra.size - 1]
            match (lastValues.lastIndexOf(b',')) {
                case Some(idx) => _extra[_extra.size - 1] = lastValues[..idx]
                case None => _extra.remove(at: _extra.size - 1) // remove the last values
            }
            return
        }
        // clear the single value
        match (_single.lastIndexOf(b',')) {
            case Some(idx) => _single = _single[..idx]
            case None => _single = "" // remove the last values
        }
        return
    }
}

class HeaderValueIterator <: Iterator<String> {
    var pos = -2

    HeaderValueIterator(var hv: HeaderValue) {}

    public func next(): ?String {
        if (pos == -2) {
            pos++
            return hv.single.toString()
        }
        if (pos < hv.extra.size - 1) {
            pos++
            return hv.extra[pos].toString()
        }
        return None
    }
}

// SDK clients can inline the frozen HttpHeaders.getFirst and isEmpty
// methods, which read the map directly. For bodyless HTTP/1 requests the
// internal empty stream owns the parsed fields. Only publish a regular
// HttpHeaders, never a partially populated map. Each request owns its own
// storage even if a handler keeps the request after returning.
class Http1Message <: SeekableInputStream {
    public prop length: Int64 {
        get() { 0 }
    }

    public func seek(_: SeekPosition): Int64 {
        0
    }

    public func read(_: Array<Byte>): Int64 {
        0
    }

    private var present = 0
    private var order = VArray<Byte, $16>(repeat: 0)
    private var count = 0
    private var repeated: ?Array<?HeaderValue> = None
    private let published = AtomicOptionReference<HttpHeaders>()
    private var host = ""
    private var connection = ""
    private var contentLength = ""
    private var transferEncoding = ""
    private var contentType = ""
    private var accept = ""
    private var date = ""
    private var userAgent = ""
    private var expect = ""
    private var trailer = ""
    private var upgrade = ""
    private var keepAlive = ""
    private var cookie = ""
    private var authorization = ""
    private var proxyConnection = ""
    private var te = ""

    func has(id: Int64): Bool {
        (present & (1 << id)) != 0
    }

    func simpleRequest(): Bool {
        const SPECIAL = (1 << HDR_CONTENT_LENGTH) | (1 << HDR_TRANSFER_ENCODING) |
            (1 << HDR_TRAILER) | (1 << HDR_EXPECT)
        return published.load().isNone() && (present & SPECIAL) == 0
    }

    func single(id: Int64): String {
        return match {
            case id == HDR_HOST => host
            case id == HDR_CONNECTION => connection
            case id == HDR_CONTENT_LENGTH => contentLength
            case id == HDR_TRANSFER_ENCODING => transferEncoding
            case id == HDR_CONTENT_TYPE => contentType
            case id == HDR_ACCEPT => accept
            case id == HDR_DATE => date
            case id == HDR_USER_AGENT => userAgent
            case id == HDR_EXPECT => expect
            case id == HDR_TRAILER => trailer
            case id == HDR_UPGRADE => upgrade
            case id == HDR_KEEP_ALIVE => keepAlive
            case id == HDR_COOKIE => cookie
            case id == HDR_AUTHORIZATION => authorization
            case id == HDR_PROXY_CONNECTION => proxyConnection
            case id == HDR_TE => te
            case _ => throw IllegalArgumentException("Invalid header slot.")
        }
    }

    func multiple(id: Int64): ?HeaderValue {
        if (let Some(values) <- repeated) {
            return values[id]
        }
        return None
    }

    private func insert(id: Int64, value: String): Unit {
        order[count] = Byte(id)
        count++
        present |= 1 << id
        match {
            case id == HDR_HOST => host = value
            case id == HDR_CONNECTION => connection = value
            case id == HDR_CONTENT_LENGTH => contentLength = value
            case id == HDR_TRANSFER_ENCODING => transferEncoding = value
            case id == HDR_CONTENT_TYPE => contentType = value
            case id == HDR_ACCEPT => accept = value
            case id == HDR_DATE => date = value
            case id == HDR_USER_AGENT => userAgent = value
            case id == HDR_EXPECT => expect = value
            case id == HDR_TRAILER => trailer = value
            case id == HDR_UPGRADE => upgrade = value
            case id == HDR_KEEP_ALIVE => keepAlive = value
            case id == HDR_COOKIE => cookie = value
            case id == HDR_AUTHORIZATION => authorization = value
            case id == HDR_PROXY_CONNECTION => proxyConnection = value
            case id == HDR_TE => te = value
            case _ => throw IllegalArgumentException("Invalid header slot.")
        }
    }

    func add(name: Str, id: Int64, value: String): Unit {
        if (id < 0 || published.load().isSome()) {
            headers().add(name, value)
        } else if (!has(id)) {
            insert(id, value)
        } else {
            if (repeated.isNone()) {
                repeated = Array<?HeaderValue>(headerNames.size, repeat: None)
            }
            let values = repeated.getOrThrow()
            let hv = values[id] ?? HeaderValue(single(id))
            hv.add(value)
            values[id] = hv
        }
    }

    func headers(): HttpHeaders {
        if (let Some(h) <- published.load()) {
            return h
        }
        let h = HttpHeaders()
        for (i in 0..count) {
            let id = Int64(order[i])
            h.map.add(Str(headerNames[id]), multiple(id) ?? HeaderValue(single(id)))
        }
        if (published.compareAndSwap(None, h)) {
            return h
        }
        return published.load().getOrThrow()
    }

    func connectionContains(token: String): Bool {
        if (let Some(h) <- published.load()) {
            return h.getInternal("connection")?.splitAnyMatch(SYMBOL_COMMA, token) ?? false
        }
        if (let Some(hv) <- multiple(HDR_CONNECTION)) {
            return hv.splitAnyMatch(SYMBOL_COMMA, token)
        }
        return has(HDR_CONNECTION) && Str(connection).splitAnyMatch(SYMBOL_COMMA, Str(token))
    }
}
