/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#include <stdint.h>

static int64_t g_encodeFini;
static int64_t g_decodeFini;

int32_t __real_CJ_ZlibStreamEncodeFini(void* stream);
int32_t __real_CJ_ZlibStreamDecodeFini(void* stream);

int32_t __wrap_CJ_ZlibStreamEncodeFini(void* stream)
{
    __atomic_add_fetch(&g_encodeFini, 1, __ATOMIC_RELAXED);
    return __real_CJ_ZlibStreamEncodeFini(stream);
}

int32_t __wrap_CJ_ZlibStreamDecodeFini(void* stream)
{
    __atomic_add_fetch(&g_decodeFini, 1, __ATOMIC_RELAXED);
    return __real_CJ_ZlibStreamDecodeFini(stream);
}

int64_t TarGzipEncodeFiniCount(void)
{
    return __atomic_load_n(&g_encodeFini, __ATOMIC_RELAXED);
}

int64_t TarGzipDecodeFiniCount(void)
{
    return __atomic_load_n(&g_decodeFini, __ATOMIC_RELAXED);
}
