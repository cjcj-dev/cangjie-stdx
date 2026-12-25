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
        this.data = HashMap<String, ArrayList<String>>()
        this.count = 0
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
            while (segEnd < n && raw[segEnd] != b'&') {
                if (eqPos < 0 && raw[segEnd] == b'=') {
                    eqPos = segEnd
                }
                segEnd++
            }
            if (segEnd > pos) {
                let key = if (eqPos < 0) {
                    decode(queryComponent[pos..segEnd], isQuery: true)
                } else {
                    decode(queryComponent[pos..eqPos], isQuery: true)
                }
                let value = if (eqPos < 0) {
                    String.empty
                } else {
                    decode(queryComponent[eqPos + 1..segEnd], isQuery: true)
                }
                ensureCanAddItem(1)
                match (data.get(key)) {
                    case Some(values) => values.add(value)
                    case None => data.add(key, ArrayList([value]))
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
        return this.data.isEmpty()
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
        if (this.data.isEmpty()) {
            return ""
        }
        let strEnCode = StringBuilder(count * 16)
        var first = true
        for ((k, v) in this.data) {
            for (vv in v) {
                if (!first) {
                    strEnCode.append(r'&')
                }
                first = false
                encode(k, UNRESERVED, strEnCode, isQuery: true)
                strEnCode.append(r'=')
                encode(vv, UNRESERVED, strEnCode, isQuery: true)
            }
        }
        return strEnCode.toString()
    }
}
