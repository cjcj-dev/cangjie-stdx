/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

#ifndef STDX_CRYPTO_CRYPTO_WASM_H
#define STDX_CRYPTO_CRYPTO_WASM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/*
 * These declarations follow the foreign functions in ../secure_random.cj and ../sm4.cj, not the
 * OpenSSL headers. WebAssembly checks signatures at link time and a mismatch traps at run time, so
 * integer widths must match exactly: Int64 is int64_t and Int32 is int.
 */

/* Same layout as DynMsg in ../secure_random.cj and dynamicLoader/opensslSymbols.h. */
typedef struct DynMsg {
    bool found;
    const char* funcName;
} DynMsg;

/* Values of EVP_CTRL_AEAD_* in openssl/evp.h. */
#define CTRL_AEAD_SET_IV_LENGTH 9
#define CTRL_AEAD_GET_TAG 16
#define CTRL_AEAD_SET_TAG 17

DynMsg* MallocDynMsg(void);
void FreeDynMsg(DynMsg* dynMsgPtr);

int DYN_RAND_bytes(unsigned char* buf, int len, DynMsg* dynMsg);
int DYN_RAND_priv_bytes(unsigned char* buf, int len, DynMsg* dynMsg);

const void* DYN_EVP_sm4_ecb(DynMsg* dynMsg);
const void* DYN_EVP_sm4_cbc(DynMsg* dynMsg);
const void* DYN_EVP_sm4_ctr(DynMsg* dynMsg);
const void* DYN_EVP_sm4_ofb(DynMsg* dynMsg);
const void* DYN_EVP_sm4_cfb(DynMsg* dynMsg);
const void* DYN_EVP_CIPHER_fetch(void* libCtx, const char* algorithm, const char* properties, DynMsg* dynMsg);
void DYN_EVP_CIPHER_free(void* cipher, DynMsg* dynMsg);

void* DYN_EVP_CIPHER_CTX_new(DynMsg* dynMsg);
void DYN_EVP_CIPHER_CTX_free(void* ctx, DynMsg* dynMsg);
int DYN_EVP_CIPHER_CTX_set_padding(void* ctx, int64_t padding, DynMsg* dynMsg);
int DYN_EVP_CIPHER_CTX_ctrl(void* ctx, int type, int arg, void* ptr, DynMsg* dynMsg);

int DYN_EVP_EncryptInit_ex(void* ctx, const void* cipher, void* impl, const unsigned char* key,
    const unsigned char* iv, DynMsg* dynMsg);
int DYN_EVP_EncryptUpdate(void* ctx, unsigned char* out, int* outLen, const unsigned char* in, int64_t inLen,
    DynMsg* dynMsg);
int DYN_EVP_EncryptFinal_ex(void* ctx, unsigned char* out, int* outLen, DynMsg* dynMsg);

int DYN_EVP_DecryptInit_ex(void* ctx, const void* cipher, void* impl, const unsigned char* key,
    const unsigned char* iv, DynMsg* dynMsg);
int DYN_EVP_DecryptUpdate(void* ctx, unsigned char* out, int* outLen, const unsigned char* in, int64_t inLen,
    DynMsg* dynMsg);
int DYN_EVP_DecryptFinal_ex(void* ctx, unsigned char* out, int* outLen, DynMsg* dynMsg);

#endif
