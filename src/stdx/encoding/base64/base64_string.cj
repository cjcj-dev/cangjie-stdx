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
 * This file defines some base64 convert methods.
 *
 */

package stdx.encoding.base64

let BASE64_ENCODE_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=".toArray()

func buildBase64DecodeTable(): Array<UInt8> {
    let table = Array<UInt8>(256, repeat: 0xFFu8)
    for (b in Int64(b'A')..=Int64(b'Z')) {
        table[b] = UInt8(b - Int64(b'A'))
    }
    for (b in Int64(b'a')..=Int64(b'z')) {
        table[b] = UInt8(b - Int64(b'a') + 26)
    }
    for (b in Int64(b'0')..=Int64(b'9')) {
        table[b] = UInt8(b - Int64(b'0') + 52)
    }
    table[Int64(b'+')] = 62u8
    table[Int64(b'/')] = 63u8
    return table
}

let BASE64_DECODE_TABLE = buildBase64DecodeTable()

/*
 * Single-pass Base64 decoding with upfront tail/canonical-padding validation and
 * branch-reduced 4-to-3 quartet loop.
 */
func fromBase64(data: Array<UInt8>): Option<Array<UInt8>> {
    let n = data.size
    if (n == 0) {
        return Option<Array<UInt8>>.Some(Array<UInt8>())
    }
    if ((n & 3) != 0) {
        return Option<Array<UInt8>>.None
    }

    let lastBlock = n - 4
    let t0 = BASE64_DECODE_TABLE[Int64(data[lastBlock])]
    let t1 = BASE64_DECODE_TABLE[Int64(data[lastBlock + 1])]
    if (((t0 | t1) & 0xC0u8) != 0) {
        return Option<Array<UInt8>>.None
    }

    let c2 = data[lastBlock + 2]
    let c3 = data[lastBlock + 3]
    var padding: Int64 = 0
    var t2: UInt8 = 0
    var t3: UInt8 = 0
    if (c3 == b'=') {
        if (c2 == b'=') {
            // Canonical 2-byte padding requires lower 4 bits of the 2nd sextet to be 0.
            if ((t1 & 0x0Fu8) != 0) {
                return Option<Array<UInt8>>.None
            }
            padding = 2
        } else {
            t2 = BASE64_DECODE_TABLE[Int64(c2)]
            // Valid non-'=' Base64 sextet (< 64) AND lower 2 bits must be 0.
            if ((t2 & 0xC3u8) != 0) {
                return Option<Array<UInt8>>.None
            }
            padding = 1
        }
    } else {
        t2 = BASE64_DECODE_TABLE[Int64(c2)]
        t3 = BASE64_DECODE_TABLE[Int64(c3)]
        if (((t2 | t3) & 0xC0u8) != 0) {
            return Option<Array<UInt8>>.None
        }
    }

    let output = Array<UInt8>((n >> 2) * 3 - padding, repeat: 0)
    var i: Int64 = 0
    var outIdx: Int64 = 0
    while (i < lastBlock) {
        let d0 = BASE64_DECODE_TABLE[Int64(data[i])]
        let d1 = BASE64_DECODE_TABLE[Int64(data[i + 1])]
        let d2 = BASE64_DECODE_TABLE[Int64(data[i + 2])]
        let d3 = BASE64_DECODE_TABLE[Int64(data[i + 3])]
        if (((d0 | d1 | d2 | d3) & 0xC0u8) != 0) {
            return Option<Array<UInt8>>.None
        }
        output[outIdx] = (d0 << 2) | (d1 >> 4)
        output[outIdx + 1] = (d1 << 4) | (d2 >> 2)
        output[outIdx + 2] = (d2 << 6) | d3
        i += 4
        outIdx += 3
    }

    output[outIdx] = (t0 << 2) | (t1 >> 4)
    if (padding < 2) {
        output[outIdx + 1] = (t1 << 4) | (t2 >> 2)
        if (padding == 0) {
            output[outIdx + 2] = (t2 << 6) | t3
        }
    }
    return Option<Array<UInt8>>.Some(output)
}

// cjlint-ignore -start !G.OTH.02
/*
 * Convert the UInt8 set to a character string (Base64ToString encoding).
 *
 * @Param data of Array<UInt8>
 * @return Parameters of String
 *
 * @since 0.17.4
 */
// cjlint-ignore -end
func toBase64(data: Array<UInt8>): String {
    let n = data.size
    if (n <= 0) {
        return ""
    }
    let numberTriplets = n / 3
    let rem = n - numberTriplets * 3
    let groups = if (rem == 0) {
        numberTriplets
    } else {
        numberTriplets + 1
    }

    let toBase64Text = Array<Byte>(groups * 4, repeat: 0)
    let fullEnd = numberTriplets * 3
    var index: Int64 = 0
    var order: Int64 = 0
    while (index < fullEnd) {
        let s1 = Int64(data[index])
        let s2 = Int64(data[index + 1])
        let s3 = Int64(data[index + 2])
        toBase64Text[order] = BASE64_ENCODE_CHARS[s1 >> 2]
        toBase64Text[order + 1] = BASE64_ENCODE_CHARS[((s1 & 0x03) << 4) | (s2 >> 4)]
        toBase64Text[order + 2] = BASE64_ENCODE_CHARS[((s2 & 0x0F) << 2) | (s3 >> 6)]
        toBase64Text[order + 3] = BASE64_ENCODE_CHARS[s3 & 0x3F]
        index += 3
        order += 4
    }

    if (rem == 1) {
        let last = Int64(data[index])
        toBase64Text[order] = BASE64_ENCODE_CHARS[last >> 2]
        toBase64Text[order + 1] = BASE64_ENCODE_CHARS[(last & 0x03) << 4]
        toBase64Text[order + 2] = b'='
        toBase64Text[order + 3] = b'='
    } else if (rem == 2) {
        let s1 = Int64(data[index])
        let s2 = Int64(data[index + 1])
        toBase64Text[order] = BASE64_ENCODE_CHARS[s1 >> 2]
        toBase64Text[order + 1] = BASE64_ENCODE_CHARS[((s1 & 0x03) << 4) | (s2 >> 4)]
        toBase64Text[order + 2] = BASE64_ENCODE_CHARS[(s2 & 0x0F) << 2]
        toBase64Text[order + 3] = b'='
    }
    return unsafe { String.withRawData(toBase64Text) }
}

/**
 * Provides the Base64 encoding conversion function and the Base64String to ByteArray function.
 * If decoding fails, Option is returned.
 *
 * @param data of String.
 * @return Parameters of Option<Array<UInt8>>
 *
 * @since 0.17.4
 */
@Frozen
public func fromBase64String(data: String): Option<Array<Byte>> {
    return fromBase64(unsafe { data.rawData() })
}

/**
 * Provides the Base64 encoding conversion function and the ByteArray to Base64String function.
 * If the encoding fails, Option is returned.
 *
 * @param data of String.
 * @return Parameters of String.
 *
 * @since 0.17.4
 */
@Frozen
public func toBase64String(data: Array<Byte>): String {
    return toBase64(data)
}
