/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/* Replaces der_cert.c when linking extended_key_usage_der_internal_test.cj, and makes its allocations fail on request. */
#include <stdbool.h>
#include <stdlib.h>

static bool g_failMalloc;

static void* TestDerMalloc(size_t size)
{
    return g_failMalloc ? NULL : malloc(size);
}

extern void CJ_TestDerFailMalloc(bool fail)
{
    g_failMalloc = fail;
}

#define malloc TestDerMalloc
#include "der_cert.c"
