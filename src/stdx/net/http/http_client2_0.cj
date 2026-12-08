/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.net.*
import std.sync.*
import std.time.MonoTime
import std.collection.*
import std.convert.Parsable
import stdx.encoding.url.*
import stdx.net.tls.common.*
import stdx.log.*

// Carries an unpublished engine and its original write error to the acquisition caller.
private class InitialWriteFailure <: Exception {
    InitialWriteFailure(let engine: HttpClientEngine2, let original: Exception) {}
}

private class EngineClosingException <: Exception {}

class HttpClient2 <: HttpClient {
    // store all connections, key is domain or host:port
    let engines = HashMap<ConnectMapKey, HttpClientEngine2>()
    // store closing connections
    let closingEngines = HashMap<ConnectMapKey, ArrayList<HttpClientEngine2>>(0)
    let engineLock = Mutex()
    private let connectLock = Mutex()
    private let connectCond: Condition
    private let inFlightConnects = HashMap<ConnectMapKey, Thread>()
    let connector: Connector
    let tlsConfig: TlsConfig
    let proxy: String
    let client: Client
    let logger: Logger
    // the cross-scheme proxy bypass warning is emitted at most once per client
    let crossSchemeProxyWarned = AtomicBool(false)
    let localSettings: Map<UInt16, UInt32> = HashMap<UInt16, UInt32>()
    let readTimeout: Duration
    let writeTimeout: Duration

    init(client: Client) {
        synchronized(connectLock) { connectCond = connectLock.condition() }
        this.client = client
        this.connector = client.connector
        this.readTimeout = client.readTimeout
        this.writeTimeout = client.writeTimeout
        this.proxy = client.httpsProxy
        this.logger = client.logger
        // h2c not supported , so if it's plain connection throws
        this.tlsConfig = client
            .getTlsConfig()
            .getOrThrow({
                => HttpConnectionException(ProtocolError, "HTTP/2 client must have a tls config.")
            })

        localSettings.add(SettingsHeaderTableSize.code, client.headerTableSize)
        localSettings.add(SettingsEnablePush.code, if (client.enablePush) {
            1
        } else {
            0
        })
        localSettings.add(SettingsMaxConcurrentStreams.code, client.maxConcurrentStreams)
        localSettings.add(SettingsInitialWindowSize.code, client.initialWindowSize)
        localSettings.add(SettingsMaxFrameSize.code, client.maxFrameSize)
        localSettings.add(SettingsMaxHeaderListSize.code, client.maxHeaderListSize)
        localSettings.add(SettingsEnableConnectProtocol.code, 0)
        localSettings.add(SettingsNoRfc7540Priorities.code, 0)
        httpLogDebug(logger, "[HttpClient2#init] HttpClient2 initial success")
    }

    func close(): Unit {
        synchronized(connectLock) { connectCond.notifyAll() }
        let pending = ArrayList<HttpClientEngine2>()
        synchronized(engineLock) {
            for (engine in engines.values()) {
                pending.add(engine)
            }
            engines.clear()
            for (retiring in closingEngines.values()) {
                for (engine in retiring) {
                    pending.add(engine)
                }
            }
            closingEngines.clear()
        }
        var firstError: ?Exception = None
        for (engine in pending) {
            try {
                engine.close()
            } catch (e: Exception) {
                if (firstError.isNone()) { firstError = e }
            }
        }
        if (let Some(e) <- firstError) { throw e }
        httpLogDebug(logger, "[HttpClient2#close] client closed")
    }

    public func request(req: HttpRequest): HttpResponse {
        return requestImpl(req, retryAvailable: true)
    }

    private func requestImpl(req: HttpRequest, retryAvailable!: Bool): HttpResponse {
        // get engine, check engine status(rebuild if stream overflow or exception ocurred)
        if (req.url.scheme != "https") {
            throw HttpException("HTTP/2 requires HTTPS scheme.")
        }
        let (targetAddrPort, proxyAddrPort, isToProxy) = parseHostAndPort(req.url)
        if (req.headers.get("host").isEmpty()) {
            req.headers.set("host", "${targetAddrPort.addr}:${targetAddrPort.port}")
        }
        let connnectKey: ConnectMapKey = match ((isToProxy)) {
            case false => ConnectMapKey(targetAddrPort, None<AddrPort>, "")
            case true => ConnectMapKey(targetAddrPort, proxyAddrPort, resolveProxyAuth(req, proxy))
        }
        let (engine, reused) = acquireEngine(connnectKey, isToProxy)
        try {
            return engine.request(req)
        } catch (e: EngineClosingException) {
            if (!retryAvailable) { throw HttpException("Connection closed.") }
        } catch (e: HttpException | SocketException | ConnectionException | TlsException) {
            if (!retryAvailable || !reused || engine.receivedGoaway.load() ||
                !(engine.quit.load() || engine.conn.isClosed()) ||
                !isIdempotentMethod(req.method)) {
                throw e
            }
            engine.shutdown()
        }
        return requestImpl(req, retryAvailable: false)
    }

    private func acquireEngine(key: ConnectMapKey, isToProxy: Bool): (HttpClientEngine2, Bool) {
        try {
            return acquireInitializedEngine(key, isToProxy)
        } catch (failure: InitialWriteFailure) {
            try { failure.engine.shutdown() } catch (_: Exception) {}
            throw failure.original
        }
    }

    private func acquireInitializedEngine(key: ConnectMapKey, isToProxy: Bool): (HttpClientEngine2, Bool) {
        var isOwner = false
        synchronized(connectLock) {
            while (true) {
                if (client.isClosed.load()) { throw HttpException("Client is already closed.") }
                let current = synchronized(engineLock) { engines.get(key) }
                if (let Some(v) <- current && !v.quit.load() && !v.isClosing() &&
                    v.lastStreamId.load() < v.maxStreamId.load()) {
                    return (v, true)
                }
                // Only top-level callers register or wait; an owner cannot depend on another owner.
                if (inFlightConnects.any({ _, owner => refEq(owner, Thread.currentThread) })) { break }
                if (inFlightConnects.contains(key)) {
                    connectCond.wait()
                } else {
                    inFlightConnects.add(key, Thread.currentThread)
                    isOwner = true
                    break
                }
            }
        }
        let (engine, previous, accepted) = try {
            let newEngine = createEngine(key, isToProxy)
            let (published, replaced) = synchronized(engineLock) {
                if (client.isClosed.load() || newEngine.shutdownStarted.load()) {
                    (false, None<HttpClientEngine2>)
                } else if (let Some(v) <- engines.add(key, newEngine) && !refEq(v, newEngine) && !v.quit.load()) {
                    // The connector may have published another engine reentrantly.
                    closingEngines.getIfAbsent(key, ArrayList<HttpClientEngine2>()).add(v)
                    (true, Some(v))
                } else {
                    (true, None<HttpClientEngine2>)
                }
            }
            (newEngine, replaced, published)
        } finally {
            if (isOwner) {
                synchronized(connectLock) {
                    inFlightConnects.remove(key)
                    connectCond.notifyAll()
                }
            }
        }
        if (!accepted) {
            try { engine.shutdown() } catch (_: Exception) {}
            throw HttpException(if (client.isClosed.load()) { "Client is already closed." } else { "Connection closed." })
        }
        previous?.retire()
        return (engine, false)
    }

    private func removeEngine(key: ConnectMapKey, engine: HttpClientEngine2): Unit {
        synchronized(engineLock) {
            if (let Some(current) <- engines.get(key) && refEq(current, engine)) {
                engines.remove(key)
            }
            if (let Some(retiring) <- closingEngines.get(key)) {
                retiring.removeIf({ v => refEq(v, engine) })
                if (retiring.isEmpty()) {
                    closingEngines.remove(key)
                }
            }
        }
    }

    public func connect(req: HttpRequest): (HttpResponse, ?StreamingSocket) {
        let response = try {
            request(req)
        } catch (e: NegotiateException) {
            throw HttpException("The server doesn't support HTTP/2.")
        }
        var socket = None<StreamingSocket>
        if (response.status / 100 == 2) {
            socket = response._body as StreamingSocket
            response._body = HttpEmptyBody.INSTANCE
        }
        return (response, socket)
    }

    /*
     * do connection handshake in this func
     */
    func createEngine(key: ConnectMapKey, isToProxy: Bool): HttpClientEngine2 {
        var addrPort: AddrPort = match (isToProxy) {
            case false => key.addrPort
            case true => key.httpsProxy.getOrThrow()
        }
        let ips = IPAddress.resolve(addrPort.addr)
        if (ips.size == 0) {
            throw HttpException("Failed to resolve address '${addrPort.addr}'.")
        }
        let sa = IPSocketAddress(ips[0], addrPort.port)
        let tmpConn = match (isToProxy) {
            case false => connector(sa)
            case true => getTunnelConnector(key)
        }
        let onShutdown = { engine: HttpClientEngine2 => removeEngine(key, engine) }
        // alpnProtocolsList have been checked before HttpClient2 initial, no need to check again
        if (let Some(conn) <- (tmpConn as TlsConnection)) {
            if (logger.enabled(LogLevel.DEBUG)) {
                httpLogDebug(logger, "[HttpClient2#createEngine] Reused existing TLS connection.")
            }
            return HttpClientEngine2(conn, localSettings, logger, readTimeout, writeTimeout, onShutdown, isToProxy)
        }
        let tlsConn: TlsConnection
        try {
            // The TLS handshake always targets the origin server (also when it
            // happens inside a proxy tunnel), so certificates are verified
            // against the request host name.
            let effectiveConfig = withTlsServerNameFallback(tlsConfig, key.addrPort.addr)
            tlsConn = getGlobalTlsKit().getTlsClient(tmpConn, effectiveConfig, session: None)
        } catch (e: Exception) {
            tmpConn.close()
            throw e
        }

        let result: TlsHandshakeResult
        try {
            result = tlsConn.handshake(timeout: None)
        } catch (e: Exception) {
            tlsConn.close()
            throw e
        }
        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(logger, "[HttpClient2#createEngine] TLS handshake result. TLS Version: ${result.version}, cipher suite: ${result.cipherSuite}")
        }
        if (result.alpnProtocol != "h2") {
            tlsConn.close()
            throw NegotiateException()
        }
        return HttpClientEngine2(tlsConn, localSettings, logger, readTimeout, writeTimeout, onShutdown, isToProxy)
    }

    /**
     * Establish the CONNECT tunnel to the https proxy.
     *
     * @throws HttpException, if the proxy replies to the CONNECT request with a non-2xx status;
     * the exception message carries the proxy status code, reason phrase and the
     * Proxy-Authenticate challenge (if present), e.g. "proxy CONNECT failed: 502 Bad Gateway".
     */
    func getTunnelConnector(key: ConnectMapKey): StreamingSocket {
        let addrPort = key.addrPort
        let headers = HttpHeaders()
        headers.add("Host", addrPort.addr + ":" + addrPort.port.toString())
        if (!key.proxyAuth.isEmpty()) {
            headers.add("proxy-authorization", key.proxyAuth)
        }
        httpLogDebug(logger, "[HttpClient2#getTunnelConnector] Client2_0 getTunnelConnector,host=${addrPort.addr}:${addrPort.port}")
        let (resp, conn) = client.connect(proxy, header: headers)
        if (conn.isNone()) {
            throw HttpException(proxyConnectErrorMessage(resp, logger))
        }
        return conn.getOrThrow()
    }

    func parseHostAndPort(url: URL): (AddrPort, ?AddrPort, Bool) {
        var proxyAddrPort: Option<AddrPort> = None<AddrPort>
        let targetAddr: String = url.hostName
        var targetport: String = url.port.ifEmpty("443")
        let targetAddrPort: AddrPort = AddrPort(targetAddr, targetport)
        var isToProxy: Bool = false
        let hostInNoProxy = matchNoProxy(url.hostName, url.port)
        if (proxy.isEmpty() && !hostInNoProxy) {
            // HTTP/2 targets always use TLS, so a configured httpProxy is ignored here
            warnIfCrossSchemeProxyIgnored(url)
        }
        if (!proxy.isEmpty() && !hostInNoProxy) {
            // check port
            // IPv6 is not considered yet
            let proxyUrl = URL.parse(proxy)
            let proxyAddr = proxyUrl.hostName
            let proxyPort = proxyUrl.port.ifEmpty("443")
            proxyAddrPort = AddrPort(proxyAddr, proxyPort)
            isToProxy = true
        }
        return (targetAddrPort, proxyAddrPort, isToProxy)
    }

    // Proxies are scheme-scoped and HTTP/2 targets always use TLS, so only httpsProxy is honored
    // here. When httpsProxy is absent, targets connect directly; a proxy configured for the other
    // scheme (httpProxy) is silently ignored. Warn once per HttpClient2 instance (the HTTP/1.1
    // and HTTP/2 clients behind one Client each emit their own warning) so the bypass is visible.
    // The one-shot flag is consumed only when the warning is actually emitted.
    private func warnIfCrossSchemeProxyIgnored(url: URL): Unit {
        if (client.httpProxy.isEmpty() || !logger.enabled(LogLevel.WARN)
            || !crossSchemeProxyWarned.compareAndSwap(false, true)) {
            return
        }
        httpLogWarn(logger,
            "[HttpClient2#request] httpProxy '${safeProxyUrl(client.httpProxy)}' does not apply to https targets; this request to host:${url.hostName} connects directly. Configure httpsProxy (or the https_proxy environment variable) if proxying is intended.")
    }
}

// Order graceful GOAWAY settlement against the actual first socket write.
// The reader stops admission immediately and never waits for the write lock.
class ClientInitialWriteGate {
    private let writeLock = Mutex()
    private let closing = AtomicBool(false)
    private let settling = AtomicBool(false)

    func write(writer: BufferedWriter, frame: Array<Byte>, admit: () -> Bool, written: () -> Unit): Unit {
        synchronized(writeLock) {
            if (!admit() || closing.load()) {
                throw UncommittedClientHeaders()
            }
            writer.writeUnbuffered(frame)
            written()
        }
    }

    func isClosing(): Bool {
        closing.load()
    }

    func stopAdmission(): Unit {
        closing.store(true)
    }

    // A later GOAWAY can lower the last stream ID while the write is pending.
    // One waiter suffices: finish reads the latest ID after crossing the lock.
    func settle(finish: () -> Unit): Unit {
        if (writeLock.tryLock()) {
            writeLock.unlock()
            finish()
        } else if (settling.compareAndSwap(false, true)) {
            spawn {
                synchronized(writeLock) {}
                settling.store(false)
                finish()
            }
        }
    }
}

// Only the connection writer calls this. A picked or cached field block can
// overtake a queued ACK, but then it still uses the acknowledged table size.
func writeClientGlobalFrame(frame: Frame, writer: BufferedWriter, encoder: Encoder): Unit {
    frame.writeTo(writer)
    if (let Some(settings) <- (frame as SettingsFrame)) {
        if (let Some(size) <- settings.tableSizeAfterAck) {
            encoder.receiveSettingsHeaderTableSize(Int64(size))
        }
    }
}

/*
 * for every single connection
 */
class HttpClientEngine2 {
    let conn: BufferedConn
    let quit: AtomicBool = AtomicBool(false)
    private let closeStarted = AtomicBool(false)
    private let inFlightWriteLock = Mutex()
    private var inFlightWriteStream: ?ClientStream = None
    let shutdownStarted = AtomicBool(false)
    let receivedGoaway = AtomicBool(false)
    private let onShutdown: (HttpClientEngine2) -> Unit
    let isToProxy: Bool
    // max stream id can be create in this connection, can be changed by goaway
    let maxStreamId: AtomicUInt32 = AtomicUInt32(MAX_STREAM_ID)

    var localWindow: AtomicUInt32 = AtomicUInt32(DEFAULT_WINDOW_SIZE)
    var remoteWindow: AtomicUInt32 = AtomicUInt32(DEFAULT_WINDOW_SIZE)
    let remoteWindowMonitor: Monitor = Monitor()

    // streams.size is num of normal stream + push stream
    let streams: Map<UInt32, ClientStream> = HashMap<UInt32, ClientStream>()
    let streamsLock = Mutex()
    private let initialWriteGate = ClientInitialWriteGate()
    private let headerSettingsLock = Mutex()
    private let goawayLock = Mutex()
    private let goawayCond: Condition
    private var goawayFlushed: Bool = false
    private var writeLoopActive: Bool = false
    private var writeThread: ?Thread = None
    private var sendHeaderLimit: Int64 = -1
    private var sendFrameSize: Int64 = Int64(MIN_FRAME_SIZE)

    let encoder: Encoder
    let decoder: Decoder
    let fieldsWriter: FieldsWriter

    // headers & continuation will be in FieldsFrame
    let outputQueue: SPMCLevelQueue<Frame> = SPMCLevelQueue<Frame>(2)

    // Active stream count that created by client
    let activeClientStreamNum: AtomicUInt32 = AtomicUInt32(0)
    // Active stream count that created by server
    let activePPStreamNum: AtomicUInt32 = AtomicUInt32(0)
    // last ids
    let lastStreamId: AtomicUInt32 = AtomicUInt32(0)
    let lastPPStreamId: AtomicUInt32 = AtomicUInt32(0)
    // setting record: send in write thread, receive in read thread
    let settingsWaitingQueue = ClosableBlockingQueue<(?Map<UInt16, UInt32>, Timer)>(Int64.Max)

    // ping record
    let pingWaitingqueue = ClosableBlockingQueue<Timer>(Int64.Max)
    let localSettings: Map<UInt16, UInt32>
    let remoteSettings: Map<UInt16, UInt32> = initializeSettings()

    let logger: Logger

    // timeout
    let readTimeout: Duration
    let writeTimeout: Duration

    init(socket: StreamingSocket, settings: Map<UInt16, UInt32>, logger: Logger, readTimeout: Duration,
        writeTimeout: Duration, onShutdown: (HttpClientEngine2) -> Unit, isToProxy: Bool) {
        this.conn = BufferedConn(socket)
        this.conn.logger = logger
        this.fieldsWriter = FieldsWriter(conn.bufferedWriter)
        this.localSettings = settings
        this.logger = logger
        this.encoder = Encoder(name: "HttpClientEngine2", _logger: logger)
        this.decoder = Decoder(encoder, name: "HttpClientEngine2", _logger: logger)
        this.readTimeout = readTimeout
        this.writeTimeout = writeTimeout
        this.onShutdown = onShutdown
        this.isToProxy = isToProxy
        this.goawayCond = synchronized(this.goawayLock) { this.goawayLock.condition() }

        // init SETTINGS_HEADER_TABLE_SIZE by user config
        decoder.setHeaderTableSizeLimit(Int64(localSettings[SettingsHeaderTableSize.code]))
        encoder.setHeaderTableSizeLimit(Int64(localSettings[SettingsHeaderTableSize.code]))
        // SETTINGS_MAX_HEADER_LIST_SIZE
        decoder.maxHeaderListSize = Int64(localSettings[SettingsMaxHeaderListSize.code])
        // RFC 9113 Section 6.5.2: SETTINGS_MAX_CONCURRENT_STREAMS has no peer limit initially;
        // use DEFAULT_MAX_CONCURRENT_STREAMS once here rather than overwriting on later SETTINGS frames.
        remoteSettings.add(SettingsMaxConcurrentStreams.code, DEFAULT_MAX_CONCURRENT_STREAMS)

        startSendLoop()
        exchangePreface(conn)
        startReceiveLoop()
    }

    private func exchangePreface(conn: BufferedConn): Unit {
        try {
            conn.write(PREFACE)
            SettingsFrame(localSettings).writeTo(conn.bufferedWriter)
        } catch (e: Exception) {
            throw InitialWriteFailure(this, e)
        }
        settingsWaitingQueue.enqueue(
            (None, Timer.once(Duration.minute) {=> close(code: SettingsTimeout, msg: "settings timeout!")}))
        // receive initial setting
        let initialSettingFrame = match (Frame.read(conn)) {
            case Some(v) => v as SettingsFrame
            case None =>
                conn.close()
                throw HttpException("HTTP/2 connection initialization failed.")
        }
        match (initialSettingFrame) {
            case Some(v) => onSettingsRead(v)
            case None =>
                conn.close()
                throw HttpException("HTTP/2 connection initialization failed.")
        }
        httpLogDebug(logger, "[HttpClientEngine2#exchangePreface] HTTP/2 connection initial success")
    }

    private func startSendLoop() {
        synchronized(goawayLock) {
            writeLoopActive = true
        }
        spawn {
            sendRequestFrames()
        }
    }

    private func startReceiveLoop() {
        spawn {
            httpLogTrace(logger, "[HttpClientEngine2#startReceiveLoop] read thread start")
            try {
                do {
                    receiveResponse()
                } while (!quit.load())
            } catch (e: HttpConnectionException) {
                // RFC 9113 5.4.1: a connection error must tear the connection
                // down, otherwise the engine stays in the pool as a zombie and
                // every later request blocks until readTimeout.
                httpLogWarn(logger,
                    "[HttpClientEngine2#startReceiveLoop] connection exception occurred in read thread: ${e.message}")
                if (!quit.load()) {
                    // a broken connection has nothing left to drain: tear it
                    // down at once instead of waiting out the graceful delay
                    close(code: e.h2Error, msg: e.message, graceful: false)
                }
            } catch (e: Exception) {
                httpLogWarn(logger,
                    "[HttpClientEngine2#startReceiveLoop] exception occurred in read thread: ${e.message}")
                if (!quit.load()) {
                    close(code: H2Error.InternalError, msg: e.message, graceful: false)
                }
            }
        }
    }

    private static func nextClientStreamId(lastSendId: UInt32): UInt32 {
        if (lastSendId == 0) {
            return 1
        }
        return lastSendId + 2
    }

    private static func discardStreamCache(id: UInt32, readyFrames: ArrayList<Frame>,
        cacheMap: HashMap<UInt32, ArrayList<Frame>>): Unit {
        cacheMap.remove(id)
        var idx = 0
        while (idx < readyFrames.size) {
            if (readyFrames[idx].streamId == id) {
                readyFrames.remove(at: idx)
                continue
            }
            idx++
        }
    }

    private static func markStreamOpenedOrSkipped(id: UInt32, lastSendId: UInt32,
        skippedIds: HashSet<UInt32>, cacheMap: HashMap<UInt32, ArrayList<Frame>>): UInt32 {
        if (id == 0 || isPushStream(id)) {
            return lastSendId
        }
        let expectedNext = nextClientStreamId(lastSendId)
        if (id < expectedNext) {
            return lastSendId
        }
        if (id > expectedNext) {
            skippedIds.add(id)
            return lastSendId
        }
        var current = expectedNext
        var candidate = nextClientStreamId(current)
        while (skippedIds.contains(candidate)) {
            skippedIds.remove(candidate)
            cacheMap.remove(candidate)
            current = candidate
            candidate = nextClientStreamId(current)
        }
        return current
    }

    private func sendRequestFrames() {
        // record last sent max client streamid along the contiguous opened/skipped prefix
        var lastSendId: UInt32 = 0
        // cache frames for not-yet-opened higher client stream ids
        let cacheMap = HashMap<UInt32, ArrayList<Frame>>()
        // cached follow-up frames (DATA/trailers) moved out of cacheMap once their
        // stream's initial HEADERS has been written, drained in FIFO order before
        // reading newer frames from outputQueue
        let readyFrames = ArrayList<Frame>()
        // client stream ids cancelled/closed/purged before their turn to open;
        // lastSendId advances across them only once all lower odd ids are opened or skipped
        let skippedIds = HashSet<UInt32>()
        httpLogDebug(logger, "[HttpClientEngine2#sendRequestFrames] write thread start")
        synchronized(goawayLock) {
            writeThread = Some(Thread.currentThread)
        }
        var stream: ?ClientStream = None
        try {
        while (!quit.load()) {
            let nextSendId = nextClientStreamId(lastSendId)
            let frame = takeFrame(readyFrames, cacheMap, nextSendId) ?? continue
            httpLogTrace(logger, "[HttpClientEngine2#sendRequestFrames] send frame ${frame}")
            try {
                // global frames
                if (frame.streamId == 0) {
                    preProcessGlobalFrame(frame)
                    writeClientGlobalFrame(frame, conn.bufferedWriter, encoder)
                    if (frame is GoawayFrame) {
                        synchronized(goawayLock) {
                            goawayFlushed = true
                            goawayCond.notifyAll()
                        }
                    }
                    continue
                }
                // if stream is None, then it`s already purged
                try {
                    stream = getStream(frame)
                } catch (e: HttpConnectionException) {
                    continue
                }
                let activeStream = match (stream) {
                    case Some(v) => v
                    case None =>
                        if (!isPushStream(frame.streamId)) {
                            discardStreamCache(frame.streamId, readyFrames, cacheMap)
                            lastSendId = markStreamOpenedOrSkipped(frame.streamId, lastSendId, skippedIds, cacheMap)
                        }
                        continue
                }
                if (activeStream.getStatus() == Closed) {
                    if (!isPushStream(frame.streamId)) {
                        discardStreamCache(frame.streamId, readyFrames, cacheMap)
                        lastSendId = markStreamOpenedOrSkipped(frame.streamId, lastSendId, skippedIds, cacheMap)
                    }
                    continue
                }
                if (activeStream.isCancelled() && !(frame is RstStreamFrame)) {
                    if (!isPushStream(frame.streamId)) {
                        discardStreamCache(frame.streamId, readyFrames, cacheMap)
                    }
                    continue
                }
                let trackInFlight = !(frame is RstStreamFrame) && !activeStream.isCancelled()
                if (trackInFlight) {
                    synchronized(inFlightWriteLock) {
                        inFlightWriteStream = Some(activeStream)
                    }
                }
                let parseResult = try {
                    parseFrame(activeStream, frame, cacheMap, nextSendId)
                } finally {
                    if (trackInFlight) {
                        synchronized(inFlightWriteLock) {
                            inFlightWriteStream = None
                        }
                    }
                    closeWhenDrained()
                }
                if (!parseResult) {
                    if (activeStream.isClosed() && !isPushStream(frame.streamId)) {
                        discardStreamCache(frame.streamId, readyFrames, cacheMap)
                        if (activeStream.getStatus() == Closed) {
                            lastSendId = markStreamOpenedOrSkipped(frame.streamId, lastSendId, skippedIds, cacheMap)
                        }
                    }
                    continue
                }
                if (isPushStream(frame.streamId)) {
                    continue
                }
                // RFC 7540 §5.1.1 monotonic stream-id ordering constrains only opening a
                // new stream (initial HEADERS). Advance lastSendId immediately once
                // initial HEADERS is written and release any cached follow-up frames
                // into readyFrames so a peer RST cannot wedge higher-numbered streams.
                if (frame is FieldsFrame) {
                    lastSendId = markStreamOpenedOrSkipped(frame.streamId, lastSendId, skippedIds, cacheMap)
                    if (let Some(remaining) <- cacheMap.remove(frame.streamId)) {
                        readyFrames.add(all: remaining)
                    }
                } else if (frame is RstStreamFrame) {
                    discardStreamCache(frame.streamId, readyFrames, cacheMap)
                    lastSendId = markStreamOpenedOrSkipped(frame.streamId, lastSendId, skippedIds, cacheMap)
                }
            } catch (e: HttpStreamException) {
                httpLogWarn(logger, "[HttpClientEngine2#sendRequestFrames] stream exception occurred: ${e.message}")
                if (!isPushStream(frame.streamId)) {
                    discardStreamCache(frame.streamId, readyFrames, cacheMap)
                }
                stream?.close(e.h2Error)
            } catch (e: HttpConnectionException) {
                httpLogWarn(logger, "[HttpClientEngine2#sendRequestFrames] connection exception occurred: ${e.message}")
                close(code: e.h2Error, msg: e.message, graceful: false)
            } catch (e: ConnectionException | SocketException) {
                if (!quit.load()) {
                    shutdown()
                    httpLogWarn(logger,
                        "[HttpClientEngine2#sendRequestFrames] SocketException during sending request: ${e.message}")
                } else {
                    httpLogDebug(logger,
                        "[HttpClientEngine2#sendRequestFrames] engine already quit, ignore SocketException")
                }
            } catch (e: Exception) {
                httpLogWarn(logger,
                    "[HttpClientEngine2#sendRequestFrames] exception occurred in write thread: ${e.message}")
                close(code: H2Error.InternalError, msg: e.message, graceful: false)
                throw e
            }
        }
        } finally {
            synchronized(goawayLock) {
                writeLoopActive = false
                writeThread = None
                goawayCond.notifyAll()
            }
        }
    }

    private func takeFrame(readyFrames: ArrayList<Frame>, cacheMap: HashMap<UInt32, ArrayList<Frame>>,
        nextSendId: UInt32): ?Frame {
        if (!readyFrames.isEmpty()) {
            return readyFrames.remove(at: 0)
        }
        // find frame from cacheMap first, if None receive from queue
        if (let Some(list) <- cacheMap.get(nextSendId)) {
            httpLogDebug(logger, "[HttpClientEngine2#sendRequestFrames] send cached fieldsFrame: ${nextSendId}")
            // already checked, must have value
            let first = list.remove(at: 0)
            if (list.isEmpty()) {
                cacheMap.remove(nextSendId)
            }
            first
        } else {
            outputQueue.receive()
        }
    }

    private func parseFrame(stream: ClientStream, frame: Frame, cacheMap: HashMap<UInt32, ArrayList<Frame>>,
        nextSendId: UInt32): Bool {
        match (frame) {
            case frame: FieldsFrame =>
                // only headers can hit this if , mustn`t happen in trailers
                // cache headers, resend when previous header is sent
                if (!isPushStream(frame.streamId) && frame.streamId > nextSendId) {
                    let list = cacheMap.getIfAbsent(frame.streamId, ArrayList<Frame>())
                    list.add(frame)
                    return false
                }
                if (!stream.prepareFieldsWrite(frame)) {
                    discardUnsentHeaders(stream)
                    return false
                }
                applySendHeaderSettings()
                fieldsWriter.streamId = frame.streamId
                fieldsWriter.streamEnd = frame.streamEnd
                if (stream.hasOpenedOnWire()) {
                    frame.writeTo(fieldsWriter, encoder)
                } else {
                    fieldsWriter.submitInitial = Some({ bytes =>
                        initialWriteGate.write(conn.bufferedWriter, bytes,
                            { => !quit.load() && !stream.isCancelled() },
                            { => stream.markOpenedOnWire() })
                    })
                    try {
                        encoder.encodeInitialTo(frame.fields, fieldsWriter)
                    } catch (_: UncommittedClientHeaders) {
                        if (isClosing()) {
                            stream.markRefusedByGoaway()
                        } else {
                            _ = stream.markClosed()
                        }
                        discardUnsentHeaders(stream)
                        return false
                    } finally {
                        fieldsWriter.submitInitial = None
                    }
                }
            case frame: WindowUpdateFrame => frame.writeTo(conn.bufferedWriter)
            case frame: RstStreamFrame =>
                cacheMap.remove(frame.streamId)
                let prevStatus = stream.closeOnRstWrite()
                // Promised streams are known to the peer before any local HEADERS.
                if (prevStatus != Idle && prevStatus != Closed &&
                    (isPushStream(frame.streamId) || stream.hasOpenedOnWire())) {
                    frame.writeTo(conn.bufferedWriter)
                }
            case frame: DataFrame =>
                // cache data frame, if id bigger than next expected send id, put it in cache map
                if (!isPushStream(frame.streamId) && frame.streamId > nextSendId) {
                    let list = cacheMap.getIfAbsent(frame.streamId, ArrayList<Frame>())
                    list.add(frame)
                    return false
                }
                // flow control
                waitWindow(frame.payloadLen, stream)
                if (quit.load() || stream.isClosed() || isStreamRefused(stream.streamId)) {
                    return false
                }
                try {
                    stream.preProcess(frame)
                } catch (e: HttpConnectionException) {
                    return false
                }
                frame.writeTo(conn.bufferedWriter)
                remoteWindow.fetchSub(frame.payloadLen)
            case _ => throw HttpException("Frame '${frame}' should not appear in this context.")
        }
        return true
    }

    private func discardUnsentHeaders(stream: ClientStream): Unit {
        purgeStream(stream.streamId)
        stream.writeTimer.cancel()
        stream.readTimer.cancel()
        stream.closeConn()
    }

    func isClosing(): Bool {
        initialWriteGate.isClosing()
    }

    // The reader publishes these limits but does not touch the writer's
    // encoder. Its HPACK table updates travel with their respective ACKs.
    private func applySendHeaderSettings(): Unit {
        let (headerLimit, frameSize) = synchronized(headerSettingsLock) {
            (sendHeaderLimit, sendFrameSize)
        }
        encoder.maxHeaderListSize = headerLimit
        if (fieldsWriter.blockSize != frameSize) {
            fieldsWriter.buffer = Array<Byte>(frameSize, repeat: 0)
            fieldsWriter.blockSize = frameSize
        }
    }

    func activeStreamsSize(): Int64 {
        synchronized(streamsLock) {
            streams.size
        }
    }

    func notifyRemoteWindow(): Unit {
        synchronized(remoteWindowMonitor) {
            remoteWindowMonitor.notifyAll()
        }
        closeWhenDrained()
    }

    func isStreamRefused(streamId: UInt32): Bool {
        !isPushStream(streamId) && streamId > maxStreamId.load()
    }

    private func waitWindow(size: UInt32, stream: ClientStream): Unit {
        while (size > remoteWindow.load() && !quit.load() && !stream.isClosed() && !isStreamRefused(stream.streamId)) {
            httpLogDebug(logger,
                "[HttpClientEngine2#waitWindow] connection wait for window update, current window:${remoteWindow.load()}, toWrite payloadLen:${size}"
            )
            synchronized(remoteWindowMonitor) {
                if (size <= remoteWindow.load() || quit.load() || stream.isClosed() || isStreamRefused(stream.streamId)) {
                    return
                }
                remoteWindowMonitor.wait(timeout: Duration.millisecond * 10)
            }
        }
    }

    private func receiveResponse(): Unit {
        let frame: Frame
        try {
            frame = match (Frame.read(conn, maxFrameSize: localSettings[SettingsMaxFrameSize.code])) {
                case Some(v) => v
                case None => return
            }
            httpLogTrace(logger, "[HttpClientEngine2#receiveResponse] receive frame:${frame}")
        } catch (e: HttpStreamException) {
            httpLogWarn(logger,
                "[HttpClientEngine2#receiveResponse] stream exception occurred when reading response: ${e}")
            return
        } catch (e: HttpConnectionException) {
            httpLogWarn(logger,
                "[HttpClientEngine2#receiveResponse] connection exception occurred when reading response: ${e}")
            close(code: e.h2Error, msg: e.message, graceful: false)
            throw HttpException("Error occurred when reading frames.")
        } catch (e: ConnectionException | SocketException) {
            if (!quit.load()) {
                shutdown()
                httpLogWarn(logger,
                    "[HttpClientEngine2#receiveResponse] SocketException during receiving response: ${e.message}")
            } else {
                httpLogDebug(logger, "[HttpClientEngine2#receiveResponse] engine already quit, ignore SocketException")
            }
            return
        }

        //handle global frame
        if (frame.streamId == 0) {
            postProcessGlobalFrame(frame)
            return
        }

        //handle other frames
        match (frame) {
            case hf: HeadersFrame => readAndDecodeHeaders(hf.streamId, hf.fieldBlock, hf.headerEnd, hf.streamEnd)
            case pf: PushFrame =>
                if (localSettings[SettingsEnablePush.code] == 0) {
                    throw HttpConnectionException(ProtocolError, "Received unexpected PushPromise frame.")
                }
                createPushStream(pf)
                readAndDecodeHeaders(pf.streamId, pf.fieldBlock, pf.headerEnd, false, pushId: pf.promisedId)
            // connection level flow control: the connection window is only re-credited
            // when the DATA frame is consumed (dequeued by the user) or dropped, never
            // on arrival. Re-crediting on arrival lets a malicious server grow the
            // buffered response body unboundedly when the user never reads it.
            case df: DataFrame =>
                let currentWindow = localWindow.load()
                if (currentWindow < df.payloadLen) {
                    throw HttpConnectionException(FlowControlError,
                        "DATA frame payload length '${df.payloadLen}' exceeds local window '${currentWindow}' on connection level.")
                }
                localWindow.fetchSub(df.payloadLen)
                processStream(df)
            case _ => processStream(frame)
        }
    }

    /**
     * Decode the field block of a response: the first HEADERS/PUSH_PROMISE
     * frame (already read) plus all its CONTINUATION frames.
     *
     * Limit the total wire bytes buffered for one field block: a malicious
     * server can either keep the header block open (never set END_HEADERS)
     * to grow memory unboundedly, or deliver an oversized block in a single
     * HEADERS frame when the advertised SETTINGS_MAX_FRAME_SIZE exceeds
     * this limit. The first frame is checked before any buffering, and the
     * accumulated size is re-checked on every CONTINUATION frame.
     * NOTE: maxHeaderListSize bounds the decoded header list size
     * (RFC 9113, section 6.5.2); the wire envelope above it covers the
     * HPACK Huffman expansion (see MAX_HEADER_BLOCK_WIRE_FACTOR). The
     * authoritative decoded-size check still happens in Decoder.decode.
     * See also RFC 9113, sections 10.5 and 10.5.1 (Limits on Field Block
     * Size); closing the connection releases the block from further
     * processing.
     *
     * @param streamId the stream the field block belongs to.
     * @param fieldBlock payload of the first HEADERS/PUSH_PROMISE frame.
     * @param headerEndFlag whether END_HEADERS is set on the first frame.
     * @param streamEndFlag whether END_STREAM is set on the first frame.
     * @param pushId the promised stream id of a PUSH_PROMISE, 0 otherwise.
     *
     * @throws HttpConnectionException, if the field block exceeds the wire
     * envelope (ENHANCE_YOUR_CALM), or the CONTINUATION sequence is missing
     * or interrupted (ProtocolError).
     * @throws HpackException, if decoding the field block fails.
     * @throws SocketException, ConnectionException or TlsException, if
     * something wrong with the socket while reading CONTINUATION frames.
     */
    private func readAndDecodeHeaders(streamId: UInt32, fieldBlock: Array<UInt8>, headerEndFlag: Bool,
        streamEndFlag: Bool, pushId!: UInt32 = 0): Unit {
        let blockLimit = min(decoder.maxHeaderListSize * MAX_HEADER_BLOCK_WIRE_FACTOR,
            MAX_HEADER_BLOCK_WIRE_CAP)
        var blockBytes = Int64(fieldBlock.size)
        if (blockLimit > 0 && blockBytes > blockLimit) {
            throw HttpConnectionException(EnhanceYourCalm,
                "Accumulated header block size '${blockBytes}' exceeds maximum header list size '${blockLimit}'.")
        }
        let fieldsBlocks = ArrayList<UInt8>()
        fieldsBlocks.add(all: fieldBlock)
        var headerEnd = headerEndFlag

        while (!headerEnd) {
            let cf = Frame
                .read(conn, maxFrameSize: localSettings[SettingsMaxFrameSize.code])
                .getOrThrow(
                    {
                        => HttpConnectionException(ProtocolError,
                            "Headers and continuation frames should be continuous on connection level.")
                    }) as ContinuationFrame ?? throw HttpConnectionException(ProtocolError, // cjlint-ignore !G.EXP.03
                "Headers and continuation frames should be continuous on connection level.")

            if (cf.streamId != streamId) {
                throw HttpConnectionException(ProtocolError, "Unexpected Continuation on stream '${streamId}'.")
            }
            blockBytes += Int64(cf.fieldBlock.size)
            if (blockLimit > 0 && blockBytes > blockLimit) {
                throw HttpConnectionException(EnhanceYourCalm,
                    "Accumulated header block size '${blockBytes}' exceeds maximum header list size '${blockLimit}'.")
            }
            fieldsBlocks.add(all: cf.fieldBlock)
            headerEnd = cf.headerEnd
        }

        let fieldsList = decodeFields(decoder, fieldsBlocks)

        let fieldsFrame = FieldsFrame(streamId, fieldsList, last: streamEndFlag, pushId: pushId)
        processStream(fieldsFrame)
    }

    private func processStream(frame: Frame): Unit {
        var target = getStream(frame)
        if (target.isNone() && frame is RstStreamFrame) {
            // The final DATA may have removed its stream before the transport write returns.
            let pending = synchronized(inFlightWriteLock) { inFlightWriteStream }
            if (let Some(s) <- pending && s.streamId == frame.streamId) { target = pending }
        }
        let stream: ClientStream = match (target) {
            case Some(v) => v
            // receive frame from purged streams or shutdown frame ,ignore
            case None =>
                httpLogDebug(logger, "[HttpClientEngine2#processStream] get stream failed ${frame.streamId}")
                // the frame is dropped without being buffered, re-credit the
                // connection window so the peer can still send data on other streams
                if (let Some(df) <- (frame as DataFrame)) {
                    sendWindowUpdate(df.payloadLen)
                }
                return
        }
        try {
            stream.postProcess(frame)
        } catch (e: HttpConnectionException) {
            httpLogWarn(logger, "[HttpClientEngine2#processStream] connection exception occurred: ${e}")
            close(code: e.h2Error, msg: e.message, graceful: false)
            throw e
        } catch (e: HttpStreamException) {
            httpLogWarn(logger, "[HttpClientEngine2#processStream] stream exception occurred: ${e}")
            // the frame was rejected before being buffered, re-credit the
            // connection window so the peer can still send data on other streams
            if (let Some(df) <- (frame as DataFrame)) {
                sendWindowUpdate(df.payloadLen)
            }
            stream.close(e.h2Error)
        }
    }

    func createPushStream(frame: PushFrame): Unit {
        let pushId = frame.promisedId
        if (pushId % 2 != 0) {
            throw HttpConnectionException(ProtocolError, "Push stream identifier '${pushId}' must be even.")
        }
        if (pushId <= lastPPStreamId.load()) {
            throw HttpConnectionException(ProtocolError, "Push stream identifier '${pushId}' is not greater than previous.")
        }
        if (activePPStreamNum.load() >= remoteSettings[SettingsMaxConcurrentStreams.code]) {
            return
        }
        let stream = match (getStream(frame)) {
            case Some(v) => v
            case None => throw HttpConnectionException(ProtocolError, "Received push from unknown stream '${frame}'.")
        }
        lastPPStreamId.store(pushId)
        activePPStreamNum.fetchAdd(1)
        let pushStream = ClientStream(pushId, this)
        synchronized(streamsLock) {
            streams.add(pushId, pushStream)
        }
        stream.pushStreams.add(pushStream)
        httpLogDebug(logger,
            "[HttpClientEngine2#createPushStream] received server push on id:${frame.streamId}, push id:${pushId}")
    }

    /*
     * this is a sync API, async one can be easily implemented based on this one
     *
     * @throws HttpException if the request is invalid (e.g. forbidden trailer
     *          fields, TRACE/CONNECT carrying trailers, stream limits reached)
     */
    func request(req: HttpRequest): HttpResponse {
        if (req.method == "CONNECT" && req.headers.getFirst(":protocol").isSome() &&
            (remoteSettings.get(SettingsEnableConnectProtocol.code) ?? 0u32) == 0u32) {
            throw HttpException("Target HTTP/2 server doesn't allow CONNECT method.")
        }
        checkUserAgent(req._version, req.headers)
        // sender-side validation for user-set trailers, symmetric with H1
        checkUserTrailersForSend(req)
        // parity with H1: validate the user-declared trailer names
        // (isReq=false: client-side pre-validation throws HttpException,
        //  not the server-side HttpStatusException)
        checkTrailerInHeader(req.headers, false)
        // parity with the H1 send path: TRACE/CONNECT must not carry trailers
        if (req.method == "TRACE" || req.method == "CONNECT") {
            if (let Some(tr) <- req._trailers) {
                if (!tr.isEmpty()) {
                    throw HttpException("Request method '${req.method}' does not support trailers.")
                }
            }
        }

        let stream: ClientStream = send(req)
        // block in receive
        try {
            httpLogDebug(logger,
                "[HttpClientEngine2#request] write request on ${stream.streamId} finished, wait for receiving response")
            return receive(stream)
        } catch (e: Exception) {
            stream.close(Cancel)
            throw e
        }
    }

    private func send(request: HttpRequest): ClientStream {
        let streamId: UInt32
        let stream: ClientStream
        // The transport may call back into the client. Check it before taking
        // the stream lock. No request bytes have been submitted at this point.
        if (conn.isClosed()) {
            shutdown()
            throw EngineClosingException()
        }
        synchronized(streamsLock) {
            if (isClosing() || quit.load()) { throw EngineClosingException() }
            let currentLast = lastStreamId.load()
            let nextId: UInt32 = if (currentLast == 0) {
                1
            } else {
                currentLast + 2
            }
            if (nextId > maxStreamId.load() || nextId > MAX_STREAM_ID) {
                throw EngineClosingException()
            }
            // throw to user thread, doesn't affect existing thread
            let maxConcurrent = remoteSettings[SettingsMaxConcurrentStreams.code]
            if (activeClientStreamNum.fetchAdd(1) >= maxConcurrent) {
                activeClientStreamNum.fetchSub(1)
                // try to block follow requests instead of throw exception
                throw HttpException(
                    "Active streams count '${maxConcurrent}' reaches limit."
                )
            }
            lastStreamId.store(nextId)
            streamId = nextId
            stream = ClientStream(streamId, this)
            streams.add(streamId, stream)
        }
        try {
            httpLogDebug(logger, "[HttpClientEngine2#send] start new stream,id:${streamId}")
            // this request is not the first request on the connection and
            // there is only current stream, send a ping first to check connection
            if (activeClientStreamNum.load() == 1 && streamId != 1) {
                sendPing()
            }
            stream.send(request)
        } catch (e: Exception) {
            // Always close/cancel the reserved stream so any throw (including a custom
            // ClientBuilder.logger callback before stream.send) purges activeClientStreamNum
            // and leaves no unskippable stream-id hole for later streams.
            stream.close(Cancel)
            throw e
        }
        return stream
    }

    private func receive(stream: ClientStream): HttpResponse {
        let response: HttpResponse
        try {
            httpLogDebug(logger, "[HttpClientEngine2#receive] start construct response of stream ${stream.streamId}")
            response = stream.constructResponse()
        } catch (e: HttpConnectionException) {
            close(code: e.h2Error, msg: e.message, graceful: false)
            throw HttpException("Transport error on connection: ${e.message}")
        } catch (e: HttpStreamException) {
            stream.close(e.h2Error)
            throw HttpException("Transport error on stream: ${e.message}")
        }
        if (stream.streamId == MAX_STREAM_ID) {
            sendGoaway(MAX_STREAM_ID, NoError, debugMsg: "stream id used up")
        }
        return response
    }

    func getStream(frame: Frame): ?ClientStream {
        let id = frame.streamId
        synchronized(streamsLock) {
            if (streams.contains(id)) {
                return streams.get(id)
            }
        }
        if (isPushStream(id) && id > lastPPStreamId.load()) {
            throw HttpConnectionException(ProtocolError, "Unknown stream: '${frame}'.")
        }
        if (!isPushStream(id) && id > lastStreamId.load()) {
            throw HttpConnectionException(ProtocolError, "Unknown stream: '${frame}'.")
        }
        // purged stream can ignore frames
        return None
    }

    // for push streams
    func getStream(id: UInt32): ?ClientStream {
        synchronized(streamsLock) {
            return streams.get(id)
        }
    }

    func close(): Unit {
        close(msg: "Connection terminated by client.")
    }

    func retire(): Unit {
        initialWriteGate.stopAdmission()
        closeWhenDrained()
    }

    // Allow shutdown to unblock a writer for a cancelled or GOAWAY-refused stream.
    private func isDrained(): Bool {
        if (activeStreamsSize() != 0) { return false }
        let stream = synchronized(inFlightWriteLock) {
            inFlightWriteStream
        }
        match (stream) {
            case None => true
            case Some(s) => s.isCancelled() || isStreamRefused(s.streamId)
        }
    }

    private func closeWhenDrained(): Unit {
        if (isClosing() && !shutdownStarted.load() && isDrained()) {
            spawn { try { close(msg: "Connection drained.") } catch (_: Exception) {} }
        }
    }

    private func close(code!: H2Error = NoError, msg!: ?String = None, graceful!: Bool = true) {
        if (shutdownStarted.load() || !closeStarted.compareAndSwap(false, true)) { return }
        try {
            httpLogDebug(logger,
                "[HttpClientEngine2#close] HTTP/2 Client closed, error code is ${code.code} , msg is ${msg ?? ""}")
        } catch (_: Exception) {
        }
        sendGoaway(this.lastStreamId.load(), code, debugMsg: msg)
        if (graceful) {
            // wait 1s to make sure server can receive the goaway
            sleep(Duration.second)
        } else {
            // Allow the write loop to flush the queued GOAWAY frame before closing the socket.
            let deadline = MonoTime.now() + Duration.millisecond * 200
            synchronized(goawayLock) {
                let isWriteThread = match (writeThread) {
                    case Some(t) => refEq(t, Thread.currentThread)
                    case None => false
                }
                while (!goawayFlushed && writeLoopActive && !isWriteThread && !quit.load()) {
                    let remaining = deadline - MonoTime.now()
                    if (remaining <= Duration.Zero) {
                        break
                    }
                    goawayCond.wait(timeout: remaining)
                }
            }
        }
        shutdown()
    }

    func shutdown(): Unit {
        initialWriteGate.stopAdmission()
        // Claim cleanup while preserving the original writer handoff before quit.
        if (!shutdownStarted.compareAndSwap(false, true)) { return }
        try {
            httpLogTrace(logger, "[HttpClientEngine2#shutdown] Shutdown.")
        } catch (_: Exception) {
        }
        quit.store(true)
        // close queue in case queue block at receive
        settingsWaitingQueue.close()
        pingWaitingqueue.close()
        outputQueue.close()
        onShutdown(this)
        try {
            closeStreams()
        } finally {
            conn.socket.close()
        }
    }

    private func closeStreams(): Unit {
        let activeStreams = ArrayList<ClientStream>()
        synchronized(streamsLock) {
            for ((_, stream) in streams) {
                activeStreams.add(stream)
            }
            streams.clear()
        }
        for (stream in activeStreams) {
            if (stream.markClosed()) {
                stream.closeConn()
                stream.writeTimer.cancel()
                stream.readTimer.cancel()
            }
        }
        notifyRemoteWindow()
    }

    /*
     * purged stream may occupy to much memory
     */
    func purgeStream(id: UInt32): Unit {
        let stream = synchronized(streamsLock) {
            streams.remove(id)
        }
        if (let Some(_) <- stream) {
            if (isPushStream(id)) {
                activePPStreamNum.fetchSub(1)
            } else {
                activeClientStreamNum.fetchSub(1)
            }
            try {
                if (logger.enabled(LogLevel.DEBUG)) {
                    httpLogDebug(logger, "[HttpClientEngine2#purgeStream] purge stream ${id}.")
                }
            } catch (_: Exception) {
                // Best-effort cleanup logging must not abort stream teardown or skip-marker delivery.
            }
            closeWhenDrained()
        }
    }

    func streamPurged(id: UInt32): Bool {
        let present = synchronized(streamsLock) {
            streams.contains(id)
        }
        if (present) {
            return false
        }
        if (isPushStream(id)) {
            return id <= lastPPStreamId.load()
        } else {
            return id <= lastStreamId.load()
        }
    }

    /*
     * process global frames to be write
     * only settings & ping frame need to handle, cause they have to wait for ack
     */
    private func preProcessGlobalFrame(frame: Frame): Unit {
        match (frame) {
            case f: SettingsFrame =>
                if (!f.ack) {
                    settingsWaitingQueue.enqueue(
                        (f.settings,
                            Timer.once(Duration.minute) {=> close(code: SettingsTimeout, msg: "settings timeout!")}))
                }
            case f: PingFrame =>
                if (!f.ack) {
                    pingWaitingqueue.enqueue(
                        Timer.once(Duration.minute) {=> close(code: ProtocolError, msg: "ping timeout!")})
                }
            case _ => ()
        }
    }

    /*
     * process received global frames
     */
    private func postProcessGlobalFrame(frame: Frame): Unit {
        match (frame) {
            case frame: SettingsFrame => onSettingsRead(frame)
            case frame: GoawayFrame => onGoawayRead(frame)
            case frame: WindowUpdateFrame => onWindowUpdateRead(frame)
            case frame: PingFrame => onPingRead(frame)
            case _ =>
                httpLogWarn(logger,
                    "[HttpClientEngine2#postProcessGlobalFrame] received unexpected global frame: ${frame}")
                close(code: ProtocolError, msg: "unknown global frame", graceful: false)
        }
    }

    /***************************** global frame ********************************/

    private func sendGoaway(lastStreamId: UInt32, errCode: H2Error, debugMsg!: ?String = None) {
        initialWriteGate.stopAdmission()
        try {
            if (logger.enabled(LogLevel.TRACE)) {
                httpLogTrace(logger, "[HttpClientEngine2#sendGoaway] prepare to send goaway frame, lastStreamId=${lastStreamId}, errCode=${errCode.code}.")
            }
        } catch (_: Exception) {
        }
        let goaway: GoawayFrame
        match (debugMsg) {
            case Some(v) => goaway = GoawayFrame(lastStreamId, errCode.code, data: v.toArray())
            case None => goaway = GoawayFrame(lastStreamId, errCode.code)
        }
        outputQueue.send(goaway, CONTROL_PRIORITY)
    }

    private func onGoawayRead(frame: GoawayFrame): Unit {
        let code = frame.errorCode
        receivedGoaway.store(true)
        initialWriteGate.stopAdmission()
        // Only the receive loop updates the peer's last stream ID.
        maxStreamId.store(min(frame.lastStreamId, maxStreamId.load()))
        try {
            httpLogDebug(logger,
                "[HttpClientEngine2#onGoawayRead] HTTP/2 client received goaway, error code:${code}, debug msg:${sanitizeForLog(frame.debugData)}"
            )
        } catch (_: Exception) {
        }
        if (code != NoError.code) {
            shutdown()
            return
        }
        initialWriteGate.settle({ => finishGoaway() })
    }

    private func finishGoaway(): Unit {
        if (quit.load()) {
            return
        }
        let effectiveMaxId = maxStreamId.load()
        let snapshot = ArrayList<ClientStream>()
        synchronized(streamsLock) {
            for ((_, stream) in streams) {
                snapshot.add(stream)
            }
        }
        let refusedStreams = ArrayList<ClientStream>()
        for (stream in snapshot) {
            if (isPushStream(stream.streamId)) {
                continue
            }
            if (stream.streamId > effectiveMaxId || !stream.hasOpenedOnWire()) {
                stream.markRefusedByGoaway()
                purgeStream(stream.streamId)
                refusedStreams.add(stream)
            }
        }
        for (stream in refusedStreams) {
            stream.writeTimer.cancel()
            stream.readTimer.cancel()
            stream.closeConn()
        }
        if (isDrained()) {
            shutdown()
            return
        }
        notifyRemoteWindow()
    }

    /*
     * provides a way for a client to easily test a connection.
     * can be used by an endpoint to measure latency to their peer.
     */
    private func sendPing(ack!: Bool = false, payload!: Array<UInt8> = Array<UInt8>(8, repeat: 0)) {
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[HttpClientEngine2#sendPing] prepare to send ping frame, ack=${ack}.")
        }
        let pingFrame = PingFrame(isAck: ack, payload: payload)
        outputQueue.send(pingFrame, CONTROL_PRIORITY)
    }

    private func onPingRead(frame: PingFrame): Unit {
        if (frame.ack) {
            // RFC 9113 6.7: a PING ack with no outstanding PING is a protocol
            // error. dequeue() would park here forever on an unsolicited ack,
            // so tryDequeue fails fast and the loop guard closes the engine.
            let timer = pingWaitingqueue
                .tryDequeue()
                .getOrThrow({
                    => HttpConnectionException(ProtocolError, "No ping in queue when receive ack.")
                })
            timer.cancel()
            return
        }
        // RFC 9113 Section 6.7: echo the 8-byte opaque payload verbatim in the PING ACK.
        sendPing(ack: true, payload: frame.payload)
    }

    /*
     * connection level
     */
    private func onWindowUpdateRead(frame: WindowUpdateFrame): Unit {
        if (remoteWindow.load() + frame.increment > MAX_WINDOW) {
            throw HttpConnectionException(FlowControlError, "Window overflow.")
        }
        remoteWindow.fetchAdd(frame.increment)
        notifyRemoteWindow()
    }

    /*
     * for connection level
     */
    private func sendWindowUpdate(increment: UInt32): Unit {
        if (increment == 0) {
            return
        }
        httpLogDebug(logger,
            "[HttpClientEngine2#sendWindowUpdate] send global window_update:${increment}, current window:${localWindow.load()}"
        )
        localWindow.fetchAdd(increment)
        outputQueue.send(WindowUpdateFrame(0, increment), CONTROL_PRIORITY)
    }

    /*
     * re-credit the connection window when a DATA frame has been consumed
     * (dequeued by the user) or dropped; called from ClientStream
     */
    func onConnDataConsumed(increment: UInt32): Unit {
        sendWindowUpdate(increment)
    }

    private func onSettingsRead(frame: SettingsFrame): Unit {
        // apply settings when receive ack and stop timeout task
        if (frame.ack) {
            // RFC 9113 6.5: a SETTINGS ack with no outstanding SETTINGS is a
            // protocol error. dequeue() would park here forever on an
            // unsolicited ack, so tryDequeue fails fast and the loop guard
            // closes the engine.
            let (setting, timer) = settingsWaitingQueue
                .tryDequeue()
                .getOrThrow({
                    => HttpConnectionException(ProtocolError, "No settings in queue when receive ack.")
                })
            timer.cancel()
            if (let Some(s) <- setting) {
                localSettings.add(all: s)
            }
            return
        }
        // non ack
        for ((k, v) in frame.settings) {
            let setting = getSettingByCode(k)
            if (let UnknownSettings <- setting) {
                continue
            }
            validSetting(setting, v)
            if (k == SettingsInitialWindowSize.code) {
                setActiveStreamWindow(v)
            }
            remoteSettings.add(k, v)
        }

        synchronized(headerSettingsLock) {
            if (let Some(limit) <- frame.settings.get(SettingsMaxHeaderListSize.code)) {
                sendHeaderLimit = Int64(limit)
            }
            sendFrameSize = Int64(remoteSettings[SettingsMaxFrameSize.code])
        }
        outputQueue.send(SettingsFrame(tableSizeAfterAck: frame.settings.get(SettingsHeaderTableSize.code)),
            CONTROL_PRIORITY)
    }

    private func setActiveStreamWindow(initialWindow: UInt32): Unit {
        let increment = Int64(initialWindow) - Int64(this.remoteSettings[SettingsInitialWindowSize.code])

        synchronized(streamsLock) {
            for (stream in streams.values()) {
                if (stream.remoteWindow.load() + increment > Int64(MAX_WINDOW)) {
                    throw HttpConnectionException(FlowControlError,
                        "SettingsInitialWindowSize causes remote window of stream '${stream.streamId}' to exceed maximum value.")
                } else {
                    stream.remoteWindow.fetchAdd(increment)
                }
            }
        }
    }
}
