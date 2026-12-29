/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.io.InputStream
import std.sync.{AtomicBool, Mutex}
import std.net.{StreamingSocket, SocketAddress, SocketException}
import std.convert.Parsable
import std.time.MonoTime
import stdx.log.{Logger, LogLevel}
import stdx.net.tls.common.{TlsConnection, TlsException}
import stdx.crypto.common.Certificate
import stdx.encoding.url.URL

private let smallLengths = Array<String>(257, {n => n.toString()})

private func lengthText(size: Int64): String {
    if (size >= 0 && size < smallLengths.size) { smallLengths[size] } else { size.toString() }
}

class HttpServer1 <: ProtocolService {
    var quit = false
    let httpConn: HttpEngineConn1
    var keepAliveTimer = HttpTimer.empty

    init(socket: StreamingSocket) {
        httpConn = HttpEngineConn1(socket)
    }

    protected func serve(): Unit {
        httpConn.readTimeout = readTimeout
        httpConn.writeTimeout = writeTimeout
        httpConn.readHeaderTimeout = readHeaderTimeout
        httpConn.maxRequestHeaderSize = maxRequestHeaderSize
        httpConn.maxRequestBodySize = maxRequestBodySize
        httpConn.logger = logger

        while (!server.quit.load() && !quit && !httpConn.isClosed()) {
            process(httpConn)
        }
    }

    func process(httpConn: HttpEngineConn1): Unit {
        // block to read request
        let request = httpConn.readRequest() ?? return ()
        // reset keep-alive timer
        keepAliveTimer.cancel()

        let handler = match {
            case request.url.path == ASTERISK && request.method == "OPTIONS" => OptionsHandler()
            case _ => distributor.distribute(request.url.path)
        }

        let responseBuilder = HttpResponseBuilder().request(request)
        let context = HttpContext(request, responseBuilder, httpConn.writerMtx)
        context.httpConn = httpConn
        (request.body as HttpExpectBodyProvider)?.setContext(context)

        try {
            if (logger.enabled(LogLevel.DEBUG)) {
                httpLogDebug(logger, "[HttpServer1#process] start handle req: ${request.toString()}")
                let handlerStartTime = MonoTime.now()
                handler.handle(context)
                let duration = MonoTime.now() - handlerStartTime
                httpLogDebug(
                    logger,
                    "[HttpServer1#process] Handler for request ${context.request.method} ${context.request.url} took ${duration.toMilliseconds()} ms."
                )
            } else {
                handler.handle(context)
            }
        } catch (e: SocketException | ConnectionException | TlsException) {
            // Unable to send 500 response, log only.
            httpLogWarn(logger, "[HttpServer1#process] Exception during process: ${e}")
            return quitAndClose()
        } catch (http: HttpStatusException) {
            httpLogWarn(logger, "[HttpServer1#process] Exception due to read request body or trailer: ${http.message}")
            if (!context.responseFlushedByUser) {
                context.responseBuilder.status(http.statusCode).header("connection", "close")
                httpConn.writeResponse(context)
                // wait for client to finish sending data in flight, and receive response
                sleep(Duration.second)
            }
            return quitAndClose()
        } catch (e: Exception) {
            httpLogWarn(logger, "[HttpServer1#process] Exception during process: ${e}")

            if (!context.upgraded && !context.responseFlushedByUser) { // websocket && chunked
                let headers = HttpHeaders()
                headers.add("content-type", "text/plain; charset=utf-8")
                headers.add(Str("connection"), "close")
                context
                    .responseBuilder
                    .status(HttpStatusCode.STATUS_INTERNAL_SERVER_ERROR)
                    .setHeaders(headers)
                    .body("Internal Server Error")
                consumeRequestAndWriteResponse(context) ?? return () // 500 Internal Server Error
            }
            return quitAndClose()
        }

        if (context.upgraded) {
            quit = true // quit only
            return
        }

        // write response
        consumeRequestAndWriteResponse(context) ?? return ()

        // check keep-alive
        if (!keepAlive(request)) {
            return quitAndClose()
        }

        let timeout = keepAliveTimeout(request)
        if (timeout != Duration.Max) {
            keepAliveTimer = HttpTimer(start: timeout, task: quitAndClose)
        }
    }

    func consumeRequestAndWriteResponse(context: HttpContext): ?Unit {
        try {
            httpConn.consumeRequest(context)
            httpConn.writeResponse(context)
        } catch (e: HttpException) {
            httpLogWarn(logger, "[HttpServer1#consumeRequestAndWriteResponse] failed: ${e}")

            let headers = HttpHeaders()
            headers.add("content-type", "text/plain; charset=utf-8")
            headers.add(Str("connection"), "close")
            context
                .responseBuilder
                .status(HttpStatusCode.STATUS_INTERNAL_SERVER_ERROR)
                .setHeaders(headers)
                .body("Internal Server Error")
            httpConn.writeResponse(context.responseBuilder.build()) // 500 Internal Server Error

            quitAndClose()
            return None
        } catch (e: Exception) {
            httpLogWarn(logger, "[HttpServer1#consumeRequestAndWriteResponse] failed: ${e}")
            quitAndClose()
            return None
        }
    }

    func quitAndClose(): Unit {
        quit = true
        httpConn.close()
    }

    func keepAliveTimeout(request: HttpRequest): Duration {
        if (request.version == HTTP1_1) {
            return httpKeepAliveTimeout
        }
        if (let Some(v) <- request.headers.getInternal("keep-alive")?.single) {
            let timeStr = Str(v).splitFirst(SYMBOL_COMMA)?.splitLast(SYMBOL_EQUAL) ?? return httpKeepAliveTimeout
            if (let Some(t) <- Int64.tryParse(timeStr.toString())) {
                if (t <= 0) {
                    return Duration.Zero
                }
                let timeout = Duration.second * t
                if (timeout < httpKeepAliveTimeout) {
                    return timeout
                }
            }
        }
        return httpKeepAliveTimeout
    }

    func keepAlive(request: HttpRequest): Bool {
        if (let Some(fields) <- request.http1Fields) {
            return if (request.version == HTTP1_0) {
                fields.connectionContains("keep-alive")
            } else {
                !fields.connectionContains("close")
            }
        }
        match (request.headers.getInternal("connection")) {
            case None => return match (request.version) {
                case HTTP1_0 => false
                case _ => true
            }
            case Some(hv) => return match (request.version) {
                case HTTP1_0 => hv.splitAnyMatch(SYMBOL_COMMA, "keep-alive")
                case _ => !hv.splitAnyMatch(SYMBOL_COMMA, "close")
            }
        }
    }

    protected func closeGracefully(): Unit {
        close()
    }

    protected func close(): Unit {
        httpConn.close()
    }
}

// Shares the connection's scratch space with chunk framing. The two are used
// sequentially under the response writer lock. Never flush a partial header.
private class ResponseBuffer <: HeaderBuffer {
    var data: Array<Byte>
    var size = 0

    init(buffer: Array<Byte>) {
        data = buffer
    }

    public func append(str: String): Unit {
        append(Str(str))
    }

    public func append(str: Str): Unit {
        if (size + str.size > data.size) {
            let larger = Array<Byte>(max(data.size * 2, size + str.size), repeat: 0)
            data.copyTo(larger, 0, 0, size)
            data = larger
        }
        str.raw.copyTo(data, 0, size, str.size)
        size += str.size
    }
}

class HttpEngineConn1 <: HttpEngineConn & BodyProviderConn {
    let conn: BufferedConn
    private let responseBuffer: ResponseBuffer
    private let remoteAddress: SocketAddress
    let writerMtx = Mutex()
    var _logger: ?Logger = None
    let _isReadTimeout = AtomicBool(false)

    var writeTimer = HttpTimer.empty

    let trash = Array<Byte>(4096, repeat: 0)
    private let date = HttpDateCache()
    // Retain only small immutable copies, never a view of the read buffer.
    // Avoid retaining credentials, cookies or arbitrary extension values.
    private var lastHost = ""
    private var lastAccept = ""
    private var lastAgent = ""

    private func fieldText(id: Int64, value: Str): String {
        if (value.size <= 256) {
            match {
                case id == HDR_HOST =>
                    if (!value.equals(Str(lastHost), sensitive: true)) {
                        lastHost = value.toString()
                    }
                    return lastHost
                case id == HDR_ACCEPT =>
                    if (!value.equals(Str(lastAccept), sensitive: true)) {
                        lastAccept = value.toString()
                    }
                    return lastAccept
                case id == HDR_USER_AGENT =>
                    if (!value.equals(Str(lastAgent), sensitive: true)) {
                        lastAgent = value.toString()
                    }
                    return lastAgent
                case id == HDR_CONNECTION && value.equals(Str("keep-alive"), sensitive: true) => return "keep-alive"
                case id == HDR_CONNECTION && value.equals(Str("close"), sensitive: true) => return "close"
                case _ => ()
            }
        }
        return value.toString()
    }

    public prop isReadTimeout: AtomicBool {
        get() {
            _isReadTimeout
        }
    }

    init(socket: StreamingSocket) {
        remoteAddress = socket.remoteAddress
        conn = BufferedConn(socket)
        responseBuffer = ResponseBuffer(conn.bufferedWriter.buf)
    }

    public prop clientCertificate: ?Array<Certificate> {
        get() {
            return match (conn.socket) {
                case tlsConn: TlsConnection => tlsConn.handshakeResult?.peerCertificate ?? None
                case _ => None
            }
        }
    }

    public func getSocket(): StreamingSocket {
        writeTimer.cancel()
        return conn
    }

    public func closeConn(): Unit {
        ()
    }

    public func returnConn(): Unit {
        ()
    }

    mut prop logger: Logger {
        get() {
            _logger ?? throw HttpException("Logger is not set.")
        }
        set(v) {
            _logger = v
            conn.logger = v
        }
    }

    public func getBufferConn(): BufferedConn {
        return conn
    }

    /*
     * Read request from client connection
     * request-message = request-line CRLF
     *                   *( field-line CRLF )
     *                   CRLF
     *                   [ message-body ]
     *
     * @throws SocketException if something wrong happened in socket
     */
    func readRequest(): ?HttpRequest {
        var readTimer = HttpTimer.empty
        var readHeaderTimer = HttpTimer.empty
        try {
            // arm the read timer before reading the request line
            if (readTimeout != Duration.Max) {
                readTimer = setReadTimout()
            }
            // 1. read request line
            let (line, method, requestTarget, version) = readRequestLine()
            // 2. read headers
            if (readHeaderTimeout != Duration.Max) {
                readHeaderTimer = setReadHeaderTimout()
            }
            let fields = readHeaderFields()
            readHeaderTimer.cancel()
            // check http header fields
            let simple = fields.simpleRequest()
            let (contentLength, chunked, expectContinue) = if (simple) {
                checkHost(fields, version)
                (Option<Int64>.None, false, false)
            } else {
                let headers = fields.headers()
                let (length, chunk) = checkHeaderFields(headers, version)
                (length, chunk, version != HTTP1_0 && expected100Continue(headers))
            }

            // 3. set body && build request
            // The parser has already validated the method, target and version.
            let request = HttpRequest(_method: method, _url: requestTarget, _version: version,
                _headers: if (simple) { None } else { fields.headers() }, _remoteAddr: remoteAddress)
            request._body = match {
                case expectContinue => HttpExpectBodyProvider(this, request, chunked, contentLength, readTimer,
                    maxRequestBodySize)
                case chunked =>
                    request._bodySize = None
                    HttpChunkedBodyProvider(this, request, readTimer, maxRequestBodySize)
                case _ => match (contentLength) {
                    case Some(contentLength) =>
                        request._bodySize = contentLength
                        HttpNormalBodyProvider(this, contentLength, readTimer)
                    case None =>
                        readTimer.cancel()
                        if (simple) { fields } else { HttpEmptyBody.INSTANCE }
                }
            }
            request.requestLine = line
            return request
        } catch (e: SocketException | ConnectionException | TlsException) {
            // Unable to send 500 response, log only.
            logExceptionAndCancelTimer(e, readTimer, readHeaderTimer)
        } catch (e: Exception) {
            // Log exception and send 500 response.
            logExceptionAndCancelTimer(e, readTimer, readHeaderTimer)

            let (status, msg) = match (e) {
                case http: HttpStatusException => (http.statusCode, e.message)
                case _ => (HttpStatusCode.STATUS_INTERNAL_SERVER_ERROR, "Internal Server Error")
            }
            let response = HttpResponseBuilder().status(status).header("connection", "close").body(msg).build()
            writeResponse(response)
            // wait for client to finish sending data in flight, and receive response
            sleep(Duration.second)
        }
        // Failed to read request, close the connection.
        close()
        return None
    }

    func logExceptionAndCancelTimer(e: Exception, readTimer: HttpTimer, readHeaderTimer: HttpTimer): Unit {
        httpLogWarn(logger, "[HttpEngineConn1#readRequest] exception: ${e}")
        readTimer.cancel()
        readHeaderTimer.cancel()
    }

    /**
     * @return (contentLength, chunked)
     */
    func checkHeaderFields(headers: HttpHeaders, version: Protocol): (?Int64, Bool) {
        // check field-name: Host in request Header
        checkHost(headers, version)

        // check content-length and chunked
        let (contentLength, chunked) = try {
            checkClAndTe(headers)
        } catch (e: HttpException) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST,
                "Invalid content-length and transfer-encoding combination.")
        }

        if (let Some(s) <- contentLength) {
            if (maxRequestBodySize != 0 && maxRequestBodySize < s) {
                throw HttpStatusException(HttpStatusCode.STATUS_REQUEST_CONTENT_TOO_LARGE,
                    "Content length '${s}' exceeds maximum '${maxRequestBodySize}'.")
            }
        }

        // check trailer with exclude list
        checkTrailerInHeader(headers, true)
        return (contentLength, chunked)
    }

    func readHeaderFields(): Http1Message {
        let headers = Http1Message()
        var headerSize = 0
        var headerCount = 0
        let debug = logger.enabled(LogLevel.DEBUG)
        while (true) {
            // Header token and value validation also rejects embedded CR.
            let headerline = try {
                conn.readLine(strictCrlf: true)
            } catch (_: HttpException) {
                throw HttpStatusException(HttpStatusCode.STATUS_REQUEST_HEADER_FIELDS_TOO_LARGE,
                    "Single header size exceeds limit '${MAX_LINE_SIZE}'.")
            }
            if (headerline.isEmpty()) {
                break
            }
            if (debug) {
                httpLogDebug(logger, "[HttpEngineConn1#readHeaderFields] header line: ${headerline}.")
            }

            let (name, id, bytes) = parseHeaderField(headerline, true)
            let value = fieldText(id, bytes)

            // The 431 status code indicates that the server is unwilling to process
            // the request because its header fields are too large.
            // RFC 6585 5
            if (maxRequestHeaderSize != 0) {
                headerSize += name.size + value.size + 1
                if (headerSize >= maxRequestHeaderSize) {
                    throw HttpStatusException(HttpStatusCode.STATUS_REQUEST_HEADER_FIELDS_TOO_LARGE,
                        "Total header size exceeds limit '${maxRequestHeaderSize}'.")
                }
            }

            // Security: Check header count limit to prevent header count attacks
            // where an attacker sends many small headers to consume memory and CPU
            headerCount++
            if (headerCount > DEFAULT_MAX_HEADER_COUNT) {
                throw HttpStatusException(HttpStatusCode.STATUS_REQUEST_HEADER_FIELDS_TOO_LARGE,
                    "Header count '${headerCount}' exceeds limit '${DEFAULT_MAX_HEADER_COUNT}'.")
            }

            if (!value.isEmpty()) {
                headers.add(name, id, value)
            } else if (id == HDR_CONTENT_LENGTH || id == HDR_TRANSFER_ENCODING || id == HDR_HOST) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Empty ${name} header.")
            }
        }
        return headers
    }

    func setReadTimout(): HttpTimer {
        let connId = ThreadContext.connId
        return HttpTimer(
            start: readTimeout,
            task: {
                =>
                    ThreadContext.connId = connId // set connection id for logger
                    isReadTimeout.swap(true)
                    httpLogWarn(logger, "[HttpEngineConn1 readTimer] read request timeout")
                    close()
                    ThreadContext.connId = None // clear connection id
            }
        )
    }

    func setReadHeaderTimout(): HttpTimer {
        let connId = ThreadContext.connId
        return HttpTimer(
            start: readHeaderTimeout,
            task: {
                =>
                    ThreadContext.connId = connId // set connection id for logger
                    httpLogWarn(logger, "[HttpEngineConn1 readHeaderTimer] read header timeout")
                    close()
                    ThreadContext.connId = None // clear connection id
            }
        )
    }

    /**
     * @return (line, method, requestTarget, version)
     */
    func readRequestLine(): (String, String, URL, Protocol) {
        // read request-line
        // If the start-line cannot be parsed, the system considers the request as a bad request and returns a response with status code 400 to the client.
        // In the interest of robustness, a server that is expecting to receive and parse a request-line SHOULD ignore at least one empty line (CRLF) received prior to the request-line.
        var line = Str.empty
        try {
            line = readLine()
            if (line.isEmpty()) {
                line = readLine()
            }
        } catch (e: HttpException) { // maybe return none is better (but such case occurs very occasionally), the length of line should be checked when read from socket
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, e.toString())
        }

        // A request-line begins with a method token, followed by a single space (SP), the request-target,
        // and another single space (SP), and ends with the protocol version.
        // RFC 9112 3
        let text = try {
            line.toString()
        } catch (_: IllegalArgumentException) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request line.")
        }
        let (method, _requestTarget, version) = parseAndCheckRequestLine(text)

        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(logger,
                "[HttpEngineConn1#readRequestLine] request line: ${method} ${_requestTarget} ${version}")
        }

        let requestTarget: URL = parseUrl(_requestTarget, method)
        return (text, method, requestTarget, version)
    }

    /*
     * read start-line and field-line from client conn.
     * In the interest of robustness, a server that is expecting to receive and parse a request-line SHOULD
     * ignore at least one empty line (CRLF) received prior to the request-line.
     */
    func readLine(): Str {
        // the request direction requires CRLF terminators: bare LF would
        // allow header-line smuggling, RFC 9112 2.2, RFC 9110 5.1
        let line = conn.readLine(strictCrlf: true)
        checkLine(line)
        return line
    }

    /*
     * A sender MUST NOT generate a bare CR (a CR character not immediately followed by LF) within any protocol elements
     * other than the content. A recipient of such a bare CR MUST consider that element to be invalid or
     * replace each bare CR with SP before processing the element or forwarding the message.
     */
    func checkLine(line: Str): Unit {
        if (line.contains(CR)) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid line contains bare CR.")
        }
    }

    func parseUrl(_requestTarget: String, method: String): URL {
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[HttpEngineConn1#parseUrl] parsing request target.")
        }
        if (method != "CONNECT" && simpleOriginPath(_requestTarget)) {
            return URL(scheme: "", hostName: "", path: _requestTarget)
        }
        // url must be one of these forms: origin-form, absolute-form, authority-form, asterisk-form
        match (method) {
            case "CONNECT" => try {
                let requestTarget = URL.parse("//" + _requestTarget)
                if (isAuthorityForm(requestTarget)) {
                    return requestTarget
                } else {
                    throw Exception()
                }
            } catch (e: Exception) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request target.")
            }
            case "OPTIONS" => try {
                let requestTarget = URL.parse(_requestTarget)
                if (isHttpForm(requestTarget) || _requestTarget == ASTERISK) {
                    return requestTarget
                } else {
                    throw Exception()
                }
            } catch (e: Exception) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request target.")
            }
            case _ => try {
                let requestTarget = URL.parse(_requestTarget)
                if (isHttpForm(requestTarget)) {
                    return requestTarget
                } else {
                    throw Exception()
                }
            } catch (e: Exception) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request target.")
            }
        }
    }

    /*
     * Check whether request-target is authority-form.
     * The "authority-form" of request-target is only used for CONNECT requests.
     * authority-form = uri-host ":" port
     */
    func isAuthorityForm(url: URL): Bool {
        let scheme = url.scheme
        let hostName = url.hostName
        let port = url.port
        let userInfo = url.userInfo.toString()
        let path = url.path
        let query = url.query
        let fragment = url.fragment

        if (hostName.isEmpty() || port.isEmpty()) {
            return false
        }

        if (!scheme.isEmpty() && !userInfo.isEmpty() && !path.isEmpty() && !query.isNone() && !fragment.isNone()) {
            return false
        }

        return true
    }

    /*
     * Check whether request-target is origin-form or absolute-form.
     * origin-form = absolute-path [ "?" query ]
     * absolute-form = absolute-URI
     */
    func isHttpForm(url: URL): Bool {
        let scheme = url.scheme
        let hostName = url.hostName
        let userInfo = url.userInfo.toString()
        let path = url.path

        if (path.isEmpty()) {
            return false
        }

        //is origin-form
        if (scheme.isEmpty() && hostName.isEmpty() && userInfo.isEmpty()) {
            return true
        }

        //is absolute-form
        if (!scheme.isEmpty() && !hostName.isEmpty()) {
            return true
        }

        return false
    }

    // Only unreserved ASCII and single slashes have identical path/rawPath
    // in the URL constructor and parser. Leave other syntax to the parser.
    private func simpleOriginPath(path: String): Bool {
        if (path.isEmpty() || path[0] != b'/') {
            return false
        }
        let raw = unsafe { path.rawData() }
        for (i in 1..raw.size) {
            let b = raw[i]
            if (b.isAsciiNumberOrLetter() || b == b'-' || b == b'_' || b == b'~') {
                continue
            }
            if ((b != b'/' && b != b'.') || raw[i - 1] == b'/') {
                return false
            }
        }
        return true
    }

    func checkHost(fields: Http1Message, version: Protocol): Unit {
        if (!fields.has(HDR_HOST)) {
            if (version == HTTP1_0) {
                return
            }
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Missing Host header.")
        }
        validateHost(fields.single(HDR_HOST), fields.multiple(HDR_HOST).isSome())
    }

    /*
     * A server MUST respond with a 400 (Bad Request) status code to any HTTP/1.1 request message that lacks a Host header field
     * and to any request message that contains more than one Host header field line or a Host header field with an invalid field value.
     */
    func checkHost(headers: HttpHeaders, version: Protocol): Unit {
        // host should be and only one
        let hv = match (version) {
            case HTTP1_0 => headers.getInternal("host") ?? return ()
            case _ => headers.getInternal("host") ?? throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, // cjlint-ignore !G.EXP.03
                "Missing Host header.")
        }

        validateHost(hv.single, !hv.isSingle())
    }

    private func validateHost(host: String, duplicate: Bool): Unit {
        if (duplicate) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Duplicate Host header.")
        }
        let raw = unsafe { host.rawData() }
        for (i in 0..raw.size where !validHostByte(raw[i])) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Malformed host header.")
        }
    }

    /*
     * validHostHeader reports whether h is a valid host header.
     */
    func validHostByte(b: Byte): Bool {
        // cjlint-ignore -start !G.OTH.03
        /*
         * Refer to RFC latest spec, where Host is:
         * https://www.rfc-editor.org/rfc/rfc9110.html#name-host-and-authority
         *     Host = uri-host [ ":" port ]
         *
         * Where uri-host is:
         *     uri-host = host
         *     https://www.rfc-editor.org/rfc/rfc3986.html#section-3.2.2
         *     host = IP-literal / IPv4address / reg-name
         *     reg-name = *( unreserved / pct-encoded / sub-delims )
         *
         * For now, we search for any byte that's not a valid byte in any of those expressions.
         */
        // cjlint-ignore -end
        if (b.isAsciiNumberOrLetter()) {
            return true
        }
        if (VALID_HOST_SYMBOLS.contains(b)) {
            return true
        }
        return false
    }

    /*
     * Write response to client connection
     * response-message = status-line CRLF
     *                    *( field-line CRLF )
     *                    CRLF
     *                    [ message-body ]
     *
     * @throws HttpException The method or status-code does not allow the response to contain the body but the body is not empty.
     * @throws HttpException, if content-length is not in form of int64, or content-length has different values,
     * or the last value of transfer-encoding is not "chunked", or content-length and transfer-encoding are set together,
     * or content-length is wrong.
     * @throws HttpException, if the response body size more than declared content-length in headers.
     */
    func writeResponse(response: HttpResponse): Unit {
        let (contentLengthInHeader, chunked) = checkResponseHeader(response, response.bodySize)
        let isHeadRequest = response.request?.method == "HEAD"
        let contentLength: Int64
        if (!chunked) {
            contentLength = checkClWithBodySize(response, contentLengthInHeader, isHeadRequest: isHeadRequest)
        } else {
            contentLength = -1
        }

        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(logger, "[HttpEngineConn1#writeResponse] response:\r\n${response}")
        }

        if (isHeadRequest || (!chunked && contentLength == 0)) {
            writeResponseHead(response)
            return
        }
        if (!chunked && contentLength <= WRITE_CHUNK_SIZE) {
            let body = match (response.body) {
                case raw: HttpRawBody => Str(raw.rawBody[..contentLength])
                case stream => readSmallBody(stream, contentLength)
            }
            writeResponseHead(response, body: body)
            return
        }
        writeResponseHead(response)

        // 2. write body
        if (chunked) {
            if (logger.enabled(LogLevel.DEBUG)) {
                httpLogDebug(logger, "[HttpEngineConn1#writeResponse] chunked = ${chunked}.")
            }
            checkTrailer(response)
            this.writeBodyByChunk(response.body)
            conn.write("0\r\n" + response.trailers.toString())
            return
        }
        this.writeBodyByCl(response.body, contentLength)
    }

    /*
     * If the response contains the "transfer-encoding" header, this method is invoked when the body is written.
     */
    func writeBodyByChunk(body: InputStream): Unit {
        httpLogTrace(logger, "[HttpEngineConn1#writeBodyByChunk] write body by chunked encoding.")
        match (body) {
            case b: HttpRawBody =>
                let chunkSize = CHUNK_SIZE
                var sendLen = 0
                while (sendLen < b.length) {
                    let len = min(chunkSize, b.length - sendLen)
                    this.writeChunk(b.rawBody.slice(sendLen, len))
                    sendLen += len
                }
            case _: HttpEmptyBody => conn.write(Array<Byte>()) // no body data
            case _ =>
                let chunkSize = CHUNK_SIZE
                var data = Array<Byte>(chunkSize, repeat: 0)
                var readLen = body.read(data)
                while (readLen > 0) {
                    this.writeChunk(data.slice(0, readLen))
                    readLen = body.read(data)
                }
        }
    }

    // A user-supplied stream must not get a reference to the reusable
    // response buffer. Read exactly the declared bytes before committing.
    private func readSmallBody(stream: InputStream, length: Int64): Str {
        let bytes = Array<Byte>(length, repeat: 0)
        var offset = 0
        while (offset < length) {
            let n = stream.read(bytes[offset..])
            if (n == 0) {
                throw HttpException("Body size '${offset}' is less than declared content-length '${length}'.")
            }
            offset += n
        }
        return Str(bytes)
    }

    func writeBodyByCl(body: InputStream, contentLength: Int64): Unit {
        match (body) {
            case b: HttpRawBody => conn.write(b.rawBody.slice(0, contentLength))
            case _: HttpEmptyBody => conn.write(Array<Byte>()) // no body data
            case _ =>
                let buff = Array<Byte>(WRITE_CHUNK_SIZE, repeat: 0)
                var readLen = body.read(buff)
                var contentLen = contentLength
                while (readLen > 0 && contentLen > 0) {
                    let sendLen = min(contentLen, readLen)
                    conn.write(buff.slice(0, sendLen))
                    contentLen -= sendLen
                    readLen = body.read(buff)
                }
        }
    }

    private func forbidsBody(response: HttpResponse): Bool {
        let status = response.status
        return status / 100 == 1 || status == HttpStatusCode.STATUS_NO_CONTENT ||
            status == HttpStatusCode.STATUS_NOT_MODIFIED ||
            (status / 100 == 2 && response.request?.method == "CONNECT")
    }

    func checkResponseHeader(response: HttpResponse, bodySize: ?Int64): (?Int64, Bool) {
        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(
                logger,
                "[HttpEngineConn1#checkResponse] raw status line: ${response.version} ${response.status} ${response.phrase}"
            )
            httpLogDebug(logger, "[HttpEngineConn1#checkResponse] raw response headers: ${response.headers.toString()}")
        }

        // A server that sends a 100 (Continue) response MUST ultimately send a final status code, once it receives and processes the request content,
        // unless the connection is closed prematurely.
        // RFC 9110 10.1.1.
        if (response.status == HttpStatusCode.STATUS_CONTINUE) {
            response._status = HttpStatusCode.STATUS_INTERNAL_SERVER_ERROR
            response._headers = HttpHeaders()
            response._body = HttpRawBody("Internal Server Error: invalid status code".toArray())
            response._bodySize = sizeOf(response._body)
            httpLogInfo(logger, "[HttpEngineConn1#checkResponse] The final status code cannot be 100")
        }

        let headers = response.headers
        if (!(response.request?.isPersistent ?? true) && response.isPersistent) {
            headers.add(Str("connection"), "close")
        }
        checkConnection(headers)

        headers.set(Str("date"), date.current())

        // check the logic of "content-length" and "transfer-encoding" in response header
        var (contentLength, chunked) = checkClAndTe(headers)
        if (chunked) {
            checkTrailerInHeader(headers, false)
        }

        if (response.version == HTTP1_0) {
            httpLogWarn(logger, "[HttpEngineConn1#checkResponse] HTTP/1.0 response is not supported")
            if (chunked) {
                throw HttpException("Chunked transfer encoding is not supported in HTTP/1.0.")
            }
            response._version = HTTP1_1
        }

        // Any response to a HEAD request and any response with a 1xx (Informational), 204 (No Content), or 304 (Not Modified) status code
        // is always terminated by the first empty line after the header fields, regardless of the header fields present in the message,
        // and thus cannot contain a message body or trailer section.
        // RFC 9112 6.3.1
        if (forbidsBody(response)) {
            if (let Some(size) <- bodySize) {
                if (chunked && size > 0) {
                    throw HttpException("Response body is not allowed for status '${response.status}'.")
                }
            }
            response._body = HttpEmptyBody.INSTANCE
            httpLogInfo(logger, "[HttpEngineConn1#checkResponse] the body should be empty")
            contentLength = 0
            // A 304 may carry an explicit representation length (RFC 9110 8.6).
            if (response.status != HttpStatusCode.STATUS_NOT_MODIFIED) {
                headers.del("content-length")
            }
            headers.del("transfer-encoding")
            response.trailers.reset()
            chunked = false
        }

        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(
                logger,
                "[HttpEngineConn1#checkResponse] status line: ${response.version} ${response.status} ${response.phrase}"
            )
            httpLogDebug(logger, "[HttpEngineConn1#checkResponse] response headers: ${headers.toString()}")
        }
        return (contentLength, chunked)
    }

    /*
     * @throws HttpException, if a field-name is not allowed in the trailers, that is field-name in TRAILER_EXCLUDE_LIST.
     */
    public func writeResponse(ctx: HttpContext): Unit {
        if (conn.isClosed()) {
            throw HttpException("Connection is closed, response cannot be written.")
        }

        synchronized(ctx.writerMtx) {
            if (ctx.upgraded) {
                return
            }
            ctx.responded = true
            if (ctx.responseFlushedByUser) {
                let response = ctx.responseBuilder.build()
                httpLogDebug(logger, "[HttpEngineConn1#writeResponse] response: ${response}")
                if (!ctx.responseFlushedWithChunked || ctx.request.method == "HEAD") {
                    writeTimer.cancel()
                    return
                }
                // 1. write last-chunk
                conn.write("0\r\n")
                checkTrailer(response)

                // 2. write trailer
                conn.write(response.trailers.toString())
                writeTimer.cancel()
                return
            }
            let builder = ctx.responseBuilder
            if (writeTimeout == Duration.Max && !logger.enabled(LogLevel.DEBUG) &&
                builder._version == HTTP1_1 && (builder._status ?? HttpStatusCode.STATUS_OK) == HttpStatusCode.STATUS_OK &&
                builder._trailers.isNone() && let Some(request) <- builder._request && request.method != "CONNECT" &&
                let raw: HttpRawBody <- builder._body && raw.length <= WRITE_CHUNK_SIZE &&
                simpleResponseHeaders(builder._headers)) {
                writeSimpleResponse(builder._headers, request, raw)
                return
            }
            writeTimedResponse(builder.build())
        }
    }

    private func writeTimedResponse(response: HttpResponse): Unit {
        if (writeTimeout == Duration.Max) {
            writeResponse(response)
            return
        }
        writeTimer = HttpTimer(
            start: writeTimeout,
            task: {
                =>
                    httpLogWarn(logger, "[HttpEngineConn1#writeResponse] write response timeout")
                    close()
            }
        )
        try {
            writeResponse(response)
        } finally {
            writeTimer.cancel()
        }
    }

    // A handler may supply an existing, mutable HttpHeaders or use a builder
    // compiled with inlined SDK setters. Inspect the final map, not a shadow
    // copy. A sole Content-Type cannot affect framing or hop-by-hop handling.
    private func simpleResponseHeaders(headers: ?HttpHeaders): Bool {
        if (let Some(h) <- headers) {
            return h.isEmpty() || (h.map.size == 1 && h.getInternal("content-type").isSome())
        }
        return true
    }

    private func writeSimpleResponse(headers: ?HttpHeaders, request: HttpRequest, raw: HttpRawBody): Unit {
        let connection = if (request.isPersistent) { "keep-alive" } else { "close" }
        let length = lengthText(raw.length)
        let now = date.current()
        let buf = responseBuffer
        buf.size = 0
        try {
            buf.append("HTTP/1.1 200 OK\r\n")
            if (let Some(h) <- headers) {
                // Preserve header mutations visible through setHeaders/build.
                h.set(Str("connection"), connection)
                h.set(Str("date"), now)
                h.set(Str("content-length"), length)
                h.writeTo(buf)
            } else {
                buf.append("connection: ")
                buf.append(connection)
                buf.append("\r\ndate: ")
                buf.append(now)
                buf.append("\r\ncontent-length: ")
                buf.append(length)
                buf.append("\r\n\r\n")
            }
            if (request.method != "HEAD") {
                buf.append(Str(raw.rawBody))
            }
            conn.write(buf.data[..buf.size])
        } finally {
            if (buf.data.size > 2 * WRITE_CHUNK_SIZE) {
                buf.data = conn.bufferedWriter.buf
            }
        }
    }

    public func writeResponseByWriter(ctx: HttpContext, bodyData: Array<UInt8>): Unit {
        if (conn.isClosed()) {
            throw HttpException("Connection is closed, response cannot be written.")
        }
        let response = ctx.responseBuilder.build()
        let request = response.request ?? return ()

        if (!ctx.responseFlushedByUser) {
            let (cl, chunked) = checkResponseHeader(response, bodyData.size)
            if (cl.isNone() && !chunked) {
                throw HttpException("Response requires Content-Length header or chunked encoding.")
            }

            let connId = ThreadContext.connId
            writeTimer = HttpTimer(
                start: writeTimeout,
                task: {
                    =>
                        ThreadContext.connId = connId // set connection id for logger
                        httpLogWarn(logger, "[HttpEngineConn1#writeResponse writeTimer] write response timeout")
                        close()
                        ThreadContext.connId = None // clear connection id
                }
            )

            let combine = !chunked && request.method != "HEAD" && cl == bodyData.size &&
                bodyData.size <= WRITE_CHUNK_SIZE
            writeResponseHead(response, body: if (combine) { Str(bodyData) } else { Str.empty })
            ctx.responseFlushedByUser = true
            ctx.responseFlushedWithChunked = chunked
            if (combine) {
                return
            }
        }
        if (bodyData.size == 0 || request.method == "HEAD" || forbidsBody(response)) {
            return
        }

        if (ctx.responseFlushedWithChunked) {
            this.writeBodyByChunk(HttpRawBody(bodyData))
        } else {
            // write body directly
            this.conn.write(bodyData)
        }
        return
    }

    public func writeUpgradeResponse(ctx: HttpContext): Unit {
        if (ctx.request.method == "CONNECT") {
            // http/1.X response to CONNECT request must have status 2XX, and headers should not contain content-length / transfer-encoding
            // cjlint-ignore -start !G.OTH.03
            // ref: https://www.rfc-editor.org/rfc/rfc9110.html#name-connect
            // cjlint-ignore -end
            let response = ctx.responseBuilder.build()
            if (response.status / 100 != 2) {
                throw HttpException("Invalid response status '${response.status}' to CONNECT request: expected 2xx.")
            }
            response.headers.del("content-length")
            response.headers.del("transfer-encoding")
            writeResponseHead(response)
        } else {
            // http/1.X response to upgrade request must have status 101
            // cjlint-ignore -start !G.OTH.03
            // ref: https://www.rfc-editor.org/rfc/rfc9110.html#name-upgrade
            // cjlint-ignore -end
            if (ctx.responseBuilder._status.isNone()) {
                ctx.responseBuilder.status(HttpStatusCode.STATUS_SWITCHING_PROTOCOLS)
            }
            let response = ctx.responseBuilder.build()
            if (response.status != HttpStatusCode.STATUS_SWITCHING_PROTOCOLS) {
                throw HttpException("Invalid response status '${response.status}' to upgrade request: expected 101.")
            }
            writeResponseHead(response)
        }
    }

    // @throws If the size of the body is known and the size of the body is smaller than the value of content-length in the header, throw this Exception.
    // If the body size is known and content-length is not set, content-length is automatically set in the header.
    func checkClWithBodySize(response: HttpResponse, contentLengthInHeader: ?Int64, isHeadRequest!: Bool = false): Int64 {
        match ((response.bodySize, contentLengthInHeader)) {
            case (Some(bodySize), Some(cl)) =>
                if (!isHeadRequest && cl > bodySize) {
                    throw HttpException("Body size '${bodySize}' is less than declared content-length '${cl}'.")
                }
                return cl
            case (None, Some(cl)) => return cl
            case (Some(bodySize), None) =>
                response.headers.set(Str("content-length"), lengthText(bodySize))
                return bodySize
            case (None, None) => throw HttpException("Unknown body size for Content-Length header.")
        }
    }

    func consumeRequest(ctx: HttpContext): Unit {
        if (ctx.request.body is HttpEmptyBody) {
            return
        }
        try {
            // clear request body
            httpLogDebug(logger, "[HttpEngineConn1#consumeRequest]: start read unfinished body")
            while (ctx.request.body.read(trash) > 0) {}
            httpLogDebug(logger, "[HttpEngineConn1#consumeRequest]: finish read body")
        } catch (e: HttpStatusException) {
            if (!ctx.responseFlushedByUser) {
                let response = HttpResponseBuilder()
                    .status(e.statusCode)
                    .header("connection", "close")
                    .body(e.message)
                    .build()
                writeResponse(response)
            }
            close()
            writeTimer.cancel()
            return
        }
    }

    func writeResponseHead(response: HttpResponse, body!: Str = Str.empty): Unit {
        let buf = responseBuffer
        buf.size = 0
        try {
            if (response.version == HTTP1_1 && response.status == HttpStatusCode.STATUS_OK) {
                buf.append("HTTP/1.1 200 OK\r\n")
            } else {
                buf.append(response.version.toString())
                buf.append(" ")
                buf.append(response.status.toString())
                buf.append(" ")
                buf.append(response.phrase)
                buf.append("\r\n")
            }
            response.headers.writeTo(buf)
            if (!body.isEmpty()) {
                buf.append(body)
            }
            conn.write(buf.data[..buf.size])
        } finally {
            // Don't pin an unusually large header for the connection lifetime.
            if (buf.data.size > 2 * WRITE_CHUNK_SIZE) {
                buf.data = conn.bufferedWriter.buf
            }
        }
    }

    func writeChunk(buf: Array<Byte>): Unit {
        conn.writeChunk(buf)
    }

    /**
     * close the connection
     */
    func close(): Unit {
        if (isClosed()) {
            return
        }
        conn.close()
    }

    public func isClosed(): Bool {
        return conn.isClosed()
    }
}
