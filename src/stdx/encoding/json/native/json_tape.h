/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#ifndef JSON_TAPE_H
#define JSON_TAPE_H

#include <stdint.h>

/*
 * One tape node is 16 bytes: { uint64_t head; uint64_t payload; }.
 *
 *   head    bits  0..31  source offset of the value (strings: first byte after the quote)
 *           bits 32..35  node kind
 *           bit  36      string contains at least one escape sequence
 *           bits 40..63  object shape id (0 means the object has no shape)
 *   payload STRING/KEY   raw byte length between the quotes
 *           INT          two's complement Int64
 *           FLOAT        IEEE-754 binary64 bits
 *           ARRAY/OBJECT low half: index one past the last descendant; high half: element/member count
 */
enum {
    TAPE_NULL = 0,
    TAPE_FALSE = 1,
    TAPE_TRUE = 2,
    TAPE_INT = 3,
    TAPE_FLOAT = 4,
    TAPE_STRING = 5,
    TAPE_ARRAY = 6,
    TAPE_OBJECT = 7
};

typedef struct CjJsonTape CjJsonTape;

/* Returns NULL when the document is too large for 32-bit offsets or memory is exhausted. */
CjJsonTape* CJ_JSON_TapeCreate(int64_t size);

/*
 * Scans until the document ends or a bounded amount of work is done, so a caller can reach a
 * safepoint between slices. Returns 1 when complete, 0 to be called again, and -1 when the
 * document must be handled by the general parser (malformed input or non-RFC number syntax).
 */
int64_t CJ_JSON_TapeScan(CjJsonTape* tape, const uint8_t* data, int64_t size);

const uint64_t* CJ_JSON_TapeNodes(CjJsonTape* tape);
int64_t CJ_JSON_TapeLength(CjJsonTape* tape);
/* target must hold 2 * CJ_JSON_TapeLength(tape) words. */
void CJ_JSON_TapeCopy(CjJsonTape* tape, uint64_t* target);
void CJ_JSON_TapeDestroy(CjJsonTape* tape);

#endif
