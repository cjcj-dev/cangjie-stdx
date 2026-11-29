/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#include <assert.h>
#include <string.h>

#include "json_string_escape.h"
#include "opensslSymbols.h"
#include "utf8_fix.h"

int main(int argc, char** argv)
{
    DynMsg msg = {true, NULL};
    if (argc == 2 && strcmp(argv[1], "missing") == 0) {
        /* Run in a fresh process with an unavailable configured OpenSSL pair. */
        assert(DYN_BN_clear(NULL, &msg) == 0);
        assert(!msg.found && strcmp(msg.funcName, "BN_clear") == 0);
        return 0;
    }
    assert(argc == 1);
    BIGNUM* value = NULL;
    assert(DYN_BN_hex2bn(&value, "FF", &msg) == 2 && msg.found);
    assert(DYN_BN_num_bits(value, &msg) == 8);
    assert(DYN_BN_clear(value, &msg) == 1 && msg.found);
    assert(DYN_BN_num_bits(value, &msg) == 0);
    DYN_BN_free(value, &msg);

    uint8_t bytes[] = {0xff, 0xc2, 0xff, 0xc2};
    const uint8_t expected[] = {0x7f, 0xc2, 0xbf, 0xc2};
    assert(CJ_fix_to_utf8(bytes, sizeof(bytes)) == 3);
    assert(memcmp(bytes, expected, sizeof(expected)) == 0);

    uint8_t digits[21] = {0};
    assert(CJ_JSON_WriteBufferAppendUint(digits, UINT64_MAX) == 20);
    assert(strcmp((char*)digits, "18446744073709551615") == 0);
    assert(CJ_JSON_WriteBufferAppendInt(digits, INT64_MIN) == 20);
    assert(strcmp((char*)digits, "-9223372036854775808") == 0);
    assert(CJ_JSON_WriteBufferAppendUint(digits, 0) == 1 && digits[0] == '0');
    return 0;
}
