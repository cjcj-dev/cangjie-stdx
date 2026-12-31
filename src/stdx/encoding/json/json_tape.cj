/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/**
 * @file
 *
 * Flat tape engine: a native scan writes one 16-byte node per JSON value, then the tape is either
 * turned into a JsonValue tree or read in place through JsonTape.
 * The node layout is documented in native/json_tape.h.
 */
package stdx.encoding.json

@FastNative
foreign func CJ_JSON_TapeCreate(size: Int64): CPointer<Unit>

@FastNative
foreign func CJ_JSON_TapeScan(tape: CPointer<Unit>, data: CPointer<UInt8>, size: Int64): Int64

@FastNative
foreign func CJ_JSON_TapeNodes(tape: CPointer<Unit>): CPointer<UInt64>

@FastNative
foreign func CJ_JSON_TapeLength(tape: CPointer<Unit>): Int64

@FastNative
foreign func CJ_JSON_TapeCopy(tape: CPointer<Unit>, target: CPointer<UInt64>): Unit

@FastNative
foreign func CJ_JSON_TapeDestroy(tape: CPointer<Unit>): Unit

const TAPE_NULL: UInt64 = 0
const TAPE_FALSE: UInt64 = 1
const TAPE_TRUE: UInt64 = 2
const TAPE_INT: UInt64 = 3
const TAPE_FLOAT: UInt64 = 4
const TAPE_STRING: UInt64 = 5
const TAPE_ARRAY: UInt64 = 6
const TAPE_OBJECT: UInt64 = 7
const TAPE_ESCAPED: UInt64 = 1 << 36
const TAPE_LOW_HALF: UInt64 = 0xFFFF_FFFF

@OverflowWrapping
func tapeKind(head: UInt64): UInt64 {
    (head >> 32) & 0xF
}

@OverflowWrapping
func tapeOffset(head: UInt64): Int64 {
    Int64(head & TAPE_LOW_HALF)
}

// Returns true when the whole document was scanned into the tape.
func scanTape(tape: CPointer<Unit>, bytes: Array<Byte>): Bool {
    var status = 0
    while (status == 0) {
        // The source is released between slices so a large document does not hold back the GC.
        unsafe {
            let handle = acquireArrayRawData<UInt8>(bytes)
            status = CJ_JSON_TapeScan(tape, handle.pointer, bytes.size)
            releaseArrayRawData(handle)
        }
    }
    return status > 0
}

// Decodes the escaped string whose first byte after the quote is `start`.
func decodeTapeString(parser: JsonParser, start: Int64): String {
    parser.offset = start - 1
    parser.strCache.clear()
    return parseJsonRawString(parser)
}

// None means the document has to go through the general parser.
func tryParseWithTape(str: String): ?JsonValue {
    let bytes = unsafe { str.rawData() }
    let tape = unsafe { CJ_JSON_TapeCreate(bytes.size) }
    if (tape.isNull()) {
        return None
    }
    try {
        if (!scanTape(tape, bytes)) {
            return None
        }
        return TapeTreeBuilder(str, bytes, unsafe { CJ_JSON_TapeNodes(tape) }).build()
    } catch (_: Exception) {
        // An invalid escape sequence; the general parser reports its position.
        return None
    } finally {
        unsafe { CJ_JSON_TapeDestroy(tape) }
    }
}

class TapeTreeBuilder {
    private let source: String
    private let bytes: Array<Byte>
    private let nodes: CPointer<UInt64>
    private var next: Int64 = 0
    private var parser: ?JsonParser = None

    init(source: String, bytes: Array<Byte>, nodes: CPointer<UInt64>) {
        this.source = source
        this.bytes = bytes
        this.nodes = nodes
    }

    @OverflowWrapping
    func build(): JsonValue {
        let head = unsafe { nodes.read(next * 2) }
        let payload = unsafe { nodes.read(next * 2 + 1) }
        next++
        match (tapeKind(head)) {
            case 5 => return JsonString(text(head, payload))
            case 3 => return JsonInt(Int64(payload))
            case 7 =>
                let count = Int64(payload >> 32)
                // HashMap iteration order depends on its growth history, and toString exposes it, so
                // the capacity has to stay the one the general parser starts with.
                let object = JsonObject(INITIAL_JSON_OBJECT_CAPACITY)
                for (_ in 0..count) {
                    let keyHead = unsafe { nodes.read(next * 2) }
                    let keyPayload = unsafe { nodes.read(next * 2 + 1) }
                    next++
                    let key = text(keyHead, keyPayload)
                    object.put(key, build())
                }
                return object
            case 6 =>
                let count = Int64(payload >> 32)
                let array = JsonArray(count)
                for (_ in 0..count) {
                    array.add(build())
                }
                return array
            case 4 => return JsonFloat(Float64.fromBits(payload))
            case 2 => return JsonBool(true)
            case 1 => return JsonBool(false)
            case _ => return JsonNull()
        }
    }

    @OverflowWrapping
    private func text(head: UInt64, payload: UInt64): String {
        let start = tapeOffset(head)
        if ((head & TAPE_ESCAPED) == 0) {
            return unsafe { String.withRawData(bytes[start..start + Int64(payload)]) }
        }
        let decoder = match (parser) {
            case Some(p) => p
            case None =>
                let p = JsonParser(source)
                parser = p
                p
        }
        return decodeTapeString(decoder, start)
    }
}

/**
 * A parsed JSON document stored as one flat array of 16-byte nodes over the source text.
 *
 * No object is allocated per JSON value: strings without escapes are views of the source, and
 * containers are navigated by skipping over the nodes of their children. Only the RFC 8259
 * grammar is accepted. A JsonTape is immutable and can be shared between threads.
 */
public class JsonTape {
    let source: String
    let nodes: Array<UInt64>

    init(source: String, nodes: Array<UInt64>) {
        this.source = source
        this.nodes = nodes
    }

    /**
     * Parses a JSON document.
     *
     * @throws JsonException if the text is not a valid RFC 8259 document.
     */
    public static func parse(text: String): JsonTape {
        let bytes = unsafe { text.rawData() }
        let tape = unsafe { CJ_JSON_TapeCreate(bytes.size) }
        if (!tape.isNull()) {
            try {
                if (scanTape(tape, bytes)) {
                    let nodes = Array<UInt64>(unsafe { CJ_JSON_TapeLength(tape) } * 2, repeat: 0)
                    unsafe {
                        let handle = acquireArrayRawData<UInt64>(nodes)
                        CJ_JSON_TapeCopy(tape, handle.pointer)
                        releaseArrayRawData(handle)
                    }
                    let document = JsonTape(text, nodes)
                    if (document.hasValidEscapes()) {
                        return document
                    }
                }
            } finally {
                unsafe { CJ_JSON_TapeDestroy(tape) }
            }
        }
        // The general parser produces the diagnostic, unless the text is one of its extensions.
        parseString(text)
        throw JsonException("The text is not supported by JsonTape: it is not strict RFC 8259 JSON or is too large.")
    }

    /**
     * The top-level value.
     */
    public func root(): JsonTapeValue {
        JsonTapeValue(this, 0)
    }

    private func hasValidEscapes(): Bool {
        var parser: ?JsonParser = None
        for (i in 0..nodes.size : 2) {
            let head = nodes[i]
            if (tapeKind(head) != TAPE_STRING || (head & TAPE_ESCAPED) == 0) {
                continue
            }
            let decoder = parser ?? JsonParser(source)
            parser = decoder
            try {
                decodeTapeString(decoder, tapeOffset(head))
            } catch (_: Exception) {
                return false
            }
        }
        return true
    }
}

/**
 * One value of a JsonTape.
 */
public struct JsonTapeValue {
    private let tape: JsonTape
    private let index: Int64

    init(tape: JsonTape, index: Int64) {
        this.tape = tape
        this.index = index
    }

    private func head(at: Int64): UInt64 {
        tape.nodes[at * 2]
    }

    private func payload(at: Int64): UInt64 {
        tape.nodes[at * 2 + 1]
    }

    private func after(at: Int64): Int64 {
        if (tapeKind(head(at)) >= TAPE_ARRAY) {
            Int64(payload(at) & TAPE_LOW_HALF)
        } else {
            at + 1
        }
    }

    private func expect(kind: UInt64, name: String): UInt64 {
        if (tapeKind(head(index)) != kind) {
            throw JsonException("Failed to convert JsonTapeValue to ${name}.")
        }
        payload(index)
    }

    private func text(at: Int64): String {
        let h = head(at)
        let start = tapeOffset(h)
        if ((h & TAPE_ESCAPED) == 0) {
            let bytes = unsafe { tape.source.rawData() }
            return unsafe { String.withRawData(bytes[start..start + Int64(payload(at))]) }
        }
        return decodeTapeString(JsonParser(tape.source), start)
    }

    /**
     * The JSON type of this value.
     */
    public func kind(): JsonKind {
        match (tapeKind(head(index))) {
            case 0 => JsNull
            case 1 | 2 => JsBool
            case 3 => JsInt
            case 4 => JsFloat
            case 5 => JsString
            case 6 => JsArray
            case _ => JsObject
        }
    }

    /**
     * @throws JsonException if this value is not true or false.
     */
    public func asBool(): Bool {
        match (tapeKind(head(index))) {
            case 1 => false
            case 2 => true
            case _ => throw JsonException("Failed to convert JsonTapeValue to Bool.")
        }
    }

    /**
     * @throws JsonException if this value is not an integer.
     */
    @OverflowWrapping
    public func asInt(): Int64 {
        Int64(expect(TAPE_INT, "Int64"))
    }

    /**
     * @throws JsonException if this value is not a number.
     */
    @OverflowWrapping
    public func asFloat(): Float64 {
        if (tapeKind(head(index)) == TAPE_INT) {
            return Float64(Int64(payload(index)))
        }
        Float64.fromBits(expect(TAPE_FLOAT, "Float64"))
    }

    /**
     * @throws JsonException if this value is not a string.
     */
    public func asString(): String {
        expect(TAPE_STRING, "String")
        text(index)
    }

    /**
     * The number of array elements, or of object members as written, including repeated names.
     *
     * @throws JsonException if this value is not an array or an object.
     */
    public prop size: Int64 {
        get() {
            if (tapeKind(head(index)) < TAPE_ARRAY) {
                throw JsonException("JsonTapeValue is not an array or an object.")
            }
            Int64(payload(index) >> 32)
        }
    }

    /**
     * Finds an object member. The last one wins when a name is repeated, as in JsonObject.
     *
     * @throws JsonException if this value is not an object.
     */
    public func get(key: String): ?JsonTapeValue {
        let count = Int64(expect(TAPE_OBJECT, "object") >> 32)
        // A shape id guarantees distinct, escape-free names, so the first match is the answer.
        let shaped = (head(index) >> 40) != 0
        var at = index + 1
        var found = -1
        for (_ in 0..count) {
            if (shaped && payload(at) != UInt64(key.size)) {
                at = after(at + 1)
                continue
            }
            if (text(at) == key) {
                found = at + 1
                if (shaped) {
                    break
                }
            }
            at = after(at + 1)
        }
        return if (found < 0) { None } else { JsonTapeValue(tape, found) }
    }

    /**
     * Iterates over the elements of an array in order.
     *
     * @throws JsonException if this value is not an array.
     */
    public func elements(): Iterator<JsonTapeValue> {
        TapeElements(tape, index + 1, Int64(expect(TAPE_ARRAY, "array") >> 32))
    }

    /**
     * Iterates over the members of an object in document order, including repeated names.
     *
     * @throws JsonException if this value is not an object.
     */
    public func members(): Iterator<(String, JsonTapeValue)> {
        TapeMembers(tape, index + 1, Int64(expect(TAPE_OBJECT, "object") >> 32))
    }

    // Internal cursor steps for the iterators.
    func following(): Int64 {
        after(index)
    }

    func rawText(): String {
        text(index)
    }
}

class TapeElements <: Iterator<JsonTapeValue> {
    private let tape: JsonTape
    private var cursor: Int64
    private var left: Int64

    init(tape: JsonTape, cursor: Int64, left: Int64) {
        this.tape = tape
        this.cursor = cursor
        this.left = left
    }

    public func next(): ?JsonTapeValue {
        if (left == 0) {
            return None
        }
        left--
        let value = JsonTapeValue(tape, cursor)
        cursor = value.following()
        return value
    }
}

class TapeMembers <: Iterator<(String, JsonTapeValue)> {
    private let tape: JsonTape
    private var cursor: Int64
    private var left: Int64

    init(tape: JsonTape, cursor: Int64, left: Int64) {
        this.tape = tape
        this.cursor = cursor
        this.left = left
    }

    public func next(): ?(String, JsonTapeValue) {
        if (left == 0) {
            return None
        }
        left--
        let name = JsonTapeValue(tape, cursor).rawText()
        let value = JsonTapeValue(tape, cursor + 1)
        cursor = value.following()
        return (name, value)
    }
}
