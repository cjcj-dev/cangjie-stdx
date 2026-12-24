/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#ifndef STDX_CRYPTO_DIGEST_WASM_H
#define STDX_CRYPTO_DIGEST_WASM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/*
 * These declarations follow the foreign functions in ../native.cj, not the OpenSSL headers.
 * WebAssembly checks signatures at link time and a mismatch traps at run time, so integer
 * widths must match exactly: Int64 is int64_t, UIntNative is size_t and Int32 is int.
 */

/* Same layout as DynMsg in ../native.cj and dynamicLoader/opensslSymbols.h. */
typedef struct DynMsg {
    bool found;
    const char* funcName;
} DynMsg;

/* Sizes in bytes of the contexts that ../native.cj allocates. */
#define MD5_STRUCT_SIZE 92
#define SHA1_STRUCT_SIZE 96
#define SHA256_STRUCT_SIZE 112
#define SHA512_STRUCT_SIZE 280

DynMsg* MallocDynMsg(void);
void FreeDynMsg(DynMsg* dynMsgPtr);
int DYN_CRYPTO_memcmp(const void* a, const void* b, size_t len, DynMsg* dynMsg);

int DYN_MD5_Init(void* ctx, DynMsg* dynMsg);
int DYN_MD5_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg);
int DYN_MD5_Final(unsigned char* md, void* ctx, DynMsg* dynMsg);

int DYN_SHA1_Init(void* ctx, DynMsg* dynMsg);
int DYN_SHA1_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg);
int DYN_SHA1_Final(unsigned char* md, void* ctx, DynMsg* dynMsg);

int DYN_SHA224_Init(void* ctx, DynMsg* dynMsg);
int DYN_SHA224_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg);
int DYN_SHA224_Final(unsigned char* md, void* ctx, DynMsg* dynMsg);

int DYN_SHA256_Init(void* ctx, DynMsg* dynMsg);
int DYN_SHA256_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg);
int DYN_SHA256_Final(unsigned char* md, void* ctx, DynMsg* dynMsg);

int DYN_SHA384_Init(void* ctx, DynMsg* dynMsg);
int DYN_SHA384_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg);
int DYN_SHA384_Final(unsigned char* md, void* ctx, DynMsg* dynMsg);

int DYN_SHA512_Init(void* ctx, DynMsg* dynMsg);
int DYN_SHA512_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg);
int DYN_SHA512_Final(unsigned char* md, void* ctx, DynMsg* dynMsg);

const void* DYN_EVP_sm3(DynMsg* dynMsg);
const void* DYN_EVP_get_digestbyname(const char* name, DynMsg* dynMsg);

void* DYN_EVP_MD_CTX_new(DynMsg* dynMsg);
int DYN_EVP_DigestInit_ex(void* ctx, const void* type, void* impl, DynMsg* dynMsg);
int DYN_EVP_DigestUpdate(void* ctx, const void* data, int64_t len, DynMsg* dynMsg);
int DYN_EVP_DigestFinal_ex(void* ctx, unsigned char* md, unsigned int* len, DynMsg* dynMsg);
void DYN_EVP_MD_CTX_free(void* ctx, DynMsg* dynMsg);

void* DYN_HMAC_CTX_new(DynMsg* dynMsg);
int DYN_HMAC_Init_ex(void* ctx, const void* key, int len, const void* md, void* impl, DynMsg* dynMsg);
int DYN_HMAC_Update(void* ctx, const unsigned char* data, size_t len, DynMsg* dynMsg);
int DYN_HMAC_Final(void* ctx, unsigned char* md, unsigned int* len, DynMsg* dynMsg);
void DYN_HMAC_CTX_free(void* ctx, DynMsg* dynMsg);

#endif
