/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.compress.tar

import std.time.DateTime
import std.convert.{Parsable, RadixConvertible}

// cjlint-ignore -start !G.OTH.03
/**
 * Utility class for parsing GNU Base256 encoded numbers.
 *
 * Specification Reference: https://www.gnu.org/software/tar/manual/html_node/Extensions.html
 *
 * - If the leading byte is 0xff (255), all bytes of the field (including the leading byte)
 *   are concatenated in big-endian order. The result is a negative number expressed
 *   in two's complement form.
 *
 * - If the leading byte is 0x80 (128), the non-leading bytes of the field are concatenated
 *   in big-endian order. The result is a positive number expressed in binary form.
 *
 * - Leading bytes other than 0xff, 0x80, and ASCII octal digits are reserved for future use.
 *   Base-256 representations of values that would be in range for the basic format are also reserved.
 */
// cjlint-ignore -end
private class GnuBase256 {
    private init() { }

    static const POSITIVE_PREFIX: UInt8 = 0x80
    static const NEGATIVE_PREFIX: UInt8 = 0xFF

    private static const BYTE_SIZE = 8

    static func parsePositive(buffer: Array<UInt8>): Int64 {
        var value: Int64 = 0
        for (b in buffer.iterator().skip(1)) {
            if (value > (Int64.Max >> BYTE_SIZE)) {
                throw TarException("GNU Base-256 positive value overflows Int64.")
            }
            value = (value << BYTE_SIZE) | Int64(b)
        }
        return value
    }

    @OverflowWrapping
    static func parseNegative(buffer: Array<UInt8>): Int64 {
        let extraBytes = buffer.size - 8
        if (extraBytes > 0) {
            for (i in 0..extraBytes) {
                if (buffer[i] != 0xFFu8) {
                    throw TarException("GNU Base-256 negative value overflows Int64.")
                }
            }
            if ((buffer[extraBytes] & 0x80u8) == 0u8) {
                throw TarException("GNU Base-256 negative value overflows Int64.")
            }
        }
        var u: UInt64 = UInt64.Max
        let start = if (extraBytes > 0) { extraBytes } else { 0 }
        for (i in start..buffer.size) {
            u = (u << BYTE_SIZE) | UInt64(buffer[i])
        }
        return Int64(u)
    }
}

extend Int64 {
    static func parseDecimal(buffer: Array<UInt8>): Int64 {
        if (buffer.size == 0) {
            return 0
        }

        let trim = buffer.trimEnd(b'\0', b' ').trimStart(b'\0', b' ')
        if (trim.size == 0) {
            return 0
        }

        return Int64.parse(String.fromUtf8(trim))
    }

    static func parseOctal(buffer: Array<UInt8>): Int64 {
        const OCTAL = 8

        let trim = buffer.trimEnd(b'\0', b' ').trimStart(b'\0', b' ')

        if (trim.size == 0) {
            return 0
        }
        return Int64.parse(String.fromUtf8(trim), radix: OCTAL)
    }

    static func parseNumeric(buffer: Array<UInt8>): Int64 {
        if (buffer.size == 0) {
            return 0
        }
        let leadingByte = buffer[0]
        if (leadingByte == GnuBase256.POSITIVE_PREFIX) {
            return GnuBase256.parsePositive(buffer)
        } else if (leadingByte == GnuBase256.NEGATIVE_PREFIX) {
            return GnuBase256.parseNegative(buffer)
        } else {
            return parseOctal(buffer)
        }
    }
}

extend Int32 {
    static func parseDecimal(buffer: Array<UInt8>): Int32 {
        if (buffer.size == 0) {
            return 0
        }

        let trim = buffer.trimEnd(b'\0', b' ').trimStart(b'\0', b' ')
        if (trim.size == 0) {
            return 0
        }

        return Int32.parse(String.fromUtf8(trim))
    }

    static func parseOctal(buffer: Array<UInt8>): Int32 {
        const OCTAL = 8

        let trim = buffer.trimEnd(b'\0', b' ').trimStart(b'\0', b' ')

        if (trim.size == 0) {
            return 0
        }
        return Int32.parse(String.fromUtf8(trim), radix: OCTAL)
    }

    static func parseNumeric(buffer: Array<UInt8>): Int32
    {
        if (buffer.size == 0) {
            return 0
        }
        let leadingByte = buffer[0]
        if (leadingByte == GnuBase256.POSITIVE_PREFIX) {
            return fromBase256(GnuBase256.parsePositive(buffer))
        } else if (leadingByte == GnuBase256.NEGATIVE_PREFIX) {
            return fromBase256(GnuBase256.parseNegative(buffer))
        } else {
            return parseOctal(buffer)
        }
    }

    private static func fromBase256(value: Int64): Int32 {
        if (value < Int64(Int32.Min) || value > Int64(Int32.Max)) {
            throw TarException("GNU Base-256 value '${value}' overflows Int32.")
        }
        return Int32(value)
    }
}

func parseTimestamp(buffer: Array<UInt8>): DateTime {
    return DateTime.fromUnixTimeStamp(Int64.parseNumeric(buffer) * Duration.second)
}

func parsePaxTimestamp(buffer: Array<UInt8>): DateTime {
    const DECIMAL_BASE = 10
    const NANOSECOND_DIGITS = 9

    if (buffer.size == 0) {
        return DateTime.UnixEpoch
    }
    let isNegative = buffer[0] == b'-'

    var integerPart = 0
    var decimalPart = 0
    var decimalDigit = 0
    var isDecimal = false

    let start = if (isNegative) { 1 } else { 0 }
    for (i in start..buffer.size) {
        let c = buffer[i]
        if (c == b'.') {
            if (isDecimal) {
                throw TarException("Invalid PAX timestamp value: '${buffer}'.")
            }
            isDecimal = true
            continue
        }
        if (c < b'0' || c > b'9') {
            throw TarException("Invalid PAX timestamp value: '${buffer}'.")
        }
        if (!isDecimal) {
            integerPart = integerPart * DECIMAL_BASE + Int64(c - b'0')
        } else if (decimalDigit < NANOSECOND_DIGITS) {
            decimalPart = decimalPart * DECIMAL_BASE + Int64(c - b'0')
            decimalDigit++
        } // `else` reaching the upper limit of accuracy (nanosecond)
    }
    for (_ in decimalDigit..NANOSECOND_DIGITS) {
        decimalPart *= DECIMAL_BASE
    }
    if (isNegative) {
        integerPart = -integerPart
        decimalPart = -decimalPart
    }

    return DateTime.fromUnixTimeStamp(integerPart * Duration.second + decimalPart * Duration.nanosecond)
}

func parseString(buffer: Array<UInt8>): String {
    return String.fromUtf8(buffer.trimEnd(b'\0'))
}

// Writers that keep the full name in a PAX or GNU extension cut the copy in the fixed-size header field
// at a byte limit, which can split the last character.
func parseNameField(buffer: Array<UInt8>): String {
    let bytes = buffer.trimEnd(b'\0')
    var start = bytes.size - 1
    while (start >= 0 && bytes.size - start < 4 && (bytes[start] & 0xC0) == 0x80) {
        start--
    }
    if (start >= 0) {
        let lead = bytes[start]
        let length = if (lead >= 0xF0) { 4 } else if (lead >= 0xE0) { 3 } else if (lead >= 0xC0) { 2 } else { 1 }
        if (length > bytes.size - start) {
            return String.fromUtf8(bytes[..start])
        }
    }
    return String.fromUtf8(bytes)
}
