/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#if defined(__unix__) || defined(__APPLE__)
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <locale.h>
#elif defined(_WIN32)
#include <locale.h>
#endif

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define JSON_CONTROL_CHARACTER (-2)

#if defined(__unix__) || defined(__APPLE__)
static locale_t g_c_numeric_locale = (locale_t)0;

static locale_t get_c_numeric_locale(void)
{
    locale_t loc = __atomic_load_n(&g_c_numeric_locale, __ATOMIC_ACQUIRE);
    if (loc != (locale_t)0) {
        return loc;
    }
    locale_t created = newlocale(LC_NUMERIC_MASK, "C", (locale_t)0);
    if (created == (locale_t)0) {
        return (locale_t)0;
    }
    locale_t expected = (locale_t)0;
    if (!__atomic_compare_exchange_n(&g_c_numeric_locale, &expected, created,
                                     0, __ATOMIC_RELEASE, __ATOMIC_ACQUIRE)) {
        freelocale(created);
        return expected;
    }
    return created;
}
#elif defined(_WIN32)
static _locale_t get_c_numeric_locale(void)
{
    static _locale_t c_loc = NULL;
    if (c_loc == NULL) {
        c_loc = _create_locale(LC_NUMERIC, "C");
    }
    return c_loc;
}
#endif

#if defined(__BYTE_ORDER__) && defined(__ORDER_LITTLE_ENDIAN__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
static inline uint64_t swar_ascii_str_stop(uint64_t w)
{
    uint64_t q = w ^ 0x2222222222222222ULL;
    uint64_t b = w ^ 0x5C5C5C5C5C5C5C5CULL;
    uint64_t ctrl = (w - 0x2020202020202020ULL) & ~w;
    return (w | ctrl | ((q - 0x0101010101010101ULL) & ~q) | ((b - 0x0101010101010101ULL) & ~b))
         & 0x8080808080808080ULL;
}

static inline uint64_t swar_syntax_str_stop(uint64_t w)
{
    uint64_t q = w ^ 0x2222222222222222ULL;
    uint64_t b = w ^ 0x5C5C5C5C5C5C5C5CULL;
    uint64_t ctrl = (w - 0x2020202020202020ULL) & ~w;
    return (ctrl | ((q - 0x0101010101010101ULL) & ~q) | ((b - 0x0101010101010101ULL) & ~b))
         & 0x8080808080808080ULL;
}

static inline uint64_t swar_structural_stop(uint64_t w)
{
    uint64_t q = w ^ 0x2222222222222222ULL;
    uint64_t b = w ^ 0x5C5C5C5C5C5C5C5CULL;
    uint64_t folded = w | 0x2020202020202020ULL;
    uint64_t lb = folded ^ 0x7B7B7B7B7B7B7B7BULL;
    uint64_t rb = folded ^ 0x7D7D7D7D7D7D7D7DULL;
    return (((q - 0x0101010101010101ULL) & ~q)
          | ((b - 0x0101010101010101ULL) & ~b)
          | ((lb - 0x0101010101010101ULL) & ~lb)
          | ((rb - 0x0101010101010101ULL) & ~rb)) & 0x8080808080808080ULL;
}
#endif

extern int64_t CJ_JSON_StreamFindStringStop(const uint8_t* str, int64_t from, int64_t end)
{
    int64_t i = from;
    while (i < end) {
#if defined(__BYTE_ORDER__) && defined(__ORDER_LITTLE_ENDIAN__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
        while (i + 16 <= end) {
            uint64_t w0, w1;
            memcpy(&w0, str + i, 8);
            memcpy(&w1, str + i + 8, 8);
            uint64_t h0 = swar_syntax_str_stop(w0);
            uint64_t h1 = swar_syntax_str_stop(w1);
            if ((h0 | h1) != 0) {
                i += (h0 != 0) ? (int64_t)(__builtin_ctzll(h0) >> 3)
                               : (8 + (int64_t)(__builtin_ctzll(h1) >> 3));
                goto check_byte;
            }
            i += 16;
        }
        while (i + 8 <= end) {
            uint64_t w;
            memcpy(&w, str + i, 8);
            uint64_t h = swar_syntax_str_stop(w);
            if (h != 0) {
                i += (int64_t)(__builtin_ctzll(h) >> 3);
                goto check_byte;
            }
            i += 8;
        }
        if (i >= end) {
            return end;
        }
check_byte:;
#endif
        uint8_t c = str[i];
        if (c == '\\') {
            if (i + 1 >= end || str[i + 1] < 0x20) {
                return i;
            }
            i += 2;
            continue;
        }
        if (c == '"' || c < 0x20) {
            return i;
        }
        i++;
    }
    return end;
}

extern int64_t CJ_JSON_StreamFindStructural(const uint8_t* str, int64_t from, int64_t end)
{
    int64_t i = from;
#if defined(__BYTE_ORDER__) && defined(__ORDER_LITTLE_ENDIAN__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    while (i + 16 <= end) {
        uint64_t w0, w1;
        memcpy(&w0, str + i, 8);
        memcpy(&w1, str + i + 8, 8);
        uint64_t h0 = swar_structural_stop(w0);
        uint64_t h1 = swar_structural_stop(w1);
        if ((h0 | h1) != 0) {
            return i + ((h0 != 0) ? (int64_t)(__builtin_ctzll(h0) >> 3)
                                  : (8 + (int64_t)(__builtin_ctzll(h1) >> 3)));
        }
        i += 16;
    }
    while (i + 8 <= end) {
        uint64_t w;
        memcpy(&w, str + i, 8);
        uint64_t h = swar_structural_stop(w);
        if (h != 0) {
            return i + (int64_t)(__builtin_ctzll(h) >> 3);
        }
        i += 8;
    }
#endif
    while (i < end) {
        uint8_t b = str[i];
        uint8_t folded = b | 0x20;
        if (folded == '{' || folded == '}' || b == '"' || b == '\\') {
            return i;
        }
        i++;
    }
    return end;
}

extern int64_t CJ_ReadString(const uint8_t* str, int64_t left, int64_t right)
{
    int64_t i = left;
    while (i < right) {
#if defined(__BYTE_ORDER__) && defined(__ORDER_LITTLE_ENDIAN__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
        while (i + 16 <= right) {
            uint64_t w0, w1;
            memcpy(&w0, str + i, 8);
            memcpy(&w1, str + i + 8, 8);
            uint64_t h0 = swar_ascii_str_stop(w0);
            uint64_t h1 = swar_ascii_str_stop(w1);
            if ((h0 | h1) != 0) {
                i += (h0 != 0) ? (int64_t)(__builtin_ctzll(h0) >> 3)
                               : (8 + (int64_t)(__builtin_ctzll(h1) >> 3));
                goto check_ascii;
            }
            i += 16;
        }
        while (i + 8 <= right) {
            uint64_t w;
            memcpy(&w, str + i, 8);
            uint64_t stop = swar_ascii_str_stop(w);
            if (stop != 0) {
                i += (int64_t)(__builtin_ctzll(stop) >> 3);
                goto check_ascii;
            }
            i += 8;
        }
        if (i >= right) {
            return i;
        }
check_ascii:;
#endif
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

    // Format a finite double with shortest round-trip precision independent of
    // process LC_NUMERIC so small values like 1e-7 / 1e-308 are preserved and
    // large values like 1e308 fit in <= 24 bytes.
    char tmp[32];
    int printed;
#if defined(__unix__) || defined(__APPLE__)
    locale_t c_loc = get_c_numeric_locale();
    locale_t prev = (c_loc != (locale_t)0) ? uselocale(c_loc) : (locale_t)0;
    printed = snprintf(tmp, sizeof(tmp), "%.15g", num);
    if (printed > 0 && (size_t)printed < sizeof(tmp)) {
        char* endptr = NULL;
        double parsed = strtod(tmp, &endptr);
        if (memcmp(&parsed, &num, sizeof(double)) != 0 || endptr != tmp + printed) {
            printed = snprintf(tmp, sizeof(tmp), "%.17g", num);
        }
    }
    if (prev != (locale_t)0) {
        uselocale(prev);
    }
#elif defined(_WIN32)
    _locale_t c_loc = get_c_numeric_locale();
    printed = (c_loc != NULL) ? _snprintf_l(tmp, sizeof(tmp), "%.15g", c_loc, num)
                              : snprintf(tmp, sizeof(tmp), "%.15g", num);
    if (printed > 0 && (size_t)printed < sizeof(tmp)) {
        char* endptr = NULL;
        double parsed = (c_loc != NULL) ? _strtod_l(tmp, &endptr, c_loc) : strtod(tmp, &endptr);
        if (parsed != num || endptr != tmp + printed) {
            printed = (c_loc != NULL) ? _snprintf_l(tmp, sizeof(tmp), "%.17g", c_loc, num)
                                      : snprintf(tmp, sizeof(tmp), "%.17g", num);
        }
    }
#else
    printed = snprintf(tmp, sizeof(tmp), "%.15g", num);
    if (printed > 0 && (size_t)printed < sizeof(tmp)) {
        char* endptr = NULL;
        double parsed = strtod(tmp, &endptr);
        if (memcmp(&parsed, &num, sizeof(double)) != 0 || endptr != tmp + printed) {
            printed = snprintf(tmp, sizeof(tmp), "%.17g", num);
        }
    }
#endif
    if (printed <= 0 || (size_t)printed >= sizeof(tmp)) {
        return -1;
    }
    if ((int64_t)printed > destSize) {
        return -1;
    }
    memcpy(dest, tmp, (size_t)printed);
    return (int64_t)printed;
}
