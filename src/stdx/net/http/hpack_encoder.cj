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
 * This is a library for Encoder class.
 */

package stdx.net.http

import std.collection.HashSet
import std.sync.{AtomicBool, AtomicInt64, Mutex}
import stdx.log.*

/**
 * HPACK Encoder
 * A encoder encode HTTP header list to HPACK-encoded data frame.
 */
class Encoder {
    private static const FLUSH_THRESHOLD: Int64 = 4096
    private static const MAX_SENSITIVE_FIELDS: Int64 = 1024
    private static const MAX_SENSITIVE_FIELDS_BYTES: Int64 = 65536

    private let headerTable: HeaderTable
    /**
     * The value of Server.headerTableSize.
     * The value will be used when receiving the SETTINGS_HEADER_TABLE_SIZE from peer.
     * The new maximum table size will be `min(headerTableSizeLimit, SETTINGS_HEADER_TABLE_SIZE)`.
     * The new maximum table size chosen by encoder will be encoded at the beginning of the first HeaderBlock.
     */
    private var headerTableSizeLimit: Int64 = 4096

    /**
     * Sensitive fields will set by user from decoder.
     */
    private let sensitiveFields = HashSet<String>()
    private var sensitiveFieldsBytes: Int64 = 0
    private let hasSensitiveFields = AtomicBool(false)
    // Once the sensitive-field tracking budget is exhausted, enter conservative
    // never-indexing mode so discarded never-indexed headers are never silently
    // promoted to incremental indexing (RFC 7541 §6.2.3).
    private let sensitiveOverflow = AtomicBool(false)

    /**
     * For encoder, this value will set by peer by using the SETTINGS_MAX_HEADER_LIST_SIZE.
     * The initial value of this setting is unlimited.
     */
    private let _maxHeaderListSize = AtomicInt64(-1)
    mut prop maxHeaderListSize: Int64 {
        get() {
            return _maxHeaderListSize.load()
        }
        set(v) {
            _maxHeaderListSize.store(v)
        }
    }

    /**
     * Pending dynamic table size updates from SETTINGS frames, serialized between
     * reader (onSettingsRead) and writer (encodeTo). Tracks both the minimum size
     * reached between blocks and the final target size per RFC 7541 §4.2.
     */
    private let settingsMtx = Mutex()
    private let hasPendingTableSize = AtomicBool(false)
    private var pendingMinTableSize: Int64 = 4096
    private var pendingTargetTableSize: Int64 = 4096

    // Reusable scratch buffer for direct integer/string/Huffman encoding.
    private var buf = Array<Byte>(256, repeat: 0)
    private var bufPos: Int64 = 0

    let name: String
    var _logger: Logger

    /**
     * Constructor
     */
    init(name!: String = "unknown", _logger!: Logger = mutexLogger()) {
        headerTable = HeaderTable("${name}.encoder", _logger, trackIndex: true)
        this._logger = _logger
        this.name = name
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
            headerTable.logger = v
        }
    }

    /**
     * Encode HTTP header list to HPACK-encoded data frame.
     *
     * @param headerList HTTP header list.
     * @param writer FieldsWriter destination.
     *
     * @throws HpackException, if encoded size greater than SettingsMaxHeaderListSize .
     */
    func encodeTo(headerList: Iterable<(String, String)>, writer: FieldsWriter): Unit {
        bufPos = 0
        let trace = logger.enabled(LogLevel.TRACE)
        let hasSensitive = hasSensitiveFields.load()
        let neverIndexAll = sensitiveOverflow.load()
        let maxListSize = _maxHeaderListSize.load()

        // Validate total header list size before applying pending table size
        // updates, inserting entries into the dynamic table, or flushing bytes
        // so an oversized block never desynchronizes the encoder and peer tables.
        if (maxListSize != -1) {
            var totalHeaderListSize: Int64 = 0 // headerSize = name.size + value.size + 32
            for (field in headerList) {
                totalHeaderListSize += fieldSize(field)
                if (totalHeaderListSize > maxListSize) {
                    throw HpackException(
                        "Total header list size '${totalHeaderListSize}' exceeds maximum '${maxListSize}'.")
                }
            }
        }

        // cjlint-ignore -start !G.OTH.03
        /*
         * Dynamic Table Size Update
         * Dynamic table size update MUST occur at the beginning of the first header block following the change to the dynamic table size.
         * https://www.rfc-editor.org/rfc/rfc7541#section-4.2
         * https://www.rfc-editor.org/rfc/rfc7541#section-6.3
         *
         *    0   1   2   3   4   5   6   7
         *  +---+---+---+---+---+---+---+---+
         *  | 0 | 0 | 1 |   Max size (5+)   |
         *  +---+---------------------------+
         */
        // cjlint-ignore -end
        if (hasPendingTableSize.load()) {
            var sizeChanged = false
            var minSize: Int64 = 0
            var targetSize: Int64 = 0
            synchronized(settingsMtx) {
                if (hasPendingTableSize.load()) {
                    sizeChanged = true
                    minSize = pendingMinTableSize
                    targetSize = pendingTargetTableSize
                    hasPendingTableSize.store(false)
                }
            }
            if (sizeChanged) {
                if (minSize < targetSize) {
                    headerTable.headerTableSize = minSize
                    writeInt(minSize, 0x20u8, 5)
                }
                headerTable.headerTableSize = targetSize
                writeInt(targetSize, 0x20u8, 5)
            }
        }

        for (field in headerList) {
            if (neverIndexAll || (hasSensitive && isSensitiveKey(field[0]))) {
                // Literal Header Field Never Indexed (prefix 0001, 4-bit)
                let index = headerTable.indexOf((field[0], ""))
                match (index) {
                    case EntryIndex(idx) =>
                        writeInt(idx, 0x10u8, 4)
                        if (trace) {
                            httpLogTrace(logger,
                                "[${this.name}.Encoder#encode] sensitive header:(${field[0]}: ${field[1]}), EntryIndex(${idx})"
                            )
                        }
                    case NameIndex(idx) =>
                        writeInt(idx, 0x10u8, 4)
                        if (trace) {
                            httpLogTrace(logger,
                                "[${this.name}.Encoder#encode] sensitive header:(${field[0]}: ${field[1]}), NameIndex(${idx})"
                            )
                        }
                    case NoneIndex =>
                        writeByte(0x10u8)
                        writeString(field[0], trace)
                        if (trace) {
                            httpLogTrace(logger,
                                "[${this.name}.Encoder#encode] sensitive header:(${field[0]}: ${field[1]}), NoneIndex")
                        }
                }
                writeString(field[1], trace)
            } else {
                let index = headerTable.indexOf(field)
                match (index) {
                    // Indexed Header Field Representation (prefix 1, 7-bit)
                    case EntryIndex(idx) =>
                        if (idx < 127) {
                            writeByte(0x80u8 | Byte(idx))
                        } else {
                            writeInt(idx, 0x80u8, 7)
                        }
                        if (trace) {
                            httpLogTrace(logger,
                                "[${this.name}.Encoder#encode] header:(${field[0]}: ${field[1]}), EntryIndex(${idx})")
                        }
                    // Literal Header Field with / without Indexing
                    case NameIndex(idx) =>
                        if (fieldSize(field) > headerTable.headerTableSize) {
                            // The entry can never fit into the dynamic table. Emit it
                            // as Literal Header Field without Indexing
                            // (RFC 7541 section 6.2.2) and keep the dynamic table
                            // untouched; inserting it would force the peer decoder to
                            // empty its table (RFC 7541 section 4.4).
                            writeInt(idx, 0x00u8, 4)
                            writeString(field[1], trace)
                            if (trace) {
                                httpLogTrace(logger,
                                    "[${this.name}.Encoder#encode] oversized header:(${field[0]}: ${field[1]}), without indexing, NameIndex(${idx})")
                            }
                        } else {
                            writeInt(idx, 0x40u8, 6)
                            writeString(field[1], trace)

                            headerTable.insert(field) // add entry to table
                            if (trace) {
                                httpLogTrace(logger,
                                    "[${this.name}.Encoder#encode] header:(${field[0]}: ${field[1]}), NameIndex(${idx})")
                            }
                        }
                    case NoneIndex =>
                        if (fieldSize(field) > headerTable.headerTableSize) {
                            // The entry can never fit into the dynamic table. Emit it
                            // as Literal Header Field without Indexing
                            // (RFC 7541 section 6.2.2) and keep the dynamic table
                            // untouched; inserting it would force the peer decoder to
                            // empty its table (RFC 7541 section 4.4).
                            writeByte(0x00u8)
                            writeString(field[0], trace)
                            writeString(field[1], trace)
                            if (trace) {
                                httpLogTrace(logger,
                                    "[${this.name}.Encoder#encode] oversized header:(${field[0]}: ${field[1]}), without indexing, NoneIndex")
                            }
                        } else {
                            writeByte(0x40u8)
                            writeString(field[0], trace)
                            writeString(field[1], trace)

                            headerTable.insert(field) // add entry to table
                            if (trace) {
                                httpLogTrace(logger,
                                    "[${this.name}.Encoder#encode] header:(${field[0]}: ${field[1]}), NoneIndex")
                            }
                        }
                }
            }

            if (bufPos >= FLUSH_THRESHOLD) {
                writer.write(buf[..bufPos])
                bufPos = 0
            }
        }
        if (bufPos > 0) {
            writer.write(buf[..bufPos])
            bufPos = 0
        }
        writer.finish()
    }

    func setHeaderTableSizeLimit(limit: Int64): Unit {
        synchronized(settingsMtx) {
            this.headerTableSizeLimit = limit
            // RFC 9113 §4.3 / §6.5.2: peer's initial header table capacity is 4096
            // until a peer SETTINGS_HEADER_TABLE_SIZE frame advertises otherwise.
            headerTable.headerTableSize = min(limit, 4096)
            if (hasPendingTableSize.load()) {
                if (pendingMinTableSize > limit) {
                    pendingMinTableSize = limit
                }
                if (pendingTargetTableSize > limit) {
                    pendingTargetTableSize = limit
                }
            }
        }
    }

    func receiveSettingsHeaderTableSize(settings: Int64): Unit {
        synchronized(settingsMtx) {
            let newMaxSize = min(settings, this.headerTableSizeLimit)
            if (!hasPendingTableSize.load()) {
                pendingMinTableSize = newMaxSize
                pendingTargetTableSize = newMaxSize
                hasPendingTableSize.store(true)
            } else {
                if (newMaxSize < pendingMinTableSize) {
                    pendingMinTableSize = newMaxSize
                }
                pendingTargetTableSize = newMaxSize
            }
        }
    }

    func setSensitive(headerField: HeaderField) {
        let name = headerField[0]
        synchronized(settingsMtx) {
            if (sensitiveFields.contains(name)) {
                hasSensitiveFields.store(true)
                return
            }
            if (sensitiveFields.size >= MAX_SENSITIVE_FIELDS ||
                sensitiveFieldsBytes + name.size > MAX_SENSITIVE_FIELDS_BYTES) {
                sensitiveOverflow.store(true)
                hasSensitiveFields.store(true)
                return
            }
            if (sensitiveFields.add(name)) {
                sensitiveFieldsBytes += name.size
            }
            hasSensitiveFields.store(true)
        }
    }

    func setInsensitive(headerField: HeaderField) {
        let name = headerField[0]
        synchronized(settingsMtx) {
            if (sensitiveFields.remove(name)) {
                sensitiveFieldsBytes -= name.size
            }
            hasSensitiveFields.store(sensitiveOverflow.load() || !sensitiveFields.isEmpty())
        }
    }

    func isSensitiveOverflow(): Bool {
        return sensitiveOverflow.load()
    }

    func isSensitiveKey(key: String): Bool {
        if (!hasSensitiveFields.load()) {
            return false
        }
        synchronized(settingsMtx) {
            return sensitiveFields.contains(key.toAsciiLower())
        }
    }

    private func ensureCap(needed: Int64): Unit {
        let required = bufPos + needed
        if (required <= buf.size) {
            return
        }
        var newCap = buf.size << 1
        while (newCap < required) {
            newCap <<= 1
        }
        let next = Array<Byte>(newCap, repeat: 0)
        buf.copyTo(next, 0, 0, bufPos)
        buf = next
    }

    private func writeByte(b: Byte): Unit {
        ensureCap(1)
        buf[bufPos] = b
        bufPos += 1
    }

    // RFC 7541 §5.1 integer encoding with direct prefix byte and bit width.
    private func writeInt(value: Int64, prefixBits: Byte, prefixN: Int64): Unit {
        let maskN = (1 << prefixN) - 1
        if (value < maskN) {
            ensureCap(1)
            buf[bufPos] = prefixBits | UInt8(value)
            bufPos += 1
            return
        }
        ensureCap(11)
        buf[bufPos] = prefixBits | UInt8(maskN)
        bufPos += 1
        var v = value - maskN
        while (v >= 128) {
            buf[bufPos] = 0x80u8 | UInt8(v & 0x7F)
            bufPos += 1
            v >>= 7
        }
        buf[bufPos] = UInt8(v)
        bufPos += 1
    }

    // RFC 7541 §5.2 string encoding directly into the reusable scratch buffer.
    private func writeString(string: String, trace: Bool): Unit {
        let rawBytes = unsafe { string.rawData() }
        let rawLen = rawBytes.size
        let codes = QuickHuffman.CODES
        var totalBits: Int64 = 0
        for (i in 0..rawLen) {
            totalBits += Int64(codes[Int64(rawBytes[i])] & 0xFFFF_FFFFu64)
        }
        let huffLen = (totalBits + 7) >> 3
        let isHuff = rawLen >= huffLen // Should use >=, see rfc7541: `C.6.2.  Second Response`

        if (trace) {
            httpLogTrace(logger, "[${this.name}#encodeString] `${string}` -->")
        }

        if (isHuff) {
            writeInt(huffLen, 0x80u8, 7)
            ensureCap(huffLen)
            var acc: UInt64 = 0
            var accBits: Int64 = 0
            for (i in 0..rawLen) {
                let entry = codes[Int64(rawBytes[i])]
                let bitsLen = Int64(entry & 0xFFFF_FFFFu64)
                let codeLsb = entry >> UInt64(64 - bitsLen)
                acc = (acc << UInt64(bitsLen)) | codeLsb
                accBits += bitsLen
                while (accBits >= 8) {
                    accBits -= 8
                    buf[bufPos] = UInt8((acc >> UInt64(accBits)) & 0xFFu64)
                    bufPos += 1
                }
            }
            if (accBits > 0) {
                let pad = 8 - accBits
                buf[bufPos] = UInt8(((acc << UInt64(pad)) | ((1u64 << UInt64(pad)) - 1u64)) & 0xFFu64)
                bufPos += 1
            }
            if (trace) {
                httpLogTrace(logger, "\t+---+---------------------------+")
                httpLogTrace(logger, "\t| H | Value Length: ${huffLen} |")
                httpLogTrace(logger, "\t+---+---------------------------+")
            }
        } else {
            writeInt(rawLen, 0x00u8, 7)
            ensureCap(rawLen)
            rawBytes.copyTo(buf, 0, bufPos, rawLen)
            bufPos += rawLen
            if (trace) {
                httpLogTrace(logger, "\t+---+---------------------------+")
                httpLogTrace(logger, "\t| 0 | Value Length: ${rawLen} |")
                httpLogTrace(logger, "\t+---+---------------------------+")
                httpLogTrace(logger, "\t| ${rawBytes} |")
                httpLogTrace(logger, "\t+-------------------------------+")
            }
        }
    }
}
