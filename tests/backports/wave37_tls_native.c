/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/*
 * Replaces ciphers.c when linking wave37_tls_internal_test.cj. It reports OpenSSL functions as missing on request,
 * and records which allocations of the cipher suite list are still live. Needs glibc and --wrap=CJ_TLS_DYN_CRYPTO_free.
 */
#include <limits.h>
#include <stdatomic.h>
#include <stdlib.h>
#include "api.h"
#include "opensslSymbols.h"

#define MAX_TRACKED 4096

enum { MISSING_NONE = 0, MISSING_CTX_FREE = 1, MISSING_CIPHER_NAME = 2, MISSING_CTX_FREE_AND_CRYPTO_FREE = 3 };

extern void __libc_free(void* ptr);
extern void __real_CJ_TLS_DYN_CRYPTO_free(void* str, DynMsg* dynMsg);

static int g_missing;
static atomic_int g_tracked;
static _Atomic(void*) g_live[MAX_TRACKED];

static void* Track(void* ptr)
{
    if (ptr != NULL) {
        int index = atomic_fetch_add(&g_tracked, 1);
        if (index >= MAX_TRACKED) {
            abort();
        }
        atomic_store(&g_live[index], ptr);
    }
    return ptr;
}

/* Takes precedence over free in libc, so that it also sees calls from Cangjie and libcrypto. */
void free(void* ptr)
{
    int count = ptr == NULL ? 0 : atomic_load(&g_tracked);
    for (int i = 0; i < count; i++) {
        void* expected = ptr;
        if (atomic_compare_exchange_strong(&g_live[i], &expected, NULL)) {
            break;
        }
    }
    __libc_free(ptr);
}

extern void CJ_Wave37Reset(int missing)
{
    int count = atomic_exchange(&g_tracked, 0);
    for (int i = 0; i < count; i++) {
        atomic_store(&g_live[i], NULL);
    }
    g_missing = missing;
}

extern int CJ_Wave37Tracked(void)
{
    return atomic_load(&g_tracked);
}

extern int CJ_Wave37Live(void)
{
    int live = 0;
    int count = atomic_load(&g_tracked);
    for (int i = 0; i < count; i++) {
        live += atomic_load(&g_live[i]) != NULL;
    }
    return live;
}

static void ReportMissing(DynMsg* dynMsg, const char* name)
{
    dynMsg->found = false;
    dynMsg->funcName = name;
}

static void* Wave37Malloc(size_t size)
{
    return Track(malloc(size));
}

static char* Wave37Strdup(const char* str, DynMsg* dynMsg)
{
    return Track(DYN_OPENSSL_strdup(str, dynMsg));
}

static const char* Wave37CipherName(const SSL_CIPHER* cipher, DynMsg* dynMsg)
{
    if (g_missing == MISSING_CIPHER_NAME) {
        ReportMissing(dynMsg, "SSL_CIPHER_get_name");
        return NULL;
    }
    return DYN_SSL_CIPHER_get_name(cipher, dynMsg);
}

static void Wave37CtxFree(SSL_CTX* ctx, DynMsg* dynMsg)
{
    DYN_SSL_CTX_free(ctx, dynMsg);
    if (g_missing == MISSING_CTX_FREE || g_missing == MISSING_CTX_FREE_AND_CRYPTO_FREE) {
        ReportMissing(dynMsg, "SSL_CTX_free");
    }
}

void __wrap_CJ_TLS_DYN_CRYPTO_free(void* str, DynMsg* dynMsg)
{
    if (g_missing == MISSING_CTX_FREE_AND_CRYPTO_FREE) {
        ReportMissing(dynMsg, "CRYPTO_free");
        return;
    }
    __real_CJ_TLS_DYN_CRYPTO_free(str, dynMsg);
}

#define malloc Wave37Malloc
#define DYN_OPENSSL_strdup Wave37Strdup
#define DYN_SSL_CIPHER_get_name Wave37CipherName
#define DYN_SSL_CTX_free Wave37CtxFree
#include "ciphers.c"
