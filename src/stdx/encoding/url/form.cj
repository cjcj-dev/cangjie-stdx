/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/**
 * @file The file declares the Form class.
 */
package stdx.encoding.url

import std.collection.*

const MAX_URL_FORM_ITEMS: Int64 = 4096

// Keep the concrete map field for callers with inlined @Frozen reads.
// This sentinel is read-only. Each form gets its own map on the first write.
private let emptyFormData = HashMap<String, ArrayList<String>>()

/**
 * Form stores the key-value pair of the query part of the URL.
 *
 * @Since 0.18.6
 */
public class Form {
    private var data: HashMap<String, ArrayList<String>>
    private var count: Int64 = 0

    private func ensureCanAddItem(addition: Int64): Unit {
        if (count + addition > MAX_URL_FORM_ITEMS) {
            throw IllegalStateException("Form item count '${count + addition}' exceeds maximum '${MAX_URL_FORM_ITEMS}'.")
        }
    }

    public init() {
        this.data = emptyFormData
    }

    private func ensureData(): Unit {
        if (refEq(data, emptyFormData)) {
            data = HashMap<String, ArrayList<String>>()
        }
    }

    /**
     * Parse the URL-encoded query string and save the key-value pair.
     *
     * @param The query String that Separated by r'&' and r'='.
     *
     * @since 0.18.6
     *
     * @throws UrlSyntaxException if get an invalid URL escape
     */
    public init(queryComponent: String) {
        this()
        let raw = unsafe { queryComponent.rawData() }
        let n = raw.size
        var pos = 0
        while (pos < n) {
            var segEnd = pos
            var eqPos = -1
            var decodeKey = false
            var decodeValue = false
            while (segEnd < n) {
                let b = raw[segEnd]
                if (b == b'&') {
                    break
                }
                if (b == b'=' && eqPos < 0) {
                    eqPos = segEnd
                } else if (b == b'%' || b == b'+' || b >= 128u8) {
                    if (eqPos < 0) {
                        decodeKey = true
                    } else {
                        decodeValue = true
                    }
                }
                segEnd++
            }
            if (segEnd > pos) {
                let keyEnd = if (eqPos < 0) { segEnd } else { eqPos }
                // ASCII separators are always UTF-8 boundaries.
                var key = unsafe { String.withRawData(raw[pos..keyEnd]) }
                if (decodeKey) {
                    key = decode(key, isQuery: true)
                }
                var value = String.empty
                if (eqPos >= 0) {
                    value = unsafe { String.withRawData(raw[eqPos + 1..segEnd]) }
                    if (decodeValue) {
                        value = decode(value, isQuery: true)
                    }
                }
                ensureCanAddItem(1)
                ensureData()
                match (data.get(key)) {
                    case Some(values) => values.add(value)
                    case None =>
                        let values = ArrayList<String>(1)
                        values.add(value)
                        data.add(key, values)
                }
                count++
            }
            pos = segEnd + 1
        }
    }

    /*
     * Call the function init(), used to clone a form.
     *
     * @since 0.18.6
     */
    private init(data: HashMap<String, ArrayList<String>>, count: Int64) {
        this.data = data
        this.count = count
    }

    /**
     * Check whether the size of data is empty. If yes, true is returned. Otherwise, false is returned.
     *
     * @return bool if yes, true is returned. Otherwise, false is returned.
     *
     * @since 0.30.3
     */
    @Frozen
    public func isEmpty(): Bool {
        return count == 0
    }

    /**
     * Obtains the value of the key. If the key corresponds to multiple values, the first value is returned.
     *
     * @param key The form query key.
     *
     * @return Option of the first value.
     *
     * @since 0.18.6
     */
    @Frozen
    public func get(key: String): Option<String> {
        match (data.get(key)) {
            case Some(buffer) => buffer.get(0)
            case None => Option<String>.None
        }
    }

    /**
     * Obtains all values corresponding to the key in the ArrayList format.
     *
     * @param key The form query key.
     *
     * @return return all value the given key.
     *
     * @since 0.24.4
     */
    public func getAll(key: String): ArrayList<String> {
        match (data.get(key)) {
            case Some(buffer) => buffer.clone()
            case None => ArrayList<String>()
        }
    }

    /**
     * Save the key-value pair. If the key already exists, the value will be replaced.
     *
     * @param key The form query key.
     * @param value The form query value.
     *
     *
     * @since 0.18.6
     */
    public func set(key: String, value: String): Unit {
        ensureData()
        match (data.get(key)) {
            case Some(old) =>
                data.add(key, ArrayList([value]))
                count = count - old.size + 1
            case None =>
                ensureCanAddItem(1)
                data.add(key, ArrayList([value]))
                count++
        }
    }

    /**
     * Save the key-value pair. If the key already exists,
     * the values are not replaced, but are stored together in the Arraylist.
     *
     * @param key The form query key.
     * @param value The form query value.
     *
     * @since 0.18.6
     */
    public func add(key: String, value: String): Unit {
        ensureCanAddItem(1)
        ensureData()
        match (data.get(key)) {
            case Some(values) => values.add(value)
            case None => data.add(key, ArrayList([value]))
        }
        count++
    }

    /**
     * Removes key-value pairs based on key.
     *
     * @param key The form query key.
     *
     * @since 0.18.6
     */
    public func remove(key: String): Unit {
        if (count == 0) {
            return
        }
        if (let Some(old) <- data.remove(key)) {
            count -= old.size
        }
    }

    /**
     * Clone Form.
     *
     * @Return The clone Form instance
     * @since 0.18.6
     */
    public func clone(): Form {
        if (count == 0) {
            return Form()
        }
        let cloneData = HashMap<String, ArrayList<String>>(data.size)
        for ((k, buffer) in data) {
            cloneData.add(k, ArrayList(buffer))
        }
        return Form(cloneData, count)
    }
    /**
     * Converting a Form to an Encoded String
     *
     * @Return The encoded String
     * @since 0.18.6
     */
    public func toEncodeString(): String {
        if (count == 0) {
            return ""
        }
        // Each byte takes at most three bytes after percent encoding.
        var capacity = count * 2
        for ((key, values) in data) {
            capacity += key.size * values.size * 3
            for (i in 0..values.size) {
                capacity += values[i].size * 3
            }
        }
        let buf = Array<Byte>(capacity, repeat: 0)
        var pos = 0
        for ((key, values) in data) {
            for (i in 0..values.size) {
                if (pos != 0) {
                    buf[pos] = b'&'
                    pos++
                }
                pos = writeFormPart(buf, pos, key)
                buf[pos] = b'='
                pos = writeFormPart(buf, pos + 1, values[i])
            }
        }
        return unsafe { String.withRawData(buf[..pos]) }
    }
}

private func writeFormPart(buf: Array<Byte>, start: Int64, part: String): Int64 {
    let safe = FORM_SAFE
    let hex = HEX_BYTE_ARR
    let raw = unsafe { part.rawData() }
    var pos = start
    for (b in raw) {
        if (safe[Int64(b)]) {
            buf[pos] = b
        } else if (b == b' ') {
            buf[pos] = b'+'
        } else {
            buf[pos] = b'%'
            buf[pos + 1] = hex[Int64(b >> 4)]
            buf[pos + 2] = hex[Int64(b & 15)]
            pos += 2
        }
        pos++
    }
    return pos
}
