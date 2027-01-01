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
 * This file defines some hex to string help methods.
 *
 */

package stdx.encoding.hex

let HEX_ENCODE_CHARS_LOW = "0123456789abcdef".toArray()
const HEX_WHITESPACE: UInt8 = 0xFEu8
const HEX_INVALID: UInt8 = 0xFFu8

func buildHexDecodeTable(): Array<UInt8> {
    let table = Array<UInt8>(256, repeat: HEX_INVALID)
    for (b in Int64(b'0')..=Int64(b'9')) {
        table[b] = UInt8(b - Int64(b'0'))
    }
    for (b in Int64(b'a')..=Int64(b'f')) {
        table[b] = UInt8(b - Int64(b'a') + 10)
    }
    for (b in Int64(b'A')..=Int64(b'F')) {
        table[b] = UInt8(b - Int64(b'A') + 10)
    }
    table[Int64(b' ')] = HEX_WHITESPACE
    table[Int64(b'\t')] = HEX_WHITESPACE
    table[Int64(b'\r')] = HEX_WHITESPACE
    table[Int64(b'\n')] = HEX_WHITESPACE
    return table
}

let HEX_DECODE_TABLE = buildHexDecodeTable()

private let hexPairs = Array<Byte>(512, {i =>
    HEX_ENCODE_CHARS_LOW[if ((i & 1) == 0) { i >> 5 } else { (i >> 1) & 15 }]
})

// The table and the output start at array bases. Copying whole pairs in
// native order works on either endian; the input slice need not be aligned.
@OverflowWrapping
private func encodePairs(data: Array<Byte>, out: Array<Byte>): Unit {
    unsafe {
        let input = acquireArrayRawData(data)
        let pairs = acquireArrayRawData(hexPairs)
        let output = acquireArrayRawData(out)
        let src = input.pointer
        let lut = CPointer<UInt16>(pairs.pointer)
        let dst = CPointer<UInt16>(output.pointer)
        for (i in 0..data.size) {
            dst.write(i, lut.read(Int64(src.read(i))))
        }
        releaseArrayRawData(output)
        releaseArrayRawData(pairs)
        releaseArrayRawData(input)
    }
}

// Decode only complete groups. The first exceptional group is left intact
// for the whitespace-aware parser, including an unmatched high nibble.
@OverflowWrapping
private func decodeGroups(data: Array<Byte>, out: Array<Byte>): Int64 {
    var i = 0
    unsafe {
        let input = acquireArrayRawData(data)
        let table = acquireArrayRawData(HEX_DECODE_TABLE)
        let output = acquireArrayRawData(out)
        let src = input.pointer
        let lut = table.pointer
        let dst = output.pointer
        while (i <= data.size - 4) {
            let a = lut.read(Int64(src.read(i)))
            let b = lut.read(Int64(src.read(i + 1)))
            let c = lut.read(Int64(src.read(i + 2)))
            let d = lut.read(Int64(src.read(i + 3)))
            if ((a | b | c | d) >= 16u8) { break }
            dst.write(i >> 1, (a << 4) | b)
            dst.write((i >> 1) + 1, (c << 4) | d)
            i += 4
        }
        releaseArrayRawData(output)
        releaseArrayRawData(table)
        releaseArrayRawData(input)
    }
    return i
}

/*
 * Decode hexadecimal UTF-8 bytes directly into a single output buffer without an intermediate
 * stripped copy, tolerating ASCII whitespace (' ', '\t', '\r', '\n') anywhere in the input.
 */
func decodeHexBytes(data: Array<UInt8>): Option<Array<UInt8>> {
    let decodeTable = HEX_DECODE_TABLE
    let n = data.size
    if (n == 0) {
        return Option<Array<UInt8>>.Some(Array<UInt8>())
    }
    if (n < 2) {
        return Option<Array<UInt8>>.None
    }
    let out = Array<UInt8>(n >> 1, repeat: 0)
    var i = if (n >= 64) { decodeGroups(data, out) } else { 0 }
    var outIdx = i >> 1
    while (i + 1 < n) {
        let d0 = decodeTable[Int64(data[i])]
        let d1 = decodeTable[Int64(data[i + 1])]
        if (((d0 | d1) & 0xF0u8) != 0) {
            break
        }
        out[outIdx] = (d0 << 4) | d1
        outIdx++
        i += 2
    }
    if (i == n) {
        return Option<Array<UInt8>>.Some(out)
    }

    var haveHigh = false
    var high: UInt8 = 0
    while (i < n) {
        let d = decodeTable[Int64(data[i])]
        i++
        if (d < 16u8) {
            if (!haveHigh) {
                high = d
                haveHigh = true
            } else {
                out[outIdx] = (high << 4) | d
                outIdx++
                haveHigh = false
            }
        } else if (d != HEX_WHITESPACE) {
            return Option<Array<UInt8>>.None
        }
    }
    if (haveHigh || outIdx == 0) {
        return Option<Array<UInt8>>.None
    }
    if (outIdx == out.size) {
        return Option<Array<UInt8>>.Some(out)
    }
    return Option<Array<UInt8>>.Some(out[0..outIdx])
}

/*
 * Converts the UInt8 collection to a character string (HexToString encodinkg).
 * ASCII: A (65)
 * Binary code: 0100 _ 0001
 * Regroup: 0000 _ 0100 0000 _ 0001
 * Hexadecimal: 4 1
 * Hex code: 41
 *
 * @param data of Array<UInt8>.
 * @return Parameters of String.
 *
 * @since 0.17.4
 */
func encode(data: Array<UInt8>): String {
    let digits = HEX_ENCODE_CHARS_LOW
    let chrLen: Int64 = data.size
    if (chrLen <= 0) {
        return ""
    }
    let chs: Array<UInt8> = Array<UInt8>(chrLen * 2, repeat: 0)
    if (chrLen >= 32) {
        encodePairs(data, chs)
        return unsafe { String.withRawData(chs) }
    }
    var index: Int64 = 0
    for (i in 0..chrLen) {
        let b = data[i]
        chs[index] = digits[Int64(b >> 4)]
        chs[index + 1] = digits[Int64(b & 0x0fu8)]
        index += 2
    }
    return unsafe { String.withRawData(chs) }
}

/**
 * Provides the Hex encoding conversion function and the HexString to ByteArray function. If decoding fails, Option is returned.
 *
 * @param data of String.
 * @return Parameters of Option<Array<UInt8>>.
 *
 * @since 0.17.4
 */
@Frozen
public func fromHexString(data: String): Option<Array<Byte>> {
    return decodeHexBytes(unsafe { data.rawData() })
}

/**
 * Provides the ByteArray to HexString function. If the encoding fails, Option is returned.
 *
 * @param data of String.
 * @return Parameters of String
 *
 * @since 0.17.4
 */
@Frozen
public func toHexString(data: Array<Byte>): String {
    return encode(data)
}
