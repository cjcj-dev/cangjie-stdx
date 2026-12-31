/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.fs.*
import std.io.*
import std.collection.ArrayList
import std.unicode.*
import stdx.encoding.url.URL

public interface HttpRequestHandler {
    func handle(ctx: HttpContext): Unit
}

public class FuncHandler <: HttpRequestHandler {
    public FuncHandler(let handler: (HttpContext) -> Unit) {}

    /**
     * handle the http request
     *
     * @param ctx request context
     */
    public func handle(ctx: HttpContext): Unit {
        handler(ctx)
    }
}

public class NotFoundHandler <: HttpRequestHandler {
    /**
     * handle the http request with Not Found response
     *
     * @param ctx request context
     */
    public func handle(ctx: HttpContext): Unit {
        notFound(ctx)
    }
}

public func notFound(ctx: HttpContext): Unit {
    handleError(ctx, HttpStatusCode.STATUS_NOT_FOUND)
}

/**
 * handle error
 *
 * @param ctx request context.
 * @param code response status code.
 */
public func handleError(ctx: HttpContext, code: UInt16): Unit {
    let text = STATUS_TEXT.get(code) ?? ""
    ctx.responseBuilder.status(code).header("content-type", "text/plain; charset=utf-8").body("${code} ${text}")
}

public class OptionsHandler <: HttpRequestHandler {
    /**
     * handle the http OPTION request
     *
     * @param ctx request context
     */
    public func handle(ctx: HttpContext): Unit {
        ctx.responseBuilder.header("allow", "OPTIONS, GET, HEAD, POST, PUT, DELETE").header("content-length", "0")
    }
}

public class RedirectHandler <: HttpRequestHandler {
    // The url that will set in Location header
    private var url: String

    // The status code of redirection
    private let code: UInt16

    private var isFullUrl: Bool = false

    /*
     * constructor of RedirectHandler
     *
     * @param url the url set in the response's Location header
     * @param code the response's status code
     *
     * @throws HttpException, if the url is Empty
     *  or the code is not a 3XX code.
     */
    public init(url: String, code: UInt16) {
        if (code >= 400 || code < 300 || code == HttpStatusCode.STATUS_NOT_MODIFIED) {
            throw HttpException("Invalid status code '${code}': expected a 3xx redirect code except '304'.")
        }
        if (url.size == 0) {
            throw HttpException("Redirect URL is empty.")
        }
        this.code = code
        // resolve url path
        var tmp = URL.parse(url)
        var path = canonicalPath(tmp.path)
        tmp = tmp.replace(path: path)
        if (!tmp.hostName.isEmpty()) {
            isFullUrl = true
        }
        this.url = tmp.toString()
    }

    /*
     * Send a redirect response through ctx
     *
     * @param ctx request context.
     */
    public func handle(ctx: HttpContext): Unit {
        var redirectUrl = url
        if (!isFullUrl && redirectUrl[0] != 47) { // r'/'
            redirectUrl = pathSplit(ctx.request.url.path) + redirectUrl
        }
        redirect(ctx, redirectUrl, code)
    }
}

/**
 * write redirect response
 * body is like <a href="http://..."">STATUS</a>
 */
func redirect(ctx: HttpContext, url: String, code: UInt16): Unit {
    ctx.responseBuilder.status(code)
    ctx.responseBuilder.header("location", url)
    // 304 has no body
    if (code != HttpStatusCode.STATUS_NOT_MODIFIED) {
        if (let Some(text) <- STATUS_TEXT.get(code)) {
            let body = StringBuilder("<a href=\"")
            body.append(htmlReplace(url))
            body.append("\">")
            body.append(text)
            body.append("</a>")
            ctx.responseBuilder.body(body.toString())
        }
    }
}

/*
 * Intercept the path of the last slash (/).
 */
func pathSplit(str: String): String {
    var index = str.size - 1
    while (index >= 0 && str[index] != 47) { // r'/'
        index--
    }
    return str[..index + 1]
}

/*
 * Replace special characters in str.
 */
func htmlReplace(str: String): String {
    let sb = StringBuilder()
    for (char in str.runes()) {
        match (char) {
            case r'>' => sb.append("&gt;")
            case r'<' => sb.append("&lt;")
            case r'&' => sb.append("&amp;")
            case r'\"' => sb.append("&#34;")
            case r'\'' => sb.append("&#39;")
            case _ => sb.append(char)
        }
    }
    return sb.toString()
}

public enum FileHandlerType {
    | DownLoad
    | UpLoad
}

/*
 * This class used for provide the handler of handle file.
 */
public class FileHandler <: HttpRequestHandler {
    /* the path of file */
    private let path: String

    /* the type of this file handler, the default value is DownLoad. */
    private let handlerType: FileHandlerType

    /* buffer size used when copying, default size is 64KB */
    private let bufferSize: Int64

    private var filenameValidator: Option<(String) -> Bool> = None

    /*
     * Create a new FileHandler object.
     * Construction with parameters.
     *
     * @param path the path of file
     * @param handlerType the type of this file handler, the default value is DownLoad.
     * @param bufferSize buffer size used when copying
     *
     * @throws HttpException if file or directory does not exist
     */
    public init(path: String, handlerType!: FileHandlerType = DownLoad, bufferSize!: Int64 = 64 * 1024) {
        this.path = path
        this.handlerType = handlerType
        if (bufferSize < 4096) {
            this.bufferSize = 4096
        } else {
            this.bufferSize = bufferSize
        }
        match (this.handlerType) {
            case DownLoad => ()
            case UpLoad =>
                if (!exists(path)) {
                    throw HttpException("File or directory not found: '${path}'.")
                }
                var info = FileInfo(path)
                if (info.isSymbolicLink()) {
                    info = FileInfo(SymbolicLink.readFrom(path, recursive: true))
                }
                if (!info.isDirectory()) {
                    throw HttpException("Path is not a directory: '${path}'.")
                }
        }
    }

    /*
     * Create a new FileHandler object.
     * Construction with parameters.
     *
     * @param path the path of file
     * @param handlerType the type of this file handler, the default value is DownLoad.
     * @param bufferSize buffer size used when copying
     * @param validator filename validator function for upload handler
     *
     * @throws HttpException if file or directory does not exist
     */
    public init(path: String, handlerType!: FileHandlerType = DownLoad, bufferSize!: Int64 = 64 * 1024,
        validator!: (String) -> Bool) {
        this(path, handlerType: handlerType, bufferSize: bufferSize)
        filenameValidator = validator
    }

    /*
     * Processing request and build responseWriteStream for FileHandler.
     *
     * @param ctx request context.
     */
    public func handle(ctx: HttpContext): Unit {
        match (this.handlerType) {
            case DownLoad => this.handlerDownLoad(ctx)
            case UpLoad => this.handlerUpLoad(ctx)
        }
    }

    /*
     * @throws FSException if path is empty when File is defined.
     * @throws IllegalArgumentException if path contains null character when File is defined.
     * @throws FSException if buffer is empty or read failed when File is read.
     * @throws FSException if system failed to close file.
     */
    private func handlerDownLoad(ctx: HttpContext): Unit {
        if (ctx.request.method != "GET") {
            handleError(ctx, HttpStatusCode.STATUS_BAD_REQUEST) // 400
            return
        }
        if (!exists(this.path)) {
            notFound(ctx) // 404
            return
        }

        ctx.responseBuilder.header("content-type", getContentType(this.path)).header("transfer-encoding", "chunked")

        let file = File(this.path, Read)
        let writer = HttpResponseWriter(ctx)
        let buf = Array<UInt8>(this.bufferSize, repeat: 0)
        while (true) {
            let readLen = file.read(buf)
            if (readLen > 0) {
                writer.write(buf[..readLen])
            } else {
                break
            }
        }

        file.close()
    }

    /*
     * @throws Exception if length of request's body less than or equal to 0
     */
    private func handlerUpLoad(ctx: HttpContext): Unit {
        if (ctx.request.method != "POST") {
            handleError(ctx, HttpStatusCode.STATUS_BAD_REQUEST) // 400
            return
        }
        let contentType = ctx.request.headers.getFirst("content-type") ?? ""
        match (multipartBoundary(contentType)) {
            case Some(boundary) =>
                let reader = MultipartReader(ctx.request.body, boundary, bufferSize)
                let parser = MultipartParser(reader, this.path, this.filenameValidator)
                try {
                    parser.parse()
                } catch (e: Exception) {
                    parser.cleanUploadedFiles()
                    throw e
                }
            case None => handleError(ctx, HttpStatusCode.STATUS_BAD_REQUEST)
        }
    }

    /*
     * get file extension by file name
     */
    private func getFileExt(s: String) {
        for (i in s.size - 1..0 : -1) {
            let c = s[i]
            if (c == b'\\' || c == b'/') {
                break
            }
            if (c == b'.') {
                return s[i..]
            }
        }
        return ""
    }

    /*
     * get Content type by file extension
     */
    private func getContentType(fileName: String): String {
        let ext = getFileExt(fileName)
        if (ext.isEmpty()) {
            return ""
        }
        if (let Some(v) <- EXT_TYPE_MAP.get(ext)) {
            return v
        }
        return ""
    }
}

/*
 * check out the path for upload path
 */
@When[os != "Windows"]
func basename(fileName: String): String {
    if (fileName.size == 0) {
        return fileName
    }
    let filePathList = fileName.split(SLASH)
    return filePathList[filePathList.size - 1]
}

@When[os == "Windows"]
func basename(fileName: String): String {
    if (fileName.size == 0) {
        return fileName
    }
    let filePathList = fileName.replace("\\", SLASH).split(SLASH)
    return filePathList[filePathList.size - 1]
}

let WINDOWS_RESERVED_NAMES: Array<String> = [
    "CON", "PRN", "AUX", "NUL",
    "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
    "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
]

func containsNullByte(fileName: String): Bool {
    for (c in fileName) {
        if (c == b'\0') {
            return true
        }
    }
    return false
}

func isWindowsReservedName(fileName: String): Bool {
    let upperName = fileName.toUpper()
    let dotIndex = upperName.indexOf('.')
    let baseName = match (dotIndex) {
        case Some(idx) => upperName[..idx]
        case None => upperName
    }
    for (reserved in WINDOWS_RESERVED_NAMES) {
        if (baseName == reserved) {
            return true
        }
    }
    return false
}

// RFC 9110 §5.6.6. A quoted value can contain separators and quoted-pairs.
private func readParameterValue(input: Str, start: Int64): ?(Str, Int64) {
    var pos = start
    if (pos < input.size && input[pos] == b'"') {
        pos++
        let bytes = ArrayList<Byte>()
        while (pos < input.size) {
            if (input[pos] == b'"') {
                return (Str(bytes.toArray()), pos + 1)
            }
            if (input[pos] == b'\\') {
                pos++
                if (pos == input.size) {
                    return None
                }
            }
            bytes.add(input[pos])
            pos++
        }
        return None
    }
    while (pos < input.size && isHttpTokenByte(input[pos])) {
        pos++
    }
    if (pos == start) {
        return None
    }
    return (input.slice(start, end: pos), pos)
}

func multipartBoundary(contentType: String): ?String {
    let input = Str(contentType)
    let mediaType = input.splitFirst(b';') ?? return None
    if (!input.isValidHeaderValue() || mediaType.trim() != Str("multipart/form-data")) {
        return None
    }
    var boundary: ?String = None
    var pos = mediaType.size
    while (pos < input.size) {
        if (input[pos] != b';') {
            return None
        }
        pos++
        while (pos < input.size && input.isBlank(input[pos])) {
            pos++
        }
        if (pos == input.size || input[pos] == b';') {
            continue
        }
        let start = pos
        while (pos < input.size && isHttpTokenByte(input[pos])) {
            pos++
        }
        if (pos == start || pos == input.size || input[pos] != b'=') {
            return None
        }
        let name = input.slice(start, end: pos)
        let (value, next) = readParameterValue(input, pos + 1) ?? return None
        if (name == Str("boundary")) {
            let decoded = value.toString()
            if (boundary.isSome() || !checkBoundary(decoded)) {
                return None
            }
            boundary = decoded
        }
        pos = next
        while (pos < input.size && input.isBlank(input[pos])) {
            pos++
        }
    }
    return boundary
}

// read multipart/form-data
class MultipartReader {
    let startBoundary: Array<UInt8>
    let crlfBoundary: Array<UInt8>
    let buffer: Array<UInt8>
    var curRead = 0
    var curParse = 0
    let remainingData = ArrayList<UInt8>()
    let body: InputStream

    init(body: InputStream, boundary: String, bufSize: Int64) {
        this.body = body
        this.buffer = Array<UInt8>(bufSize, repeat: 0)
        let boundaryBytes = unsafe { boundary.rawData() }
        startBoundary = Array<UInt8>(boundaryBytes.size + 2, repeat: b'-')
        boundaryBytes.copyTo(startBoundary, 0, 2, boundaryBytes.size)
        crlfBoundary = Array<UInt8>(startBoundary.size + 2, repeat: 0)
        crlfBoundary[0] = CR
        crlfBoundary[1] = LF
        startBoundary.copyTo(crlfBoundary, 0, 2, startBoundary.size)
    }

    /**
     * for read boundary line or header field
     * read until \r\n, but return bytes without \r\n
     * @throw HttpStatusException if multipart header size exceeds MAX_LINE_SIZE
     */
    func readLine(): Array<UInt8> {
        var start = curParse
        while (true) {
            let readLF = readUntilLF()
            if (!readLF) {
                start = 0
                if (remainingData.size > MAX_LINE_SIZE) {
                    throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Header field too long.")
                } else {
                    continue
                }
            }
            let hasCR = if (curParse - start >= 2) {
                buffer[curParse - 2] == CR
            } else {
                !remainingData.isEmpty() && remainingData[remainingData.size - 1] == CR
            }
            if (!hasCR) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Malformed multipart body.")
            }
            break
        }
        if (remainingData.isEmpty()) {
            return buffer[start..curParse - 2]
        }
        remainingData.add(all: buffer[..curParse])
        let line = remainingData.toArray()[..remainingData.size - 2]
        remainingData.clear()
        return line
    }

    /**
     * for from buffer until \n
     * @throw ConnectionException if connection closed
     * @throw SocketException if connection closed
     */
    private func readUntilLF(): Bool {
        if (curRead == 0) {
            curRead = body.read(buffer)
            if (curRead == 0) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Malformed multipart body.")
            }
        }
        var index = curParse
        while (index < curRead && buffer[index] != LF) {
            index++
        }
        var gotLF = false
        if (index < curRead) {
            curParse = index + 1
            gotLF = true
        } else {
            remainingData.add(all: buffer[curParse..curRead])
            curRead = 0
            curParse = 0
        }
        return gotLF
    }

    // RFC 2046 §5.1.1 permits a preamble and SP/HTAB after the opening delimiter.
    func readStartBoundary(): Unit {
        while (true) {
            let line = readLine()
            var end = line.size
            while (end > 0 && (line[end - 1] == b' ' || line[end - 1] == b'\t')) {
                end--
            }
            if (line[..end] == startBoundary) {
                return
            }
        }
    }

    // read until boundary
    func readPayload(): (Array<UInt8>, Bool, Bool) {
        if (let Some(index) <- buffer[curParse..curRead].indexOf(crlfBoundary)) {
            var payload = buffer[curParse..curParse + index]
            curParse += index + crlfBoundary.size
            // A split delimiter line needs a refill, which overwrites the payload.
            if (buffer[curParse..curRead].indexOf(LF).isNone()) {
                payload = payload.clone()
            }
            return (payload, true, checkBoundaryEnd())
        }
        // Retain enough bytes for a partial delimiter across reads.
        let writeLen = curRead - curParse - (crlfBoundary.size - 1)
        if (writeLen > 0) {
            let payload = buffer[curParse..curParse + writeLen]
            curParse += writeLen
            return (payload, false, false)
        }
        copyAndRead()
        return (Array<Byte>(), false, false)
    }

    /**
     * copy unparsed data to head of buffer
     * @throws HttpStatusException when read 0 byte from input stream
     */
    private func copyAndRead(): Unit {
        let copyLen = curRead - curParse
        if (curParse > 0 && copyLen > 0) {
            buffer.copyTo(buffer, curParse, 0, copyLen)
        }
        curRead = copyLen
        curParse = 0
        if (copyLen >= buffer.size) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Malformed multipart body.")
        }
        let len = body.read(buffer[copyLen..])
        if (len == 0) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Malformed multipart body.")
        }
        curRead += len
    }

    private func readBoundaryByte(): ?Byte {
        if (curParse == curRead) {
            curParse = 0
            curRead = body.read(buffer)
            if (curRead == 0) {
                return None
            }
        }
        let b = buffer[curParse]
        curParse++
        return b
    }

    // Only a closing delimiter may end at EOF instead of CRLF.
    private func checkBoundaryEnd(): Bool {
        var next = readBoundaryByte()
        let closing = next == Some(b'-')
        if (closing) {
            if (readBoundaryByte() != Some(b'-')) {
                throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Malformed multipart body.")
            }
            next = readBoundaryByte()
        }
        while (next == Some(b' ') || next == Some(b'\t')) {
            next = readBoundaryByte()
        }
        if (closing && next.isNone()) {
            return true
        }
        if (next != Some(CR) || readBoundaryByte() != Some(LF)) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Malformed multipart body.")
        }
        return closing
    }
}

class MultipartParser {
    let headers = HttpHeaders()
    var parseEnd = false

    // uploaded files(full path), used for clean up when exception occurred
    var uploadedFiles: ArrayList<String> = ArrayList<String>()

    MultipartParser(let reader: MultipartReader, let basePath: String, let filenameValidator: Option<(String) -> Bool>) {}

    /**
     * parse multipart/form-data
     * @throw HttpStatusException if parse form data failed
     * @throw FSException if file exception occurred
     * @throw ConnectionException if connection closed
     * @throw SocketException if connection closed
     */
    func parse(): Unit {
        reader.readStartBoundary()
        while (!parseEnd) {
            parseEnd = parseSection()
        }
    }

    private func parseSection(): Bool {
        // headerField.size = 0 -> read \r\n\r\n
        while (true) {
            let headerField = reader.readLine()
            if (headerField.size <= 0) {
                break
            }
            parseHeaderLine(headerField)
        }

        parseContentDisposition(headers)
        var fileName = match (headers.getFirst("filename")) {
            case Some(name) => name
            case None => throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Filename not found.")
        }

        // if filenameValidator is set, validate the filename
        if (let Some(validator) <- filenameValidator && !validator(fileName)) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid filename '${fileName}'.") /*cjlint-ignore !G.ERR.01 */
        }

        // strip any directory info in the fileName
        fileName = basename(fileName)

        // reject null bytes in filename
        if (containsNullByte(fileName)) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Filename contains null byte.")
        }

        // reject Windows reserved device names
        if (isWindowsReservedName(fileName)) {
            throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Filename is a reserved device name.")
        }

        let fullPath = concatPath(fileName)
        let file = File.create(fullPath)
        var parseEnd = false
        try {
            parseEnd = writeFile(file)
        } catch (e: Exception) {
            file.close()
            removeIfExists(fullPath)
            throw e
        } finally {
            file.close()
        }

        // store the uploaded file path for clean up when exception occurred
        uploadedFiles.add(fullPath)

        // clear headers map for next section parse
        if (!parseEnd) {
            headers.clear()
        }
        return parseEnd
    }

    /*
     * clean up uploaded files when exception occurred
     */
    func cleanUploadedFiles() {
        for (filePath in uploadedFiles) {
            try {
                removeIfExists(filePath)
            } catch (e: Exception) { /*cjlint-ignore !G.ERR.01 */
                // ignore exception
            }
        }
    }

    private func concatPath(fileName: String): String {
        this.basePath + SLASH + fileName
    }

    private func parseHeaderLine(header: Array<UInt8>) {
        let colonIndex = match (header.indexOf(b':')) {
            case Some(i) => i
            case None => throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Missing ':' in header line.")
        }
        let key = String.fromUtf8(header[0..colonIndex])
        let val = String.fromUtf8(header[colonIndex + 1..header.size]).trimAscii()
        headers.set(key, val)
    }

    private func writeFile(file: File): Bool {
        var sectionEnd = false
        var multipartEnd = false
        while (!sectionEnd) {
            let bytes: Array<UInt8>
            (bytes, sectionEnd, multipartEnd) = reader.readPayload()
            file.write(bytes)
        }
        file.close()
        return multipartEnd
    }

    /*
     * ------WebKitFormBoundarypPgEUiV3g1leAAx3
     *  Content-Disposition: form-data; name="myFile"; filename="upload.html"
     *
     *  ...
     * ------WebKitFormBoundarypPgEUiV3g1leAAx3--
     * parser this data and set name and filename to header
     *
     * @throws HttpStatusException if header failed to match "Content-Disposition"
     * @throws HttpStatusException if header value cannot parse
     */
    private func parseContentDisposition(header: HttpHeaders): Unit {
        match (header.getFirst("content-disposition")) {
            case Some(v) =>
                let elements = v.split(";")
                if (!(elements[0].trimAscii() == "form-data")) {
                    throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST,
                        "Unsupported content-disposition type: '${elements[0].trimAscii()}'.")
                }
                for (i in 1..elements.size) {
                    let element = elements[i].trimAscii().split("=", 2)
                    if (element.size < 2) {
                        throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid multipart header value.")
                    }
                    let key = element[0]
                    let value = element[1]
                    if (value[0] != b'\"' || value[value.size - 1] != b'\"') {
                        throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Invalid multipart header value.")
                    }
                    header.set(key, value[1..value.size - 1])
                }
            case _ => throw HttpStatusException(HttpStatusCode.STATUS_BAD_REQUEST, "Content-disposition header not found.")
        }
    }
}
