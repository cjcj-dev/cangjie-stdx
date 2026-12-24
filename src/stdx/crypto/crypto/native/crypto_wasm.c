/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/*
 * SecureRandom and SM4 for WebAssembly, where OpenSSL cannot be loaded. This file provides the
 * functions that ../secure_random.cj and ../sm4.cj import, with the return values and streaming
 * behaviour of their OpenSSL counterparts: 1 on success and 0 on failure.
 *
 * SM4 follows GB/T 32907-2016. ECB, CBC, CFB, OFB and CTR follow NIST SP 800-38A and GCM follows
 * SP 800-38D. Memory accesses and branches do not depend on keys or plaintext.
 */

/* Makes getentropy visible when compiling with -std=c99. */
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif

#include "crypto_wasm.h"

#if defined(__wasm__) && !defined(__wasi__)
/* This target has no libc headers. The module still links an allocator and the byte operations. */
extern void* malloc(size_t size);
extern void free(void* ptr);
extern void* memcpy(void* dest, const void* src, size_t size);
extern void* memset(void* dest, int byte, size_t size);
extern int strcmp(const char* left, const char* right);

/* JavaScript hosts supply the WASI entropy function, as they do for the standard library. */
__attribute__((import_module("wasi_snapshot_preview1"), import_name("random_get")))
extern int32_t HostRandomGet(uint8_t* buf, size_t size);
#define ENTROPY_FUNCTION "random_get"
#else
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#define ENTROPY_FUNCTION "getentropy"
#endif

/* The digest library and opensslSymbols.c define these too. Weak definitions can be linked together. */
#if defined(__GNUC__) || defined(__clang__)
#define SHARED_HELPER __attribute__((weak))
#else
#define SHARED_HELPER
#endif

/* POSIX limits getentropy to 256 bytes. Web Crypto also has a limit, which is larger. */
#define MAX_ENTROPY_REQUEST 256

#define SM4_BLOCK_SIZE 16
#define SM4_ROUNDS 32
#define SBOX_ROW_SIZE 8
#define SBOX_ROWS 32

#define GCM_TAG_SIZE 16
#define GCM_DEFAULT_NONCE_SIZE 12
#define GCM_MAX_NONCE_SIZE 128                          /* the same limit as OpenSSL */
#define GCM_MAX_AAD_SIZE ((uint64_t)1 << 61)            /* bytes */
#define GCM_MAX_TEXT_SIZE (((uint64_t)1 << 36) - 32)    /* bytes */

typedef enum CipherMode {
    MODE_ECB,
    MODE_CBC,
    MODE_CTR,
    MODE_OFB,
    MODE_CFB,
    MODE_GCM
} CipherMode;

typedef struct Cipher {
    const char* name;
    CipherMode mode;
} Cipher;

typedef enum GcmState {
    GCM_NEEDS_NONCE,
    GCM_READY,   /* the nonce is set and nothing has been processed */
    GCM_AAD,
    GCM_TEXT
} GcmState;

typedef struct GcmContext {
    GcmState state;
    uint8_t nonce[GCM_MAX_NONCE_SIZE];
    size_t nonceSize;
    uint8_t hashKey[SM4_BLOCK_SIZE];
    uint8_t hash[SM4_BLOCK_SIZE];
    size_t hashUsed; /* bytes absorbed into the current GHASH block */
    uint8_t tagMask[SM4_BLOCK_SIZE];
    uint64_t aadSize;
    uint64_t textSize;
    uint8_t tag[GCM_TAG_SIZE]; /* the result when encrypting, the expected tag when decrypting */
    size_t tagSize;            /* 0 when there is no tag */
} GcmContext;

typedef struct CipherContext {
    const Cipher* cipher;
    bool encrypting;
    bool padding;
    bool hasKey;
    bool hasIv;
    uint32_t roundKeys[SM4_ROUNDS];
    uint8_t initialIv[SM4_BLOCK_SIZE];
    uint8_t iv[SM4_BLOCK_SIZE]; /* the chaining value, or the next counter */
    uint8_t keystream[SM4_BLOCK_SIZE];
    size_t keystreamUsed; /* 0 when the next byte needs a new keystream block */
    uint8_t pending[SM4_BLOCK_SIZE];
    size_t pendingSize;
    GcmContext gcm;
} CipherContext;

static const Cipher CIPHERS[] = {
    {"SM4-ECB", MODE_ECB},
    {"SM4-CBC", MODE_CBC},
    {"SM4-CTR", MODE_CTR},
    {"SM4-OFB", MODE_OFB},
    {"SM4-CFB", MODE_CFB},
    {"SM4-GCM", MODE_GCM}
};

/**============= Helpers =============*/

static uint32_t RotateLeft32(uint32_t value, unsigned int count)
{
    return (value << count) | (value >> (32U - count));
}

static uint32_t LoadBig32(const uint8_t* bytes)
{
    return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) | ((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
}

static uint64_t LoadBig64(const uint8_t* bytes)
{
    return ((uint64_t)LoadBig32(bytes) << 32) | LoadBig32(bytes + 4);
}

static uint64_t LoadLittle64(const uint8_t* bytes)
{
    return (uint64_t)bytes[0] | ((uint64_t)bytes[1] << 8) | ((uint64_t)bytes[2] << 16) | ((uint64_t)bytes[3] << 24) |
        ((uint64_t)bytes[4] << 32) | ((uint64_t)bytes[5] << 40) | ((uint64_t)bytes[6] << 48) |
        ((uint64_t)bytes[7] << 56);
}

static void StoreBig32(uint8_t* bytes, uint32_t value)
{
    bytes[0] = (uint8_t)(value >> 24);
    bytes[1] = (uint8_t)(value >> 16);
    bytes[2] = (uint8_t)(value >> 8);
    bytes[3] = (uint8_t)value;
}

static void StoreBig64(uint8_t* bytes, uint64_t value)
{
    StoreBig32(bytes, (uint32_t)(value >> 32));
    StoreBig32(bytes + 4, (uint32_t)value);
}

static void XorBlock(uint8_t* target, const uint8_t* source)
{
    size_t i;
    for (i = 0; i < SM4_BLOCK_SIZE; i++) {
        target[i] ^= source[i];
    }
}

/* Writes through a volatile pointer so that the compiler cannot drop the store. */
static void Wipe(void* memory, size_t size)
{
    volatile uint8_t* bytes = (volatile uint8_t*)memory;
    while (size > 0) {
        *bytes++ = 0;
        size--;
    }
}

/* Adds one to the last `size` bytes of a block, read as a big-endian number. */
static void IncrementCounter(uint8_t* block, size_t size)
{
    uint32_t carry = 1;
    size_t i;
    for (i = 0; i < size; i++) {
        uint8_t* byte = &block[SM4_BLOCK_SIZE - 1 - i];
        carry += *byte;
        *byte = (uint8_t)carry;
        carry >>= 8;
    }
}

static void MarkFound(DynMsg* dynMsg)
{
    if (dynMsg != NULL) {
        dynMsg->found = true;
        dynMsg->funcName = NULL;
    }
}

/**============= Random bytes =============*/

static bool ReadEntropy(uint8_t* buf, size_t size)
{
#if defined(__wasm__) && !defined(__wasi__)
    return HostRandomGet(buf, size) == 0;
#else
    return getentropy(buf, size) == 0;
#endif
}

static int RandomBytes(unsigned char* buf, int len, DynMsg* dynMsg)
{
    size_t remaining;

    MarkFound(dynMsg);
    if (len == 0) {
        return 1;
    }
    if (buf == NULL || len < 0) {
        return 0;
    }
    remaining = (size_t)len;
    while (remaining > 0) {
        size_t size = remaining < MAX_ENTROPY_REQUEST ? remaining : MAX_ENTROPY_REQUEST;
        if (!ReadEntropy(buf, size)) {
            if (dynMsg != NULL) {
                dynMsg->found = false;
                dynMsg->funcName = ENTROPY_FUNCTION;
            }
            return 0;
        }
        buf += size;
        remaining -= size;
    }
    return 1;
}

/**============= SM4 block cipher =============*/

static const uint8_t SBOX[SBOX_ROWS * SBOX_ROW_SIZE] = {
    0xd6, 0x90, 0xe9, 0xfe, 0xcc, 0xe1, 0x3d, 0xb7, 0x16, 0xb6, 0x14, 0xc2, 0x28, 0xfb, 0x2c, 0x05,
    0x2b, 0x67, 0x9a, 0x76, 0x2a, 0xbe, 0x04, 0xc3, 0xaa, 0x44, 0x13, 0x26, 0x49, 0x86, 0x06, 0x99,
    0x9c, 0x42, 0x50, 0xf4, 0x91, 0xef, 0x98, 0x7a, 0x33, 0x54, 0x0b, 0x43, 0xed, 0xcf, 0xac, 0x62,
    0xe4, 0xb3, 0x1c, 0xa9, 0xc9, 0x08, 0xe8, 0x95, 0x80, 0xdf, 0x94, 0xfa, 0x75, 0x8f, 0x3f, 0xa6,
    0x47, 0x07, 0xa7, 0xfc, 0xf3, 0x73, 0x17, 0xba, 0x83, 0x59, 0x3c, 0x19, 0xe6, 0x85, 0x4f, 0xa8,
    0x68, 0x6b, 0x81, 0xb2, 0x71, 0x64, 0xda, 0x8b, 0xf8, 0xeb, 0x0f, 0x4b, 0x70, 0x56, 0x9d, 0x35,
    0x1e, 0x24, 0x0e, 0x5e, 0x63, 0x58, 0xd1, 0xa2, 0x25, 0x22, 0x7c, 0x3b, 0x01, 0x21, 0x78, 0x87,
    0xd4, 0x00, 0x46, 0x57, 0x9f, 0xd3, 0x27, 0x52, 0x4c, 0x36, 0x02, 0xe7, 0xa0, 0xc4, 0xc8, 0x9e,
    0xea, 0xbf, 0x8a, 0xd2, 0x40, 0xc7, 0x38, 0xb5, 0xa3, 0xf7, 0xf2, 0xce, 0xf9, 0x61, 0x15, 0xa1,
    0xe0, 0xae, 0x5d, 0xa4, 0x9b, 0x34, 0x1a, 0x55, 0xad, 0x93, 0x32, 0x30, 0xf5, 0x8c, 0xb1, 0xe3,
    0x1d, 0xf6, 0xe2, 0x2e, 0x82, 0x66, 0xca, 0x60, 0xc0, 0x29, 0x23, 0xab, 0x0d, 0x53, 0x4e, 0x6f,
    0xd5, 0xdb, 0x37, 0x45, 0xde, 0xfd, 0x8e, 0x2f, 0x03, 0xff, 0x6a, 0x72, 0x6d, 0x6c, 0x5b, 0x51,
    0x8d, 0x1b, 0xaf, 0x92, 0xbb, 0xdd, 0xbc, 0x7f, 0x11, 0xd9, 0x5c, 0x41, 0x1f, 0x10, 0x5a, 0xd8,
    0x0a, 0xc1, 0x31, 0x88, 0xa5, 0xcd, 0x7b, 0xbd, 0x2d, 0x74, 0xd0, 0x12, 0xb8, 0xe5, 0xb4, 0xb0,
    0x89, 0x69, 0x97, 0x4a, 0x0c, 0x96, 0x77, 0x7e, 0x65, 0xb9, 0xf1, 0x09, 0xc5, 0x6e, 0xc6, 0x84,
    0x18, 0xf0, 0x7d, 0xec, 0x3a, 0xdc, 0x4d, 0x20, 0x79, 0xee, 0x5f, 0x3e, 0xd7, 0xcb, 0x39, 0x48
};

static const uint32_t FK[4] = {0xa3b1bac6U, 0x56aa3350U, 0x677d9197U, 0xb27022dcU};

/*
 * The transformation tau: replaces each byte of the word with its S-box entry. Reads the whole table
 * and keeps the wanted rows, because an index that depends on the key would leak through the cache.
 */
static uint32_t Tau(uint32_t word)
{
    uint64_t rows[4] = {0, 0, 0, 0};
    uint32_t result = 0;
    uint32_t row;
    unsigned int i;

    for (row = 0; row < SBOX_ROWS; row++) {
        uint64_t entries = LoadLittle64(SBOX + row * SBOX_ROW_SIZE);
        for (i = 0; i < 4; i++) {
            uint32_t difference = ((word >> (8 * i + 3)) & 31U) ^ row;
            uint64_t mask = (uint64_t)0 - ((difference - 1U) >> 31); /* all ones when the row matches */
            rows[i] |= entries & mask;
        }
    }
    for (i = 0; i < 4; i++) {
        uint32_t column = (word >> (8 * i)) & 7U;
        result |= (uint32_t)((rows[i] >> (8 * column)) & 0xffU) << (8 * i);
    }
    return result;
}

static void ExpandKey(uint32_t* roundKeys, const uint8_t* key)
{
    uint32_t k[4];
    uint32_t i;
    uint32_t j;

    for (i = 0; i < 4; i++) {
        k[i] = LoadBig32(key + 4 * i) ^ FK[i];
    }
    for (i = 0; i < SM4_ROUNDS; i++) {
        uint32_t ck = 0;
        uint32_t t;
        for (j = 0; j < 4; j++) {
            ck = (ck << 8) | (((4 * i + j) * 7) & 0xffU);
        }
        t = Tau(k[1] ^ k[2] ^ k[3] ^ ck);
        t = k[0] ^ t ^ RotateLeft32(t, 13) ^ RotateLeft32(t, 23);
        k[0] = k[1];
        k[1] = k[2];
        k[2] = k[3];
        k[3] = t;
        roundKeys[i] = t;
    }
    Wipe(k, sizeof(k));
}

/* Decryption is encryption with the round keys in reverse order. `in` and `out` may be the same. */
static void CryptBlock(const uint32_t* roundKeys, bool encrypting, const uint8_t* in, uint8_t* out)
{
    uint32_t x[4];
    size_t i;

    for (i = 0; i < 4; i++) {
        x[i] = LoadBig32(in + 4 * i);
    }
    for (i = 0; i < SM4_ROUNDS; i++) {
        uint32_t t = Tau(x[1] ^ x[2] ^ x[3] ^ roundKeys[encrypting ? i : SM4_ROUNDS - 1 - i]);
        t = x[0] ^ t ^ RotateLeft32(t, 2) ^ RotateLeft32(t, 10) ^ RotateLeft32(t, 18) ^ RotateLeft32(t, 24);
        x[0] = x[1];
        x[1] = x[2];
        x[2] = x[3];
        x[3] = t;
    }
    for (i = 0; i < 4; i++) {
        StoreBig32(out + 4 * i, x[3 - i]);
    }
}

static void EncryptBlock(const CipherContext* ctx, const uint8_t* in, uint8_t* out)
{
    CryptBlock(ctx->roundKeys, true, in, out);
}

/**============= ECB and CBC =============*/

/* Encrypts or decrypts the pending block and empties it. */
static void FlushPending(CipherContext* ctx, uint8_t* out)
{
    uint8_t result[SM4_BLOCK_SIZE];

    if (ctx->cipher->mode == MODE_ECB) {
        CryptBlock(ctx->roundKeys, ctx->encrypting, ctx->pending, result);
    } else if (ctx->encrypting) {
        XorBlock(ctx->pending, ctx->iv);
        EncryptBlock(ctx, ctx->pending, result);
        memcpy(ctx->iv, result, SM4_BLOCK_SIZE);
    } else {
        CryptBlock(ctx->roundKeys, false, ctx->pending, result);
        XorBlock(result, ctx->iv);
        memcpy(ctx->iv, ctx->pending, SM4_BLOCK_SIZE);
    }
    ctx->pendingSize = 0;
    memcpy(out, result, SM4_BLOCK_SIZE);
    Wipe(result, sizeof(result));
}

static size_t UpdateBlocks(CipherContext* ctx, uint8_t* out, const uint8_t* in, size_t size)
{
    /* The last block may be padding, which only the final call can check and remove. */
    bool keepLastBlock = !ctx->encrypting && ctx->padding;
    size_t written = 0;

    while (size > 0) {
        size_t taken;
        if (ctx->pendingSize == SM4_BLOCK_SIZE) {
            FlushPending(ctx, out + written);
            written += SM4_BLOCK_SIZE;
        }
        taken = SM4_BLOCK_SIZE - ctx->pendingSize;
        if (taken > size) {
            taken = size;
        }
        memcpy(ctx->pending + ctx->pendingSize, in, taken);
        ctx->pendingSize += taken;
        in += taken;
        size -= taken;
        if (ctx->pendingSize == SM4_BLOCK_SIZE && !keepLastBlock) {
            FlushPending(ctx, out + written);
            written += SM4_BLOCK_SIZE;
        }
    }
    return written;
}

/* Returns the PKCS#7 padding size, or 0 when the padding is invalid. Does not reveal which byte is wrong. */
static size_t CheckPadding(const uint8_t* block)
{
    uint32_t size = block[SM4_BLOCK_SIZE - 1];
    uint32_t bad = (SM4_BLOCK_SIZE - size) >> 31; /* 1 when size > 16; a size of 0 is returned as it is */
    uint32_t i;

    for (i = 0; i < SM4_BLOCK_SIZE; i++) {
        uint32_t inPadding = 0U - ((i - size) >> 31); /* all ones when i < size */
        bad |= inPadding & (block[SM4_BLOCK_SIZE - 1 - i] ^ size);
    }
    return size & (0U - ((bad - 1U) >> 31));
}

static int FinishBlocks(CipherContext* ctx, uint8_t* out, int* outLen)
{
    uint8_t block[SM4_BLOCK_SIZE];
    size_t size = SM4_BLOCK_SIZE;

    if (ctx->padding && ctx->encrypting) {
        size_t paddingSize = SM4_BLOCK_SIZE - ctx->pendingSize;
        memset(ctx->pending + ctx->pendingSize, (int)paddingSize, paddingSize);
        ctx->pendingSize = SM4_BLOCK_SIZE;
    } else if (!ctx->padding && ctx->pendingSize == 0) {
        return 1;
    }
    if (ctx->pendingSize != SM4_BLOCK_SIZE || out == NULL) {
        return 0;
    }

    FlushPending(ctx, block);
    if (ctx->padding && !ctx->encrypting) {
        size_t paddingSize = CheckPadding(block);
        if (paddingSize == 0) {
            Wipe(block, sizeof(block));
            return 0;
        }
        size -= paddingSize;
    }
    memcpy(out, block, size);
    Wipe(block, sizeof(block));
    *outLen = (int)size;
    return 1;
}

/**============= CTR, OFB and CFB =============*/

/* `counterSize` is the number of counter bytes that wrap around: 16 for CTR and 4 for GCM. */
static void UpdateCounter(CipherContext* ctx, size_t counterSize, uint8_t* out, const uint8_t* in, size_t size)
{
    size_t i;
    for (i = 0; i < size; i++) {
        if (ctx->keystreamUsed == 0) {
            EncryptBlock(ctx, ctx->iv, ctx->keystream);
            IncrementCounter(ctx->iv, counterSize);
        }
        out[i] = in[i] ^ ctx->keystream[ctx->keystreamUsed];
        ctx->keystreamUsed = (ctx->keystreamUsed + 1) % SM4_BLOCK_SIZE;
    }
}

/* Encrypts the chaining value, then feeds back the keystream (OFB) or the ciphertext (CFB). */
static void UpdateFeedback(CipherContext* ctx, uint8_t* out, const uint8_t* in, size_t size)
{
    size_t i;
    for (i = 0; i < size; i++) {
        uint8_t* feedback = &ctx->iv[ctx->keystreamUsed];
        uint8_t input = in[i];
        uint8_t output;
        if (ctx->keystreamUsed == 0) {
            EncryptBlock(ctx, ctx->iv, ctx->iv);
        }
        output = input ^ *feedback;
        if (ctx->cipher->mode == MODE_CFB) {
            *feedback = ctx->encrypting ? output : input;
        }
        out[i] = output;
        ctx->keystreamUsed = (ctx->keystreamUsed + 1) % SM4_BLOCK_SIZE;
    }
}

/**============= GCM =============*/

/* Multiplies the hash by the hash key in GF(2^128), where the first bit is the coefficient of x^0. */
static void MultiplyHash(GcmContext* gcm)
{
    uint64_t factor[2];
    uint64_t high = 0;
    uint64_t low = 0;
    uint64_t keyHigh = LoadBig64(gcm->hashKey);
    uint64_t keyLow = LoadBig64(gcm->hashKey + 8);
    unsigned int i;

    factor[0] = LoadBig64(gcm->hash);
    factor[1] = LoadBig64(gcm->hash + 8);
    for (i = 0; i < 128; i++) {
        uint64_t selected = (uint64_t)0 - ((factor[i / 64] >> (63 - i % 64)) & 1);
        uint64_t reduction = ((uint64_t)0 - (keyLow & 1)) & 0xe100000000000000ULL;
        high ^= keyHigh & selected;
        low ^= keyLow & selected;
        keyLow = (keyLow >> 1) | (keyHigh << 63);
        keyHigh = (keyHigh >> 1) ^ reduction;
    }
    StoreBig64(gcm->hash, high);
    StoreBig64(gcm->hash + 8, low);
}

static void HashBytes(GcmContext* gcm, const uint8_t* data, size_t size)
{
    size_t i;
    for (i = 0; i < size; i++) {
        gcm->hash[gcm->hashUsed] ^= data[i];
        gcm->hashUsed++;
        if (gcm->hashUsed == SM4_BLOCK_SIZE) {
            MultiplyHash(gcm);
            gcm->hashUsed = 0;
        }
    }
}

/* Completes the current GHASH block with zeros. */
static void PadHash(GcmContext* gcm)
{
    if (gcm->hashUsed > 0) {
        MultiplyHash(gcm);
        gcm->hashUsed = 0;
    }
}

/* Completes the hash with a block that holds two sizes, which are given in bytes and hashed in bits. */
static void FinishHash(GcmContext* gcm, uint64_t firstSize, uint64_t secondSize)
{
    uint8_t sizes[SM4_BLOCK_SIZE];
    PadHash(gcm);
    StoreBig64(sizes, firstSize * 8);
    StoreBig64(sizes + 8, secondSize * 8);
    HashBytes(gcm, sizes, sizeof(sizes));
}

/* Derives the hash key, the first counter and the tag mask once both the key and the nonce are set. */
static void StartGcm(CipherContext* ctx)
{
    GcmContext* gcm = &ctx->gcm;

    memset(gcm->hashKey, 0, sizeof(gcm->hashKey));
    EncryptBlock(ctx, gcm->hashKey, gcm->hashKey);
    memset(gcm->hash, 0, sizeof(gcm->hash));
    gcm->hashUsed = 0;
    if (gcm->nonceSize == GCM_DEFAULT_NONCE_SIZE) {
        memset(ctx->iv, 0, sizeof(ctx->iv));
        memcpy(ctx->iv, gcm->nonce, GCM_DEFAULT_NONCE_SIZE);
        ctx->iv[SM4_BLOCK_SIZE - 1] = 1;
    } else {
        HashBytes(gcm, gcm->nonce, gcm->nonceSize);
        FinishHash(gcm, 0, gcm->nonceSize);
        memcpy(ctx->iv, gcm->hash, sizeof(ctx->iv));
        memset(gcm->hash, 0, sizeof(gcm->hash));
    }
    EncryptBlock(ctx, ctx->iv, gcm->tagMask);
    IncrementCounter(ctx->iv, sizeof(uint32_t));
    ctx->keystreamUsed = 0;
    gcm->aadSize = 0;
    gcm->textSize = 0;
    gcm->state = GCM_AAD;
}

static bool UpdateGcm(CipherContext* ctx, uint8_t* out, const uint8_t* in, size_t size)
{
    GcmContext* gcm = &ctx->gcm;

    if (gcm->state == GCM_READY) {
        StartGcm(ctx);
    }
    if (out == NULL) {
        if (gcm->state != GCM_AAD || size > GCM_MAX_AAD_SIZE - gcm->aadSize) {
            return false;
        }
        HashBytes(gcm, in, size);
        gcm->aadSize += size;
        return true;
    }
    if (size > GCM_MAX_TEXT_SIZE - gcm->textSize) {
        return false;
    }
    if (gcm->state == GCM_AAD) {
        PadHash(gcm);
        gcm->state = GCM_TEXT;
    }
    if (!ctx->encrypting) {
        HashBytes(gcm, in, size);
    }
    UpdateCounter(ctx, sizeof(uint32_t), out, in, size);
    if (ctx->encrypting) {
        HashBytes(gcm, out, size);
    }
    gcm->textSize += size;
    return true;
}

static int FinishGcm(CipherContext* ctx)
{
    GcmContext* gcm = &ctx->gcm;
    uint32_t difference = 0;
    size_t i;

    if (!ctx->encrypting && gcm->tagSize == 0) {
        return 0;
    }
    if (gcm->state == GCM_READY) {
        StartGcm(ctx);
    }
    FinishHash(gcm, gcm->aadSize, gcm->textSize);
    XorBlock(gcm->hash, gcm->tagMask);
    gcm->state = GCM_NEEDS_NONCE; /* using a nonce twice would reveal the hash key */
    if (ctx->encrypting) {
        memcpy(gcm->tag, gcm->hash, GCM_TAG_SIZE);
        gcm->tagSize = GCM_TAG_SIZE;
        return 1;
    }
    for (i = 0; i < gcm->tagSize; i++) {
        difference |= (uint32_t)(gcm->tag[i] ^ gcm->hash[i]);
    }
    Wipe(gcm->hash, sizeof(gcm->hash)); /* the correct tag of a message that may be forged */
    return (int)((difference - 1U) >> 31);
}

static int ControlGcm(CipherContext* ctx, int type, int arg, void* ptr)
{
    GcmContext* gcm = &ctx->gcm;

    if (arg <= 0) {
        return 0;
    }
    if (type == CTRL_AEAD_SET_IV_LENGTH) {
        if (arg > GCM_MAX_NONCE_SIZE) {
            return 0;
        }
        if (gcm->nonceSize != (size_t)arg) {
            gcm->nonceSize = (size_t)arg;
            gcm->state = GCM_NEEDS_NONCE;
        }
        return 1;
    }
    if (ptr == NULL || arg > GCM_TAG_SIZE) {
        return 0;
    }
    if (type == CTRL_AEAD_GET_TAG && ctx->encrypting && gcm->tagSize > 0) {
        memcpy(ptr, gcm->tag, (size_t)arg);
        return 1;
    }
    if (type == CTRL_AEAD_SET_TAG && !ctx->encrypting) {
        memcpy(gcm->tag, ptr, (size_t)arg);
        gcm->tagSize = (size_t)arg;
        return 1;
    }
    return 0;
}

/**============= Cipher contexts =============*/

/* The cipher, the key and the IV may be set by separate calls, and what is NULL stays as it was. */
static int InitCipher(CipherContext* ctx, const Cipher* cipher, const uint8_t* key, const uint8_t* iv, bool encrypting)
{
    if (ctx == NULL || (cipher == NULL && ctx->cipher == NULL)) {
        return 0;
    }
    if (cipher != NULL) {
        bool padding = ctx->padding;
        Wipe(ctx, sizeof(*ctx));
        ctx->padding = padding;
        ctx->cipher = cipher;
        ctx->gcm.nonceSize = GCM_DEFAULT_NONCE_SIZE;
    }
    ctx->encrypting = encrypting;
    ctx->pendingSize = 0;
    ctx->keystreamUsed = 0;
    if (key != NULL) {
        ExpandKey(ctx->roundKeys, key);
        ctx->hasKey = true;
    }

    if (ctx->cipher->mode == MODE_GCM) {
        if (iv != NULL) {
            memcpy(ctx->gcm.nonce, iv, ctx->gcm.nonceSize);
            ctx->gcm.state = GCM_READY;
        } else if (ctx->gcm.state != GCM_READY) {
            ctx->gcm.state = GCM_NEEDS_NONCE;
        }
        if (encrypting) {
            ctx->gcm.tagSize = 0;
        }
        return 1;
    }
    /* ECB has no IV, and the caller may pass a pointer to fewer bytes than a block. */
    if (iv != NULL && ctx->cipher->mode != MODE_ECB) {
        memcpy(ctx->initialIv, iv, SM4_BLOCK_SIZE);
        ctx->hasIv = true;
    }
    /* Without a new IV, CTR goes on from the current counter and the other modes start over. */
    if (iv != NULL || ctx->cipher->mode != MODE_CTR) {
        memcpy(ctx->iv, ctx->initialIv, SM4_BLOCK_SIZE);
    }
    return 1;
}

/* Unlike OpenSSL, refuses to work with a missing IV instead of using zeros or a random one. */
static bool IsReady(const CipherContext* ctx, bool encrypting)
{
    if (ctx == NULL || ctx->cipher == NULL || ctx->encrypting != encrypting || !ctx->hasKey) {
        return false;
    }
    if (ctx->cipher->mode == MODE_GCM) {
        return ctx->gcm.state != GCM_NEEDS_NONCE;
    }
    return ctx->hasIv || ctx->cipher->mode == MODE_ECB;
}

static int UpdateCipher(CipherContext* ctx, uint8_t* out, int* outLen, const uint8_t* in, int64_t inLen,
    bool encrypting)
{
    size_t size;

    if (outLen == NULL) {
        return 0;
    }
    *outLen = 0;
    /* The output can be one block longer than the input, and its size has to fit in an int. */
    if (!IsReady(ctx, encrypting) || inLen < 0 || inLen > INT32_MAX - SM4_BLOCK_SIZE) {
        return 0;
    }
    if (inLen == 0) {
        return 1;
    }
    if (in == NULL || (out == NULL && ctx->cipher->mode != MODE_GCM)) {
        return 0;
    }

    size = (size_t)inLen;
    switch (ctx->cipher->mode) {
        case MODE_ECB:
        case MODE_CBC:
            size = UpdateBlocks(ctx, out, in, size);
            break;
        case MODE_CTR:
            UpdateCounter(ctx, SM4_BLOCK_SIZE, out, in, size);
            break;
        case MODE_OFB:
        case MODE_CFB:
            UpdateFeedback(ctx, out, in, size);
            break;
        case MODE_GCM:
            if (!UpdateGcm(ctx, out, in, size)) {
                return 0;
            }
            break;
    }
    *outLen = (int)size;
    return 1;
}

static int FinishCipher(CipherContext* ctx, uint8_t* out, int* outLen, bool encrypting)
{
    if (outLen == NULL) {
        return 0;
    }
    *outLen = 0;
    if (!IsReady(ctx, encrypting)) {
        return 0;
    }
    if (ctx->cipher->mode == MODE_GCM) {
        return FinishGcm(ctx);
    }
    if (ctx->cipher->mode == MODE_ECB || ctx->cipher->mode == MODE_CBC) {
        return FinishBlocks(ctx, out, outLen);
    }
    return 1;
}

static const Cipher* FindCipher(const char* name)
{
    size_t i;
    for (i = 0; name != NULL && i < sizeof(CIPHERS) / sizeof(CIPHERS[0]); i++) {
        if (strcmp(CIPHERS[i].name, name) == 0) {
            return &CIPHERS[i];
        }
    }
    return NULL;
}

/**============= Functions imported by secure_random.cj and sm4.cj =============*/

SHARED_HELPER DynMsg* MallocDynMsg(void)
{
    DynMsg* dynMsg = (DynMsg*)malloc(sizeof(DynMsg));
    MarkFound(dynMsg);
    return dynMsg;
}

SHARED_HELPER void FreeDynMsg(DynMsg* dynMsgPtr)
{
    free(dynMsgPtr);
}

int DYN_RAND_bytes(unsigned char* buf, int len, DynMsg* dynMsg)
{
    return RandomBytes(buf, len, dynMsg);
}

int DYN_RAND_priv_bytes(unsigned char* buf, int len, DynMsg* dynMsg)
{
    return RandomBytes(buf, len, dynMsg);
}

const void* DYN_EVP_sm4_ecb(DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return FindCipher("SM4-ECB");
}

const void* DYN_EVP_sm4_cbc(DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return FindCipher("SM4-CBC");
}

const void* DYN_EVP_sm4_ctr(DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return FindCipher("SM4-CTR");
}

const void* DYN_EVP_sm4_ofb(DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return FindCipher("SM4-OFB");
}

const void* DYN_EVP_sm4_cfb(DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return FindCipher("SM4-CFB");
}

const void* DYN_EVP_CIPHER_fetch(void* libCtx, const char* algorithm, const char* properties, DynMsg* dynMsg)
{
    (void)libCtx;
    (void)properties;
    MarkFound(dynMsg);
    return FindCipher(algorithm);
}

/* Ciphers are constants, so there is nothing to free. */
void DYN_EVP_CIPHER_free(void* cipher, DynMsg* dynMsg)
{
    (void)cipher;
    MarkFound(dynMsg);
}

void* DYN_EVP_CIPHER_CTX_new(DynMsg* dynMsg)
{
    CipherContext* ctx = (CipherContext*)malloc(sizeof(CipherContext));
    MarkFound(dynMsg);
    if (ctx != NULL) {
        memset(ctx, 0, sizeof(*ctx));
        ctx->padding = true;
    }
    return ctx;
}

void DYN_EVP_CIPHER_CTX_free(void* ctx, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    if (ctx != NULL) {
        Wipe(ctx, sizeof(CipherContext));
        free(ctx);
    }
}

int DYN_EVP_CIPHER_CTX_set_padding(void* ctx, int64_t padding, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    if (ctx == NULL) {
        return 0;
    }
    ((CipherContext*)ctx)->padding = padding != 0;
    return 1;
}

int DYN_EVP_CIPHER_CTX_ctrl(void* ctx, int type, int arg, void* ptr, DynMsg* dynMsg)
{
    CipherContext* context = (CipherContext*)ctx;
    MarkFound(dynMsg);
    if (context == NULL || context->cipher == NULL || context->cipher->mode != MODE_GCM) {
        return 0;
    }
    return ControlGcm(context, type, arg, ptr);
}

int DYN_EVP_EncryptInit_ex(void* ctx, const void* cipher, void* impl, const unsigned char* key,
    const unsigned char* iv, DynMsg* dynMsg)
{
    (void)impl;
    MarkFound(dynMsg);
    return InitCipher((CipherContext*)ctx, (const Cipher*)cipher, key, iv, true);
}

int DYN_EVP_EncryptUpdate(void* ctx, unsigned char* out, int* outLen, const unsigned char* in, int64_t inLen,
    DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return UpdateCipher((CipherContext*)ctx, out, outLen, in, inLen, true);
}

int DYN_EVP_EncryptFinal_ex(void* ctx, unsigned char* out, int* outLen, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return FinishCipher((CipherContext*)ctx, out, outLen, true);
}

int DYN_EVP_DecryptInit_ex(void* ctx, const void* cipher, void* impl, const unsigned char* key,
    const unsigned char* iv, DynMsg* dynMsg)
{
    (void)impl;
    MarkFound(dynMsg);
    return InitCipher((CipherContext*)ctx, (const Cipher*)cipher, key, iv, false);
}

int DYN_EVP_DecryptUpdate(void* ctx, unsigned char* out, int* outLen, const unsigned char* in, int64_t inLen,
    DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return UpdateCipher((CipherContext*)ctx, out, outLen, in, inLen, false);
}

int DYN_EVP_DecryptFinal_ex(void* ctx, unsigned char* out, int* outLen, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return FinishCipher((CipherContext*)ctx, out, outLen, false);
}
