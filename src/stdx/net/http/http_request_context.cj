/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.net.StreamingSocket
import std.sync.Mutex
import stdx.crypto.common.Certificate

public class HttpContext {
    // HTTP/1 serializes response writes and upgrades on the connection.
    // HTTP/2 streams continue to own independent locks.
    let writerMtx: Mutex
    // response flushed by user
    var responseFlushedByUser: Bool = false
    // response flushed by user and with chunked
    var responseFlushedWithChunked: Bool = false
    // remaining declared content-length bytes for fixed-length streaming writes (-1 if unset)
    var responseRemainingLength: Int64 = -1

    // such as upgraded to websocket
    var upgraded: Bool = false
    var responded: Bool = false

    var _httpConn: ?HttpEngineConn = None

    let _request: HttpRequest
    let _responseBuilder: HttpResponseBuilder

    init(request: HttpRequest, builder: HttpResponseBuilder) {
        this(request, builder, Mutex())
    }

    init(request: HttpRequest, builder: HttpResponseBuilder, lock: Mutex) {
        _request = request
        _responseBuilder = builder
        writerMtx = lock
    }

    mut prop httpConn: HttpEngineConn {
        get() {
            _httpConn ?? throw HttpException("Internal error: connection in HttpContext is None.")
        }
        set(v) {
            _httpConn = v
        }
    }

    func reset(): Unit {
        responseFlushedByUser = false
        responseFlushedWithChunked = false
        responseRemainingLength = -1
        upgraded = false
        responded = false
        _request.reset()
        _responseBuilder.reset()
    }

    public func isClosed(): Bool {
        return httpConn.isClosed()
    }


    public prop request: HttpRequest {
        get() {
            return _request
        }
    }

    public prop responseBuilder: HttpResponseBuilder {
        get() {
            return _responseBuilder
        }
    }

    public prop clientCertificate: ?Array<Certificate> {
        get() {
            match (httpConn.clientCertificate) {
                case Some(c) =>
                    if (c.isEmpty()) {
                        None
                    } else {
                        c
                    }
                case None => None
            }
        }
    }
}

public func upgrade(ctx: HttpContext): StreamingSocket {
    synchronized(ctx.writerMtx) {
        if (ctx.upgraded) {
            throw HttpException("Upgrade cannot be called more than once.")
        }
        if (ctx.responseFlushedByUser) {
            throw HttpException("Cannot upgrade after response has been written.")
        }
        if (ctx.responded) {
            throw HttpException("Response has already been sent.")
        }
        ctx.httpConn.writeUpgradeResponse(ctx)
        ctx.upgraded = true
        ctx.request._body = HttpEmptyBody.INSTANCE
        return ctx.httpConn.getSocket()
    }
}
