/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.collection.ArrayList
import std.io.*

// The WASI 0.3 host owns connections, TLS, protocol negotiation and async I/O.
public class ClientBuilder {
    private var readLimit = Duration.second * 15
    private var writeLimit = Duration.second * 15

    public init() {}

    public func readTimeout(timeout: Duration): ClientBuilder {
        readLimit = checkDuration(timeout)
        return this
    }

    public func writeTimeout(timeout: Duration): ClientBuilder {
        writeLimit = checkDuration(timeout)
        return this
    }

    public func build(): Client {
        Client(readLimit, writeLimit)
    }
}

public class Client {
    private var closed = false

    Client(public let readTimeout: Duration, public let writeTimeout: Duration) {}

    public func close(): Unit {
        closed = true
    }

    public func send(req: HttpRequest): HttpResponse {
        validateSend(req, closed)
        let url = req.url
        if ((url.scheme != "http" && url.scheme != "https") || url.hostName.isEmpty()) {
            throw HttpException("Expected an absolute HTTP or HTTPS URL.")
        }
        if (!url.userInfo.username().isEmpty() || url.userInfo.password().isSome()) {
            throw HttpException("WASI HTTP requires credentials in an Authorization header.")
        }
        if (req.method == "TRACE") {
            removeSensitiveHeaders(req.headers)
        }
        if (!req.trailers.isEmpty()) {
            throw HttpException("Request trailers are unsupported on WASI.")
        }
        // Trigger lazy escape validation, but preserve the original query on the wire.
        _ = url.query
        let path = url.rawPath.ifEmpty("/") + (url.rawQuery.map {q => "?" + q} ?? "")
        let readNs = timeoutNs(req.readTimeout ?? readTimeout)
        let writeNs = timeoutNs(req.writeTimeout ?? writeTimeout)
        return sendWasi(req, path, readNs, writeNs)
    }

    public func get(url: String): HttpResponse {
        send(HttpRequestBuilder().get().url(url).build())
    }

    public func head(url: String): HttpResponse {
        send(HttpRequestBuilder().head().url(url).build())
    }

    public func options(url: String): HttpResponse {
        send(HttpRequestBuilder().options().url(url).build())
    }

    public func delete(url: String): HttpResponse {
        send(HttpRequestBuilder().delete().url(url).build())
    }

    public func post(url: String, body: String): HttpResponse {
        post(url, HttpRawBody(body))
    }

    public func post(url: String, body: Array<Byte>): HttpResponse {
        post(url, HttpRawBody(body))
    }

    public func post(url: String, body: InputStream): HttpResponse {
        send(HttpRequestBuilder().post().url(url).body(body).build())
    }

    public func put(url: String, body: String): HttpResponse {
        put(url, HttpRawBody(body))
    }

    public func put(url: String, body: Array<Byte>): HttpResponse {
        put(url, HttpRawBody(body))
    }

    public func put(url: String, body: InputStream): HttpResponse {
        send(HttpRequestBuilder().put().url(url).body(body).build())
    }
}

private func timeoutNs(limit: Duration): UInt64 {
    if (limit == Duration.Zero) {
        throw HttpTimeoutException("HTTP timeout expired.")
    }
    if (limit >= Duration.nanosecond * Int64.Max) {
        return UInt64(Int64.Max)
    }
    UInt64(limit.toNanoseconds())
}

// Match the Canonical ABI string, list<u8> and list<tuple<string, list<u8>>>
// layouts on wasm32. All sizes count bytes, including embedded zeroes.
@C
struct WasiBytes {
    WasiBytes(let data: CPointer<Byte>, let len: UInt32) {}

    unsafe func copy(): Array<Byte> {
        let bytes = Array<Byte>(Int64(len), repeat: 0)
        if (len != 0) {
            let handle = acquireArrayRawData(bytes)
            try {
                memcpy(handle.pointer, data, UIntNative(len))
            } finally {
                releaseArrayRawData(handle)
            }
        }
        bytes
    }
}

@C
struct WasiField {
    WasiField(let name: WasiBytes, let value: WasiBytes) {}
}

@C
struct WasiRequest {
    WasiRequest(let method: WasiBytes, let authority: WasiBytes, let path: WasiBytes, let body: WasiBytes,
        let fields: CPointer<WasiField>, let count: UInt32) {}
}

@C
struct WasiResponse {
    WasiResponse(let fields: CPointer<WasiField>, let count: UInt32, let body: WasiBytes) {}
}

foreign func memcpy(dest: CPointer<Byte>, src: CPointer<Byte>, len: UIntNative): CPointer<Byte>
foreign func CJ_WasiHttpSend(req: CPointer<WasiRequest>, https: Int32, readNs: UInt64, writeNs: UInt64,
    response: CPointer<WasiResponse>): Int32
foreign func CJ_WasiHttpFree(response: CPointer<WasiResponse>): Unit

private class RequestBuffers {
    let handles = ArrayList<CPointerHandle<Byte>>()

    unsafe func pin(bytes: Array<Byte>): WasiBytes {
        let handle = acquireArrayRawData(bytes)
        handles.add(handle)
        WasiBytes(handle.pointer, UInt32(bytes.size))
    }

    unsafe func release(): Unit {
        for (handle in handles) {
            releaseArrayRawData(handle)
        }
    }
}

private func readBody(stream: InputStream): Array<Byte> {
    let buffer = ByteBuffer()
    let chunk = Array<Byte>(16384, repeat: 0)
    while (true) {
        let n = stream.read(chunk)
        if (n == 0) {
            break
        }
        if (n > 64 * 1024 * 1024 - buffer.bytes().size) {
            throw HttpException("WASI request body exceeds 64 MiB.")
        }
        buffer.write(chunk[..n])
    }
    buffer.bytes()
}

private func sendWasi(req: HttpRequest, path: String, readNs: UInt64, writeNs: UInt64): HttpResponse {
    let length = checkCl(req.headers)
    let bytes = readBody(req.body)
    if (let Some(n) <- length && n != bytes.size) {
        throw HttpException("Content-Length does not match the request body.")
    }
    let buffers = RequestBuffers()
    let fields = ArrayList<WasiField>()
    unsafe {
        try {
            for ((name, values) in req.headers) {
                let key = buffers.pin(name.rawData())
                for (value in values) {
                    fields.add(WasiField(key, buffers.pin(value.rawData())))
                }
            }
            if (length.isNone() && (bytes.size > 0 || req.method == "POST" || req.method == "PUT")) {
                fields.add(WasiField(buffers.pin("content-length".rawData()), buffers.pin(bytes.size.toString().rawData())))
            }
            let headers = acquireArrayRawData(fields.toArray())
            try {
                let request = WasiRequest(buffers.pin(req.method.rawData()), buffers.pin(req.url.host.rawData()),
                    buffers.pin(path.rawData()), buffers.pin(bytes), headers.pointer, UInt32(fields.size))
                return exchange(req, request, readNs, writeNs)
            } finally {
                releaseArrayRawData(headers)
            }
        } finally {
            buffers.release()
        }
    }
}

private unsafe func exchange(req: HttpRequest, request: WasiRequest, readNs: UInt64, writeNs: UInt64): HttpResponse {
    let input = acquireArrayRawData([request])
    let output = LibC.malloc<WasiResponse>()
    try {
        if (output.isNull()) {
            throw HttpException("Cannot allocate WASI HTTP buffers.")
        }
        let https = if (req.url.scheme == "https") { 1i32 } else { 0i32 }
        let status = CJ_WasiHttpSend(input.pointer, https, readNs, writeNs, output)
        try {
            match (status) {
                case -1 => throw HttpTimeoutException("WASI HTTP request timed out.")
                case -2 => throw HttpException("Invalid WASI HTTP request, fields or options.")
                case -4 => throw HttpException("WASI response body exceeds the available buffer.")
                case -5 => throw HttpException("WASI 0.3 HTTP imports are not wired in this component.")
                case _ where status < 0 => throw ConnectionException("WASI HTTP transport error (${status}).")
                case _ => ()
            }
            let result = output.read()
            let response = HttpResponseBuilder().status(UInt16(status)).request(req)
            for (i in 0..Int64(result.count)) {
                let field = result.fields.read(i)
                response.header(String.fromUtf8(field.name.copy()), String.fromUtf8(field.value.copy()))
            }
            return response.body(result.body.copy()).build()
        } finally {
            CJ_WasiHttpFree(output)
        }
    } finally {
        releaseArrayRawData(input)
        LibC.free(output)
    }
}

// RFC 9110 tchar. Avoid importing the native cookie and date machinery.
func isTokenByte(b: Byte): Bool {
    (b >= b'0' && b <= b'9') || (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') ||
        Str("!#$%&'*+-.^_`|~").contains(b)
}
