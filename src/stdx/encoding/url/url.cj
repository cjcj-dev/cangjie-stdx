/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/**
 * @file The file declares the class URL
 */

package stdx.encoding.url

import std.collection.*
import std.convert.Parsable

/**
 * URL objects can be obtained through parsing functions or constructors.
 * The string to be parsed must comply with RFC3986.
 * [scheme]://[userinfo@hostname:port][path]?[query]#[fragment]
 * or
 * [scheme]:[opaque]?[query]#[fragment]
 *
 * @Since 0.19.5
 */
public class URL <: ToString {
    private var _scheme = String.empty
    private var _opaque = String.empty
    private var _userInfo: ?UserInfo = None
    private var _rawUserInfo: ?UserInfo = None
    private var _host = Host()
    private var _port = String.empty
    private var _path = String.empty
    private var _rawPath = String.empty
    private var _query: ?String = None
    private var _rawQuery: ?String = None
    private var _fragment: ?String = None
    private var _rawFragment: ?String = None
    private var _hasAuthority = false
    /* variables used when parsing raw url */
    private var _rawUrl = String.empty
    private var _portEnd: ?Int64 = None

    @Frozen
    public prop scheme: String {
        get() {
            _scheme
        }
    }

    @Frozen
    public prop opaque: String {
        get() {
            _opaque
        }
    }

    public prop userInfo: UserInfo {
        get() {
            _userInfo ?? UserInfo.empty
        }
    }

    public prop rawUserInfo: UserInfo {
        get() {
            _rawUserInfo ?? UserInfo.empty
        }
    }

    @Frozen
    public prop hostName: String {
        get() {
            _host.hostname
        }
    }

    public prop host: String {
        get() {
            let sb = StringBuilder()
            if (_host.hostType == Host.IPV6) {
                sb.append("[")
                sb.append(_host.hostname)
                sb.append("]")
            } else {
                sb.append(_host.hostname)
            }
            if (_port != String.empty) {
                sb.append(":")
                sb.append(_port)
            }
            return sb.toString()
        }
    }

    @Frozen
    public prop port: String {
        get() {
            _port
        }
    }

    @Frozen
    public prop path: String {
        get() {
            _path
        }
    }

    @Frozen
    public prop rawPath: String {
        get() {
            _rawPath
        }
    }

    public prop query: ?String {
        get() {
            match (_query) {
                case Some(q) => Some(q)
                case None =>
                    if (let Some(rq) <- _rawQuery) {
                        let decoded = if (rq.isEmpty()) {
                            String.empty
                        } else {
                            checkAndDecode(VALID_QUERY, rq)
                        }
                        _query = Some(decoded)
                        return Some(decoded)
                    }
                    return None
            }
        }
    }

    public prop rawQuery: ?String {
        get() {
            _rawQuery
        }
    }

    public prop fragment: ?String {
        get() {
            _fragment
        }
    }

    public prop rawFragment: ?String {
        get() {
            _rawFragment
        }
    }

    public prop queryForm: Form {
        get() {
            getQueryForm()
        }
    }

    private init() {}

    // HTTP has already checked the origin-form path and established that
    // encoding and decoding leave every byte unchanged.
    protected init(simpleOriginPath!: String) {
        _path = simpleOriginPath
        _rawPath = simpleOriginPath
    }

    // cjlint-ignore -start !G.OTH.03
    /**
     * The scheme and host should be lowercase.
     * Ref: https://www.rfc-editor.org/rfc/rfc3986#section-6.2.2.1
     */
    // cjlint-ignore -end
    public init(scheme!: String, hostName!: String, path!: String) {
        verifyInit(scheme, hostName, path)
        if (!scheme.isEmpty()) {
            verifyScheme(scheme)
        }
        this._scheme = scheme.ensureAsciiLower()
        if (hostName.contains(":")) {
            checkIPv6(hostName)
        }
        this._host.hostname = hostName.ensureAsciiLower()
        if (!hostName.isEmpty()) {
            this._hasAuthority = true
        }
        if (!scheme.isEmpty() && !path.isEmpty() && path[0] != b'/') {
            throw UrlSyntaxException("Absolute URL requires an absolute path.")
        }
        this._path = path
        this._rawPath = encode(path, PATH)
    }

    /**
     * Parse the original string into a URL object.
     *
     * @param rawUrl The URL string.
     * @return parsed result of URL obj.
     *
     * @since 0.19.5
     *
     * @throws UrlSyntaxException if there is illegal character in authority,
     * or if URL is empty or invalid,
     * or if the path is begin with two slash characters while authority is not present
     * @throws IllegalArgumentException if there is an invalid utf8 leading code in 'rawUrl'
     */
    public static func parse(rawUrl: String): URL {
        return URL().parseURL(rawUrl)
    }

    /*
     * @throws UrlSyntaxException if URL is empty or invalid,
     * or if the path is begin with two slash characters while authority is not present,
     * or if protocol scheme is missing
     * @throws IllegalArgumentException if there is an invalid utf8 leading code in 'rawUrl'
     */
    private func parseURL(rawUrl: String): URL {
        _rawUrl = rawUrl
        // An origin-form request with only a clean path needs one scan.
        // Delimiters, escapes, backslashes and authority references take
        // the full parser below, preserving validation and error ordering.
        if (rawUrl.size > 1 && rawUrl[0] == b'/' && rawUrl[1] != b'/') {
            let valid = VALID_PATH
            let bytes = unsafe { rawUrl.rawData() }
            var pos = 1
            while (pos < bytes.size && bytes[pos] != b'%' && valid[Int64(bytes[pos])]) {
                pos++
            }
            if (pos == bytes.size) {
                _rawPath = rawUrl
                _path = rawUrl
                return this
            }
            // The query stays raw and is validated when it is first decoded,
            // exactly as in parseQuery. Fragments and backslashes fall through.
            if (bytes[pos] == b'?') {
                var end = pos + 1
                while (end < bytes.size && bytes[end] != b'#' && bytes[end] != b'\\') {
                    end++
                }
                if (end == bytes.size) {
                    let path = rawUrl[0..pos]
                    _rawPath = path
                    _path = path
                    parseQuery(pos + 1, end)
                    return this
                }
            }
        }

        // Reject backslashes in URL to prevent path traversal attacks.
        // Many HTTP servers and browsers treat \ as equivalent to /.
        // A URL like http://example.com/allowed\..\secret would be parsed
        // literally but the server might resolve .. traversals through backslashes.
        // Per WHATWG URL Standard, backslashes should be normalized to /,
        // but we choose to reject them for security.
        if (_rawUrl.contains("\\")) {
            throw UrlSyntaxException(_rawUrl, "Backslash is not allowed in URL.")
        }
        var i = 0
        while (i < _rawUrl.size) {
            match (_rawUrl[i]) {
                case ':' => // find the first part ends with r':', finish parse in this branch
                    parseScheme(i)
                    i++
                    if (i >= _rawUrl.size) {
                        return this
                    }
                    match (_rawUrl[i]) {
                        case '/' =>
                            i++
                            tryParseFromAuthority(i) // the most likely
                        case '?' => parseQuery(i + 1, findFrag(i + 1))
                        case '#' => parseFragment(_rawUrl[i + 1.._rawUrl.size])
                        case _ => _opaque = _rawUrl[i..findQuery(i + 1)]
                    }
                    return this
                case '/' => // find the first part ends with r'/', finish
                    if (i != 0) {
                        parsePath(0, findQuery(i + 1))
                    } else {
                        tryParseFromAuthority(i + 1)
                    }
                    return this
                case '?' => // find the first part ends with r'?', finish
                    if (i != 0) {
                        parsePath(0, i)
                    }
                    parseQuery(i + 1, findFrag(i + 1))
                    return this
                case '#' => // find the first part ends with r'#', finish
                    if (i != 0) {
                        parsePath(0, i)
                    }
                    parseFragment(_rawUrl[i + 1.._rawUrl.size])
                    return this
                case _ => i++ // continue
            }
        }
        parsePath(0, i)
        return this
    }

    private func tryParseFromAuthority(start: Int64): Unit {
        var i = start
        match {
            // scheme:/
            case i >= _rawUrl.size =>
                _rawPath = "/"
                _path = "/"
            // scheme:/...
            case _rawUrl[i] != b'/' => parsePath(i - 1, findQuery(i))
            // scheme://...
            case _ =>
                _hasAuthority = true
                i++
                if (i == _rawUrl.size) {
                    throw UrlSyntaxException(_rawUrl, "Missing authority component.")
                }
                if (_rawUrl[i] != b'[') {
                    parseFromHost(i)
                } else {
                    parseFromIpv6Host(i)
                }
        }
    }

    private func parseFromIpv6Host(start: Int64): Unit {
        var ipv6Mid = -1
        let end = _rawUrl.size
        var i = start + 1
        while (i < end) { // parse and decode ipv6 host
            if (_rawUrl[i] == b']') {
                parseIpv6Host(start, ipv6Mid, i)
                break
            }
            if (_rawUrl[i] == b'%') {
                if (ipv6Mid == -1 && i + 2 < end && _rawUrl[i + 1] == b'2' && _rawUrl[i + 2] == b'5') {
                    ipv6Mid = i
                    i += 3
                    continue
                }
            }
            i++
        }
        if (i == end) {
            throw UrlSyntaxException(_rawUrl[start..], "Missing ']' in host.")
        }
        i++
        if (i == end) {
            return
        }
        match (_rawUrl[i]) { // parse remaining
            case ':' =>
                parsePort(i + 1, findPath(i + 1))
                if (!_portEnd.isNone()) {
                    throw UrlSyntaxException(_rawUrl[i + 1..], "Invalid URL part.")
                }
            case '/' => parsePath(i, findQuery(i + 1))
            case '?' => parseQuery(i + 1, findFrag(i + 1))
            case '#' => parseFragment(_rawUrl[i + 1..end])
            case _ => throw UrlSyntaxException(_rawUrl[start..],
                "Colon required between host and port.")
        }
    }

    private func parseFromHost(start: Int64): Unit {
        var end = _rawUrl.size
        for (i in start..end) {
            match (_rawUrl[i]) {
                case '@' => // finish
                    parseUserInfo(start, i, -1, -1)
                    let next = i + 1
                    match {
                        case end == next => ()
                        case _rawUrl[next] == b'[' => parseFromIpv6Host(next)
                        case _ => parseRegHost(next, findPort(next))
                    }
                    return
                case ':' => return findHostOrPath(i + 1, start, i, i + 1) // finish
                case '/' => parsePath(i, findQuery(i + 1))
                case '?' => parseQuery(i + 1, findFrag(i + 1))
                case '#' => parseFragment(_rawUrl[i + 1..end])
                case _ => continue
            }
            end = i
            break
        }
        parseRegHost(start, end) // finish
    }

    private func findHostOrPath(start: Int64, hostStart: Int64, hostEnd: Int64, portStart: Int64): Unit {
        var i = start
        var end = _rawUrl.size
        while (i < end) {
            match (_rawUrl[i]) {
                case '@' => // there is user info before host, finish
                    parseUserInfo(hostStart, hostEnd, portStart, i)
                    i++
                    match {
                        case i == end => ()
                        case _rawUrl[i] == b'[' => return parseFromIpv6Host(i)
                        case _ => parseRegHost(i, findPort(i))
                    }
                    return
                case '/' => parsePath(i, findQuery(i + 1)) // path after host
                case '?' => parseQuery(i + 1, findFrag(i + 1)) // query after host
                case '#' => parseFragment(_rawUrl[i + 1..end]) // frag after host
                case _ =>
                    i++
                    continue
            }
            break
        }
        parsePort(portStart, i)
        parseRegHost(hostStart, hostEnd)
    }

    private func findPort(start: Int64): Int64 {
        let end = _rawUrl.size
        for (i in start..end) {
            match (_rawUrl[i]) {
                case ':' => parsePort(i + 1, findPath(i + 1))
                case '/' => parsePath(i, findQuery(i + 1))
                case '?' => parseQuery(i + 1, findFrag(i + 1))
                case '#' => parseFragment(_rawUrl[i + 1..end])
                case _ => continue
            }
            return i
        }
        return end
    }

    private func findPath(start: Int64): Int64 {
        let end = _rawUrl.size
        for (i in start..end) {
            match (_rawUrl[i]) {
                case '/' => parsePath(i, findQuery(i + 1))
                case '?' => parseQuery(i + 1, findFrag(i + 1))
                case '#' => parseFragment(_rawUrl[i + 1..end])
                case _ => continue
            }
            return i
        }
        return end
    }

    private func findQuery(start: Int64): Int64 {
        let end = _rawUrl.size
        for (i in start..end) {
            match (_rawUrl[i]) {
                case '?' => parseQuery(i + 1, findFrag(i + 1))
                case '#' => parseFragment(_rawUrl[i + 1..end])
                case _ => continue
            }
            return i
        }
        return end
    }

    private func findFrag(start: Int64): Int64 {
        let end = _rawUrl.size
        for (i in start..end) {
            let b = _rawUrl[i]
            if (b == b'#') {
                parseFragment(_rawUrl[i + 1..end])
                return i
            }
        }
        return end
    }

    /*
     * Parsing scheme
     * 1. The scheme is case-insensitive.
     * 2. The first part of the scheme must be a letter.
     * 3. The symbols available for the scheme can only be selected from alphanumeric and +-.
     *
     * @throws UrlSyntaxException if protocol scheme is missing,
     * or if there is illegal character in URL
     */
    private func parseScheme(end: Int64): Unit {
        _scheme = _rawUrl[..end]
        var arr = unsafe { _scheme.rawData() }
        var isRaw = true
        var b = _rawUrl[0]
        match {
            case b.isAsciiLowerCase() => ()
            case b.isAsciiUpperCase() =>
                _scheme = _scheme.clone() // clone _scheme when it is necessary to modify the Array<Byte> in it
                arr = unsafe { _scheme.rawData() }
                isRaw = false
                arr[0] = b + 32
            case _ => throw UrlSyntaxException(_rawUrl[..end], "Scheme must start with a letter.")
        }
        for (i in end - 1..0 : -1) {
            b = _rawUrl[i]
            match {
                case b.isAsciiUpperCase() =>
                    if (!isRaw) {
                        arr[i] = b + 32
                        continue
                    }
                    _scheme = _scheme.clone()
                    arr = unsafe { _scheme.rawData() }
                    isRaw = false
                    arr[i] = b + 32
                case isByteInSet(b, SCHEME) => ()
                case _ => throw UrlSyntaxException(_rawUrl[..end],
                    "Scheme contains invalid characters: only letters, digits, '+', '-', and '.' allowed.")
            }
        }
    }

    /*
     * Parses the ipv6 host.
     *
     * @throws UrlSyntaxException if IPv6 address in [] is empty,
     * or the character r']' is missing in host, or IPv6 syntax is invalid,
     * or there is illegal character in the authority
     */
    private func parseIpv6Host(start: Int64, mid: Int64, end: Int64): Unit {
        if (end - start <= 1) {
            throw UrlSyntaxException(_rawUrl[start..end], "IPv6 address within brackets is empty.")
        }
        let decoded = StringBuilder(end - start + 1)
        if (mid == -1) {
            decoded.append(checkAndDecode(VALID_IPV6, _rawUrl[start + 1..end]))
        } else {
            decoded.append(checkAndDecode(VALID_IPV6, _rawUrl[start + 1..mid]))
            decoded.append(checkAndDecode(VALID_ZONE, _rawUrl[mid..end]))
        }
        _host.hostname = decoded.toString().ensureAsciiLower()
        checkIPv6(_host.hostname)
    }

    private func parseRegHost(start: Int64, end: Int64): Unit {
        let hostEnd = _portEnd ?? end
        _host.hostname = checkAndDecode(VALID_REG_NAME, _rawUrl[start..hostEnd]).ensureAsciiLower()
        if (_host.hostname.contains(":")) {
            throw UrlSyntaxException(_host.hostname, "IPv6 address requires square brackets.")
        }
        // Validate hostname does not contain control characters (0x00-0x1F, 0x7F)
        // to prevent CRLF injection and other header injection attacks.
        // Similar to Go CVE-2023-29406.
        validateNoControlChars(_host.hostname, "hostname")
    }

    /**
     * Validate that a string does not contain control characters (bytes 0x00-0x1F, 0x7F).
     * Control characters can enable injection attacks like CRLF injection when used
     * in HTTP headers.
     *
     * @param str The string to validate
     * @param context The context for error message (e.g., "hostname")
     * @throws UrlSyntaxException if control characters are found
     */
    private static func validateNoControlChars(str: String, context: String): Unit {
        for (b in str) {
            if ((b >= 0 && b <= 0x1F) || b == 0x7F) {
                throw UrlSyntaxException(str, "Invalid '${context}': contains control characters.")
            }
        }
    }

    /*
     * @throws UrlSyntaxException if there is illegal character in URL
     * @throws IllegalArgumentException if there is an invalid utf8 leading code
     */
    private func parsePath(start: Int64, end: Int64): Unit {
        let rawPath = _rawUrl[start..end]
        // Validate raw path characters, percent-encoding, and UTF-8 before dot-segment
        // normalization so malformed segments like /%GG/../a cannot be erased.
        let decodedRaw = checkAndDecode(VALID_PATH, rawPath)
        // Normalize dot-segments for absolute URIs (RFC 3986 Section 5.2.4)
        // Only normalize if we have a scheme and the path is absolute (starts with /)
        if (!_scheme.isEmpty() && !rawPath.isEmpty() && rawPath[0] == b'/') {
            _rawPath = normalizePath(rawPath)
            if (_rawPath == rawPath) {
                _path = decodedRaw
                return
            }
        } else {
            _rawPath = rawPath
            _path = decodedRaw
            return
        }
        _path = checkAndDecode(VALID_PATH, _rawPath)
    }

    /**
     * Normalize path by removing dot-segments (. and ..) according to RFC 3986 Section 5.2.4.
     *
     * @param path The path to normalize
     * @return The normalized path
     */
    private static func normalizePath(path: String): String {
        // Common absolute paths have no dot segments.
        let raw = unsafe { path.rawData() }
        var i = 1
        while (i < raw.size) {
            if (raw[i] == b'.' && raw[i - 1] == b'/') {
                return removeDotSegments(path)
            }
            i++
        }
        return path
    }

    private func parsePort(start: Int64, end: Int64): Unit {
        _port = _rawUrl[start..end]
        if (_port.isEmpty()) {
            throw UrlSyntaxException(_rawUrl[start..end], "Port is empty.")
        }
        for (b in _port) {
            if (!isByteInSet(b, DIGIT)) {
                throw UrlSyntaxException(_rawUrl[start..end], "Port contains non-digit characters.")
            }
        }
        try {
            let port = Int64.parse(_port)
            if (port <= 0 || port > 65535) {
                throw UrlSyntaxException(_rawUrl[start..end], "Port out of range.")
            }
        } catch (_: Exception) {
            throw UrlSyntaxException(_rawUrl[start..end], "Port out of range.")
        }
    }

    private func parseQuery(start: Int64, end: Int64): Unit {
        _rawQuery = Some(if (start == end) {
            String.empty
        } else {
            _rawUrl[start..end]
        })
    }

    /*
     * @throws UrlSyntaxException if there is illegal character in URL
     */
    private func parseFragment(raw: String): Unit {
        if (raw.size != 0) {
            _fragment = Some(checkAndDecode(VALID_FRAGMENT, raw))
            _rawFragment = Some(raw)
        } else {
            _fragment = Some(String.empty)
            _rawFragment = Some(String.empty)
        }
    }

    /*
     * @throws UrlSyntaxException if there is illegal character in URL
     */
    private func parseUserInfo(nameStart: Int64, nameEnd: Int64, passwordStart: Int64, passwordEnd: Int64): Unit {
        try {
            let name = checkAndDecode(VALID_USERINFO, _rawUrl[nameStart..nameEnd])
            if (name.contains("@")) {
                throw UrlSyntaxException("Userinfo contains an encoded '@' character.")
            }
            if (passwordStart != -1) {
                let password = checkAndDecode(VALID_USERINFO, _rawUrl[passwordStart..passwordEnd]) // cjlint-ignore !G.OTH.02
                if (password.contains("@")) {
                    throw UrlSyntaxException("Userinfo contains an encoded '@' character.")
                }
                _userInfo = UserInfo(name, password)
                _rawUserInfo = UserInfo(_rawUrl[nameStart..nameEnd], _rawUrl[passwordStart..passwordEnd])
            } else {
                _userInfo = UserInfo(name)
                _rawUserInfo = UserInfo(_rawUrl[nameStart..nameEnd])
            }
        } catch (_) {
            throw UrlSyntaxException("Userinfo contains an invalid encoding sequence.")
        }
    }

    private func checkAndDecode(valid: Array<Bool>, raw: String): String {
        let bytes = unsafe { raw.rawData() }
        var i = 0
        while (i < bytes.size && bytes[i] != b'%') {
            if (!valid[Int64(bytes[i])]) {
                throw UrlSyntaxException(raw, "Invalid URL part.")
            }
            i++
        }
        if (i == bytes.size) {
            return raw
        }

        let hex = URL_HEX_DECODE_TABLE
        let out = Array<Byte>(bytes.size, repeat: 0)
        bytes.copyTo(out, 0, 0, i)
        var pos = i
        while (i < bytes.size) {
            let b = bytes[i]
            if (!valid[Int64(b)]) {
                throw UrlSyntaxException(raw, "Invalid URL part.")
            }
            if (b == b'%') {
                if (i + 2 >= bytes.size) {
                    throw UrlSyntaxException(raw, "Invalid URL escape.")
                }
                let hi = hex[Int64(bytes[i + 1])]
                let lo = hex[Int64(bytes[i + 2])]
                if ((hi | lo) >= 16u8) {
                    throw UrlSyntaxException(raw, "Invalid URL escape.")
                }
                let decoded = (hi << 4) | lo
                if (decoded == 0) {
                    throw UrlSyntaxException(raw, "Null byte is not allowed in URL.")
                }
                out[pos] = decoded
                i += 3
            } else {
                out[pos] = b
                i++
            }
            pos++
        }
        return String.fromUtf8(out[..pos])
    }

    private func checkIPv6(host: String) {
        var (_, zone, err) = parseIPv6(host)
        if (err) {
            throw UrlSyntaxException(host, "Invalid IPv6 address.")
        }
        for (b in zone) {
            if (!isByteInSet(b, ZONE)) {
                throw UrlSyntaxException(zone, "Invalid IPv6 zone ID.")
            }
        }
        _host.hostType = Host.IPV6
    }

    private func verifyScheme(scheme: String): Unit {
        /* Back-to-front traversal can reduce boundary checks and improve performance */
        for (i in scheme.size - 1..=0 : -1) {
            if (i == 0) {
                if (!isByteInSet(scheme[i], ALPHA)) {
                    throw UrlSyntaxException(scheme, "Scheme must start with a letter.")
                }
            } else {
                if (!isByteInSet(scheme[i], SCHEME)) {
                    throw UrlSyntaxException(scheme,
                        "Scheme contains invalid characters: only letters, digits, '+', '-', and '.' allowed.")
                }
            }
        }
    }

    private static func verifyInit(scheme: String, hostName: String, path: String): Unit {
        if (scheme.isEmpty() && !hostName.isEmpty()) {
            throw UrlSyntaxException("Hostname exists but scheme is empty.")
        }
        if (!scheme.isEmpty() && hostName.isEmpty() && path.isEmpty()) {
            throw UrlSyntaxException("Scheme exists but hostname and path are empty.")
        }
    }

    private func replaceUserInfo(newUrl: URL, userinfo: String) {
        let tempUserInfo = strToUserInfo(userinfo)
        newUrl._userInfo = tempUserInfo
        newUrl._rawUserInfo = match (tempUserInfo.password()) {
            case Some(i) => UserInfo(encode(tempUserInfo.username(), ENCODE_USERINFO), encode(i, ENCODE_USERINFO))
            case None => UserInfo(encode(tempUserInfo.username(), ENCODE_USERINFO))
        }
    }

    private func strToUserInfo(userinfo: String): UserInfo {
        let symbolPos = userinfo.indexOf(b':') ?? -1
        if (symbolPos >= 0) {
            UserInfo(userinfo[0..symbolPos], userinfo[symbolPos + 1..])
        } else {
            UserInfo(userinfo)
        }
    }

    private func isDigit(str: String): Bool {
        for (i in str) {
            if (!isByteInSet(i, DIGIT)) {
                return false
            }
        }
        return true
    }

    private func replacePath(newUrl: URL, path: String) {
        if (path.isEmpty()) {
            if (!newUrl._scheme.isEmpty() && newUrl._host.hostname.isEmpty()) {
                throw UrlSyntaxException(
                    "Scheme exists but hostname and path are empty.")
            }
            newUrl._path = String.empty
            newUrl._rawPath = String.empty
            return
        }
        if (!newUrl._scheme.isEmpty() && path[0] != b'/') {
            throw UrlSyntaxException("Absolute URL requires an absolute path.")
        }
        newUrl._path = path
        newUrl._rawPath = encode(newUrl._path, PATH)
    }

    private func replaceQuery(newUrl: URL, query: String) {
        if (query.isEmpty()) {
            newUrl._rawQuery = Some(String.empty)
            newUrl._query = Some(String.empty)
        } else {
            newUrl._rawQuery = Some(encode(query, QUERY))
            newUrl._query = Some(query)
        }
    }

    private func replaceFragment(newUrl: URL, fragment: String) {
        if (fragment.isEmpty()) {
            newUrl._rawFragment = Some(String.empty)
            newUrl._fragment = Some(String.empty)
        } else {
            newUrl._fragment = Some(fragment)
            newUrl._rawFragment = Some(encode(fragment, FRAGMENT))
        }
    }

    public func replace(
        scheme!: Option<String> = None,
        userInfo!: Option<String> = None,
        hostName!: Option<String> = None,
        port!: Option<String> = None,
        path!: Option<String> = None,
        query!: Option<String> = None,
        fragment!: Option<String> = None
    ): URL {
        let newUrl = this.shallowCopy()
        if (let Some(v) <- scheme) {
            verifyScheme(v)
            newUrl._scheme = v.ensureAsciiLower()
        }
        if (let Some(v) <- userInfo) {
            replaceUserInfo(newUrl, v)
        }
        if (let Some(v) <- hostName) {
            if (v.contains(":")) {
                newUrl.checkIPv6(v)
            } else {
                newUrl._host.hostType = Host.DOMAIN
            }
            newUrl._host.hostname = v.ensureAsciiLower()
        }
        if (let Some(v) <- port) {
            if (!isDigit(v)) {
                throw UrlSyntaxException("Port number string contains non-digit characters.")
            }
            newUrl._port = v
        }
        if (let Some(v) <- path) {
            replacePath(newUrl, v)
        }
        var noUserInfo = true
        if (let Some(v) <- newUrl._userInfo) {
            if (!v.username().isEmpty() || (v.password().isSome() && !(v.password().getOrThrow().isEmpty()))) {
                noUserInfo = false
            }
        }
        match ((newUrl._scheme.isEmpty(), noUserInfo, newUrl._host.hostname.isEmpty(), newUrl._port.isEmpty(),
            newUrl._path.isEmpty())) {
            case (true, _, false, _, _) => throw UrlSyntaxException("Hostname exists but scheme is empty.")
            case (_, false, true, _, _) => throw UrlSyntaxException(
                "Userinfo exists but hostname is empty.")
            case (_, _, true, false, _) => throw UrlSyntaxException("Port exists but hostname is empty.")
            case (false, _, true, _, true) => throw UrlSyntaxException(
                "Scheme exists but hostname and path are empty.")
            case (false, _, _, _, false) =>
                if (newUrl._path[0] != b'/') {
                    throw UrlSyntaxException("Absolute URL requires an absolute path.")
                }
            case (_, _, _, _, _) => ()
        }
        if (let Some(v) <- query) {
            replaceQuery(newUrl, v)
        }
        if (let Some(v) <- fragment) {
            replaceFragment(newUrl, v)
        }
        return newUrl
    }

    /**
     * Whether the URL is absolute. If the scheme exists, it is an absolute URL.
     *
     * @return true or false
     *
     * @since 0.19.3
     */
    @Frozen
    public func isAbsoluteURL(): Bool {
        return !_scheme.isEmpty()
    }

    /**
     * Generate a Form object based on the key-value pair in the query component.
     * @return the Form that has a parsed query
     *
     * @since 0.19.3
     */
    private func getQueryForm(): Form {
        return match (_rawQuery) {
            case Some(rq) where !rq.isEmpty() => Form(rq)
            case _ => Form()
        }
    }

    /**
     * shallowCopy the URL.
     *
     * @return the new URL obj.
     *
     * @since 0.19.5
     */
    private func shallowCopy(): URL {
        let url = URL()
        url._scheme = _scheme
        url._opaque = _opaque
        if (let Some(v) <- _userInfo) {
            url._userInfo = UserInfo(v.username(), v.password())
        }
        if (let Some(v) <- _rawUserInfo) {
            url._rawUserInfo = UserInfo(v.username(), v.password())
        }
        url._host = _host
        url._port = _port
        url._path = _path
        url._rawPath = _rawPath
        url._query = _query
        url._rawQuery = _rawQuery
        url._fragment = _fragment
        url._rawFragment = _rawFragment
        url._hasAuthority = _hasAuthority
        return url
    }

    /**
     * Create a new URL object based on the base URL and reference URL.
     *
     * @param The initial URL instance.
     * @return The absolute URL instance.
     *
     * @since 0.19.5
     */
    public func resolveURL(ref: URL): URL {
        let result = ref.shallowCopy()
        if (!ref.opaque.isEmpty()) {
            result._opaque = removeDotSegments(ref.opaque)
            return result
        }
        if (!ref.scheme.isEmpty()) {
            result._rawPath = toAbsolutePath(mergePaths(ref.rawPath, ""))
            result._path = decode(result._rawPath)
        } else {
            let refHasAuthority = ref.hasAuthorityComponent()
            if (!refHasAuthority) {
                let mergedPath = if (!ref.rawPath.isEmpty() && ref.rawPath[0] != b'/' && _rawPath.isEmpty() &&
                    hasAuthorityComponent()) {
                    removeDotSegments("/" + ref.rawPath)
                } else {
                    mergePaths(_rawPath, ref.rawPath)
                }
                result._rawPath = toAbsolutePath(mergedPath)
                result._path = decode(result._rawPath)
                if (ref.rawPath.isEmpty() && ref._rawQuery.isNone() && _rawQuery.isSome()) {
                    result._rawQuery = _rawQuery
                    result._query = _query
                }
                result._userInfo = _userInfo
                result._rawUserInfo = _rawUserInfo
                result._host = _host
                result._port = _port
                result._hasAuthority = _hasAuthority
            } else {
                result._rawPath = toAbsolutePath(mergePaths(ref.rawPath, ""))
                result._path = decode(result._rawPath)
            }
            result._scheme = _scheme
        }
        return result
    }

    /**
     * Add r'/' before the relative path.
     *
     * @param A path
     * @return Absolute path
     *
     * @since 0.38.2
     */
    private static func toAbsolutePath(path: String) {
        if (!path.isEmpty() && path[0] != b'/') {
            return "/${path}"
        }
        return path
    }

    public static func mergePaths(basePath: String, refPath: String): String {
        let absPath = if (refPath.isEmpty()) {
            basePath
        } else if (refPath[0] == b'/') {
            /* absolute path */
            refPath
        } else {
            /* relative path */
            match (basePath.lastIndexOf(b'/')) {
                case Some(i) => basePath[0..=i] + refPath
                case None => refPath
            }
        }
        return removeDotSegments(absPath)
    }

    private func hasRawUserInfo(): Bool {
        if (let Some(v) <- _rawUserInfo) {
            if (!v.username().isEmpty()) {
                return true
            }
            if (let Some(p) <- v.password() && !p.isEmpty()) {
                return true
            }
        }
        return false
    }

    /**
     * Reassembles the URL into a valid URL string.
     *
     * @return The URL string input
     *
     * @since 0.19.5
     */
    public func toString(): String {
        /* host should be encoded, the max size of encoded hostName is _host.size * 3, 7 is the num of delimiters*/
        var size = _scheme.size + _opaque.size + _host.hostname.size * 3 + _port.size + _rawPath.size +
            (_rawQuery?.size ?? 0) + (_rawFragment?.size ?? 0) + 7
        if (let Some(v) <- _rawUserInfo) {
            size += v.username().size + (v.password()?.size ?? 0)
        }
        let result = StringBuilder(size)
        if (!_scheme.isEmpty()) {
            result.append(_scheme)
            result.append(r':')
        }
        if (!_opaque.isEmpty()) {
            result.append(_opaque)
        } else {
            writeUserHostPath(result)
        }
        if (let Some(rq) <- _rawQuery) {
            result.append(r'?')
            result.append(rq)
        }
        if (let Some(rf) <- _rawFragment) {
            result.append(r'#')
            result.append(rf)
        }
        return result.toString()
    }

    private func hasAuthorityComponent(): Bool {
        return _hasAuthority || !_host.hostname.isEmpty() || !_port.isEmpty() || hasRawUserInfo()
    }

    private func writeUserHostPath(result: StringBuilder): Unit {
        let hasUserInfo = hasRawUserInfo()
        let hasAuthority = hasAuthorityComponent()
        if (hasAuthority) {
            result.append("//")
            if (hasUserInfo) {
                if (let Some(v) <- _rawUserInfo) {
                    result.append(v.toString())
                    result.append(r'@')
                }
            }
            if (!_host.hostname.isEmpty()) {
                var host = _host.hostname
                if (host.contains(":") && !host.startsWith("[") && !host.endsWith("]")) {
                    host = "[${host}]"
                }
                encode(host, HOST, result)
            }
            if (!_port.isEmpty()) {
                result.append(r':')
                result.append(_port)
            }
        }
        writePath(result, hasAuthority)
    }

    /* If the path is set to "this:that", "this" will be parsed into a scheme during re-parsing.
        Therefore, "/" is added before the path according to the protocol.
        Absolute UR requires an absolute path. */
    private func writePath(result: StringBuilder, hasAuthority: Bool): Unit {
        if (!_rawPath.isEmpty()) {
            if ((!_scheme.isEmpty() || hasAuthority) && _rawPath[0] != b'/') {
                result.append(r'/')
            }
            if (_scheme.isEmpty() && !hasAuthority) {
                for (i in 0.._rawPath.size) {
                    if (_rawPath[i] == b'/') {
                        break
                    }
                    if (_rawPath[i] == b':') {
                        result.append(r'/')
                        break
                    }
                }
            }
            result.append(_rawPath)
        }
    }

    public static func encode(url: String): String {
        return encodeByTuple(url, ENCODE_URL_CHAR)
    }

    public static func encodeComponent(component: String): String {
        return encodeByTuple(component, ENCODE_URL_COMPONENT_CHAR)
    }

    private static func encodeByTuple(str: String, maskTuple: (Int64, Int64)): String {
        let safe = if (maskTuple == ENCODE_URL_CHAR) { URL_SAFE } else { COMPONENT_SAFE }
        if (str.size <= 0) {
            return String.empty
        }
        let raw = unsafe { str.rawData() }
        var firstEsc = -1
        for (i in 0..raw.size) {
            let byte = raw[i]
            if (!safe[Int64(byte)]) {
                firstEsc = i
                break
            }
        }
        if (firstEsc < 0) {
            return str
        }
        let buf = Array<Byte>(raw.size * 3, repeat: 0)
        if (firstEsc > 0) {
            raw.copyTo(buf, 0, 0, firstEsc)
        }
        let hex = HEX_BYTE_ARR
        var index = firstEsc
        for (i in firstEsc..raw.size) {
            let byte = raw[i]
            if (!safe[Int64(byte)]) {
                buf[index] = b'%'
                buf[index + 1] = hex[Int64(byte >> 4)]
                buf[index + 2] = hex[Int64(byte & 0xF)]
                index += 3
            } else {
                buf[index] = byte
                index++
            }
        }
        return unsafe { String.withRawData(buf[..index]) }
    }

    public static func decode(url: String): String {
        return decodeByTuple(url, false)
    }

    public static func decodeComponent(component: String): String {
        return decodeByTuple(component, true)
    }

    private static func decodeByTuple(str: String, changeComponent: Bool): String {
        let raw = unsafe { str.rawData() }
        let n = raw.size
        if (n == 0) {
            return String.empty
        }

        var firstPct = -1
        var hasNonAscii = false
        for (i in 0..n) {
            let b = raw[i]
            if (b == b'%') {
                firstPct = i
                break
            }
            if (b >= 0x80u8) {
                hasNonAscii = true
            }
        }
        if (firstPct < 0) {
            if (hasNonAscii && !String.checkUtf8Encoding(raw)) {
                throw IllegalArgumentException("Invalid utf8 byte sequence.")
            }
            return str
        }
        if (hasNonAscii && !String.checkUtf8Encoding(raw[0..firstPct])) {
            throw IllegalArgumentException("Invalid utf8 byte sequence.")
        }

        let hex = URL_HEX_DECODE_TABLE
        let reserved = RESERVED_COMPONENT
        let out = Array<Byte>(n, repeat: 0)
        if (firstPct > 0) {
            raw.copyTo(out, 0, 0, firstPct)
        }
        var idx = firstPct
        var outIdx = firstPct
        var escStart = -1
        var escNonAscii = false

        while (idx < n) {
            let b = raw[idx]
            if (b == b'%') {
                if (idx + 2 >= n) {
                    checkInvalidPercentUtf8(raw, idx)
                    throw UrlSyntaxException("Invalid URL format.")
                }
                let b1 = raw[idx + 1]
                let b2 = raw[idx + 2]
                let h1 = hex[Int64(b1)]
                let h2 = hex[Int64(b2)]
                if (((h1 | h2) & 0xF0u8) != 0) {
                    checkInvalidPercentUtf8(raw, idx)
                    throw UrlSyntaxException("Invalid URL format.")
                }
                let decodedByte = (h1 << 4) | h2
                if (changeComponent || !reserved[Int64(decodedByte)]) {
                    if (escStart < 0) {
                        escStart = outIdx
                        escNonAscii = false
                    }
                    if (decodedByte >= 0x80u8) {
                        escNonAscii = true
                    }
                    out[outIdx] = decodedByte
                    outIdx++
                } else {
                    validateEscapeUtf8Span(out, escStart, outIdx, escNonAscii)
                    escStart = -1
                    out[outIdx] = b'%'
                    out[outIdx + 1] = b1
                    out[outIdx + 2] = b2
                    outIdx += 3
                }
                idx += 3
            } else if (b < 0x80u8) {
                validateEscapeUtf8Span(out, escStart, outIdx, escNonAscii)
                escStart = -1
                let start = idx
                idx++
                while (idx < n && raw[idx] < 0x80u8 && raw[idx] != b'%') {
                    idx++
                }
                raw.copyTo(out, start, outIdx, idx - start)
                outIdx += idx - start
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
}

/**
 * The Userinfo type is an immutable encapsulation of username and
 * password details for a URL. An existing Userinfo value is guaranteed
 * to have a username set (potentially empty, as allowed by RFC 2396),
 * and optionally a password.
 *
 * @Since 0.19.5
 */
public class UserInfo <: ToString {
    private var userName: String = String.empty
    private var passWord = Option<String>.None

    static let empty = UserInfo()

    public init() {}

    public init(userName: String) {
        this.userName = userName
    }

    public init(userName: String, passWord: String) {
        this.userName = userName
        this.passWord = Option<String>.Some(passWord)
    }

    public init(userName: String, passWord: Option<String>) {
        this.userName = userName
        this.passWord = passWord
    }

    public func toString(): String {
        match (passWord) {
            case Some(p) where !p.isEmpty() => "${userName}:${p}"
            case _ => userName
        }
    }
    @Frozen
    public func password(): Option<String> {
        return passWord
    }

    @Frozen
    public func username(): String {
        return userName
    }
}

struct Host {
    static const IPV6: Int8 = 2
    static const DOMAIN: Int8 = 3
    var hostname: String = String.empty
    var hostType: Int8 = Host.DOMAIN
}
