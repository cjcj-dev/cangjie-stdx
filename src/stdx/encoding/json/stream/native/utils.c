/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define JSON_CONTROL_CHARACTER (-2)

extern int64_t CJ_ReadString(const uint8_t* str, int64_t left, int64_t right)
{
    int64_t i = left;
    while (i < right) {
        unsigned char c = str[i];
        if (c <= 0x7F) {
            // ASCII character
            if (str[i] == '\"' || str[i] == '\\') {
                return i;
            }
            // RFC 8259 forbids unescaped control characters in strings.
            if (c < 0x20) {
                return JSON_CONTROL_CHARACTER;
            }
            i++;
            continue;
        }
        switch (c >> 4) { // 4 refer to leading four bits
            case 12:      // 1100 xxxx; 12 == 1100
            case 13:      // 1101 xxxx; 13 == 1101
                // 2-byte sequence
                if (i + 1 >= right) {
                    return i;
                }
                if ((c & 0x1e) == 0 || (str[i + 1] & 0xC0) != 0x80) {
                    return -1;
                }
                i += 2; // 2-byte sequence
                break;
            case 14: // 1110 xxxx; 14 == 1110
                // 3-byte sequence
                if (i + 2 >= right) { // i + 2 refer to 3rd char
                    return i;
                }
                if ((str[i + 1] & 0xC0) != 0x80 || (str[i + 2] & 0xC0) != 0x80 || // i + 2 refer to 3rd char
                    ((c & 0b1111) == 0 && (str[i + 1] & 0b00100000) == 0) ||
                    ((c & 0b1111) == 0b1101 && (str[i + 1] & 0b00100000) != 0)) {
                    return -1;
                }
                i += 3; // 3-byte sequence
                break;
            case 15: // 1111 xxxx; 15 == 1111
                // 4-byte sequence
                if (i + 3 >= right) { // check length 3
                    return i;
                }
                if ((str[i + 1] & 0xC0) != 0x80 || (str[i + 2] & 0xC0) != 0x80 || // i + 2 refer to 3rd char
                    (str[i + 3] & 0xC0) != 0x80 ||                                // i + 3 refer to 4th char
                    (c > 0xF4) || ((c & 0b111) == 0 && (str[i + 1] & 0b00110000) == 0) ||
                    ((c & 0b111) == 0b100 && (str[i + 1] & 0b00110000) != 0)) {
                    return -1;
                }
                i += 4; // 4-byte sequence
                break;
            default:
                return -1;
        }
    }
    return i;
}

extern int64_t CJ_JSON_FloatPrint(const double num, uint8_t* dest, const int64_t destSize)
{
    if (dest == NULL || destSize <= 0 || destSize > INT32_MAX) {
        return -1;
    }

    // Format a finite double with shortest round-trip precision so small values
    // like 1e-7 / 1e-308 are preserved and large values like 1e308 fit in <= 24 bytes.
    char tmp[32];
    int printed = snprintf(tmp, sizeof(tmp), "%.15g", num);
    if (printed <= 0 || (size_t)printed >= sizeof(tmp)) {
        return -1;
    }
    if (strtod(tmp, NULL) != num) {
        printed = snprintf(tmp, sizeof(tmp), "%.17g", num);
        if (printed <= 0 || (size_t)printed >= sizeof(tmp)) {
            return -1;
        }
    }
    if ((int64_t)printed > destSize) {
        return -1;
    }
    memcpy(dest, tmp, (size_t)printed);
    return (int64_t)printed;
}
