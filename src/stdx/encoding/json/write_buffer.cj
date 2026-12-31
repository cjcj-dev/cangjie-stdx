/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.encoding.json

let BOOL_TRUE_STRING = "true".toArray()
let BOOL_FALSE_STRING = "false".toArray()
let NULL_STRING = "null".toArray()
let EMPTY_WRITE_BUFFER_BYTES = Array<Byte>()
const MIN_CAPACITY = 16
const BLANK: Byte = ' '
const MAX_JSON_WRITE_DEPTH = 100

// Extra bytes beyond the input byte. Keep these in sync with CJ_JSON_ReplaceEscapeChar.
func escapeLengths(htmlSafe: Bool): Array<Byte> {
    let lengths = Array<Byte>(256, repeat: 0)
    for (i in 0..32) {
        lengths[i] = 5
    }
    lengths[127] = 5
    if (htmlSafe) {
        lengths[Int64(b'&')] = 5
    }
    for (b in [b'\b', b'\t', b'\n', b'\f', b'\r', b'"', b'\\']) {
        lengths[Int64(b)] = 1
    }
    return lengths
}

let JSON_SAFE_LENGTHS = escapeLengths(true)
let JSON_LENGTHS = escapeLengths(false)

// Shorter strings finish on the table before pinning pays for itself.
const SWAR_MIN_SIZE = 32
const SWAR_ONES: UInt64 = 0x0101010101010101
const SWAR_HIGHS: UInt64 = 0x8080808080808080
const SWAR_SPACES: UInt64 = 0x2020202020202020
const SWAR_QUOTES: UInt64 = 0x2222222222222222
const SWAR_AMPS: UInt64 = 0x2626262626262626
const SWAR_SLASHES: UInt64 = 0x5C5C5C5C5C5C5C5C

// End of the leading words that need no escape. Each term sets the high bit of an
// ASCII byte that is below 0x20, 0x7F, or one of the listed characters. Borrows can
// only flag extra bytes, which the table then settles. Bytes from 0x80 are clean.
@OverflowWrapping
func cleanWordsEnd(raw: Array<Byte>, htmlSafe: Bool): Int64 {
    // Without htmlSafe, look for the quote twice instead of branching in the loop.
    let amps = if (htmlSafe) { SWAR_AMPS } else { SWAR_QUOTES }
    let last = raw.size - 8
    var i = 0
    unsafe {
        let handle = acquireArrayRawData(raw)
        let start = handle.pointer
        while (i <= last) {
            let word = CPointer<UInt64>(start + i).read()
            if ((((word - SWAR_SPACES) | (word + SWAR_ONES) | ((word ^ SWAR_QUOTES) - SWAR_ONES) |
                ((word ^ SWAR_SLASHES) - SWAR_ONES) | ((word ^ amps) - SWAR_ONES)) & !word & SWAR_HIGHS) != 0) {
                break
            }
            i += 8
        }
        releaseArrayRawData(handle)
    }
    return i
}

func countJsonEscapeBytes(raw: Array<Byte>, htmlSafe: Bool): Int64 {
    let lengths = if (htmlSafe) { JSON_SAFE_LENGTHS } else { JSON_LENGTHS }
    var extra = 0
    let start = if (raw.size >= SWAR_MIN_SIZE) { cleanWordsEnd(raw, htmlSafe) } else { 0 }
    for (i in start..raw.size) {
        extra += Int64(lengths[Int64(raw[i])])
    }
    return extra
}

// The surrounding quotes and all escapes fit in a single allocation.
func quotedJsonString(value: String, htmlSafe: Bool): String {
    let raw = unsafe { value.rawData() }
    let extra = countJsonEscapeBytes(raw, htmlSafe)
    let bytes = Array<Byte>(raw.size + extra + 2, repeat: 0)
    bytes[0] = b'"'
    if (extra == 0) {
        raw.copyTo(bytes, 0, 1, raw.size)
    } else {
        unsafe {
            let input = acquireArrayRawData(raw)
            let output = acquireArrayRawData(bytes)
            CJ_JSON_ReplaceEscapeChar(input.pointer, raw.size, output.pointer + 1, htmlSafe)
            releaseArrayRawData(input)
            releaseArrayRawData(output)
        }
    }
    bytes[bytes.size - 1] = b'"'
    return unsafe { String.withRawData(bytes) }
}

@When[local_mode_api == "on"]
func countJsonEscapeBytes(raw: Array<Byte> @local?, htmlSafe: Bool): Int64 {
    var extra: Int64 = 0
    for (i in 0..raw.size) {
        let b = raw[i]
        if (b >= 32u8 && b != b'\"' && b != b'\\' && b != 127u8 && (!htmlSafe || b != b'&')) {
            continue
        }
        match (b) {
            case b'\b' | b'\t' | b'\n' | b'\f' | b'\r' | b'\"' | b'\\' => extra += 1
            case _ => extra += 5
        }
    }
    return extra
}

/*
 * This is a stringbuilder customized for json serialization.
 * Compared with stringbuilder, it has the following optimization points:
 *  1. Constructor with capacity, and func asumecapacity(jv: JsonVaule) is used to
 *     estimate the capacity in advance. Although this is not accurate,
 *     it can reduce a large amount of memory application and copy during
 *     long jsonvalue serialization.
 *  2. The cache(_buffer) is initialized with blank character. when adding blanks,
 *     only need to move the pointer.
 *  3. append(str: String), faster then StringBuilder.
 *  4. func removetail(), faster then StringBuilder.
 */
class WriteBuffer {
    private var _buffer: Array<Byte>
    private var _size: Int64 = 0

    /*
     * buff must be filled with blank
     */
    init(capacity: Int64) {
        let cap = if (capacity > MIN_CAPACITY) {
            capacity
        } else {
            MIN_CAPACITY
        }
        _buffer = Array<Byte>(cap, repeat: BLANK)
    }

    prop size: Int64 {
        get() {
            return _size
        }
    }

    /*
     * buff must be filled with blank
     */
    func checkAndExpend(addition: Int64): Unit {
        let minCapacity = _size + addition
        let oldCapacity: Int64 = _buffer.size
        if (minCapacity <= oldCapacity) {
            return
        }

        var newCapacity: Int64 = oldCapacity + (oldCapacity >> 1)
        if (newCapacity < minCapacity) {
            newCapacity = minCapacity
        }
        let newArr: Array<Byte> = Array<Byte>(newCapacity, repeat: BLANK)
        _buffer.copyTo(newArr, 0, 0, _size)
        _buffer = newArr
    }

    func append(arr: Array<Byte>): WriteBuffer {
        checkAndExpend(arr.size)

        arr.copyTo(_buffer, 0, _size, arr.size)
        _size += arr.size
        return this
    }

    func append(str: String): WriteBuffer {
        append(unsafe { str.rawData() })
        return this
    }

    func append(byte: Byte): WriteBuffer {
        checkAndExpend(1)
        _buffer[_size] = byte
        _size++
        return this
    }

    func append(n: Int64): WriteBuffer {
        if (n >= 0 && n < 10) {
            return append(b'0' + Byte(n))
        }
        checkAndExpend(22)
        let buffer = _buffer
        var rest = magnitude(n)
        if (n < 0) {
            buffer[_size] = b'-'
            _size++
        }
        var end = _size + 1
        var probe = rest
        while (probe >= 10) {
            probe /= 10
            end++
        }
        _size = end
        while (end > 0) {
            end--
            let next = rest / 10
            buffer[end] = b'0' + Byte(rest - next * 10)
            rest = next
            if (rest == 0) {
                break
            }
        }
        return this
    }

    // Two's complement negation also covers Int64.Min.
    @OverflowWrapping
    private static func magnitude(n: Int64): UInt64 {
        return if (n < 0) { 0 - UInt64(n) } else { UInt64(n) }
    }

    // Write a quoted JSON string with one scan and one capacity check.
    func appendQuoted(str: String, htmlSafe!: Bool = true): WriteBuffer {
        let raw = unsafe { str.rawData() }
        let extra = countJsonEscapeBytes(raw, htmlSafe)
        checkAndExpend(raw.size + extra + 2)
        let buffer = _buffer
        buffer[_size] = b'"'
        _size++
        if (extra == 0) {
            raw.copyTo(buffer, 0, _size, raw.size)
            _size += raw.size
        } else {
            unsafe {
                let input = acquireArrayRawData(raw)
                let output = acquireArrayRawData(buffer)
                _size += CJ_JSON_ReplaceEscapeChar(input.pointer, raw.size, output.pointer + _size, htmlSafe)
                releaseArrayRawData(input)
                releaseArrayRawData(output)
            }
        }
        buffer[_size] = b'"'
        _size++
        return this
    }

    func append(fl: Float64): WriteBuffer {
        if (isJsonFloatInfinite(fl)) {
            throw JsonException("Failed to serialize JSON float.")
        }
        // Shortest round-trip %.15g/%.17g fits in <= 24 bytes (e.g. -1.7976931348623157e+308).
        checkAndExpend(32)
        while (true) {
            let space = _buffer.size - _size
            let len = unsafe {
                let dest = acquireArrayRawData(_buffer)
                let written = CJ_JSON_WriteBufferAppendFloat(dest.pointer + _size, space, fl)
                releaseArrayRawData(dest)
                written
            }
            if (len <= 0) {
                throw JsonException("Failed to serialize JSON float.")
            }
            if (len <= space) {
                _size += len
                break
            }
            checkAndExpend(len)
        }
        return this
    }

    func append(b: Bool): WriteBuffer {
        if (b) {
            append(BOOL_TRUE_STRING)
        } else {
            append(BOOL_FALSE_STRING)
        }
    }

    func appendBlank(n: Int64): WriteBuffer {
        checkAndExpend(n)
        // Float trimming and removetail() leave stale bytes past _size, so the blanks must be written.
        for (_ in 0..n) {
            _buffer[_size] = BLANK
            _size++
        }
        return this
    }

    func removetail(): WriteBuffer {
        if (_size > 0) {
            _size--
        }
        return this
    }

    func appendEscape(str: String, htmlSafe!: Bool = true) {
        let raw = unsafe { str.rawData() }
        let escapenum = countJsonEscapeBytes(raw, htmlSafe)

        if (escapenum == 0) {
            append(raw)
            return this
        } else {
            checkAndExpend(raw.size + escapenum)
            unsafe {
                let input = acquireArrayRawData(raw)
                let buff = acquireArrayRawData<Byte>(_buffer)
                let len = CJ_JSON_ReplaceEscapeChar(input.pointer, raw.size, buff.pointer + _size, htmlSafe)
                releaseArrayRawData(input)
                releaseArrayRawData(buff)
                _size += len
                return this
            }
        }
    }

    func getAndClear(): Array<Byte> {
        let ret = _buffer[0.._size]
        _buffer = EMPTY_WRITE_BUFFER_BYTES
        _size = 0
        return ret
    }

    @When[local_mode_api == "on"]
    public exclave init(this @local!, capacity: Int64) {
        let cap = if (capacity > MIN_CAPACITY) {
            capacity
        } else {
            MIN_CAPACITY
        }
        _buffer = Array<Byte>(cap, repeat: BLANK) @local!
    }

    @When[local_mode_api == "on"]
    public exclave func checkAndExpend(this @local!, addition: Int64): Unit {
        let minCapacity = _size + addition
        let oldCapacity: Int64 = _buffer.size
        if (minCapacity <= oldCapacity) {
            return
        }

        var newCapacity: Int64 = oldCapacity + (oldCapacity >> 1)
        if (newCapacity < minCapacity) {
            newCapacity = minCapacity
        }
        let newArr: Array<Byte> @local! = Array<Byte>(newCapacity, repeat: BLANK)
        _buffer.copyTo(newArr, 0, 0, _size)
        _buffer = newArr
    }

    @When[local_mode_api == "on"]
    public exclave func append(this @local!, arr: Array<Byte> @local!): WriteBuffer @local! {
        appendBytes(arr)
    }

    @When[local_mode_api == "on"]
    public exclave func append(this @local!, arr: Array<Byte> @local?): WriteBuffer @local! { // cjlint-ignore !G.DCL.01
        appendBytes(arr)
    }

    @When[local_mode_api == "on"]
    private exclave func appendBytes(this @local!, arr: Array<Byte> @local?): WriteBuffer @local! {
        checkAndExpend(arr.size)

        if (arr.size < 32) {
            for (index in 0..arr.size) {
                _buffer[_size] = arr[index]
                _size++
            }
        } else {
            arr.copyTo(_buffer, 0, _size, arr.size)
            _size += arr.size
        }
        this
    }

    @When[local_mode_api == "on"]
    public exclave func append(this @local!, str: String @local!): WriteBuffer @local! { // cjlint-ignore !G.DCL.01
        append(unsafe { str.rawData() })
    }

    @When[local_mode_api == "on"]
    public exclave func append(this @local!, str: String @local?): WriteBuffer @local! { // cjlint-ignore !G.DCL.01
        append(unsafe { str.toString().rawData() })
    }

    @When[local_mode_api == "on"]
    public exclave func append(this @local!, byte: Byte): WriteBuffer @local! {
        checkAndExpend(1)
        _buffer[_size] = byte
        _size++
        this
    }

    @When[local_mode_api == "on"]
    public exclave func append(this @local!, n: Int64): WriteBuffer @local! {
        checkAndExpend(22)
        unsafe {
            let buff = acquireArrayRawData<Byte>(_buffer)
            let len = CJ_JSON_WriteBufferAppendInt(buff.pointer + _size, n)
            releaseArrayRawData(buff)
            _size += len
        }
        this
    }

    @When[local_mode_api == "on"]
    public exclave func append(this @local!, fl: Float64): WriteBuffer @local! {
        if (isJsonFloatInfinite(fl)) {
            throw JsonException("Failed to serialize JSON float.")
        }
        // Shortest round-trip %.15g/%.17g fits in <= 24 bytes (e.g. -1.7976931348623157e+308).
        checkAndExpend(32)
        while (true) {
            let space = _buffer.size - _size
            let len = unsafe {
                let dest = acquireArrayRawData(_buffer)
                let written = CJ_JSON_WriteBufferAppendFloat(dest.pointer + _size, space, fl)
                releaseArrayRawData(dest)
                written
            }
            if (len <= 0) {
                throw JsonException("Failed to serialize JSON float.")
            }
            if (len <= space) {
                _size += len
                break
            }
            checkAndExpend(len)
        }
        this
    }

    @When[local_mode_api == "on"]
    public exclave func append(this @local!, b: Bool): WriteBuffer @local! {
        if (b) {
            append(b't').append(b'r').append(b'u').append(b'e')
        } else {
            append(b'f').append(b'a').append(b'l').append(b's').append(b'e')
        }
    }

    @When[local_mode_api == "on"]
    public exclave func appendBlank(this @local!, n: Int64): WriteBuffer @local! {
        checkAndExpend(n)
        // Float trimming and removetail() leave stale bytes past _size, so the blanks must be written.
        for (_ in 0..n) {
            _buffer[_size] = BLANK
            _size++
        }
        this
    }

    @When[local_mode_api == "on"]
    public exclave func removetail(this @local!): WriteBuffer @local! {
        if (_size > 0) {
            _size--
        }
        this
    }

    @When[local_mode_api == "on"]
    public exclave func appendEscape(this @local!, str: String @local!, htmlSafe!: Bool = true): WriteBuffer @local! { // cjlint-ignore !G.DCL.01
        appendEscapeOwned(str, htmlSafe)
    }

    @When[local_mode_api == "on"]
    public exclave func appendEscape(this @local!, str: String @local?, htmlSafe!: Bool = true): WriteBuffer @local! { // cjlint-ignore !G.DCL.01
        appendEscapeOwned(str.toString(), htmlSafe)
    }

    @When[local_mode_api == "on"]
    private exclave func appendEscapeOwned(this @local!, materialised: String @local!, htmlSafe: Bool): WriteBuffer @local! {
        let raw = unsafe { materialised.rawData() }
        let escapenum = countJsonEscapeBytes(raw, htmlSafe)

        if (escapenum == 0) {
            append(raw)
            return this
        }

        checkAndExpend(raw.size + escapenum)
        unsafe {
            let input = acquireArrayRawData(raw)
            let buff = acquireArrayRawData<Byte>(_buffer)
            let len = CJ_JSON_ReplaceEscapeChar(input.pointer, raw.size, buff.pointer + _size, htmlSafe)
            releaseArrayRawData(input)
            releaseArrayRawData(buff)
            _size += len
        }
        this
    }

    @When[local_mode_api == "on"]
    public exclave func getAndClear(this @local!): Array<Byte> @local! {
        let ret: Array<Byte> @local! = _buffer[0.._size]
        _buffer = Array<Byte>(0, repeat: BLANK) @local!
        _size = 0
        ret
    }
}

@When[local_mode_api == "on"]
exclave func jsonWriteWithoutFormat(json: JsonValue @local?, buff: WriteBuffer @local!, htmlSafe!: Bool = true): Unit {
    jsonWriteWithoutFormat(json, buff, 0, htmlSafe: htmlSafe)
}

@When[local_mode_api == "on"]
exclave func jsonWriteWithoutFormat(json: JsonValue @local?, buff: WriteBuffer @local!, depth: Int64,
    htmlSafe!: Bool = true): Unit {
    checkJsonWriteDepth(depth)
    match (json) {
        case jo: JsonObject =>
            if (jo.size() == 0) {
                buff.append(b'{').append(b'}')
                return
            }
            buff.append(b'{')
            for ((strKey, jv) in jo.getFields()) {
                buff.append(b'\"').appendEscape(strKey, htmlSafe: htmlSafe).append(b'\"').append(b':')
                jsonWriteWithoutFormat(jv, buff, depth + 1, htmlSafe: htmlSafe)
                buff.append(b',')
            }
            buff.removetail()
            buff.append(b'}')
        case ja: JsonArray =>
            if (ja.size() == 0) {
                buff.append(b'[').append(b']')
                return
            }
            buff.append(b'[')
            let items = ja.getItems()
            for (index in 0..items.size) {
                jsonWriteWithoutFormat(items[index], buff, depth + 1, htmlSafe: htmlSafe)
                buff.append(b',')
            }
            buff.removetail()
            buff.append(b']')
        case js: JsonString => buff.append(b'\"').appendEscape(js.getValue(), htmlSafe: htmlSafe).append(b'\"')
        case jb: JsonBool => buff.append(jb.getValue())
        case ji: JsonInt => buff.append(ji.getValue())
        case jf: JsonFloat => buff.append(jf.getValue())
        case _: JsonNull => buff.append(b'n').append(b'u').append(b'l').append(b'l')
        // Unreachable once all JsonValue subclasses are covered; kept for exhaustiveness.
        case _ => throw JsonException("Unsupported JsonValue type.")
    }
}

@When[local_mode_api == "on"]
exclave func jsonWriteObject(json: JsonObject @local?, buff: WriteBuffer @local!, depth: Int64,
    bracketInNewLine: Bool, indent: String @local?, htmlSafe!: Bool = true): Unit {
    checkJsonWriteDepth(depth)
    if (bracketInNewLine) {
        for (_ in 0..depth) {
            buff.append(indent)
        }
    }

    if (json.size() == 0) {
        buff.append(b'{').append(b'}')
        return
    }

    buff.append(b'{')
    let new_depth = depth + 1
    for ((key, jv) in json.getFields()) {
        buff.append(b'\n')
        for (_ in 0..new_depth) {
            buff.append(indent)
        }
        buff.append(b'\"').appendEscape(key, htmlSafe: htmlSafe).append(b'\"').append(b':').appendBlank(1)
        match (jv) {
            case jo: JsonObject => jsonWriteObject(jo, buff, new_depth, false, indent, htmlSafe: htmlSafe)
            case ja: JsonArray => jsonWriteArray(ja, buff, new_depth, false, indent, htmlSafe: htmlSafe)
            case _ => jsonWriteWithoutFormat(jv, buff, new_depth, htmlSafe: htmlSafe)
        }
        buff.append(b',')
    }
    buff.removetail()
    buff.append(b'\n')
    for (_ in 0..depth) {
        buff.append(indent)
    }
    buff.append(b'}')
}

@When[local_mode_api == "on"]
exclave func jsonWriteArray(json: JsonArray @local?, buff: WriteBuffer @local!, depth: Int64,
    bracketInNewLine: Bool, indent: String @local?, htmlSafe!: Bool = true): Unit {
    checkJsonWriteDepth(depth)
    if (bracketInNewLine) {
        for (_ in 0..depth) {
            buff.append(indent)
        }
    }

    if (json.size() == 0) {
        buff.append(b'[').append(b']')
        return
    }

    buff.append(b'[')
    let new_depth = depth + 1
    let items = json.getItems()
    for (index in 0..items.size) {
        buff.append(b'\n')
        for (_ in 0..new_depth) {
            buff.append(indent)
        }
        let value = items[index]
        match (value) {
            case jo: JsonObject => jsonWriteObject(jo, buff, new_depth, false, indent, htmlSafe: htmlSafe)
            case ja: JsonArray => jsonWriteArray(ja, buff, new_depth, false, indent, htmlSafe: htmlSafe)
            case _ => jsonWriteWithoutFormat(value, buff, new_depth, htmlSafe: htmlSafe)
        }
        buff.append(b',')
    }
    buff.removetail()
    buff.append(b'\n')
    for (_ in 0..depth) {
        buff.append(indent)
    }
    buff.append(b']')
}

@When[local_mode_api == "on"]
func asumecapacity(json: JsonValue @local?, depth: Int64): Int64 {
    checkJsonWriteDepth(depth)
    match (json) {
        case jo: JsonObject =>
            var sum: Int64 = 2
            for ((key, value) in jo.getFields()) {
                sum += key.size + 4
                sum += asumecapacity(value, depth + 1)
            }
            sum
        case ja: JsonArray =>
            var sum: Int64 = 2
            let items = ja.getItems()
            for (index in 0..items.size) {
                sum += asumecapacity(items[index], depth + 1) + 1
            }
            sum
        case js: JsonString => js.getValue().size + 2
        case _: JsonBool => 5
        case _: JsonInt => 22
        case _: JsonFloat => 200
        case _: JsonNull => 4
        // Unreachable once all JsonValue subclasses are covered; kept for exhaustiveness.
        case _ => throw JsonException("Unsupported JsonValue type.")
    }
}

@When[local_mode_api == "on"]
func asumecapacity(json: JsonValue @local?): Int64 {
    asumecapacity(json, 0)
}

func checkJsonWriteDepth(depth: Int64): Unit {
    if (depth > MAX_JSON_WRITE_DEPTH) {
        throw JsonException("JSON nested depth '${depth}' exceeds maximum '${MAX_JSON_WRITE_DEPTH}'.")
    }
}

func jsonWriteWithoutFormat(json: JsonValue, buff: WriteBuffer, htmlSafe!: Bool = true): Unit {
    jsonWriteWithoutFormat(json, buff, 0, htmlSafe: htmlSafe)
}

func jsonWriteWithoutFormat(json: JsonValue, buff: WriteBuffer, depth: Int64, htmlSafe!: Bool = true): Unit {
    checkJsonWriteDepth(depth)
    match (json) {
        case jo: JsonObject =>
            if (jo.size() == 0) {
                buff.append(b'{').append(b'}')
                return
            }
            buff.append(b'{')
            for ((strKey, jv) in jo.getFields()) {
                buff.appendQuoted(strKey).append(b':')
                jsonWriteWithoutFormat(jv, buff, depth + 1, htmlSafe: htmlSafe)
                buff.append(b',')
            }
            buff.removetail()
            buff.append(b'}')
        case ja: JsonArray =>
            if (ja.size() == 0) {
                buff.append(b'[').append(b']')
                return
            }
            buff.append(b'[')
            for (item in ja.getItems()) {
                jsonWriteWithoutFormat(item, buff, depth + 1, htmlSafe: htmlSafe)
                buff.append(b',')
            }
            buff.removetail()
            buff.append(b']')
        case js: JsonString => buff.appendQuoted(js.getValue(), htmlSafe: htmlSafe)
        case jb: JsonBool => buff.append(jb.getValue())
        case ji: JsonInt => buff.append(ji.getValue())
        case jf: JsonFloat => buff.append(jf.getValue())
        case _ => buff.append(NULL_STRING)
    }
}

func jsonWriteObject(json: JsonObject, buff: WriteBuffer, depth: Int64, bracketInNewLine: Bool, indent: String, htmlSafe!: Bool = true): Unit {
    checkJsonWriteDepth(depth)
    if (bracketInNewLine) {
        for (_ in 0..depth) {
            buff.append(indent)
        }
    }

    if (json.size() == 0) {
        buff.append(b'{').append(b'}')
        return
    }

    buff.append(b'{')
    let new_depth = depth + 1
    for ((key, jv) in json.getFields()) {
        buff.append(b'\n')
        for (_ in 0..new_depth) {
            buff.append(indent)
        }
        buff.append(b'\"').appendEscape(key).append(b'\"').append(b':').appendBlank(1)
        match (jv) {
            case jo: JsonObject => jsonWriteObject(jo, buff, new_depth, false, indent, htmlSafe: htmlSafe)
            case ja: JsonArray => jsonWriteArray(ja, buff, new_depth, false, indent, htmlSafe: htmlSafe)
            case _ => jsonWriteWithoutFormat(jv, buff, new_depth, htmlSafe: htmlSafe)
        }
        buff.append(b',')
    }
    buff.removetail()
    buff.append(b'\n')
    for (_ in 0..depth) {
        buff.append(indent)
    }
    buff.append(b'}')
}

func jsonWriteArray(json: JsonArray, buff: WriteBuffer, depth: Int64, bracketInNewLine: Bool, indent: String, htmlSafe!: Bool = true): Unit {
    checkJsonWriteDepth(depth)
    if (bracketInNewLine) {
        for (_ in 0..depth) {
            buff.append(indent)
        }
    }

    if (json.size() == 0) {
        buff.append(b'[').append(b']')
        return
    }

    buff.append(b'[')
    let new_depth = depth + 1
    for (v in json.getItems()) {
        buff.append(b'\n')
        for (_ in 0..new_depth) {
            buff.append(indent)
        }
        match (v) {
            case jo: JsonObject => jsonWriteObject(jo, buff, new_depth, false, indent, htmlSafe: htmlSafe)
            case ja: JsonArray => jsonWriteArray(ja, buff, new_depth, false, indent, htmlSafe: htmlSafe)
            case _ => jsonWriteWithoutFormat(v, buff, new_depth, htmlSafe: htmlSafe)
        }
        buff.append(b',')
    }
    buff.removetail()
    buff.append(b'\n')
    for (_ in 0..depth) {
        buff.append(indent)
    }
    buff.append(b']')
}

// Keep container capacity estimation recomputed on each serialization. JsonArray and JsonObject expose
// mutable backing collections, so a persistent cached capacity could become stale after external mutation.
func asumecapacity(json: JsonValue, depth: Int64): Int64 {
    checkJsonWriteDepth(depth)
    match (json) {
        case jo: JsonObject =>
            var sum: Int64 = 2  // {}
            for ((k, v) in jo.getFields()) {
                sum += k.size + 4  // "key": ,
                sum += asumecapacity(v, depth + 1)
            }
            return sum
        case ja: JsonArray =>
            var sum: Int64 = 2  // []
            for (v in ja.getItems()) {
                sum += asumecapacity(v, depth + 1) + 1  // value + comma
            }
            return sum
        case js: JsonString => return js.getValue().size + 2  // "value"
        case _: JsonBool => return 5  // max of "false" and "true"
        case _: JsonInt => return 22  // max len is 22
        case _: JsonFloat => return 200  // not precision
        case _: JsonNull => return 4  // "null"
        case _ => return 0
    }
}

func asumecapacity(json: JsonValue): Int64 {
    return asumecapacity(json, 0)
}
