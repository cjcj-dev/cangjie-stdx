/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "json_string_escape.h"

// Zero means a clean byte. The remaining codes are the bytes that
// follow a backslash. The DOM's HTML-safe mode additionally escapes '&'.
static const uint8_t ESCAPE_CODES[256] = {
    'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'b', 't', 'n', 'u', 'f', 'r', 'u', 'u',
    'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u', 'u',
    ['"'] = '"', ['\\'] = '\\', [127] = 'u'
};

int64_t CJ_JSON_ReplaceEscapeChar(const uint8_t* input, int64_t inputlen, uint8_t* buffer, bool htmlSafe)
{
    enum { INLINE_BYTES = 8 };
    static const uint8_t hex[] = "0123456789abcdef";
    uint8_t* out = buffer;
    int64_t start = 0;
    for (int64_t i = 0; i < inputlen; ++i) {
        uint8_t b = input[i];
        uint8_t code = (htmlSafe && b == '&') ? 'u' : ESCAPE_CODES[b];
        if (code == 0) {
            // Copy short runs inline and batch the rest of a long run.
            if (i - start < INLINE_BYTES) {
                *out++ = b;
            }
            continue;
        }
        if (i - start > INLINE_BYTES) {
            memcpy(out, input + start + INLINE_BYTES, (size_t)(i - start - INLINE_BYTES));
            out += i - start - INLINE_BYTES;
        }
        *out++ = '\\';
        *out++ = code;
        if (code == 'u') {
            *out++ = '0';
            *out++ = '0';
            *out++ = hex[b >> 4];
            *out++ = hex[b & 15];
        }
        start = i + 1;
    }
    if (inputlen - start > INLINE_BYTES) {
        memcpy(out, input + start + INLINE_BYTES, (size_t)(inputlen - start - INLINE_BYTES));
        out += inputlen - start - INLINE_BYTES;
    }
    return out - buffer;
}

// Format a finite double with full round-trip precision without rounding small
// values like 1e-7 to 0. Try %.15g first for clean decimal spelling, falling
// back to %.17g whenever strtod does not reproduce the exact IEEE-754 value.
int64_t CJ_JSON_WriteBufferAppendFloat(uint8_t* buffer, int64_t capacity, double num)
{
    char tmp[32];
    int len = snprintf(tmp, sizeof(tmp), "%.15g", num);
    if (len <= 0 || (size_t)len >= sizeof(tmp)) {
        return -1;
    }
    if (strtod(tmp, NULL) != num) {
        len = snprintf(tmp, sizeof(tmp), "%.17g", num);
        if (len <= 0 || (size_t)len >= sizeof(tmp)) {
            return -1;
        }
    }
    if ((int64_t)len <= capacity) {
        memcpy(buffer, tmp, (size_t)len);
    }
    return (int64_t)len;
}

int64_t CJ_JSON_WriteBufferAppendInt(uint8_t* buffer, const int64_t num)
{
    if (num < 0) {
        uint64_t unum = (uint64_t)(-(num + 1)) + 1;
        buffer[0] = '-';
        buffer++;
        return CJ_JSON_WriteBufferAppendUint(buffer, unum) + 1;
    } else {
        return CJ_JSON_WriteBufferAppendUint(buffer, (uint64_t)num);
    }
}

int64_t CJ_JSON_WriteBufferAppendUint(uint8_t* buffer, const uint64_t num)
{
    int64_t index = 0, numStartPos = 0;
    uint64_t unum = num;
    do {
        buffer[index++] = unum % 10 + '0'; // mod 10
        unum /= 10;                        // mod 10
    } while (unum > 0);

    uint8_t temp;
    int64_t i = 0, iOpposite;
    int64_t mid = (index - 1) / 2;
    for (i = numStartPos; i <= mid; i++) {
        iOpposite = (index + numStartPos - i) - 1;
        temp = buffer[i];
        buffer[i] = buffer[iOpposite];
        buffer[iOpposite] = temp;
    }
    return index;
}

int64_t CJ_JSON_StringEscapeCharNumGet(const uint8_t* input, int64_t strlen, bool htmlSafe)
{
    const uint8_t* inputPointer;
    int64_t len = strlen;
    uint32_t escapeCharacters = 0;

    for (inputPointer = input; len > 0; inputPointer++, len--) {
        if (*inputPointer == 127) { // ASCII 127 is DEL
            escapeCharacters += 5;  // 5 is the size need to add
            continue;
        }

        // ASCII code over 32 don't need escape
        if ((*inputPointer >= 32) && (*inputPointer != '\"') && (*inputPointer != '\\') && ((!htmlSafe && *inputPointer == '&') || *inputPointer != '&')) {
            continue;
        }

        switch (*inputPointer) {
            case '\r':
            case '\f':
            case '\t':
            case '\b':
            case '\n':
            case '\"':
            case '\\':
                escapeCharacters++;
                break;
            default:
                escapeCharacters += 5; // 5 is the size need to add
                break;
        }
    }
    return escapeCharacters;
}

double CJ_JSON_ParseFloat64(const uint8_t* data, int64_t start, int64_t end)
{
    if (start >= end) {
        return 0.0;
    }

    if (data == NULL || start < 0 || (uint64_t)end > SIZE_MAX || end - start >= INT32_MAX) {
        return HUGE_VAL;
    }

    // Create a null-terminated temporary buffer
    int64_t len = end - start;
    char stackTemp[512];
    char* temp = stackTemp;

    if (len >= (int64_t)sizeof(stackTemp)) {
        temp = (char*)malloc((size_t)len + 1);
        if (temp == NULL) {
            return HUGE_VAL;
        }
    }

    memcpy(temp, data + start, (size_t)len);
    temp[len] = '\0';
    double result = strtod(temp, NULL);
    if (temp != stackTemp) {
        free(temp);
    }
    return result;
}
