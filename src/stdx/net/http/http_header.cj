/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.*
import std.math.trailingZeros

// A zero-length array cannot be grown by callers of get().
private let emptyHeaderValues: Collection<String> = Array<String>()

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

// Join the separator once for every named slot, for both text and wire output.
private let fieldPrefixes = Array<Str>(headerNames.size, {i => Str(headerNames[i] + ": ")})
let WIRE_CONTENT_LENGTH_PREFIX = Str("content-length: ")
let WIRE_CONN_KEEP_ALIVE = Str("connection: keep-alive\r\n")
let WIRE_CRLF = Str("\r\n")

const HOP_FIELDS = (1 << HDR_CONNECTION) | (1 << HDR_PROXY_CONNECTION) | (1 << HDR_KEEP_ALIVE) |
    (1 << HDR_TE) | (1 << HDR_TRANSFER_ENCODING) | (1 << HDR_UPGRADE)

// Offsets and pre-resolved known header slot ID into a single READ_CHUNK_SIZE window.
// Scratch contains no references to request data and is overwritten on every scan.
struct FieldSpan {
    FieldSpan(let colon: UInt16, let beg: UInt16, let last: UInt16, let end: UInt16, let id: Int8) {}

    // Offsets are relative to start, and end is the largest. None means they do not fit in 16 bits.
    static func of(start: Int64, colon: Int64, beg: Int64, last: Int64, end: Int64, id: Int64): ?FieldSpan {
        if (end - start > 0xFFFF) {
            return None
        }
        return FieldSpan(UInt16(colon - start), UInt16(beg - start), UInt16(last - start), UInt16(end - start), Int8(id))
    }
}

// An owned request head and offsets, never the reader's reusable span window.
// First-value lookups need neither a map nor normalized extension names.
// All collection views and mutations use the ordinary, fully expanded slots.
struct RequestFields {
    RequestFields(let text: String, let start: Int64, let spans: Array<FieldSpan>,
        let mask: UInt64, let persistent: Bool) {}

    func first(name: Str): ?String {
        let id = name.headerId()
        if (id >= 0 && (mask & (1u64 << UInt64(id))) == 0u64) {
            return None
        }
        var pos = start
        for (field in spans) {
            if (Int64(field.id) == id && field.beg < field.last &&
                (id >= 0 || name == Str(text[pos..Int64(field.colon)]))) {
                return text[Int64(field.beg)..Int64(field.last)]
            }
            pos = Int64(field.end) + 2
        }
        return None
    }
}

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
    private var pending: ?RequestFields = None

    func initRequestFields(fields: RequestFields): Unit {
        pending = fields
        headerMask = fields.mask
    }

    private func expand(): Unit {
        let fields = pending ?? return ()
        pending = None
        var pos = fields.start
        for (field in fields.spans) {
            if (field.beg < field.last) {
                let value = fields.text[Int64(field.beg)..Int64(field.last)]
                let id = Int64(field.id)
                if (id >= 0) {
                    addKnown(id, value)
                } else {
                    let key = fields.text[pos..Int64(field.colon)]
                    add(Str(stringTable.get(Str(key)) ?? key.toAsciiLower()), id, value)
                }
            }
            pos = Int64(field.end) + 2
        }
    }

    // VArray cannot hold GC references. Keep the references in the object
    // and walk only populated slots when serializing or clearing headers.
    private var present = 0
    var headerMask: UInt64 = 0u64
    private var overflow: ?HashMap<Str, HeaderValue> = None
    private var host: ?HeaderValue = None
    private var connection: ?HeaderValue = None
    // Defer the String and collection until a caller actually reads the
    // generated field. Explicit lengths still go through normal validation.
    private var generatedLength: Int64 = -1
    private var contentLength: ?HeaderValue = None
    private var transferEncoding: ?HeaderValue = None
    private var contentType: ?HeaderValue = None
    private var accept: ?HeaderValue = None
    private var date: ?HeaderValue = None
    private var userAgent: ?HeaderValue = None
    private var expect: ?HeaderValue = None
    private var trailer: ?HeaderValue = None
    private var upgrade: ?HeaderValue = None
    private var keepAlive: ?HeaderValue = None
    private var cookie: ?HeaderValue = None
    private var authorization: ?HeaderValue = None
    private var proxyConnection: ?HeaderValue = None
    private var te: ?HeaderValue = None

    prop map: HeaderEntries {
        get() { HeaderEntries(this) }
    }

    func hasAny(mask: Int64): Bool {
        expand()
        (present & mask) != 0
    }

    func simpleRequest(): Bool {
        const SPECIAL = (1 << HDR_CONTENT_LENGTH) | (1 << HDR_TRANSFER_ENCODING) |
            (1 << HDR_TRAILER) | (1 << HDR_EXPECT)
        return !hasAny(SPECIAL)
    }

    func setGeneratedLength(length: Int64): Unit {
        expand()
        contentLength = None
        generatedLength = length
        present |= 1 << HDR_CONTENT_LENGTH
        headerMask |= HDR_MASK_CONTENT_LENGTH
    }

    func setResponseFields(persistence: String, timestamp: String, length: Int64): Unit {
        expand()
        connection = HeaderValue(persistence)
        date = HeaderValue(timestamp)
        setGeneratedLength(length)
        let bits = (1 << HDR_CONNECTION) | (1 << HDR_DATE)
        present |= bits
        headerMask |= UInt64(bits)
    }

    func connectionContains(token: String): Bool {
        if (let Some(fields) <- pending) {
            if (token == "close") {
                return !fields.persistent
            }
            expand()
        }
        if (let Some(hv) <- connection) {
            if (hv.isSingle() && (hv.single == "keep-alive" || hv.single == "close")) {
                return hv.single == token
            }
            return hv.splitAnyMatch(SYMBOL_COMMA, token)
        }
        return false
    }

    func simpleResponse(): Bool {
        // All application fields are allowed. Only explicit framing or
        // hop-by-hop fields need additional validation before generation.
        !hasAny(HOP_FIELDS | (1 << HDR_CONTENT_LENGTH))
    }

    func slot(id: Int64): ?HeaderValue {
        expand()
        return expandedSlot(id)
    }

    private func expandedSlot(id: Int64): ?HeaderValue {
        return match {
            case id == HDR_HOST => host
            case id == HDR_CONNECTION => connection
            case id == HDR_CONTENT_LENGTH =>
                if (generatedLength >= 0) {
                    contentLength = HeaderValue(generatedLength.toString())
                    generatedLength = -1
                }
                contentLength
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

    private func store(id: Int64, value: ?HeaderValue): Unit {
        match {
            case id == HDR_HOST => host = value
            case id == HDR_CONNECTION => connection = value
            case id == HDR_CONTENT_LENGTH =>
                generatedLength = -1
                contentLength = value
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

    func reset(): Unit {
        pending = None
        while (present != 0) {
            store(trailingZeros(present), None)
            present &= present - 1
        }
        headerMask = 0u64
        overflow = None
    }

    func entries(): HeaderEntriesIterator {
        expand()
        HeaderEntriesIterator(this, present, overflow?.iterator())
    }

    func lookup(name: Str, id: Int64): ?HeaderValue {
        expand()
        if (id < 0) {
            return overflow?.get(name) ?? None
        }
        return if ((present & (1 << id)) != 0) { expandedSlot(id) } else { None }
    }

    func put(name: Str, id: Int64, value: HeaderValue): Unit {
        expand()
        if (id >= 0) {
            store(id, value)
            present |= 1 << id
            headerMask |= 1u64 << UInt64(id)
        } else {
            if (overflow.isNone()) {
                overflow = HashMap<Str, HeaderValue>()
            }
            overflow.getOrThrow().add(name, value)
            let (_, bits) = identifyHeaderSlice(name.raw, 0, name.size)
            headerMask |= bits
        }
    }

    func remove(name: Str): Unit {
        expand()
        let id = name.headerId()
        if (id >= 0) {
            store(id, None)
            present &= !(1 << id)
            headerMask &= !(1u64 << UInt64(id))
        } else {
            overflow?.remove(name)
            let (_, bits) = identifyHeaderSlice(name.raw, 0, name.size)
            headerMask &= !(bits & !HDR_MASK_CUSTOM)
            if (overflow?.isEmpty() ?? true) {
                headerMask &= !HDR_MASK_CUSTOM
            }
        }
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
        let key = if (id >= 0) { Str.empty } else { toLowerCaseStr(name) }
        let trimmed = checkFieldValue(value)
        if (!trimmed.isEmpty()) {
            if (id >= 0) {
                addKnown(id, trimmed)
            } else {
                add(key, id, trimmed)
            }
        }
    }

    // Internal callers supply validated, lowercase names with stable storage.
    func add(name: Str, value: String): Unit {
        add(name, name.headerId(), value)
    }

    func add(name: Str, id: Int64, value: String): Unit {
        if (let Some(hv) <- lookup(name, id)) {
            hv.add(value)
        } else {
            put(name, id, HeaderValue(value))
        }
    }

    // Only for generated fields with a known slot and an already valid value.
    func addKnown(id: Int64, value: String): Unit {
        expand()
        if ((present & (1 << id)) != 0) {
            expandedSlot(id).getOrThrow().add(value)
        } else {
            storeKnown(id, value)
        }
    }

    func setKnown(id: Int64, value: String): Unit {
        expand()
        storeKnown(id, value)
    }

    private func storeKnown(id: Int64, value: String): Unit {
        store(id, HeaderValue(value))
        present |= 1 << id
        headerMask |= 1u64 << UInt64(id)
    }

    func set(name: Str, value: String): Unit {
        put(name, name.headerId(), HeaderValue(value))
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
        let key = if (id >= 0) { Str.empty } else { toLowerCaseStr(name) }
        let trimmed = checkFieldValue(value)
        if (!trimmed.isEmpty()) {
            put(key, id, HeaderValue(trimmed))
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
        getInternal(name) ?? emptyHeaderValues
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
        if (let Some(fields) <- pending) {
            return fields.first(Str(name))
        }
        getInternal(name)?.single
    }

    /**
     * Deletes the specified key-value pair.
     *
     * @param name the field name, case insensitive.
     */
    public func del(name: String): Unit {
        remove(Str(name))
    }

    /**
     * Traverse all elements in the header.
     *
     * @return Iterator of key value pairs.
     */
    public func iterator(): Iterator<(String, Collection<String>)> {
        HttpHeadersIterator(entries())
    }

    /**
     * Whether the header is empty.
     *
     * @return whether the header is empty.
     */
    @Frozen
    public func isEmpty(): Bool {
        return pending.isNone() && present == 0 && (overflow?.isEmpty() ?? true)
    }

    func toString(): String {
        let buf = StringBuilder(128)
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
        expand()
        let hasExclude = !exclude.isEmpty()
        let excludeStr = if (hasExclude) { Str(exclude) } else { Str.empty }
        var bits = present
        let excludedId = if (hasExclude) { excludeStr.headerId() } else { HDR_CUSTOM }
        if (excludedId >= 0) {
            bits &= !(1 << excludedId)
        }
        while (bits != 0) {
            let id = trailingZeros(bits)
            bits &= bits - 1
            if (id == HDR_CONTENT_LENGTH && generatedLength >= 0) {
                buf.appendLength(generatedLength)
                continue
            }
            let value = expandedSlot(id).getOrThrow()
            if (id == HDR_CONNECTION && value.isSingle() && value.single == "keep-alive") {
                buf.append(WIRE_CONN_KEEP_ALIVE)
                continue
            }
            buf.append(fieldPrefixes[id])
            if (value.isSingle()) {
                buf.append(value.single)
            } else if (id == HDR_COOKIE) {
                value.writeTo(buf, "; ")
            } else {
                value.writeTo(buf)
            }
            buf.append(WIRE_CRLF)
        }
        if (let Some(custom) <- overflow) {
            for ((n, v) in custom) {
                if (hasExclude && n == excludeStr) {
                    continue
                }
                buf.append(n)
                buf.append(": ")
                if (n == SET_COOKIE_STR) {
                    buf.append(v.single)
                    for (i in 0..v.extra.size) {
                        buf.append("\r\nset-cookie: ")
                        buf.append(v.extra[i])
                    }
                } else {
                    v.writeTo(buf)
                }
                buf.append("\r\n")
            }
        }
        buf.append("\r\n")
    }

    func getInternal(name: String): ?HeaderValue {
        let key = Str(name)
        lookup(key, key.headerId())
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
        reset()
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
        let s = Str(value)
        if (!s.isValidHeaderValue()) {
            throw HttpException("Invalid header value: '${value}'.")
        }
        let trimmed = s.trim()
        return if (trimmed.size == s.size) { value } else { trimmed.toString() }
    }
}

// A live view for the HTTP/2, trailer and WebSocket paths. It never
// materializes a second copy of the fields.
struct HeaderEntries <: Iterable<(Str, HeaderValue)> {
    HeaderEntries(let headers: HttpHeaders) {}

    func get(name: Str): ?HeaderValue {
        headers.lookup(name, name.headerId())
    }

    func add(name: Str, value: HeaderValue): Unit {
        headers.put(name, name.headerId(), value)
    }

    public func iterator(): HeaderEntriesIterator {
        headers.entries()
    }
}

class HeaderEntriesIterator <: Iterator<(Str, HeaderValue)> {
    HeaderEntriesIterator(let headers: HttpHeaders, var bits: Int64, let custom: ?HashMapIterator<Str, HeaderValue>) {}

    public func next(): ?(Str, HeaderValue) {
        while (bits != 0) {
            let id = trailingZeros(bits)
            bits &= bits - 1
            if (let Some(v) <- headers.slot(id)) {
                return (Str(headerNames[id]), v)
            }
        }
        return custom?.next() ?? None
    }
}

class HttpHeadersIterator <: Iterator<(String, Collection<String>)> {
    HttpHeadersIterator(let iter: HeaderEntriesIterator) {}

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
        if (isSingle()) {
            return _single
        }
        let buf = StringBuilder(_single.size + 32)
        writeTo(buf)
        return buf.toString()
    }

    // Older optimized SDK consumers call the concrete overload directly.
    func writeTo(buf: StringBuilder): Unit {
        writeTo<StringBuilder>(buf)
    }

    func writeTo<T>(buf: T): Unit where T <: HeaderBuffer {
        writeTo(buf, ",")
    }

    func writeTo<T>(buf: T, separator: String): Unit where T <: HeaderBuffer {
        buf.append(_single)
        for (i in 0.._extra.size) {
            buf.append(separator)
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
