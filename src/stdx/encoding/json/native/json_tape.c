/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#include "json_tape.h"

#include <float.h>
#include <math.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#include "json_string_escape.h"

#define TAPE_MAX_DEPTH 100          /* same limit as MAX_JSON_PARSE_DEPTH */
#define TAPE_SLICE_NODES 65536      /* work bound per call */
#define TAPE_MAX_SHAPE_KEYS 16      /* larger objects use a hash table */
#define TAPE_MAX_SHAPES 0xFFFFFFu
#define TAPE_ESCAPED (1ULL << 36)
#define TAPE_KIND_SHIFT 32
#define TAPE_SHAPE_SHIFT 40

#if defined(__BYTE_ORDER__) && defined(__ORDER_LITTLE_ENDIAN__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
#define TAPE_SWAR 1
#else
#define TAPE_SWAR 0
#endif

typedef struct {
    uint64_t head;
    uint64_t payload;
} TapeNode;

typedef struct {
    uint32_t node;      /* tape index of the open container */
    uint32_t count;     /* members or elements seen so far */
    uint32_t proto;     /* next key node of the predicted layout, 0 when there is no prediction */
    uint32_t protoLeft; /* predicted keys not yet matched */
    uint32_t protoId;   /* shape id of the predicted layout */
    uint8_t isObject;
    uint8_t escapedKey;
} TapeFrame;

enum { EXPECT_VALUE, EXPECT_FIRST_VALUE, EXPECT_FIRST_KEY, EXPECT_KEY, AFTER_VALUE };

struct CjJsonTape {
    TapeNode* nodes;
    int64_t length;
    int64_t capacity;
    int64_t pos;
    int64_t depth;
    uint32_t shapes;
    int state;
    /* Last shaped object completed at each depth; it predicts the next sibling's layout. */
    uint32_t lastObject[TAPE_MAX_DEPTH + 1];
    TapeFrame frames[TAPE_MAX_DEPTH + 1];
};

CjJsonTape* CJ_JSON_TapeCreate(int64_t size)
{
    if (size <= 0 || size >= (int64_t)INT32_MAX) {
        return NULL;
    }
    CjJsonTape* tape = (CjJsonTape*)malloc(sizeof(CjJsonTape));
    if (tape == NULL) {
        return NULL;
    }
    tape->capacity = size / 8 + 16;
    tape->nodes = (TapeNode*)malloc((size_t)tape->capacity * sizeof(TapeNode));
    if (tape->nodes == NULL) {
        free(tape);
        return NULL;
    }
    tape->length = 0;
    tape->pos = 0;
    tape->depth = 0;
    tape->shapes = 0;
    tape->state = EXPECT_VALUE;
    memset(tape->lastObject, 0, sizeof(tape->lastObject));
    return tape;
}

const uint64_t* CJ_JSON_TapeNodes(CjJsonTape* tape)
{
    return (const uint64_t*)tape->nodes;
}

int64_t CJ_JSON_TapeLength(CjJsonTape* tape)
{
    return tape->length;
}

void CJ_JSON_TapeCopy(CjJsonTape* tape, uint64_t* target)
{
    memcpy(target, tape->nodes, (size_t)tape->length * sizeof(TapeNode));
}

void CJ_JSON_TapeDestroy(CjJsonTape* tape)
{
    if (tape != NULL) {
        free(tape->nodes);
        free(tape);
    }
}

static inline int64_t SkipSpace(const uint8_t* data, int64_t pos, int64_t size)
{
    while (pos < size) {
        uint8_t c = data[pos];
        if (c > ' ' || (c != ' ' && c != '\n' && c != '\r' && c != '\t')) {
            return pos;
        }
        pos++;
#if TAPE_SWAR
        /* Indentation is long runs of blanks; the first non-blank byte is the lowest set lane. */
        while (pos + 8 <= size) {
            uint64_t w;
            memcpy(&w, data + pos, 8);
            w ^= 0x2020202020202020ULL;
            if (w != 0) {
                pos += __builtin_ctzll(w) >> 3;
                break;
            }
            pos += 8;
        }
#endif
    }
    return pos;
}

/* First '"', '\\' or control byte at or after pos. */
static inline int64_t StringStop(const uint8_t* data, int64_t pos, int64_t size)
{
#if TAPE_SWAR
    const uint64_t ones = 0x0101010101010101ULL;
    const uint64_t highs = 0x8080808080808080ULL;
    while (pos + 8 <= size) {
        uint64_t w;
        memcpy(&w, data + pos, 8);
        uint64_t q = w ^ (ones * '"');
        uint64_t b = w ^ (ones * '\\');
        /* Borrow can only create false hits above a true one, so the lowest hit is exact. */
        uint64_t hit = (((q - ones) & ~q) | ((b - ones) & ~b) | ((w - ones * 0x20) & ~w)) & highs;
        if (hit != 0) {
            return pos + (__builtin_ctzll(hit) >> 3);
        }
        pos += 8;
    }
#endif
    while (pos < size && data[pos] != '"' && data[pos] != '\\' && data[pos] >= 0x20) {
        pos++;
    }
    return pos;
}

/* pos is the first byte after the opening quote. Returns the closing quote or -1. */
static inline int64_t ScanString(const uint8_t* data, int64_t pos, int64_t size, uint64_t* flags)
{
    *flags = 0;
    for (;;) {
        pos = StringStop(data, pos, size);
        if (pos >= size || data[pos] < 0x20) {
            return -1;
        }
        if (data[pos] == '"') {
            return pos;
        }
        /* The escape itself is validated when the string is decoded. */
        *flags = TAPE_ESCAPED;
        pos += 2;
    }
}

static inline bool IsDigit(uint8_t c)
{
    return (uint8_t)(c - '0') <= 9;
}

/* Accumulates a digit run; *digits counts significant digits. value is exact while digits <= 19. */
static inline int64_t ScanDigits(const uint8_t* data, int64_t pos, int64_t size, uint64_t* value, int* digits)
{
    uint64_t v = *value;
    int n = *digits;
#if TAPE_SWAR
    while (pos + 8 <= size) {
        uint64_t w;
        memcpy(&w, data + pos, 8);
        uint64_t d = w ^ 0x3030303030303030ULL;
        if (((d | (d + 0x7676767676767676ULL)) & 0x8080808080808080ULL) != 0) {
            break;
        }
        d = d * 10 + (d >> 8);
        d = (((d & 0x000000FF000000FFULL) * 0x000F424000000064ULL) +
            (((d >> 16) & 0x000000FF000000FFULL) * 0x0000271000000001ULL)) >> 32;
        v = v * 100000000ULL + (uint32_t)d;
        n = (n == 0 && v == 0) ? 0 : (n < 1000 ? n + 8 : n);
        pos += 8;
    }
#endif
    while (pos < size && IsDigit(data[pos])) {
        v = v * 10 + (uint64_t)(data[pos] - '0');
        n = (n == 0 && v == 0) ? 0 : (n < 1000 ? n + 1 : n);
        pos++;
    }
    *value = v;
    *digits = n;
    return pos;
}

static const double g_pow10[] = {
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
};

static int64_t ScanNumber(const uint8_t* data, int64_t start, int64_t size, TapeNode* node)
{
    int64_t pos = start;
    bool negative = data[pos] == '-';
    if (negative) {
        pos++;
    }
    if (pos >= size || !IsDigit(data[pos])) {
        return -1;
    }
    uint64_t mantissa = 0;
    int digits = 0;
    if (data[pos] == '0') {
        pos++;
        if (pos < size && IsDigit(data[pos])) {
            return -1;
        }
    } else {
        pos = ScanDigits(data, pos, size, &mantissa, &digits);
    }
    bool isFloat = false;
    int64_t exponent = 0;
    if (pos < size && data[pos] == '.') {
        isFloat = true;
        int64_t fraction = pos + 1;
        pos = ScanDigits(data, fraction, size, &mantissa, &digits);
        if (pos == fraction) {
            return -1;
        }
        exponent = fraction - pos;
    }
    if (pos < size && (data[pos] == 'e' || data[pos] == 'E')) {
        isFloat = true;
        pos++;
        bool expNegative = false;
        if (pos < size && (data[pos] == '+' || data[pos] == '-')) {
            expNegative = data[pos] == '-';
            pos++;
        }
        int64_t expStart = pos;
        int64_t e = 0;
        while (pos < size && IsDigit(data[pos])) {
            if (e < 100000) {
                e = e * 10 + (data[pos] - '0');
            }
            pos++;
        }
        if (pos == expStart) {
            return -1;
        }
        exponent += expNegative ? -e : e;
    }
    if (!isFloat) {
        const uint64_t limit = (uint64_t)INT64_MAX + (negative ? 1 : 0);
        if (digits > 19 || mantissa > limit) {
            return -1;
        }
        node->head = ((uint64_t)TAPE_INT << TAPE_KIND_SHIFT) | (uint64_t)start;
        node->payload = negative ? 0 - mantissa : mantissa;
        return pos;
    }
    double value;
#if defined(FLT_EVAL_METHOD) && FLT_EVAL_METHOD == 0
    /* An exact mantissa and an exact power of ten need one rounding, which IEEE makes correct. */
    if (digits <= 19 && mantissa <= (1ULL << 53) && exponent >= -22 && exponent <= 22) {
        value = (double)mantissa;
        value = exponent < 0 ? value / g_pow10[-exponent] : value * g_pow10[exponent];
        value = negative ? -value : value;
    } else
#endif
    {
        value = CJ_JSON_ParseFloat64(data, start, pos);
        if (!isfinite(value)) {
            return -1;
        }
    }
    node->head = ((uint64_t)TAPE_FLOAT << TAPE_KIND_SHIFT) | (uint64_t)start;
    memcpy(&node->payload, &value, sizeof(value));
    return pos;
}

static inline uint32_t NextSibling(const TapeNode* nodes, uint32_t index)
{
    uint32_t kind = (uint32_t)(nodes[index].head >> TAPE_KIND_SHIFT) & 0xF;
    return kind >= TAPE_ARRAY ? (uint32_t)nodes[index].payload : index + 1;
}

/* A new shape needs distinct keys. Keys with escapes never get here, so raw bytes are the names. */
static bool HasDuplicateKeys(const TapeNode* nodes, uint32_t object, uint32_t count, const uint8_t* data)
{
    uint32_t keys[TAPE_MAX_SHAPE_KEYS];
    uint32_t at = object + 1;
    for (uint32_t i = 0; i < count; i++) {
        keys[i] = at;
        for (uint32_t j = 0; j < i; j++) {
            if (nodes[keys[j]].payload == nodes[at].payload &&
                memcmp(data + (uint32_t)nodes[keys[j]].head, data + (uint32_t)nodes[at].head,
                    (size_t)nodes[at].payload) == 0) {
                return true;
            }
        }
        at = NextSibling(nodes, at + 1);
    }
    return false;
}

static void CloseObject(CjJsonTape* tape, TapeFrame* frame, const uint8_t* data)
{
    TapeNode* nodes = tape->nodes;
    uint32_t shape = 0;
    if (frame->count > 0 && frame->protoId != 0 && frame->protoLeft == 0) {
        shape = frame->protoId;
    } else if (frame->count > 0 && frame->count <= TAPE_MAX_SHAPE_KEYS && !frame->escapedKey &&
        tape->shapes < TAPE_MAX_SHAPES && !HasDuplicateKeys(nodes, frame->node, frame->count, data)) {
        shape = ++tape->shapes;
    }
    nodes[frame->node].head |= (uint64_t)shape << TAPE_SHAPE_SHIFT;
    if (shape != 0) {
        tape->lastObject[tape->depth] = frame->node + 1; /* index of its first key, never 0 */
    }
}

static inline void OpenObjectPrediction(const CjJsonTape* tape, TapeFrame* frame)
{
    uint32_t firstKey = tape->lastObject[tape->depth];
    frame->proto = firstKey;
    if (firstKey == 0) {
        frame->protoId = 0;
        frame->protoLeft = 0;
        return;
    }
    const TapeNode* object = &tape->nodes[firstKey - 1];
    frame->protoId = (uint32_t)(object->head >> TAPE_SHAPE_SHIFT);
    frame->protoLeft = (uint32_t)(object->payload >> 32);
}

/* pos is the first byte after the opening quote of a key. */
static inline int64_t ScanKey(CjJsonTape* tape, TapeFrame* frame, const uint8_t* data, int64_t pos, int64_t size,
    TapeNode* out)
{
    uint64_t flags = 0;
    int64_t end;
    if (frame->protoId != 0) {
        if (frame->protoLeft != 0) {
            const TapeNode* key = &tape->nodes[frame->proto];
            int64_t length = (int64_t)key->payload;
            end = pos + length;
            if (end < size && data[end] == '"' && memcmp(data + pos, data + (uint32_t)key->head, (size_t)length) == 0) {
                frame->protoLeft--;
                frame->proto = NextSibling(tape->nodes, frame->proto + 1);
                goto done;
            }
        }
        frame->protoId = 0;
    }
    end = ScanString(data, pos, size, &flags);
    if (end < 0) {
        return -1;
    }
    if (flags != 0) {
        frame->escapedKey = 1;
    }
done:
    out->head = ((uint64_t)TAPE_STRING << TAPE_KIND_SHIFT) | flags | (uint64_t)pos;
    out->payload = (uint64_t)(end - pos);
    return end + 1;
}

int64_t CJ_JSON_TapeScan(CjJsonTape* tape, const uint8_t* data, int64_t size)
{
    int64_t pos = tape->pos;
    int state = tape->state;
    const int64_t sliceEnd = tape->length + TAPE_SLICE_NODES;
    for (;;) {
        /* Each iteration appends at most two nodes. */
        if (tape->length + 2 > tape->capacity) {
            int64_t capacity = tape->capacity * 2;
            TapeNode* grown = (TapeNode*)realloc(tape->nodes, (size_t)capacity * sizeof(TapeNode));
            if (grown == NULL) {
                return -1;
            }
            tape->nodes = grown;
            tape->capacity = capacity;
        }
        if (tape->length >= sliceEnd) {
            tape->pos = pos;
            tape->state = state;
            return 0;
        }
        TapeFrame* frame = &tape->frames[tape->depth];
        pos = SkipSpace(data, pos, size);
        if (pos >= size) {
            return (state == AFTER_VALUE && tape->depth == 0) ? 1 : -1;
        }
        uint8_t c = data[pos];

        if (state == AFTER_VALUE) {
            if (tape->depth == 0) {
                return -1;
            }
            if (c == ',') {
                pos++;
                state = frame->isObject ? EXPECT_KEY : EXPECT_VALUE;
                continue;
            }
            if (c != (frame->isObject ? '}' : ']')) {
                return -1;
            }
        close:
            pos++;
            tape->nodes[frame->node].payload = ((uint64_t)frame->count << 32) | (uint64_t)tape->length;
            if (frame->isObject) {
                CloseObject(tape, frame, data);
            }
            tape->depth--;
            state = AFTER_VALUE;
            continue;
        }

        if (state == EXPECT_FIRST_KEY || state == EXPECT_KEY) {
            if (c == '}' && state == EXPECT_FIRST_KEY) {
                goto close;
            }
            if (c != '"') {
                return -1;
            }
            pos = ScanKey(tape, frame, data, pos + 1, size, &tape->nodes[tape->length]);
            if (pos < 0) {
                return -1;
            }
            tape->length++;
            pos = SkipSpace(data, pos, size);
            if (pos >= size || data[pos] != ':') {
                return -1;
            }
            pos = SkipSpace(data, pos + 1, size);
            if (pos >= size) {
                return -1;
            }
            c = data[pos];
        } else if (state == EXPECT_FIRST_VALUE && c == ']') {
            goto close;
        }

        /* A value starts at pos. The root has frame 0, whose count is never read. */
        TapeNode* node = &tape->nodes[tape->length];
        if (tape->depth > 0) {
            frame->count++;
        }
        state = AFTER_VALUE;
        switch (c) {
            case '"': {
                uint64_t flags;
                int64_t end = ScanString(data, pos + 1, size, &flags);
                if (end < 0) {
                    return -1;
                }
                node->head = ((uint64_t)TAPE_STRING << TAPE_KIND_SHIFT) | flags | (uint64_t)(pos + 1);
                node->payload = (uint64_t)(end - pos - 1);
                pos = end + 1;
                break;
            }
            case '{':
            case '[': {
                if (tape->depth >= TAPE_MAX_DEPTH) {
                    return -1;
                }
                bool isObject = c == '{';
                node->head = ((uint64_t)(isObject ? TAPE_OBJECT : TAPE_ARRAY) << TAPE_KIND_SHIFT) | (uint64_t)pos;
                node->payload = 0;
                frame = &tape->frames[++tape->depth];
                frame->node = (uint32_t)tape->length;
                frame->count = 0;
                frame->isObject = isObject;
                frame->escapedKey = 0;
                if (isObject) {
                    OpenObjectPrediction(tape, frame);
                }
                state = isObject ? EXPECT_FIRST_KEY : EXPECT_FIRST_VALUE;
                pos++;
                break;
            }
            case 't':
                if (pos + 4 > size || memcmp(data + pos, "true", 4) != 0) {
                    return -1;
                }
                node->head = ((uint64_t)TAPE_TRUE << TAPE_KIND_SHIFT) | (uint64_t)pos;
                node->payload = 0;
                pos += 4;
                break;
            case 'f':
                if (pos + 5 > size || memcmp(data + pos, "false", 5) != 0) {
                    return -1;
                }
                node->head = ((uint64_t)TAPE_FALSE << TAPE_KIND_SHIFT) | (uint64_t)pos;
                node->payload = 0;
                pos += 5;
                break;
            case 'n':
                if (pos + 4 > size || memcmp(data + pos, "null", 4) != 0) {
                    return -1;
                }
                node->head = ((uint64_t)TAPE_NULL << TAPE_KIND_SHIFT) | (uint64_t)pos;
                node->payload = 0;
                pos += 4;
                break;
            default:
                pos = ScanNumber(data, pos, size, node);
                if (pos < 0) {
                    return -1;
                }
                break;
        }
        tape->length++;
    }
}
