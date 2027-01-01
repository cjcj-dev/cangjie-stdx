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
 * This is a library for Decoder class.
 */

package stdx.net.http

import stdx.log.*

// cjlint-ignore -start !G.OTH.03
/**
 * HPACK Decoder
 * A decoder decode HPACK-encoded data frame to HTTP header list.
 *
 * https://www.rfc-editor.org/rfc/rfc7541#section-3
 */
// cjlint-ignore -end
class Decoder {
    private let headerTable: HeaderTable
    /**
     * The active limit used to validate 'Dynamic Table Size Update'.
     * Starts at 4096 (RFC 7541 §4.2) until a local SETTINGS_HEADER_TABLE_SIZE
     * is acknowledged by the peer.
     */
    private var headerTableSizeLimit: Int64 = 4096
    private var pendingHeaderTableSizeLimit: ?Int64 = None
    private var needDynamicTableSizeUpdate: Bool = false

    /**
     * For decoder, this value will set by user by using the SETTINGS_MAX_HEADER_LIST_SIZE.
     * The initial value of this setting is unlimited.
     */
    var maxHeaderListSize = -1

    // Reusable buffer for Huffman-decoded header strings.
    private var huffBuf = Array<Byte>(256, repeat: 0)

    /**
     * Constructor
     */
    Decoder(let encoder: Encoder, let name!: String = "unknown", var _logger!: Logger = mutexLogger()) {
        headerTable = HeaderTable("${name}.decoder", _logger, trackIndex: false)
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

    // cjlint-ignore -start !G.OTH.03
    /**
     * Decode HPACK-encoded data frame to HTTP header list.
     *
     * https://www.rfc-editor.org/rfc/rfc7541#section-3.2
     *
     * @param headerBlock HPACK-encoded data frame.
     * @return FieldsList HTTP header list.
     *
     * @throws HpackException, if index not exists.
     */
    // cjlint-ignore -end
    func decode(headerBlock: Array<UInt8>): FieldsList {
        let headerList = FieldsList()
        var totalHeaderListSize: Int64 = 0 // headerSize = name.size + value.size + 32
        var isFirstByte = true
        let trace = logger.enabled(LogLevel.TRACE)
        var pos: Int64 = 0
        let end = headerBlock.size

        while (pos < end) {
            let b = headerBlock[pos]
            pos += 1
            if ((b & 0xE0) == 0x20) {
                // Dynamic Table Size Update (RFC 7541 §6.3)
                if (!isFirstByte) {
                    throw HpackException(
                        "Dynamic table size update must occur at the beginning of the first header block.")
                }
                let (size, nextPos) = decodeIntAt(b, 5, headerBlock, pos, end)
                pos = nextPos
                updateDynamicTableSize(size)
                if (trace) {
                    httpLogTrace(logger, "[${this.name}.Decoder#decode] Max size: ${size}")
                }
                continue
            }
            if (needDynamicTableSizeUpdate) {
                throw HpackException(
                    "Expected dynamic table size update after SETTINGS_HEADER_TABLE_SIZE reduction.")
            }
            let field: HeaderField = match {
                // Indexed Header Field Representation (RFC 7541 §6.1)
                case (b & 0x80) == 0x80 =>
                    var index = Int64(b & 0x7f)
                    if (index == 127) {
                        (index, pos) = decodeIntAt(b, 7, headerBlock, pos, end)
                    }
                    let field = headerTable.get(index) // Will throw exception while index not exists
                    if (trace) {
                        httpLogTrace(logger,
                            "[${this.name}.Decoder#decode] index7: ${index}, header:(${field[0]}, ${field[1]})")
                    }
                    field

                // Literal Header Field with Incremental Indexing (RFC 7541 §6.2.1)
                case (b & 0x40) == 0x40 =>
                    let (field, nextPos) = parseLiteralAt(b, 6, headerBlock, pos, end, trace)
                    pos = nextPos
                    headerTable.insert(field)
                    field

                // Literal Header Field Never Indexed (RFC 7541 §6.2.3)
                case (b & 0x10) == 0x10 =>
                    let (field, nextPos) = parseLiteralAt(b, 4, headerBlock, pos, end, trace)
                    pos = nextPos
                    // Intermediaries MUST use the same representation for encoding this header field.
                    encoder.setSensitive(field)
                    field

                // Literal Header Field without Indexing (RFC 7541 §6.2.2)
                case _ =>
                    let (field, nextPos) = parseLiteralAt(b, 4, headerBlock, pos, end, trace)
                    pos = nextPos
                    field
            }
            isFirstByte = false // used by check 0x20

            // check total header list size
            if (maxHeaderListSize != -1) {
                totalHeaderListSize += fieldSize(field)
                if (totalHeaderListSize > maxHeaderListSize) {
                    throw HpackException(
                        "Total header list size '${totalHeaderListSize}' exceeds maximum '${maxHeaderListSize}'.")
                }
            }
            // append to header list
            headerList.add(field)
        }

        return headerList
    }

    private func parseLiteralAt(
        b: Byte,
        n: Int64,
        block: Array<UInt8>,
        startPos: Int64,
        end: Int64,
        trace: Bool
    ): (HeaderField, Int64) {
        let (index, posAfterIdx) = decodeIntAt(b, n, block, startPos, end)
        var pos = posAfterIdx
        let name: String
        if (index == 0) {
            if (pos >= end) {
                throw HpackException("Failed to decode header block: unexpected end of data.")
            }
            let nb = block[pos]
            pos += 1
            let (decodedName, nextPos) = decodeStringAt(nb, block, pos, end)
            name = decodedName
            pos = nextPos
        } else {
            let field = headerTable.get(index) // Will throw exception while index not exists
            name = field[0]
        }

        if (pos >= end) {
            throw HpackException("Failed to decode header block: unexpected end of data.")
        }
        let vb = block[pos]
        pos += 1
        let (value, nextPos) = decodeStringAt(vb, block, pos, end)
        pos = nextPos

        if (trace) {
            httpLogTrace(logger, "[${this.name}.Decoder#parseLiteral] index${n}: ${index}, header:(${name}, ${value})")
        }
        return ((name, value), pos)
    }

    func setHeaderTableSizeLimit(limit: Int64): Unit {
        this.headerTableSizeLimit = limit
        if (limit < headerTable.headerTableSize) {
            headerTable.headerTableSize = limit
        }
    }

    func setPendingHeaderTableSizeLimit(limit: Int64): Unit {
        pendingHeaderTableSizeLimit = Some(limit)
    }

    func ackHeaderTableSizeLimit(): Unit {
        if (let Some(limit) <- pendingHeaderTableSizeLimit) {
            pendingHeaderTableSizeLimit = None
            this.headerTableSizeLimit = limit
            if (limit < headerTable.headerTableSize) {
                needDynamicTableSizeUpdate = true
            }
        }
    }

    func updateDynamicTableSize(newMaxSize: Int64): Unit {
        if (newMaxSize > this.headerTableSizeLimit) {
            throw HpackException(
                "Dynamic table size '${newMaxSize}' exceeds limit '${headerTableSizeLimit}'.")
        }
        headerTable.headerTableSize = newMaxSize
        needDynamicTableSizeUpdate = false
    }

    private func decodeStringAt(b: Byte, block: Array<UInt8>, startPos: Int64, end: Int64): (String, Int64) {
        let (len, pos) = decodeIntAt(b, 7, block, startPos, end)
        let remaining = end - pos
        if (len > remaining) {
            throw HpackException(
                "Header string length '${len}' exceeds remaining header block size '${remaining}'.")
        }
        let nextPos = pos + len
        if ((b & 0x80u8) == 0x80u8) {
            let outLen = decodeHuffmanRange(block, pos, nextPos, maxHeaderListSize)
            // RFC 7541 §5.2: string literals are opaque octets; HTTP field values
            // may contain obs-text (0x80-0xFF) that is not valid UTF-8.
            return (unsafe { String.fromUtf8Unchecked(huffBuf[..outLen]) }, nextPos)
        }
        if (maxHeaderListSize != -1 && len > maxHeaderListSize) {
            throw HpackException(
                "Header string length '${len}' exceeds maximum header list size '${maxHeaderListSize}'.")
        }
        return (unsafe { String.fromUtf8Unchecked(block[pos..nextPos]) }, nextPos)
    }

    private func decodeHuffmanRange(block: Array<UInt8>, startPos: Int64, endPos: Int64, maxDecodedLen: Int64): Int64 {
        let len = endPos - startPos
        // Shortest HPACK Huffman code is 5 bits, so max decoded size is floor(len * 8 / 5).
        let rawMaxOut = ((len << 3) / 5) + 1
        let maxOut = if (maxDecodedLen >= 0 && rawMaxOut > maxDecodedLen) { maxDecodedLen } else { rawMaxOut }
        if (huffBuf.size < maxOut) {
            var newCap = huffBuf.size << 1
            while (newCap < maxOut) {
                newCap <<= 1
            }
            huffBuf = Array<Byte>(newCap, repeat: 0)
        }
        let out = huffBuf
        var outLen: Int64 = 0
        var buffer: UInt64 = 0
        var bufferLen: Int64 = 0

        for (i in startPos..endPos) {
            while (bufferLen + 8 > 64) {
                let (rawByte, bitsLen) = QuickHuffman.decode(buffer)
                if (maxDecodedLen >= 0 && outLen >= maxDecodedLen) {
                    throw HpackException(
                        "Header string length exceeds maximum header list size '${maxDecodedLen}'.")
                }
                out[outLen] = rawByte
                outLen += 1
                buffer <<= UInt64(bitsLen)
                bufferLen -= bitsLen
            }
            buffer |= (UInt64(block[i]) << UInt64(56 - bufferLen))
            bufferLen += 8
        }

        while (bufferLen > 0) {
            if (buffer == 0 && (bufferLen % 5) != 0) {
                throw HpackException("Unexpected padding value 0.")
            }
            if (isHuffmanPadding(buffer, bufferLen)) {
                if (bufferLen > 7) {
                    throw HpackException("Invalid padding size '${bufferLen}'.")
                }
                break
            }
            let (rawByte, bitsLen) = QuickHuffman.decode(buffer)
            if (bitsLen > bufferLen) {
                throw HpackException("Huffman padding error: '${bufferLen}' bits left, code needs '${bitsLen}' bits.")
            }
            if (maxDecodedLen >= 0 && outLen >= maxDecodedLen) {
                throw HpackException(
                    "Header string length exceeds maximum header list size '${maxDecodedLen}'.")
            }
            out[outLen] = rawByte
            outLen += 1
            buffer <<= UInt64(bitsLen)
            bufferLen -= bitsLen
        }
        return outLen
    }
}

private func isHuffmanPadding(buffer: UInt64, bitsLen: Int64): Bool {
    if (bitsLen == 64) {
        return buffer == 0xff_ff_ff_ff_ff_ff_ff_ffu64
    }
    return (buffer | (0xff_ff_ff_ff_ff_ff_ff_ffu64 >> UInt64(bitsLen))) == 0xff_ff_ff_ff_ff_ff_ff_ffu64
}

private func decodeIntAt(b: Byte, n: Int64, block: Array<UInt8>, startPos: Int64, end: Int64): (Int64, Int64) {
    let maskN = (1 << n) - 1
    var value = Int64(b) & maskN
    if (value < maskN) {
        return (value, startPos)
    }
    var pos = startPos
    var shift: Int64 = 0
    while (true) {
        if (pos >= end) {
            throw HpackException("Failed to decode header block: unexpected end of data.")
        }
        let t = Int64(block[pos])
        pos += 1
        let part = t & 0x7F
        if (shift >= 63 || part > ((Int64.Max - value) >> shift)) {
            throw HpackException("Failed to decode integer: value exceeds maximum representable size.")
        }
        value += part << shift
        if ((t & 0x80) == 0) {
            break
        }
        shift += 7
    }
    return (value, pos)
}
