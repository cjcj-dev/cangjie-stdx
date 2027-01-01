/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/**
 * @file
 *
 * This is a library for HeaderTable class.
 */

package stdx.net.http

import stdx.log.*
import std.collection.*

private struct StaticNameBucket {
    StaticNameBucket(
        let firstIndex: Int64,
        let firstValue: String,
        let extra: ?Array<(String, Int64)>
    ) {}
}

// cjlint-ignore -start !G.OTH.03
/**
 * HPACK HeaderTable
 * HeaderTable is used to support both `Static Table` and `Dynamic Table` operations of HPACK.
 *
 * Static Table: https://www.rfc-editor.org/rfc/rfc7541#appendix-A
 * Dynamic Table: https://www.rfc-editor.org/rfc/rfc7541#section-2.3.2
 * Index Address Space: https://www.rfc-editor.org/rfc/rfc7541#section-2.3.3
 */
// cjlint-ignore -end
class HeaderTable {
    private static let STATIC_TABLE = [
        ("", ""),
        (":authority", ""),                     //  1
        (":method", "GET"),                     //  2
        (":method", "POST"),                    //  3
        (":path", "/"),                         //  4
        (":path", "/index.html"),               //  5
        (":scheme", "http"),                    //  6
        (":scheme", "https"),                   //  7
        (":status", "200"),                     //  8
        (":status", "204"),                     //  9
        (":status", "206"),                     // 10
        (":status", "304"),                     // 11
        (":status", "400"),                     // 12
        (":status", "404"),                     // 13
        (":status", "500"),                     // 14
        ("accept-charset", ""),                 // 15
        ("accept-encoding", "gzip, deflate"),   // 16
        ("accept-language", ""),                // 17
        ("accept-ranges", ""),                  // 18
        ("accept", ""),                         // 19
        ("access-control-allow-origin", ""),    // 20
        ("age", ""),                            // 21
        ("allow", ""),                          // 22
        ("authorization", ""),                  // 23
        ("cache-control", ""),                  // 24
        ("content-disposition", ""),            // 25
        ("content-encoding", ""),               // 26
        ("content-language", ""),               // 27
        ("content-length", ""),                 // 28
        ("content-location", ""),               // 29
        ("content-range", ""),                  // 30
        ("content-type", ""),                   // 31
        ("cookie", ""),                         // 32
        ("date", ""),                           // 33
        ("etag", ""),                           // 34
        ("expect", ""),                         // 35
        ("expires", ""),                        // 36
        ("from", ""),                           // 37
        ("host", ""),                           // 38
        ("if-match", ""),                       // 39
        ("if-modified-since", ""),              // 40
        ("if-none-match", ""),                  // 41
        ("if-range", ""),                       // 42
        ("if-unmodified-since", ""),            // 43
        ("last-modified", ""),                  // 44
        ("link", ""),                           // 45
        ("location", ""),                       // 46
        ("max-forwards", ""),                   // 47
        ("proxy-authenticate", ""),             // 48
        ("proxy-authorization", ""),            // 49
        ("range", ""),                          // 50
        ("referer", ""),                        // 51
        ("refresh", ""),                        // 52
        ("retry-after", ""),                    // 53
        ("server", ""),                         // 54
        ("set-cookie", ""),                     // 55
        ("strict-transport-security", ""),      // 56
        ("transfer-encoding", ""),              // 57
        ("user-agent", ""),                     // 58
        ("vary", ""),                           // 59
        ("via", ""),                            // 60
        ("www-authenticate", "")                // 61
    ]

    private static let STATIC_NAME_MAP: HashMap<String, StaticNameBucket> = buildStaticMap()

    // Flat power-of-2 ring buffer indexed by absolute insertion order.
    private var ring = Array<HeaderField>(16, repeat: ("", ""))
    private var ringMask: Int64 = 15
    private var insertedCnt: Int64 = 0

    // Encoder-only intrusive index: name -> latest order, plus parallel prev-order links.
    private let trackIndex: Bool
    private var prevSameName: Array<Int64>
    private let dynamicNameHead: HashMap<String, Int64>

    // cjlint-ignore -start !G.OTH.03
    /**
     * This limit is the last value of the SETTINGS_HEADER_TABLE_SIZE parameter received from the decoder and acknowledged by the encoder.
     * Reducing the maximum size of the dynamic table can cause entries to be evicted.
     * https://www.rfc-editor.org/rfc/rfc7541.html#section-6.3
     */
    // cjlint-ignore -end
    var maxSize: Int64 = 4096

    var size: Int64 = 0
    var evictedSize: Int64 = 0
    var evictedCnt: Int64 = 0

    private static func buildStaticMap(): HashMap<String, StaticNameBucket> {
        let grouped = HashMap<String, ArrayList<(String, Int64)>>(64)
        for (i in 1..STATIC_TABLE.size) {
            let key = STATIC_TABLE[i][0]
            let val = STATIC_TABLE[i][1]
            match (grouped.get(key)) {
                case Some(list) => list.add((val, i))
                case None =>
                    let list = ArrayList<(String, Int64)>(2)
                    list.add((val, i))
                    grouped.add(key, list)
            }
        }
        let map = HashMap<String, StaticNameBucket>(128)
        for ((key, list) in grouped) {
            let first = list[0]
            if (list.size == 1) {
                map.add(key, StaticNameBucket(first[1], first[0], None))
            } else {
                let extra = Array<(String, Int64)>(list.size - 1, {idx => list[idx + 1]})
                map.add(key, StaticNameBucket(first[1], first[0], Some(extra)))
            }
        }
        return map
    }

    let name: String
    var _logger: Logger

    /**
     * Constructor
     */
    init(name: String, _logger: Logger, trackIndex!: Bool = true) {
        this.name = name
        this._logger = _logger
        this.trackIndex = trackIndex
        if (trackIndex) {
            this.prevSameName = Array<Int64>(16, repeat: -1)
            this.dynamicNameHead = HashMap<String, Int64>(32)
        } else {
            this.prevSameName = Array<Int64>()
            this.dynamicNameHead = HashMap<String, Int64>(0)
        }
    }

    /**
     * Logger
     */
    mut prop logger: Logger {
        get() {
            return _logger
        }
        set(v) {
            _logger = v
        }
    }

    /**
     * Get HTTP header field from `Static Table` or `Dynamic Table`
     *
     * @param index the index value.
     * @return HeaderField header field associated with `index`.
     *
     * @throw HpackException header field not exists.
     */
    func get(index: Int64): HeaderField {
        if (index > 0 && index < STATIC_TABLE.size) {
            return STATIC_TABLE[index]
        }
        let dynamicCount = insertedCnt - evictedCnt
        let dynamicIndex = index - STATIC_TABLE.size
        if (0 <= dynamicIndex && dynamicIndex < dynamicCount) {
            let order = insertedCnt - 1 - dynamicIndex
            return ring[order & ringMask]
        }
        throw HpackException(
            "Invalid index '${index}': static table size is '${STATIC_TABLE.size}', dynamic table size is '${dynamicCount}'."
        )
    }

    // cjlint-ignore -start !G.OTH.03
    /**
     * Insert HTTP header field to `Dynamic Table`
     *
     * The index of latest field is always 62.
     *
     * Insert operation may cause entry eviction.
     * https://www.rfc-editor.org/rfc/rfc7541#section-4.4
     *
     * @param field new entry to be insert.
     */
    // cjlint-ignore -end
    func insert(field: HeaderField): Unit {
        let incrSize = fieldSize(field)
        // cjlint-ignore -start !G.OTH.03
        // RFC 7541 §4.4: an attempt to add an entry larger than the maximum table size
        // causes the table to be emptied of all existing entries and results in an empty table.
        // cjlint-ignore -end
        if (incrSize > maxSize) {
            reduceSizeTo(0)
            return
        }
        reduceSizeTo(maxSize - incrSize) // make sure `size + incrSize <= maxSize`

        let dynamicCount = insertedCnt - evictedCnt
        if (dynamicCount == ring.size) {
            growRing()
        }

        let order = insertedCnt
        let slot = order & ringMask
        ring[slot] = field
        if (trackIndex) {
            let prev = dynamicNameHead.get(field[0]) ?? -1
            prevSameName[slot] = prev
            dynamicNameHead.add(field[0], order)
        }
        insertedCnt = order + 1
        size += incrSize

        if (logger.enabled(LogLevel.TRACE)) {
            let loggedIndex = if (trackIndex) { indexOf(field) } else { EntryIndex(STATIC_TABLE.size) }
            httpLogTrace(logger,
                "[${name}.HeaderTable#insert] index: ${loggedIndex}, dynamic table size:${insertedCnt - evictedCnt}, evicted count:${evictedCnt}, header:(${field[0]}: ${field[1]})"
            )
        }
    }

    /**
     * Get the index of the HTTP field from `Static Table` or `Dynamic Table`
     *
     * @param field HTTP field.
     * @return Index enum: EntryIndex(v) | NameIndex(v) | NoneIndex
     */
    func indexOf(field: HeaderField): Index {
        let fieldName = field[0]
        let val = field[1]

        // Exact static matches always precede dynamic entries. Leave name-only
        // and nonstandard values to the normal table search.
        if (!fieldName.isEmpty() && fieldName[0] == b':') {
            match (fieldName) {
                case ":method" =>
                    if (val == "GET") { return EntryIndex(2) }
                    if (val == "POST") { return EntryIndex(3) }
                case ":path" where val == "/" => return EntryIndex(4)
                case ":scheme" =>
                    if (val == "https") { return EntryIndex(7) }
                    if (val == "http") { return EntryIndex(6) }
                case ":status" where val == "200" => return EntryIndex(8)
                case _ => ()
            }
        }

        var staticNameIdx: Int64 = 0
        if (let Some(bucket) <- STATIC_NAME_MAP.get(fieldName)) {
            if (bucket.firstValue == val) {
                return EntryIndex(bucket.firstIndex)
            }
            if (let Some(extra) <- bucket.extra) {
                for (i in 0..extra.size) {
                    if (extra[i][0] == val) {
                        return EntryIndex(extra[i][1])
                    }
                }
            }
            staticNameIdx = bucket.firstIndex
        }

        if (trackIndex) {
            if (let Some(headOrder) <- dynamicNameHead.get(fieldName)) {
                var cur = headOrder
                while (cur >= evictedCnt) {
                    let slot = cur & ringMask
                    if (ring[slot][1] == val) {
                        return EntryIndex(STATIC_TABLE.size + (insertedCnt - 1 - cur))
                    }
                    cur = prevSameName[slot]
                }
                if (staticNameIdx != 0) {
                    return NameIndex(staticNameIdx)
                }
                if (headOrder >= evictedCnt) {
                    return NameIndex(STATIC_TABLE.size + (insertedCnt - 1 - headOrder))
                }
                return NoneIndex
            }
        }

        if (staticNameIdx != 0) {
            return NameIndex(staticNameIdx)
        }
        return NoneIndex
    }

    /**
     * The value will set by user for encoder, and set by peer for decoder, using the SETTINGS_HEADER_TABLE_SIZE.
     * The initial value is 4,096 octets.
     */
    mut prop headerTableSize: Int64 {
        get() {
            return maxSize
        }
        set(newMaxSize) {
            if (newMaxSize < maxSize) {
                reduceSizeTo(newMaxSize)
            }
            maxSize = newMaxSize
        }
    }

    prop totalEvictedSize: Int64 {
        get() {
            return evictedSize
        }
    }

    private func growRing(): Unit {
        let oldMask = ringMask
        let newCap = ring.size << 1
        let newMask = newCap - 1
        let newRing = Array<HeaderField>(newCap, repeat: ("", ""))
        if (trackIndex) {
            let newPrev = Array<Int64>(newCap, repeat: -1)
            for (ord in evictedCnt..insertedCnt) {
                let oldSlot = ord & oldMask
                let newSlot = ord & newMask
                newRing[newSlot] = ring[oldSlot]
                newPrev[newSlot] = prevSameName[oldSlot]
            }
            prevSameName = newPrev
        } else {
            for (ord in evictedCnt..insertedCnt) {
                newRing[ord & newMask] = ring[ord & oldMask]
            }
        }
        ring = newRing
        ringMask = newMask
    }

    // cjlint-ignore -start !G.OTH.03
    /**
     * Table size change or insert may cause entry eviction.
     * Reduce until size <= limit.
     *
     * https://www.rfc-editor.org/rfc/rfc7541#section-4.3
     * https://www.rfc-editor.org/rfc/rfc7541#section-4.4
     */
    // cjlint-ignore -end
    private func reduceSizeTo(limit: Int64) {
        let trace = logger.enabled(LogLevel.TRACE)
        while (size > limit && evictedCnt < insertedCnt) {
            let evictedOrder = evictedCnt
            let slot = evictedOrder & ringMask
            let evictedField = ring[slot]
            ring[slot] = ("", "")
            if (trackIndex) {
                prevSameName[slot] = -1
                if (let Some(headOrder) <- dynamicNameHead.get(evictedField[0]) && headOrder == evictedOrder) {
                    dynamicNameHead.remove(evictedField[0])
                }
            }

            let decSize = fieldSize(evictedField)
            size -= decSize
            evictedSize += decSize
            evictedCnt = evictedOrder + 1

            if (trace) {
                httpLogTrace(logger,
                    "[${name}.HeaderTable#reduceSizeTo] new limit: ${limit}, dynamicTableSize:${insertedCnt - evictedCnt}, evicted header:(${evictedField[0]}: ${evictedField[1]})"
                )
            }
        }
    }
}
