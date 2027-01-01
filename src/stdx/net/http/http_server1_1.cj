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

private let WIRE_STATUS_200 = Str("HTTP/1.1 200 OK\r\n")
private let WIRE_STATUS_204 = Str("HTTP/1.1 204 No Content\r\n")
private let WIRE_STATUS_400 = Str("HTTP/1.1 400 Bad Request\r\n")
private let WIRE_STATUS_404 = Str("HTTP/1.1 404 Not Found\r\n")
private let WIRE_STATUS_500 = Str("HTTP/1.1 500 Internal Server Error\r\n")
private let WIRE_CONN_CLOSE = Str("connection: close\r\n")

class HttpServer1 <: ProtocolService {
    var quit = false
    var upgraded = false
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

        try {
            while (!server.quit.load() && !quit && !httpConn.isClosed()) {
                process(httpConn)
            }
        } finally {
            keepAliveTimer.cancel()
            synchronized(httpConn.writerMtx) {
                try {
                    httpConn.flushPendingResponses()
                } catch (_: Exception) {}
                httpConn.releaseResponseScratch()
                httpConn.conn.detachServerWindows()
            }
            if (!upgraded && !httpConn.isClosed()) {
                try {
                    httpConn.close()
                } catch (_: Exception) {}
            }
        }
    }

    func process(httpConn: HttpEngineConn1): Unit {
        // block to read request
        let request = httpConn.readRequest() ?? return ()
        httpConn.responseCommitted = false
        httpConn.responseClose = false
        httpConn.deferPipelineFlush = false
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
                let start = httpLogStart(httpConn.logConnId, "[HttpServer1#process] start handle req: ", 160)
                request.writeTo(start)
                httpLogFinish(logger, LogLevel.DEBUG, start)
                let handlerStartTime = MonoTime.now()
                handler.handle(context)
                let duration = MonoTime.now() - handlerStartTime
                let done = httpLogStart(httpConn.logConnId, "[HttpServer1#process] Handler for request ", 64)
                done.append(context.request.method)
                done.append(" ")
                done.append(context.request.url.toString())
                done.append(" took ")
                done.append(duration.toMilliseconds())
                done.append(" ms.")
                httpLogFinish(logger, LogLevel.DEBUG, done)
            } else {
                handler.handle(context)
            }
        } catch (e: SocketException | ConnectionException | TlsException) {
            // Unable to send 500 response, log only.
            httpLogWarn(logger, "[HttpServer1#process] Exception during process: ${e}")
            return quitAndClose()
        } catch (http: HttpStatusException) {
            httpLogWarn(logger, "[HttpServer1#process] Exception due to read request body or trailer: ${http.message}")
            if (!context.responseFlushedByUser && !httpConn.responseCommitted) {
                context.responseBuilder.status(http.statusCode).header("connection", "close")
                httpConn.writeResponse(context)
                // wait for client to finish sending data in flight, and receive response
                sleep(Duration.second)
            }
            return quitAndClose()
        } catch (e: Exception) {
            httpLogWarn(logger, "[HttpServer1#process] Exception during process: ${e}")

            if (!context.upgraded && !context.responseFlushedByUser && !httpConn.responseCommitted) { // websocket && chunked
                let headers = HttpHeaders()
                headers.addKnown(HDR_CONTENT_TYPE, "text/plain; charset=utf-8")
                headers.addKnown(HDR_CONNECTION, "close")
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
            upgraded = true
            quit = true // quit only
            return
        }

        if (context.responded) {
            httpConn.flushPendingResponses()
            return quitAndClose()
        }

        // Coalesce response writeout when another complete pipelined keep-alive
        // request head is already buffered in memory (flushed automatically
        // once the read buffer drains or the 16 KiB staging window fills).
        httpConn.deferPipelineFlush = request.isPersistent && !httpConn.shouldClose &&
            httpConn.hasCompleteBufferedRequest()

        // write response
        consumeRequestAndWriteResponse(context) ?? return ()
        httpConn.deferPipelineFlush = false

        // check keep-alive
        if (!keepAlive(request)) {
            httpConn.flushPendingResponses()
            return quitAndClose()
        }

        // Drain pipelined keep-alive requests already sitting in the read buffer
        // without arming/canceling keepAliveTimer or issuing redundant read syscalls.
        if (httpConn.hasBufferedData()) {
            if (!httpConn.hasCompleteBufferedRequest()) {
                httpConn.flushPendingResponses()
            }
            return
        }

        httpConn.flushPendingResponses()

        let timeout = keepAliveTimeout(request)
        if (timeout != Duration.Max) {
            keepAliveTimer = HttpTimer(start: timeout, task: quitAndClose)
        }
    }

    func consumeRequestAndWriteResponse(context: HttpContext): ?Unit {
        try {
            // RFC 9110 §10.1.1: if the handler finished without reading an
            // Expect: 100-continue body (e.g. rejected the request with 4xx/5xx),
            // do not emit 100 Continue via consumeRequest; close after sending the final response.
            let skipExpectConsume = match (context.request.body) {
                case expectBody: HttpExpectBodyProvider where !expectBody.respondedContinue =>
                    expectBody.timer.cancel()
                    true
                case _ => false
            }
            if (skipExpectConsume) {
                httpConn.shouldClose = true
                if (!context.responseFlushedByUser) {
                    context.responseBuilder._headers?.del("connection")
                    context.responseBuilder.header("connection", "close")
                }
                httpConn.writeResponse(context)
            } else {
                httpConn.consumeRequest(context)
                httpConn.writeResponse(context)
            }
        } catch (e: HttpException) {
            httpLogWarn(logger, "[HttpServer1#consumeRequestAndWriteResponse] failed: ${e}")

            if (!context.upgraded && !context.responseFlushedByUser && !httpConn.responseCommitted) {
                let headers = HttpHeaders()
                headers.addKnown(HDR_CONTENT_TYPE, "text/plain; charset=utf-8")
                headers.addKnown(HDR_CONNECTION, "close")
                context
                    .responseBuilder
                    .status(HttpStatusCode.STATUS_INTERNAL_SERVER_ERROR)
                    .setHeaders(headers)
                    .body("Internal Server Error")
                synchronized(context.writerMtx) {
                    if (!context.upgraded && !context.responseFlushedByUser && !httpConn.responseCommitted) {
                        context.responded = true
                        httpConn.writeResponse(context.responseBuilder.build()) // 500 Internal Server Error
                    }
                }
            }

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
        if (isHttp11(request.version)) {
            return httpKeepAliveTimeout
        }
        if (let Some(v) <- request.headers.slot(HDR_KEEP_ALIVE)?.single) {
            if (let Some(t) <- keepAliveSeconds(v)) {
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

    // Returns the "timeout" parameter. A number without a name is a timeout as well.
    private func keepAliveSeconds(value: String): ?Int64 {
        for (parameter in value.split(",")) {
            let parts = parameter.split("=", 2)
            if (parts.size == 1 || parts[0].trimAscii().toAsciiLower() == "timeout") {
                return Int64.tryParse(parts[parts.size - 1].trimAscii())
            }
        }
        return None
    }

    func keepAlive(request: HttpRequest): Bool {
        return request.isPersistent && !httpConn.responseClose && !httpConn.shouldClose
    }

    protected func closeGracefully(): Unit {
        close()
    }

    protected func close(): Unit {
        httpConn.close()
    }
}

private const COALESCE_SCRATCH_MAX = 16 * 1024

// Never flush a partial header. Write directly into the native send
// window on TCP. Other transports reuse a contiguous scratch array up to 16 KiB.
private class ResponseBuffer <: HeaderBuffer {
    private var data = Str.empty.raw
    private var chunkPrefix = Str.empty.raw
    private var head: ?NativeBuf = None
    private var size = 0

    // The writer lock covers user writes, both upgrade handoffs and final
    // detach. Idle release runs between requests, after sendResponse resets.
    func begin(conn: BufferedConn): Unit {
        if (conn.bufferedWriter.tcp.isSome()) {
            head = conn.bufferedWriter.headerWindow()
        }
    }

    // Only the initial window is borrowed from the connection. Grown
    // windows belong to this response and cannot survive a failed send.
    private func releaseExtra(): Unit {
        let previous = head
        head = None
        if (let Some(w) <- previous && w.size > WRITE_CHUNK_SIZE) {
            w.release()
        }
    }

    func reset(): Unit {
        releaseExtra()
        size = 0
        if (data.size > COALESCE_SCRATCH_MAX) {
            data = Str.empty.raw
        }
    }

    func releaseScratch(): Unit {
        releaseExtra()
        size = 0
        data = Str.empty.raw
    }

    func send(conn: BufferedConn, body: Str, deferFlush!: Bool = false): Unit {
        if (let Some(w) <- head) {
            conn.bufferedWriter.sendResponse(w, size, body.raw, deferFlush: deferFlush)
        } else {
            conn.bufferedWriter.sendResponseBytes(data, size, body.raw, deferFlush: deferFlush)
        }
    }

    // Only three-digit codes fit the fixed-width representation.
    func statusLine(version: Protocol, status: UInt16): Unit {
        if (isHttp11(version)) {
            match (status) {
                case 200 => return append(WIRE_STATUS_200)
                case 204 => return append(WIRE_STATUS_204)
                case 400 => return append(WIRE_STATUS_400)
                case 404 => return append(WIRE_STATUS_404)
                case 500 => return append(WIRE_STATUS_500)
                case _ => ()
            }
        }
        append(version.toString())
        if (let Some(w) <- head && status >= 100u16 && status <= 999u16 && size + 5 <= w.size) {
            let p = w.ptr
            unsafe {
                p.write(size, WS)
                p.write(size + 1, b'0' + Byte(status / 100))
                p.write(size + 2, b'0' + Byte(status / 10 % 10))
                p.write(size + 3, b'0' + Byte(status % 10))
                p.write(size + 4, WS)
            }
            size += 5
        } else {
            append(" ")
            append(status.toString())
            append(" ")
        }
        append(STATUS_TEXT.get(status) ?? "")
        append("\r\n")
    }

    public func append(str: String): Unit {
        append(Str(str))
    }

    private func reserve(required: Int64): Unit {
        if (let Some(w) <- head) {
            if (required > w.size) {
                let larger = w.grow(size, required)
                releaseExtra()
                head = larger
            }
        } else if (required > data.size) {
            let larger = Array<Byte>(max(512i64, max(data.size * 2, required)), repeat: 0)
            data.copyTo(larger, 0, 0, size)
            data = larger
        }
    }

    // Generated lengths are nonnegative. Reserve before taking a native
    // pointer, then fill backwards into the final coalesced header window.
    public func appendLength(length: Int64): Unit {
        append(WIRE_CONTENT_LENGTH_PREFIX)
        var digits = 1
        var n = length
        while (n >= 10) {
            n /= 10
            digits++
        }
        let end = size + digits
        reserve(end + 2)
        n = length
        var i = end
        if (let Some(w) <- head) {
            let p = w.ptr
            unsafe {
                do {
                    i--
                    p.write(i, b'0' + Byte(n % 10))
                    n /= 10
                } while (i > size)
                p.write(end, CR)
                p.write(end + 1, LF)
            }
        } else {
            do {
                i--
                data[i] = b'0' + Byte(n % 10)
                n /= 10
            } while (i > size)
            data[end] = CR
            data[end + 1] = LF
        }
        size = end + 2
    }

    func appendChunkPrefix(length: Int64): Unit {
        if (head.isNone()) {
            reserve(size + 18)
            size = putChunkPrefix(data, size, length)
        } else {
            if (chunkPrefix.isEmpty()) {
                chunkPrefix = Array<Byte>(18, repeat: 0)
            }
            let end = putChunkPrefix(chunkPrefix, 0, length)
            append(Str(chunkPrefix[..end]))
        }
    }

    public func append(str: Str): Unit {
        let required = size + str.size
        reserve(required)
        if (let Some(w) <- head) {
            w.copyFrom(size, str.raw)
        } else {
            str.raw.copyTo(data, 0, size, str.size)
        }
        size = required
    }
}

// Single-entry pool owned by the serial HTTP/1 reader. Only the fields
// needed for framing, host validation and persistence are decoded here.
// Nothing in this object (including the mutable values) reaches user code.
private class RequestScratch {
    let headers = HttpHeaders()
    let request: HttpRequest
    private let host = HeaderValue("")
    private let connection = HeaderValue("")
    private let length = HeaderValue("")

    init() {
        request = HttpRequest(_headers: headers)
    }

    func reset(): Unit {
        request.reset()
        host._single = ""
        connection._single = ""
        length._single = ""
    }

    // Only offsets and slot IDs are cached. Identical field layouts can share
    // this immutable index even when every name and value differs.
    private var layout = Array<FieldSpan>()

    func snapshot(text: String, start: Int64, fields: Array<FieldSpan>, mask: UInt64): RequestFields {
        if (!sameLayout(fields)) {
            layout = fields.clone()
        }
        return RequestFields(text, start, layout, mask, request.isPersistent)
    }

    private func sameLayout(fields: Array<FieldSpan>): Bool {
        if (layout.size != fields.size) {
            return false
        }
        for (i in 0..fields.size) {
            let a = layout[i]
            let b = fields[i]
            if (a.id != b.id || a.colon != b.colon || a.beg != b.beg || a.last != b.last || a.end != b.end) {
                return false
            }
        }
        return true
    }

    func prepare(text: String, fields: Array<FieldSpan>, version: Protocol): Bool {
        request._version = version
        for (field in fields) {
            let id = Int64(field.id)
            let slot = match {
                case id == HDR_HOST => host
                case id == HDR_CONNECTION => connection
                case id == HDR_CONTENT_LENGTH => length
                case _ => continue
            }
            // Preserve the general parser's duplicate handling, normalization
            // of comma-separated lengths and diagnostics for empty fields.
            if (field.beg == field.last || !slot._single.isEmpty()) {
                return false
            }
            let value = text[Int64(field.beg)..Int64(field.last)]
            if (id == HDR_CONTENT_LENGTH && value.contains(",")) {
                return false
            }
            slot._single = value
            headers.put(Str(headerNames[id]), id, slot)
        }
        return true
    }
}

class HttpEngineConn1 <: HttpEngineConn & BodyProviderConn {
    let conn: BufferedConn
    // The serving thread keeps its connection context for the entire loop.
    // A user can also write from another thread with its own logging context.
    private let servingThread = Thread.currentThread.id
    private let servingConnId = ThreadContext.connId
    prop logConnId: ?UInt64 {
        get() {
            if (Thread.currentThread.id == servingThread) { servingConnId } else { ThreadContext.connId }
        }
    }
    private let responseBuffer: ResponseBuffer
    private let remoteAddress: SocketAddress
    let writerMtx = Mutex()
    var _logger: ?Logger = None
    let _isReadTimeout = AtomicBool(false)

    var writeTimer = HttpTimer.empty
    var currentReadTimer = HttpTimer.empty
    var responseCommitted = false
    var responseClose = false
    var shouldClose = false
    var deferPipelineFlush = false

    // Only for draining built-in request providers. Never pass this array
    // to a user-provided response stream or to an upgraded transport.
    private var drainBuffer = Str.empty.raw
    private var requestScratch: ?RequestScratch = None
    private var internalHeaders: ?HttpHeaders = None

    func hasBufferedData(): Bool {
        conn.bufferedReader.remainingData > 0
    }

    func hasCompleteBufferedRequest(): Bool {
        conn.bufferedReader.hasCompleteBufferedHead()
    }

    func flushPendingResponses(): Unit {
        conn.flushPendingResponses()
    }

    func releaseResponseScratch(): Unit {
        responseBuffer.releaseScratch()
        requestScratch = None
        drainBuffer = Str.empty.raw
    }
    public prop isReadTimeout: AtomicBool {
        get() {
            _isReadTimeout
        }
    }

    init(socket: StreamingSocket) {
        remoteAddress = socket.remoteAddress
        conn = BufferedConn(socket, initialSize: 0)
        conn.enableServerWindows()
        responseBuffer = ResponseBuffer()
    }

    public prop clientCertificate: ?Array<Certificate> {
        get() {
            return match (conn.socket) {
                case tlsConn: TlsConnection => tlsConn.handshakeResult?.peerCertificate ?? None
                case _ => None
            }
        }
    }

    func detachForUpgrade(): BufferedConn {
        currentReadTimer.cancel()
        currentReadTimer = HttpTimer.empty
        writeTimer.cancel()
        conn.detachServerWindows(upgrading: true)
        return conn
    }

    public func getSocket(): StreamingSocket {
        return detachForUpgrade()
    }

    public func closeConn(): Unit {
        shouldClose = true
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
                currentReadTimer = readTimer
            }
            if (conn.bufferedReader.remainingData == 0) {
                conn.waitForRequest()
            }
            // 1. read request line
            let head = conn.bufferedReader.tryRequestHead(maxRequestHeaderSize)
            let (line, method, requestTarget, version) = if (let Some((text, first, second, proto, _)) <- head) {
                let reader = conn.bufferedReader
                let m = if (!reader.lastMethod.isEmpty()) { reader.lastMethod } else { text[..first] }
                finishRequestLine(text[..second + 9], m, text[first + 1..second], proto,
                    simpleOrigin: reader.lastSimpleOrigin)
            } else {
                readRequestLine()
            }
            // 2. Parse only the control fields for ordinary HTTP/1.1 heads.
            // Both representations go through exactly the same validation.
            let request = HttpRequest(_method: method, _url: requestTarget, _version: version,
                _remoteAddr: remoteAddress)
            let headers = if (let Some((text, _, second, _, fields)) <- head) {
                requestHeaders(request, text, second + 11, fields, conn.bufferedReader.lastHeaderMask)
            } else {
                if (readHeaderTimeout != Duration.Max) {
                    readHeaderTimer = setReadHeaderTimout()
                }
                let h = readHeaderFields()
                readHeaderTimer.cancel()
                h
            }
            // check http header fields
            let (contentLength, chunked, expectContinue) = if (headers.simpleRequest()) {
                checkHost(headers, version)
                (Option<Int64>.None, false, false)
            } else {
                let (length, chunk) = checkHeaderFields(headers, version)
                (length, chunk, !isHttp10(version) && expected100Continue(headers))
            }

            // Never expose the scratch headers to a handler, a body provider
            // or a retained context. Chunked and Expect use full owned fields.
            if (request.pendingFields.isNone()) {
                request._headers = headers
            }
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
                        currentReadTimer = HttpTimer.empty
                        HttpEmptyBody.INSTANCE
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
        } finally {
            requestScratch?.reset()
        }
        // Failed to read request, close the connection.
        close()
        return None
    }

    private func requestHeaders(request: HttpRequest, text: String, start: Int64, fields: Array<FieldSpan>,
        mask: UInt64): HttpHeaders {
        const FULL_FIELDS = HDR_MASK_TRANSFER_ENCODING | HDR_MASK_EXPECT | HDR_MASK_TRAILER |
            HDR_MASK_UPGRADE | HDR_MASK_DUPLICATE_HOST
        if (isHttp11(request.version) && (mask & FULL_FIELDS) == 0u64 && !logger.enabled(LogLevel.DEBUG)) {
            let scratch = requestScratch ?? RequestScratch()
            requestScratch = scratch
            if (scratch.prepare(text, fields, request.version)) {
                request.pendingFields = scratch.snapshot(text, start, fields, mask)
                return scratch.headers
            }
        }
        return readOwnedFields(text, start, fields, mask)
    }

    func logExceptionAndCancelTimer(e: Exception, readTimer: HttpTimer, readHeaderTimer: HttpTimer): Unit {
        httpLogWarn(logger, "[HttpEngineConn1#readRequest] exception: ${e}")
        readTimer.cancel()
        currentReadTimer = HttpTimer.empty
        readHeaderTimer.cancel()
    }

    /**
     * @return (contentLength, chunked)
     */
    func checkHeaderFields(headers: HttpHeaders, version: Protocol): (?Int64, Bool) {
        // check field-name: Host in request Header
        checkHost(headers, version)

        // RFC 9112 §6.1: Transfer-Encoding is not defined for HTTP/1.0
        if (isHttp10(version) && headers.slot(HDR_TRANSFER_ENCODING).isSome()) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST,
                "Transfer-Encoding is not supported in HTTP/1.0.")
        }

        // check content-length and chunked
        let (contentLength, chunked) = try {
            checkClAndTe(headers, isReq: true)
        } catch (e: HttpStatusException) {
            throw e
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

    private func readField(debug: Bool): (Str, Int64, String) {
        let reader = conn.bufferedReader
        if (reader.remainingData == 0) {
            reader.fill()
        }
        if (let Some((name, id, value, text)) <- reader.tryHeaderField(debug)) {
            if (debug && !name.isEmpty()) {
                logField(text)
            }
            return (name, id, value)
        }
        let line = try {
            conn.readLine(strictCrlf: true)
        } catch (_: HttpException) {
            throw HttpStatusException(HttpStatusCode.STATUS_REQUEST_HEADER_FIELDS_TOO_LARGE,
                "Single header size exceeds limit '${MAX_LINE_SIZE}'.")
        }
        if (line.isEmpty()) {
            return (Str.empty, HDR_CUSTOM, "")
        }
        if (debug) {
            logField(line.toString())
        }
        let (name, id, bytes) = parseHeaderField(line, true)
        return (name, id, bytes.toString())
    }

    private func logField(line: String): Unit {
        let buf = httpLogStart(logConnId, "[HttpEngineConn1#readHeaderFields] header line: ", line.size + 1)
        buf.append(line)
        buf.append(".")
        httpLogFinish(logger, LogLevel.DEBUG, buf)
    }

    private func addField(headers: HttpHeaders, name: Str, id: Int64, value: String): Unit {
        if (!value.isEmpty()) {
            headers.add(name, id, value)
        } else if (id == HDR_CONTENT_LENGTH || id == HDR_TRANSFER_ENCODING || id == HDR_HOST) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Empty ${name} header.")
        }
    }

    // Slice only immutable text, with no native borrow across logger calls.
    private func readOwnedFields(text: String, start: Int64, fields: Array<FieldSpan>, mask: UInt64): HttpHeaders {
        let headers = HttpHeaders()
        let debug = logger.enabled(LogLevel.DEBUG)
        var pos = start
        for (field in fields) {
            let end = Int64(field.end)
            if (debug) {
                logField(text[pos..end])
            }
            let id = Int64(field.id)
            let beg = Int64(field.beg)
            let last = Int64(field.last)
            if (id >= 0 && beg < last) {
                headers.addKnown(id, text[beg..last])
            } else {
                let key = text[pos..Int64(field.colon)]
                let value = text[beg..last]
                // toAsciiLower returns the original slice for lowercase keys.
                addField(headers, Str(key.toAsciiLower()), id, value)
            }
            pos = end + 2
        }
        headers.headerMask |= mask
        return headers
    }

    func readHeaderFields(): HttpHeaders {
        let headers = HttpHeaders()
        var headerSize = 0
        var headerCount = 0
        let debug = logger.enabled(LogLevel.DEBUG)
        while (true) {
            let (name, id, value) = readField(debug)
            if (name.isEmpty()) {
                break
            }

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

            addField(headers, name, id, value)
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
        let (text, method, target, version) = requestParts()
        finishRequestLine(text, method, target, version)
    }

    private func finishRequestLine(text: String, method: String, target: String, version: Protocol,
        simpleOrigin!: Bool = false): (String, String, URL, Protocol) {
        if (logger.enabled(LogLevel.DEBUG)) {
            let buf = httpLogStart(logConnId, "[HttpEngineConn1#readRequestLine] request line: ", text.size)
            buf.append(text)
            httpLogFinish(logger, LogLevel.DEBUG, buf)
        }
        let url = if (simpleOrigin && !logger.enabled(LogLevel.TRACE)) {
            URL(simpleOriginPath: target)
        } else {
            parseUrl(target, method)
        }
        return (text, method, url, version)
    }

    private func requestParts(): (String, String, String, Protocol) {
        // Ignore one leading empty line, including a CRLF split over reads.
        var line = Str.empty
        try {
            if (let Some(parts) <- conn.bufferedReader.tryRequestLine()) {
                return parts
            }
            line = readLine()
            if (line.isEmpty()) {
                if (let Some(parts) <- conn.bufferedReader.tryRequestLine()) {
                    return parts
                }
                line = readLine()
            }
        } catch (e: HttpException) {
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
        let (method, target, version) = parseAndCheckRequestLine(text)
        return (text, method, target, version)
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
            httpLogConn(logger, LogLevel.TRACE, logConnId, "[HttpEngineConn1#parseUrl] parsing request target.")
        }
        if (method != "CONNECT" && simpleOriginPath(_requestTarget)) {
            return URL(simpleOriginPath: _requestTarget)
        }
        // A target starting with one slash cannot carry a scheme or an authority,
        // so a successful parse is always origin-form.
        if (method != "CONNECT" && _requestTarget.size > 1 && _requestTarget[0] == b'/' && _requestTarget[1] != b'/') {
            try {
                return URL.parse(_requestTarget)
            } catch (e: Exception) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid request target.")
            }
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

        if (!scheme.isEmpty() || !userInfo.isEmpty() || !path.isEmpty() || !query.isNone() || !fragment.isNone()) {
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

    /*
     * A server MUST respond with a 400 (Bad Request) status code to any HTTP/1.1 request message that lacks a Host header field
     * and to any request message that contains more than one Host header field line or a Host header field with an invalid field value.
     */
    func checkHost(headers: HttpHeaders, version: Protocol): Unit {
        // host should be and only one
        let hv = match (version) {
            case HTTP1_0 => headers.slot(HDR_HOST) ?? return ()
            case _ => headers.slot(HDR_HOST) ?? throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, // cjlint-ignore !G.EXP.03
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
        return isValidHostByte(b)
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
            logResponse("[HttpEngineConn1#writeResponse] response:\r\n", response)
        }

        if (isHeadRequest || (!chunked && contentLength == 0)) {
            writeResponseHead(response)
            return
        }
        if (!chunked && let raw: HttpRawBody <- response.body) {
            writeResponseHead(response, body: Str(raw.rawBody[..contentLength]))
            return
        }
        if (!chunked) {
            if (contentLength <= WRITE_CHUNK_SIZE) {
                writeResponseHead(response, body: readSmallBody(response.body, contentLength))
            } else {
                writeStream(response, contentLength)
            }
            return
        }
        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogConn(logger, LogLevel.DEBUG, logConnId, "[HttpEngineConn1#writeResponse] chunked = true.")
        }
        checkTrailer(response)
        // Coalesce small/medium chunked HttpRawBody + final chunk + trailers into one contiguous write.
        if (let raw: HttpRawBody <- response.body && raw.length <= WRITE_CHUNK_SIZE) {
            writeCoalescedChunkedResponse(response, raw)
            return
        }
        if (let _: HttpEmptyBody <- response.body) {
            writeCoalescedChunkedResponse(response, HttpRawBody(Str.empty.raw))
            return
        }
        writeResponseHead(response)
        this.writeBodyByChunk(response.body)
        let end = StringBuilder(64)
        end.append("0\r\n")
        response.trailers.writeTo(end)
        conn.write(end.toString())
    }

    private func writeCoalescedChunkedResponse(response: HttpResponse, raw: HttpRawBody): Unit {
        let buf = responseBuffer
        buf.begin(conn)
        try {
            buf.statusLine(response.version, response.status)
            response.headers.writeTo(buf)
            if (raw.length > 0) {
                buf.appendChunkPrefix(raw.length)
                buf.append(Str(raw.rawBody))
                buf.append(WIRE_CRLF)
            }
            buf.append("0\r\n")
            response.trailers.writeTo(buf)
            if (response.status / 100 != 1) {
                responseCommitted = true
                if (response.headers.connectionContains("close")) {
                    responseClose = true
                }
            }
            let deferNow = deferPipelineFlush && response.status / 100 != 1 &&
                !responseClose && !shouldClose && writeTimeout == Duration.Max &&
                hasCompleteBufferedRequest()
            buf.send(conn, Str.empty, deferFlush: deferNow)
        } finally {
            buf.reset()
        }
    }

    /*
     * If the response contains the "transfer-encoding" header, this method is invoked when the body is written.
     */
    func writeBodyByChunk(body: InputStream): Unit {
        httpLogConn(logger, LogLevel.TRACE, logConnId, "[HttpEngineConn1#writeBodyByChunk] write body by chunked encoding.")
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

    // Bound the staging space for a streaming body. Send the first available
    // block with the header and never read past the declared length.
    private func writeStream(response: HttpResponse, length: Int64): Unit {
        let block = Array<Byte>(min(length, 64 * 1024), repeat: 0)
        let body = response.body
        var remaining = length
        while (remaining > 0) {
            let n = body.read(block[..min(remaining, block.size)])
            if (n == 0) {
                // The first block may already be on the wire. Do not append
                // an error response to an incomplete fixed-length body.
                throw ConnectionException("Body shorter than declared content-length '${length}'.")
            }
            if (remaining == length) {
                writeResponseHead(response, body: Str(block[..n]))
            } else {
                conn.write(block[..n])
            }
            remaining -= n
        }
    }

    private func logResponse(prefix: String, response: HttpResponse): Unit {
        let buf = httpLogStart(logConnId, prefix, 192)
        response.writeTo(buf)
        httpLogFinish(logger, LogLevel.DEBUG, buf)
    }

    private func logHead(response: HttpResponse, statusPrefix: String, fieldsPrefix: String): Unit {
        let status = httpLogStart(logConnId, statusPrefix, 64)
        response.writeStatus(status)
        httpLogFinish(logger, LogLevel.DEBUG, status)
        let fields = httpLogStart(logConnId, fieldsPrefix, 128)
        response.headers.writeTo(fields)
        httpLogFinish(logger, LogLevel.DEBUG, fields)
    }

    private func forbidsBody(status: UInt16, request: ?HttpRequest): Bool {
        return status / 100 == 1 || status == HttpStatusCode.STATUS_NO_CONTENT ||
            status == HttpStatusCode.STATUS_NOT_MODIFIED ||
            (status / 100 == 2 && request?.method == "CONNECT")
    }

    func checkResponseHeader(response: HttpResponse, bodySize: ?Int64): (?Int64, Bool) {
        if (logger.enabled(LogLevel.DEBUG)) {
            logHead(response, "[HttpEngineConn1#checkResponse] raw status line: ",
                "[HttpEngineConn1#checkResponse] raw response headers: ")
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
            headers.addKnown(HDR_CONNECTION, "close")
        }
        checkConnection(headers)

        headers.setKnown(HDR_DATE, currentHttpDate().headerStr)

        // check the logic of "content-length" and "transfer-encoding" in response header
        var (contentLength, chunked) = checkClAndTe(headers)
        if (chunked) {
            checkTrailerInHeader(headers, false)
        }

        let reqIsHttp10 = if (let Some(req) <- response.request) { isHttp10(req.version) } else { false }
        if (isHttp10(response.version) || reqIsHttp10) {
            if (chunked) {
                throw HttpException("Chunked transfer encoding is not supported in HTTP/1.0.")
            }
            if (isHttp10(response.version)) {
                httpLogWarn(logger, "[HttpEngineConn1#checkResponse] HTTP/1.0 response is not supported")
                response._version = http11
            }
        }

        // Any response to a HEAD request and any response with a 1xx (Informational), 204 (No Content), or 304 (Not Modified) status code
        // is always terminated by the first empty line after the header fields, regardless of the header fields present in the message,
        // and thus cannot contain a message body or trailer section.
        // RFC 9112 6.3.1
        if (forbidsBody(response.status, response.request)) {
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
            logHead(response, "[HttpEngineConn1#checkResponse] status line: ",
                "[HttpEngineConn1#checkResponse] response headers: ")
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
                logResponse("[HttpEngineConn1#writeResponse] response: ", response)
                if (!ctx.responseFlushedWithChunked || ctx.request.method == "HEAD") {
                    writeTimer.cancel()
                    if (!ctx.responseFlushedWithChunked && ctx.responseRemainingLength > 0) {
                        close()
                        throw ConnectionException(
                            "Response body shorter than declared content-length: '${ctx.responseRemainingLength}' bytes remaining."
                        )
                    }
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
                !isHttp10(builder._version) && let raw: HttpRawBody <- builder._body &&
                (builder._headers?.simpleResponse() ?? true)) {
                let status = builder._status ?? HttpStatusCode.STATUS_OK
                if (!forbidsBody(status, builder._request)) {
                    writeFixedResponse(builder, status, raw)
                    return
                }
            }
            let response = builder.build()
            // Only reuse headers created here for a private wire response.
            // Handlers may retain contexts, builders and supplied headers.
            if (response._headers.isSome()) {
                writeTimedResponse(response)
            } else {
                let headers = internalHeaders ?? HttpHeaders()
                internalHeaders = headers
                response._headers = headers
                try {
                    writeTimedResponse(response)
                } finally {
                    headers.reset()
                }
            }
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

    // No framing or hop-by-hop fields supplied. The only mutations
    // required are the same generated fields as checkResponseHeader and
    // checkClWithBodySize. Keep them visible to callers retaining headers.
    private func writeFixedResponse(builder: HttpResponseBuilder, status: UInt16, raw: HttpRawBody): Unit {
        let supplied = builder._headers
        let persistent = builder._request?.isPersistent ?? true
        let body = if (builder._request?.method == "HEAD") { Str.empty } else { Str(raw.rawBody) }
        if (supplied.isNone()) {
            // Fast path: no user-retained headers; serialize directly with cached 37-byte Date line.
            let buf = responseBuffer
            buf.begin(conn)
            try {
                buf.statusLine(builder._version, status)
                buf.append(if (persistent) { WIRE_CONN_KEEP_ALIVE } else { WIRE_CONN_CLOSE })
                buf.appendLength(raw.length)
                buf.append(currentHttpDate().wireDateLineStr)
                buf.append(WIRE_CRLF)
                if (status / 100 != 1) {
                    responseCommitted = true
                    if (!persistent) {
                        responseClose = true
                    }
                }
                let deferNow = deferPipelineFlush && status / 100 != 1 && persistent &&
                    !responseClose && !shouldClose && writeTimeout == Duration.Max &&
                    hasCompleteBufferedRequest()
                buf.send(conn, body, deferFlush: deferNow)
            } finally {
                buf.reset()
            }
            return
        }
        let headers = supplied.getOrThrow()
        let connection = if (persistent) { "keep-alive" } else { "close" }
        headers.setResponseFields(connection, currentHttpDate().headerStr, raw.length)
        sendResponse(builder._version, status, headers, body)
    }

    public func writeResponseByWriter(ctx: HttpContext, bodyData: Array<UInt8>): Unit {
        if (conn.isClosed()) {
            throw HttpException("Connection is closed, response cannot be written.")
        }
        conn.flushPendingResponses()
        let response = ctx.responseBuilder.build()
        let request = response.request ?? return ()

        if (!ctx.responseFlushedByUser) {
            let (cl, chunked) = checkResponseHeader(response, bodyData.size)
            if (cl.isNone() && !chunked) {
                throw HttpException("Response requires Content-Length header or chunked encoding.")
            }

            let noBody = request.method == "HEAD" || forbidsBody(response.status, response.request)
            let declaredLen = if (!chunked && !noBody) { cl ?? 0 } else { -1 }
            if (declaredLen >= 0 && bodyData.size > declaredLen) {
                throw HttpException(
                    "Response body length '${bodyData.size}' exceeds declared content-length '${declaredLen}'.")
            }

            if (writeTimeout != Duration.Max) {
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
            }

            let combine = !chunked && !noBody && declaredLen == bodyData.size
            writeResponseHead(response, body: if (combine) { Str(bodyData) } else { Str.empty })
            ctx.responseFlushedByUser = true
            ctx.responseFlushedWithChunked = chunked
            if (combine) {
                ctx.responseRemainingLength = 0
                return
            }
            ctx.responseRemainingLength = if (declaredLen >= 0) { declaredLen } else { -1 }
        }
        if (bodyData.size == 0 || request.method == "HEAD" || forbidsBody(response.status, response.request)) {
            return
        }

        if (ctx.responseFlushedWithChunked) {
            this.writeBodyByChunk(HttpRawBody(bodyData))
        } else {
            if (ctx.responseRemainingLength >= 0 && bodyData.size > ctx.responseRemainingLength) {
                throw HttpException(
                    "Response body length '${bodyData.size}' exceeds remaining content-length '${ctx.responseRemainingLength}'."
                )
            }
            // write body directly
            this.conn.write(bodyData)
            if (ctx.responseRemainingLength >= 0) {
                ctx.responseRemainingLength -= bodyData.size
            }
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
                response.headers.setGeneratedLength(bodySize)
                return bodySize
            case (None, None) => throw HttpException("Unknown body size for Content-Length header.")
        }
    }

    func consumeRequest(ctx: HttpContext): Unit {
        let body = ctx.request.body
        let provider = (body as HttpExpectBodyProvider)?.realBody ?? body
        match (provider) {
            case _: HttpEmptyBody => return
            case normal: HttpNormalBodyProvider where normal.failed =>
                shouldClose = true
                if (!ctx.responseFlushedByUser) {
                    ctx.responseBuilder._headers?.del("connection")
                    ctx.responseBuilder.header("connection", "close")
                }
                return
            case chunks: HttpChunkedBodyProvider where chunks.failed =>
                shouldClose = true
                if (!ctx.responseFlushedByUser) {
                    ctx.responseBuilder._headers?.del("connection")
                    ctx.responseBuilder.header("connection", "close")
                }
                return
            case normal: HttpNormalBodyProvider where normal.eof => return
            case chunks: HttpChunkedBodyProvider where chunks.eof => return
            case _ => ()
        }
        try {
            // clear request body
            httpLogConn(logger, LogLevel.DEBUG, logConnId, "[HttpEngineConn1#consumeRequest]: start read unfinished body")
            if (drainBuffer.isEmpty()) {
                drainBuffer = Array<Byte>(READ_CHUNK_SIZE, repeat: 0)
            }
            while (body.read(drainBuffer) > 0) {}
            httpLogConn(logger, LogLevel.DEBUG, logConnId, "[HttpEngineConn1#consumeRequest]: finish read body")
        } catch (e: HttpStatusException) {
            if (!ctx.responseFlushedByUser) {
                let response = HttpResponseBuilder()
                    .status(e.statusCode)
                    .header("connection", "close")
                    .body(e.message)
                    .build()
                synchronized(ctx.writerMtx) {
                    if (!ctx.upgraded && !ctx.responseFlushedByUser) {
                        ctx.responded = true
                        writeResponse(response)
                    }
                }
            }
            close()
            writeTimer.cancel()
            return
        }
    }

    func writeResponseHead(response: HttpResponse, body!: Str = Str.empty): Unit {
        sendResponse(response.version, response.status, response.headers, body)
    }

    private func sendResponse(version: Protocol, status: UInt16, headers: HttpHeaders, body: Str): Unit {
        let buf = responseBuffer
        buf.begin(conn)
        try {
            buf.statusLine(version, status)
            headers.writeTo(buf)
            if (status / 100 != 1) {
                responseCommitted = true
                if (headers.connectionContains("close")) {
                    responseClose = true
                }
            }
            let deferNow = deferPipelineFlush && status / 100 != 1 && !responseClose &&
                !shouldClose && writeTimeout == Duration.Max && hasCompleteBufferedRequest()
            buf.send(conn, body, deferFlush: deferNow)
        } finally {
            buf.reset()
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
