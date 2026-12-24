/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/*
 * Digest backend for WebAssembly, where OpenSSL cannot be loaded. It provides the functions
 * that ../native.cj imports, with the return values of their OpenSSL counterparts: 1 on
 * success and 0 on failure. Every function exists here, so DynMsg always reports "found".
 *
 * MD5 follows RFC 1321, SHA-1 and SHA-2 follow FIPS 180-4, SM3 follows GM/T 0004-2012 and
 * HMAC follows RFC 2104.
 */

#include "digest_wasm.h"

#include <stdlib.h>
#include <string.h>

/*
 * Weak definitions on MallocDynMsg, FreeDynMsg and DYN_CRYPTO_memcmp avoid duplicate-symbol
 * collisions when statically linking alongside sibling Wasm32 FFI backends (such as
 * stdx.crypto.crypto).
 */
#if defined(__GNUC__) || defined(__clang__)
#define SHARED_HELPER __attribute__((weak))
#else
#define SHARED_HELPER
#endif

#define BLOCK_SIZE_64 64
#define BLOCK_SIZE_128 128
#define LENGTH_OFFSET_64 56
#define LENGTH_OFFSET_128 112
#define MAX_BLOCK_SIZE BLOCK_SIZE_128
#define MAX_DIGEST_SIZE 64

#define MD5_DIGEST_SIZE 16
#define SHA1_DIGEST_SIZE 20
#define SHA224_DIGEST_SIZE 28
#define SHA256_DIGEST_SIZE 32
#define SHA384_DIGEST_SIZE 48
#define SHA512_DIGEST_SIZE 64
#define SM3_DIGEST_SIZE 32

#define HMAC_INNER_PAD 0x36
#define HMAC_OUTER_PAD 0x5c

/* The length is kept as two words so that the contexts fit the sizes ../native.cj allocates. */
typedef struct Buffer64 {
    uint32_t lengthLow;
    uint32_t lengthHigh;
    uint8_t block[BLOCK_SIZE_64];
} Buffer64;

typedef struct Buffer128 {
    uint64_t lengthLow;
    uint64_t lengthHigh;
    uint8_t block[BLOCK_SIZE_128];
} Buffer128;

typedef struct Md5Context {
    Buffer64 buffer;
    uint32_t state[4];
} Md5Context;

typedef struct Sha1Context {
    Buffer64 buffer;
    uint32_t state[5];
} Sha1Context;

typedef struct Sha256Context {
    Buffer64 buffer;
    uint32_t state[8];
} Sha256Context;

typedef struct Sha512Context {
    Buffer128 buffer;
    uint64_t state[8];
} Sha512Context;

typedef Sha256Context Sm3Context;

typedef char Md5ContextFits[(sizeof(Md5Context) <= MD5_STRUCT_SIZE) ? 1 : -1];
typedef char Sha1ContextFits[(sizeof(Sha1Context) <= SHA1_STRUCT_SIZE) ? 1 : -1];
typedef char Sha256ContextFits[(sizeof(Sha256Context) <= SHA256_STRUCT_SIZE) ? 1 : -1];
typedef char Sha512ContextFits[(sizeof(Sha512Context) <= SHA512_STRUCT_SIZE) ? 1 : -1];

typedef union HashContext {
    Md5Context md5;
    Sha1Context sha1;
    Sha256Context sha256;
    Sha512Context sha512;
    Sm3Context sm3;
} HashContext;

typedef struct DigestAlgorithm {
    const char* name;
    size_t digestSize;
    size_t blockSize;
    void (*start)(void* ctx);
    void (*append)(void* ctx, const uint8_t* data, size_t len);
    void (*finish)(void* ctx, uint8_t* digest);
} DigestAlgorithm;

typedef struct DigestContext {
    const DigestAlgorithm* algorithm;
    bool active;
    HashContext hash;
} DigestContext;

typedef struct HmacContext {
    const DigestAlgorithm* algorithm;
    bool active;
    HashContext keyedInner;
    HashContext keyedOuter;
    HashContext inner;
} HmacContext;

/**============= Helpers =============*/

static uint32_t RotateLeft32(uint32_t value, unsigned int count)
{
    return (value << count) | (value >> ((32U - count) & 31U));
}

static uint32_t RotateRight32(uint32_t value, unsigned int count)
{
    return (value >> count) | (value << (32U - count));
}

static uint64_t RotateRight64(uint64_t value, unsigned int count)
{
    return (value >> count) | (value << (64U - count));
}

static uint32_t LoadLittle32(const uint8_t* bytes)
{
    return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) | ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

static uint32_t LoadBig32(const uint8_t* bytes)
{
    return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) | ((uint32_t)bytes[2] << 8) | (uint32_t)bytes[3];
}

static uint64_t LoadBig64(const uint8_t* bytes)
{
    return ((uint64_t)LoadBig32(bytes) << 32) | LoadBig32(bytes + 4);
}

static void StoreLittle32(uint8_t* bytes, uint32_t value)
{
    bytes[0] = (uint8_t)value;
    bytes[1] = (uint8_t)(value >> 8);
    bytes[2] = (uint8_t)(value >> 16);
    bytes[3] = (uint8_t)(value >> 24);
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

/* Writes through a volatile pointer so that the compiler cannot drop the store. */
static void Wipe(void* memory, size_t len)
{
    volatile uint8_t* bytes = (volatile uint8_t*)memory;
    while (len > 0) {
        *bytes++ = 0;
        len--;
    }
}

static void MarkFound(DynMsg* dynMsg)
{
    if (dynMsg != NULL) {
        dynMsg->found = true;
        dynMsg->funcName = NULL;
    }
}

/**============= Block buffering =============*/

typedef void (*Compress32)(uint32_t* state, const uint8_t* block);

static void Append64(Buffer64* buffer, uint32_t* state, Compress32 compress, const uint8_t* data, size_t len)
{
    size_t used = buffer->lengthLow % BLOCK_SIZE_64;
    uint64_t length = (((uint64_t)buffer->lengthHigh << 32) | buffer->lengthLow) + len;
    buffer->lengthLow = (uint32_t)length;
    buffer->lengthHigh = (uint32_t)(length >> 32);

    if (len < BLOCK_SIZE_64 - used) {
        memcpy(buffer->block + used, data, len);
        return;
    }
    if (used > 0) {
        size_t taken = BLOCK_SIZE_64 - used;
        memcpy(buffer->block + used, data, taken);
        compress(state, buffer->block);
        data += taken;
        len -= taken;
    }
    while (len >= BLOCK_SIZE_64) {
        compress(state, data);
        data += BLOCK_SIZE_64;
        len -= BLOCK_SIZE_64;
    }
    memcpy(buffer->block, data, len);
}

/* Appends the 0x80 marker and zeros, leaving the last 8 bytes of the block for the length. */
static void Pad64(Buffer64* buffer, uint32_t* state, Compress32 compress)
{
    size_t used = buffer->lengthLow % BLOCK_SIZE_64;
    buffer->block[used++] = 0x80;
    if (used > LENGTH_OFFSET_64) {
        memset(buffer->block + used, 0, BLOCK_SIZE_64 - used);
        compress(state, buffer->block);
        used = 0;
    }
    memset(buffer->block + used, 0, LENGTH_OFFSET_64 - used);
}

static void FinishBig64(Buffer64* buffer, uint32_t* state, Compress32 compress, uint8_t* digest, size_t digestSize)
{
    size_t i;
    Pad64(buffer, state, compress);
    StoreBig32(buffer->block + LENGTH_OFFSET_64, (buffer->lengthHigh << 3) | (buffer->lengthLow >> 29));
    StoreBig32(buffer->block + LENGTH_OFFSET_64 + 4, buffer->lengthLow << 3);
    compress(state, buffer->block);
    for (i = 0; i < digestSize / 4; i++) {
        StoreBig32(digest + i * 4, state[i]);
    }
}

/**============= MD5 =============*/

static const uint32_t MD5_INITIAL_STATE[4] = {0x67452301U, 0xefcdab89U, 0x98badcfeU, 0x10325476U};

static const uint32_t MD5_CONSTANTS[64] = {
    0xd76aa478U, 0xe8c7b756U, 0x242070dbU, 0xc1bdceeeU, 0xf57c0fafU, 0x4787c62aU, 0xa8304613U, 0xfd469501U,
    0x698098d8U, 0x8b44f7afU, 0xffff5bb1U, 0x895cd7beU, 0x6b901122U, 0xfd987193U, 0xa679438eU, 0x49b40821U,
    0xf61e2562U, 0xc040b340U, 0x265e5a51U, 0xe9b6c7aaU, 0xd62f105dU, 0x02441453U, 0xd8a1e681U, 0xe7d3fbc8U,
    0x21e1cde6U, 0xc33707d6U, 0xf4d50d87U, 0x455a14edU, 0xa9e3e905U, 0xfcefa3f8U, 0x676f02d9U, 0x8d2a4c8aU,
    0xfffa3942U, 0x8771f681U, 0x6d9d6122U, 0xfde5380cU, 0xa4beea44U, 0x4bdecfa9U, 0xf6bb4b60U, 0xbebfbc70U,
    0x289b7ec6U, 0xeaa127faU, 0xd4ef3085U, 0x04881d05U, 0xd9d4d039U, 0xe6db99e5U, 0x1fa27cf8U, 0xc4ac5665U,
    0xf4292244U, 0x432aff97U, 0xab9423a7U, 0xfc93a039U, 0x655b59c3U, 0x8f0ccc92U, 0xffeff47dU, 0x85845dd1U,
    0x6fa87e4fU, 0xfe2ce6e0U, 0xa3014314U, 0x4e0811a1U, 0xf7537e82U, 0xbd3af235U, 0x2ad7d2bbU, 0xeb86d391U
};

static const uint8_t MD5_SHIFTS[4][4] = {{7, 12, 17, 22}, {5, 9, 14, 20}, {4, 11, 16, 23}, {6, 10, 15, 21}};

static void Md5Compress(uint32_t* state, const uint8_t* block)
{
    uint32_t words[16];
    uint32_t a = state[0];
    uint32_t b = state[1];
    uint32_t c = state[2];
    uint32_t d = state[3];
    unsigned int i;

    for (i = 0; i < 16; i++) {
        words[i] = LoadLittle32(block + i * 4);
    }
    for (i = 0; i < 64; i++) {
        uint32_t mix;
        unsigned int index;
        if (i < 16) {
            mix = (b & c) | (~b & d);
            index = i;
        } else if (i < 32) {
            mix = (d & b) | (~d & c);
            index = (5 * i + 1) % 16;
        } else if (i < 48) {
            mix = b ^ c ^ d;
            index = (3 * i + 5) % 16;
        } else {
            mix = c ^ (b | ~d);
            index = (7 * i) % 16;
        }
        mix += a + MD5_CONSTANTS[i] + words[index];
        a = d;
        d = c;
        c = b;
        b += RotateLeft32(mix, MD5_SHIFTS[i / 16][i % 4]);
    }
    state[0] += a;
    state[1] += b;
    state[2] += c;
    state[3] += d;
}

static void Md5Start(void* ctx)
{
    Md5Context* md5 = (Md5Context*)ctx;
    memset(md5, 0, sizeof(*md5));
    memcpy(md5->state, MD5_INITIAL_STATE, sizeof(md5->state));
}

static void Md5Append(void* ctx, const uint8_t* data, size_t len)
{
    Md5Context* md5 = (Md5Context*)ctx;
    Append64(&md5->buffer, md5->state, Md5Compress, data, len);
}

static void Md5Finish(void* ctx, uint8_t* digest)
{
    Md5Context* md5 = (Md5Context*)ctx;
    Buffer64* buffer = &md5->buffer;
    size_t i;
    Pad64(buffer, md5->state, Md5Compress);
    StoreLittle32(buffer->block + LENGTH_OFFSET_64, buffer->lengthLow << 3);
    StoreLittle32(buffer->block + LENGTH_OFFSET_64 + 4, (buffer->lengthHigh << 3) | (buffer->lengthLow >> 29));
    Md5Compress(md5->state, buffer->block);
    for (i = 0; i < MD5_DIGEST_SIZE / 4; i++) {
        StoreLittle32(digest + i * 4, md5->state[i]);
    }
    Wipe(md5, sizeof(*md5));
}

/**============= SHA-1 =============*/

static const uint32_t SHA1_INITIAL_STATE[5] = {0x67452301U, 0xefcdab89U, 0x98badcfeU, 0x10325476U, 0xc3d2e1f0U};

static const uint32_t SHA1_CONSTANTS[4] = {0x5a827999U, 0x6ed9eba1U, 0x8f1bbcdcU, 0xca62c1d6U};

static void Sha1Compress(uint32_t* state, const uint8_t* block)
{
    uint32_t words[80];
    uint32_t a = state[0];
    uint32_t b = state[1];
    uint32_t c = state[2];
    uint32_t d = state[3];
    uint32_t e = state[4];
    unsigned int i;

    for (i = 0; i < 16; i++) {
        words[i] = LoadBig32(block + i * 4);
    }
    for (i = 16; i < 80; i++) {
        words[i] = RotateLeft32(words[i - 3] ^ words[i - 8] ^ words[i - 14] ^ words[i - 16], 1);
    }
    for (i = 0; i < 80; i++) {
        uint32_t mix;
        uint32_t next;
        if (i < 20) {
            mix = (b & c) | (~b & d);
        } else if (i >= 40 && i < 60) {
            mix = (b & c) | (b & d) | (c & d);
        } else {
            mix = b ^ c ^ d;
        }
        next = RotateLeft32(a, 5) + mix + e + SHA1_CONSTANTS[i / 20] + words[i];
        e = d;
        d = c;
        c = RotateLeft32(b, 30);
        b = a;
        a = next;
    }
    state[0] += a;
    state[1] += b;
    state[2] += c;
    state[3] += d;
    state[4] += e;
}

static void Sha1Start(void* ctx)
{
    Sha1Context* sha1 = (Sha1Context*)ctx;
    memset(sha1, 0, sizeof(*sha1));
    memcpy(sha1->state, SHA1_INITIAL_STATE, sizeof(sha1->state));
}

static void Sha1Append(void* ctx, const uint8_t* data, size_t len)
{
    Sha1Context* sha1 = (Sha1Context*)ctx;
    Append64(&sha1->buffer, sha1->state, Sha1Compress, data, len);
}

static void Sha1Finish(void* ctx, uint8_t* digest)
{
    Sha1Context* sha1 = (Sha1Context*)ctx;
    FinishBig64(&sha1->buffer, sha1->state, Sha1Compress, digest, SHA1_DIGEST_SIZE);
    Wipe(sha1, sizeof(*sha1));
}

/**============= SHA-224 and SHA-256 =============*/

static const uint32_t SHA224_INITIAL_STATE[8] = {
    0xc1059ed8U, 0x367cd507U, 0x3070dd17U, 0xf70e5939U, 0xffc00b31U, 0x68581511U, 0x64f98fa7U, 0xbefa4fa4U
};

static const uint32_t SHA256_INITIAL_STATE[8] = {
    0x6a09e667U, 0xbb67ae85U, 0x3c6ef372U, 0xa54ff53aU, 0x510e527fU, 0x9b05688cU, 0x1f83d9abU, 0x5be0cd19U
};

static const uint32_t SHA256_CONSTANTS[64] = {
    0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U, 0x3956c25bU, 0x59f111f1U, 0x923f82a4U, 0xab1c5ed5U,
    0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U, 0x72be5d74U, 0x80deb1feU, 0x9bdc06a7U, 0xc19bf174U,
    0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU, 0x2de92c6fU, 0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU,
    0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U, 0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U,
    0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU, 0x53380d13U, 0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U,
    0xa2bfe8a1U, 0xa81a664bU, 0xc24b8b70U, 0xc76c51a3U, 0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U,
    0x19a4c116U, 0x1e376c08U, 0x2748774cU, 0x34b0bcb5U, 0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
    0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U, 0x90befffaU, 0xa4506cebU, 0xbef9a3f7U, 0xc67178f2U
};

static void Sha256Compress(uint32_t* state, const uint8_t* block)
{
    uint32_t words[64];
    uint32_t v[8];
    unsigned int i;

    for (i = 0; i < 16; i++) {
        words[i] = LoadBig32(block + i * 4);
    }
    for (i = 16; i < 64; i++) {
        uint32_t w15 = words[i - 15];
        uint32_t w2 = words[i - 2];
        uint32_t s0 = RotateRight32(w15, 7) ^ RotateRight32(w15, 18) ^ (w15 >> 3);
        uint32_t s1 = RotateRight32(w2, 17) ^ RotateRight32(w2, 19) ^ (w2 >> 10);
        words[i] = words[i - 16] + s0 + words[i - 7] + s1;
    }
    memcpy(v, state, sizeof(v));
    for (i = 0; i < 64; i++) {
        uint32_t s0 = RotateRight32(v[0], 2) ^ RotateRight32(v[0], 13) ^ RotateRight32(v[0], 22);
        uint32_t s1 = RotateRight32(v[4], 6) ^ RotateRight32(v[4], 11) ^ RotateRight32(v[4], 25);
        uint32_t choice = (v[4] & v[5]) ^ (~v[4] & v[6]);
        uint32_t majority = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
        uint32_t t1 = v[7] + s1 + choice + SHA256_CONSTANTS[i] + words[i];
        uint32_t t2 = s0 + majority;
        v[7] = v[6];
        v[6] = v[5];
        v[5] = v[4];
        v[4] = v[3] + t1;
        v[3] = v[2];
        v[2] = v[1];
        v[1] = v[0];
        v[0] = t1 + t2;
    }
    for (i = 0; i < 8; i++) {
        state[i] += v[i];
    }
}

static void Sha256StartWith(void* ctx, const uint32_t* initialState)
{
    Sha256Context* sha256 = (Sha256Context*)ctx;
    memset(sha256, 0, sizeof(*sha256));
    memcpy(sha256->state, initialState, sizeof(sha256->state));
}

static void Sha224Start(void* ctx)
{
    Sha256StartWith(ctx, SHA224_INITIAL_STATE);
}

static void Sha256Start(void* ctx)
{
    Sha256StartWith(ctx, SHA256_INITIAL_STATE);
}

static void Sha256Append(void* ctx, const uint8_t* data, size_t len)
{
    Sha256Context* sha256 = (Sha256Context*)ctx;
    Append64(&sha256->buffer, sha256->state, Sha256Compress, data, len);
}

static void Sha224Finish(void* ctx, uint8_t* digest)
{
    Sha256Context* sha256 = (Sha256Context*)ctx;
    FinishBig64(&sha256->buffer, sha256->state, Sha256Compress, digest, SHA224_DIGEST_SIZE);
    Wipe(sha256, sizeof(*sha256));
}

static void Sha256Finish(void* ctx, uint8_t* digest)
{
    Sha256Context* sha256 = (Sha256Context*)ctx;
    FinishBig64(&sha256->buffer, sha256->state, Sha256Compress, digest, SHA256_DIGEST_SIZE);
    Wipe(sha256, sizeof(*sha256));
}

/**============= SHA-384 and SHA-512 =============*/

static const uint64_t SHA384_INITIAL_STATE[8] = {
    0xcbbb9d5dc1059ed8ULL, 0x629a292a367cd507ULL, 0x9159015a3070dd17ULL, 0x152fecd8f70e5939ULL,
    0x67332667ffc00b31ULL, 0x8eb44a8768581511ULL, 0xdb0c2e0d64f98fa7ULL, 0x47b5481dbefa4fa4ULL
};

static const uint64_t SHA512_INITIAL_STATE[8] = {
    0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
    0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL, 0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL
};

static const uint64_t SHA512_CONSTANTS[80] = {
    0x428a2f98d728ae22ULL, 0x7137449123ef65cdULL, 0xb5c0fbcfec4d3b2fULL, 0xe9b5dba58189dbbcULL,
    0x3956c25bf348b538ULL, 0x59f111f1b605d019ULL, 0x923f82a4af194f9bULL, 0xab1c5ed5da6d8118ULL,
    0xd807aa98a3030242ULL, 0x12835b0145706fbeULL, 0x243185be4ee4b28cULL, 0x550c7dc3d5ffb4e2ULL,
    0x72be5d74f27b896fULL, 0x80deb1fe3b1696b1ULL, 0x9bdc06a725c71235ULL, 0xc19bf174cf692694ULL,
    0xe49b69c19ef14ad2ULL, 0xefbe4786384f25e3ULL, 0x0fc19dc68b8cd5b5ULL, 0x240ca1cc77ac9c65ULL,
    0x2de92c6f592b0275ULL, 0x4a7484aa6ea6e483ULL, 0x5cb0a9dcbd41fbd4ULL, 0x76f988da831153b5ULL,
    0x983e5152ee66dfabULL, 0xa831c66d2db43210ULL, 0xb00327c898fb213fULL, 0xbf597fc7beef0ee4ULL,
    0xc6e00bf33da88fc2ULL, 0xd5a79147930aa725ULL, 0x06ca6351e003826fULL, 0x142929670a0e6e70ULL,
    0x27b70a8546d22ffcULL, 0x2e1b21385c26c926ULL, 0x4d2c6dfc5ac42aedULL, 0x53380d139d95b3dfULL,
    0x650a73548baf63deULL, 0x766a0abb3c77b2a8ULL, 0x81c2c92e47edaee6ULL, 0x92722c851482353bULL,
    0xa2bfe8a14cf10364ULL, 0xa81a664bbc423001ULL, 0xc24b8b70d0f89791ULL, 0xc76c51a30654be30ULL,
    0xd192e819d6ef5218ULL, 0xd69906245565a910ULL, 0xf40e35855771202aULL, 0x106aa07032bbd1b8ULL,
    0x19a4c116b8d2d0c8ULL, 0x1e376c085141ab53ULL, 0x2748774cdf8eeb99ULL, 0x34b0bcb5e19b48a8ULL,
    0x391c0cb3c5c95a63ULL, 0x4ed8aa4ae3418acbULL, 0x5b9cca4f7763e373ULL, 0x682e6ff3d6b2b8a3ULL,
    0x748f82ee5defb2fcULL, 0x78a5636f43172f60ULL, 0x84c87814a1f0ab72ULL, 0x8cc702081a6439ecULL,
    0x90befffa23631e28ULL, 0xa4506cebde82bde9ULL, 0xbef9a3f7b2c67915ULL, 0xc67178f2e372532bULL,
    0xca273eceea26619cULL, 0xd186b8c721c0c207ULL, 0xeada7dd6cde0eb1eULL, 0xf57d4f7fee6ed178ULL,
    0x06f067aa72176fbaULL, 0x0a637dc5a2c898a6ULL, 0x113f9804bef90daeULL, 0x1b710b35131c471bULL,
    0x28db77f523047d84ULL, 0x32caab7b40c72493ULL, 0x3c9ebe0a15c9bebcULL, 0x431d67c49c100d4cULL,
    0x4cc5d4becb3e42b6ULL, 0x597f299cfc657e2aULL, 0x5fcb6fab3ad6faecULL, 0x6c44198c4a475817ULL
};

static void Sha512Compress(uint64_t* state, const uint8_t* block)
{
    uint64_t words[80];
    uint64_t v[8];
    unsigned int i;

    for (i = 0; i < 16; i++) {
        words[i] = LoadBig64(block + i * 8);
    }
    for (i = 16; i < 80; i++) {
        uint64_t w15 = words[i - 15];
        uint64_t w2 = words[i - 2];
        uint64_t s0 = RotateRight64(w15, 1) ^ RotateRight64(w15, 8) ^ (w15 >> 7);
        uint64_t s1 = RotateRight64(w2, 19) ^ RotateRight64(w2, 61) ^ (w2 >> 6);
        words[i] = words[i - 16] + s0 + words[i - 7] + s1;
    }
    memcpy(v, state, sizeof(v));
    for (i = 0; i < 80; i++) {
        uint64_t s0 = RotateRight64(v[0], 28) ^ RotateRight64(v[0], 34) ^ RotateRight64(v[0], 39);
        uint64_t s1 = RotateRight64(v[4], 14) ^ RotateRight64(v[4], 18) ^ RotateRight64(v[4], 41);
        uint64_t choice = (v[4] & v[5]) ^ (~v[4] & v[6]);
        uint64_t majority = (v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]);
        uint64_t t1 = v[7] + s1 + choice + SHA512_CONSTANTS[i] + words[i];
        uint64_t t2 = s0 + majority;
        v[7] = v[6];
        v[6] = v[5];
        v[5] = v[4];
        v[4] = v[3] + t1;
        v[3] = v[2];
        v[2] = v[1];
        v[1] = v[0];
        v[0] = t1 + t2;
    }
    for (i = 0; i < 8; i++) {
        state[i] += v[i];
    }
}

static void Sha512StartWith(void* ctx, const uint64_t* initialState)
{
    Sha512Context* sha512 = (Sha512Context*)ctx;
    memset(sha512, 0, sizeof(*sha512));
    memcpy(sha512->state, initialState, sizeof(sha512->state));
}

static void Sha384Start(void* ctx)
{
    Sha512StartWith(ctx, SHA384_INITIAL_STATE);
}

static void Sha512Start(void* ctx)
{
    Sha512StartWith(ctx, SHA512_INITIAL_STATE);
}

static void Sha512Append(void* ctx, const uint8_t* data, size_t len)
{
    Sha512Context* sha512 = (Sha512Context*)ctx;
    Buffer128* buffer = &sha512->buffer;
    size_t used = (size_t)(buffer->lengthLow % BLOCK_SIZE_128);

    buffer->lengthLow += len;
    if (buffer->lengthLow < len) {
        buffer->lengthHigh++;
    }
    if (len < BLOCK_SIZE_128 - used) {
        memcpy(buffer->block + used, data, len);
        return;
    }
    if (used > 0) {
        size_t taken = BLOCK_SIZE_128 - used;
        memcpy(buffer->block + used, data, taken);
        Sha512Compress(sha512->state, buffer->block);
        data += taken;
        len -= taken;
    }
    while (len >= BLOCK_SIZE_128) {
        Sha512Compress(sha512->state, data);
        data += BLOCK_SIZE_128;
        len -= BLOCK_SIZE_128;
    }
    memcpy(buffer->block, data, len);
}

static void Sha512FinishWith(void* ctx, uint8_t* digest, size_t digestSize)
{
    Sha512Context* sha512 = (Sha512Context*)ctx;
    Buffer128* buffer = &sha512->buffer;
    size_t used = (size_t)(buffer->lengthLow % BLOCK_SIZE_128);
    size_t i;

    buffer->block[used++] = 0x80;
    if (used > LENGTH_OFFSET_128) {
        memset(buffer->block + used, 0, BLOCK_SIZE_128 - used);
        Sha512Compress(sha512->state, buffer->block);
        used = 0;
    }
    memset(buffer->block + used, 0, LENGTH_OFFSET_128 - used);
    StoreBig64(buffer->block + LENGTH_OFFSET_128, (buffer->lengthHigh << 3) | (buffer->lengthLow >> 61));
    StoreBig64(buffer->block + LENGTH_OFFSET_128 + 8, buffer->lengthLow << 3);
    Sha512Compress(sha512->state, buffer->block);
    for (i = 0; i < digestSize / 8; i++) {
        StoreBig64(digest + i * 8, sha512->state[i]);
    }
    Wipe(sha512, sizeof(*sha512));
}

static void Sha384Finish(void* ctx, uint8_t* digest)
{
    Sha512FinishWith(ctx, digest, SHA384_DIGEST_SIZE);
}

static void Sha512Finish(void* ctx, uint8_t* digest)
{
    Sha512FinishWith(ctx, digest, SHA512_DIGEST_SIZE);
}

/**============= SM3 =============*/

static const uint32_t SM3_INITIAL_STATE[8] = {
    0x7380166fU, 0x4914b2b9U, 0x172442d7U, 0xda8a0600U, 0xa96f30bcU, 0x163138aaU, 0xe38dee4dU, 0xb0fb0e4eU
};

#define SM3_CONSTANT_FIRST 0x79cc4519U
#define SM3_CONSTANT_SECOND 0x7a879d8aU

static void Sm3Compress(uint32_t* state, const uint8_t* block)
{
    uint32_t words[68];
    uint32_t v[8];
    unsigned int i;

    for (i = 0; i < 16; i++) {
        words[i] = LoadBig32(block + i * 4);
    }
    for (i = 16; i < 68; i++) {
        uint32_t x = words[i - 16] ^ words[i - 9] ^ RotateLeft32(words[i - 3], 15);
        x ^= RotateLeft32(x, 15) ^ RotateLeft32(x, 23);
        words[i] = x ^ RotateLeft32(words[i - 13], 7) ^ words[i - 6];
    }
    memcpy(v, state, sizeof(v));
    for (i = 0; i < 64; i++) {
        uint32_t a12 = RotateLeft32(v[0], 12);
        uint32_t constant = (i < 16) ? SM3_CONSTANT_FIRST : SM3_CONSTANT_SECOND;
        uint32_t ss1 = RotateLeft32(a12 + v[4] + RotateLeft32(constant, i % 32), 7);
        uint32_t ss2 = ss1 ^ a12;
        uint32_t ff;
        uint32_t gg;
        uint32_t tt1;
        uint32_t tt2;
        if (i < 16) {
            ff = v[0] ^ v[1] ^ v[2];
            gg = v[4] ^ v[5] ^ v[6];
        } else {
            ff = (v[0] & v[1]) | (v[0] & v[2]) | (v[1] & v[2]);
            gg = (v[4] & v[5]) | (~v[4] & v[6]);
        }
        tt1 = ff + v[3] + ss2 + (words[i] ^ words[i + 4]);
        tt2 = gg + v[7] + ss1 + words[i];
        v[3] = v[2];
        v[2] = RotateLeft32(v[1], 9);
        v[1] = v[0];
        v[0] = tt1;
        v[7] = v[6];
        v[6] = RotateLeft32(v[5], 19);
        v[5] = v[4];
        v[4] = tt2 ^ RotateLeft32(tt2, 9) ^ RotateLeft32(tt2, 17);
    }
    for (i = 0; i < 8; i++) {
        state[i] ^= v[i];
    }
}

static void Sm3Start(void* ctx)
{
    Sm3Context* sm3 = (Sm3Context*)ctx;
    memset(sm3, 0, sizeof(*sm3));
    memcpy(sm3->state, SM3_INITIAL_STATE, sizeof(sm3->state));
}

static void Sm3Append(void* ctx, const uint8_t* data, size_t len)
{
    Sm3Context* sm3 = (Sm3Context*)ctx;
    Append64(&sm3->buffer, sm3->state, Sm3Compress, data, len);
}

static void Sm3Finish(void* ctx, uint8_t* digest)
{
    Sm3Context* sm3 = (Sm3Context*)ctx;
    FinishBig64(&sm3->buffer, sm3->state, Sm3Compress, digest, SM3_DIGEST_SIZE);
    Wipe(sm3, sizeof(*sm3));
}

/**============= Algorithms =============*/

static const DigestAlgorithm MD5_ALGORITHM = {
    "MD5", MD5_DIGEST_SIZE, BLOCK_SIZE_64, Md5Start, Md5Append, Md5Finish
};
static const DigestAlgorithm SHA1_ALGORITHM = {
    "SHA1", SHA1_DIGEST_SIZE, BLOCK_SIZE_64, Sha1Start, Sha1Append, Sha1Finish
};
static const DigestAlgorithm SHA224_ALGORITHM = {
    "SHA224", SHA224_DIGEST_SIZE, BLOCK_SIZE_64, Sha224Start, Sha256Append, Sha224Finish
};
static const DigestAlgorithm SHA256_ALGORITHM = {
    "SHA256", SHA256_DIGEST_SIZE, BLOCK_SIZE_64, Sha256Start, Sha256Append, Sha256Finish
};
static const DigestAlgorithm SHA384_ALGORITHM = {
    "SHA384", SHA384_DIGEST_SIZE, BLOCK_SIZE_128, Sha384Start, Sha512Append, Sha384Finish
};
static const DigestAlgorithm SHA512_ALGORITHM = {
    "SHA512", SHA512_DIGEST_SIZE, BLOCK_SIZE_128, Sha512Start, Sha512Append, Sha512Finish
};
static const DigestAlgorithm SM3_ALGORITHM = {
    "SM3", SM3_DIGEST_SIZE, BLOCK_SIZE_64, Sm3Start, Sm3Append, Sm3Finish
};

static const DigestAlgorithm* const ALGORITHMS[] = {
    &MD5_ALGORITHM, &SHA1_ALGORITHM, &SHA224_ALGORITHM, &SHA256_ALGORITHM,
    &SHA384_ALGORITHM, &SHA512_ALGORITHM, &SM3_ALGORITHM
};

static int StartDigest(const DigestAlgorithm* algorithm, void* ctx, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    if (ctx == NULL) {
        return 0;
    }
    algorithm->start(ctx);
    return 1;
}

static int AppendDigest(const DigestAlgorithm* algorithm, void* ctx, const void* data, size_t len, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    if (ctx == NULL || (data == NULL && len > 0)) {
        return 0;
    }
    if (len > 0) {
        algorithm->append(ctx, (const uint8_t*)data, len);
    }
    return 1;
}

static int FinishDigest(const DigestAlgorithm* algorithm, unsigned char* md, void* ctx, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    if (ctx == NULL || md == NULL) {
        return 0;
    }
    algorithm->finish(ctx, md);
    return 1;
}

/**============= Api =============*/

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

/* Reads every byte whatever the contents, so the running time does not reveal where they differ. */
SHARED_HELPER int DYN_CRYPTO_memcmp(const void* a, const void* b, size_t len, DynMsg* dynMsg)
{
    const volatile uint8_t* left = (const volatile uint8_t*)a;
    const volatile uint8_t* right = (const volatile uint8_t*)b;
    uint8_t difference = 0;
    size_t i;
    MarkFound(dynMsg);
    for (i = 0; i < len; i++) {
        difference |= (uint8_t)(left[i] ^ right[i]);
    }
    return difference;
}

int DYN_MD5_Init(void* ctx, DynMsg* dynMsg)
{
    return StartDigest(&MD5_ALGORITHM, ctx, dynMsg);
}

int DYN_MD5_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg)
{
    return AppendDigest(&MD5_ALGORITHM, ctx, data, len, dynMsg);
}

int DYN_MD5_Final(unsigned char* md, void* ctx, DynMsg* dynMsg)
{
    return FinishDigest(&MD5_ALGORITHM, md, ctx, dynMsg);
}

int DYN_SHA1_Init(void* ctx, DynMsg* dynMsg)
{
    return StartDigest(&SHA1_ALGORITHM, ctx, dynMsg);
}

int DYN_SHA1_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg)
{
    return AppendDigest(&SHA1_ALGORITHM, ctx, data, len, dynMsg);
}

int DYN_SHA1_Final(unsigned char* md, void* ctx, DynMsg* dynMsg)
{
    return FinishDigest(&SHA1_ALGORITHM, md, ctx, dynMsg);
}

int DYN_SHA224_Init(void* ctx, DynMsg* dynMsg)
{
    return StartDigest(&SHA224_ALGORITHM, ctx, dynMsg);
}

int DYN_SHA224_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg)
{
    return AppendDigest(&SHA224_ALGORITHM, ctx, data, len, dynMsg);
}

int DYN_SHA224_Final(unsigned char* md, void* ctx, DynMsg* dynMsg)
{
    return FinishDigest(&SHA224_ALGORITHM, md, ctx, dynMsg);
}

int DYN_SHA256_Init(void* ctx, DynMsg* dynMsg)
{
    return StartDigest(&SHA256_ALGORITHM, ctx, dynMsg);
}

int DYN_SHA256_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg)
{
    return AppendDigest(&SHA256_ALGORITHM, ctx, data, len, dynMsg);
}

int DYN_SHA256_Final(unsigned char* md, void* ctx, DynMsg* dynMsg)
{
    return FinishDigest(&SHA256_ALGORITHM, md, ctx, dynMsg);
}

int DYN_SHA384_Init(void* ctx, DynMsg* dynMsg)
{
    return StartDigest(&SHA384_ALGORITHM, ctx, dynMsg);
}

int DYN_SHA384_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg)
{
    return AppendDigest(&SHA384_ALGORITHM, ctx, data, len, dynMsg);
}

int DYN_SHA384_Final(unsigned char* md, void* ctx, DynMsg* dynMsg)
{
    return FinishDigest(&SHA384_ALGORITHM, md, ctx, dynMsg);
}

int DYN_SHA512_Init(void* ctx, DynMsg* dynMsg)
{
    return StartDigest(&SHA512_ALGORITHM, ctx, dynMsg);
}

int DYN_SHA512_Update(void* ctx, const void* data, size_t len, DynMsg* dynMsg)
{
    return AppendDigest(&SHA512_ALGORITHM, ctx, data, len, dynMsg);
}

int DYN_SHA512_Final(unsigned char* md, void* ctx, DynMsg* dynMsg)
{
    return FinishDigest(&SHA512_ALGORITHM, md, ctx, dynMsg);
}

const void* DYN_EVP_sm3(DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return &SM3_ALGORITHM;
}

static char ToUpperAscii(char c)
{
    return (c >= 'a' && c <= 'z') ? (char)(c - 'a' + 'A') : c;
}

/* Like OpenSSL, ignores case and returns NULL for an unknown name. */
const void* DYN_EVP_get_digestbyname(const char* name, DynMsg* dynMsg)
{
    size_t i;
    MarkFound(dynMsg);
    if (name == NULL) {
        return NULL;
    }
    for (i = 0; i < sizeof(ALGORITHMS) / sizeof(ALGORITHMS[0]); i++) {
        const char* expected = ALGORITHMS[i]->name;
        size_t at = 0;
        while (expected[at] != '\0' && ToUpperAscii(name[at]) == expected[at]) {
            at++;
        }
        if (expected[at] == '\0' && name[at] == '\0') {
            return ALGORITHMS[i];
        }
    }
    return NULL;
}

void* DYN_EVP_MD_CTX_new(DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return calloc(1, sizeof(DigestContext));
}

/* A NULL type restarts the algorithm that the context already uses. */
int DYN_EVP_DigestInit_ex(void* ctx, const void* type, void* impl, DynMsg* dynMsg)
{
    DigestContext* digest = (DigestContext*)ctx;
    (void)impl;
    MarkFound(dynMsg);
    if (digest == NULL) {
        return 0;
    }
    if (type != NULL) {
        digest->algorithm = (const DigestAlgorithm*)type;
    }
    if (digest->algorithm == NULL) {
        return 0;
    }
    Wipe(&digest->hash, sizeof(digest->hash));
    digest->algorithm->start(&digest->hash);
    digest->active = true;
    return 1;
}

int DYN_EVP_DigestUpdate(void* ctx, const void* data, int64_t len, DynMsg* dynMsg)
{
    DigestContext* digest = (DigestContext*)ctx;
    MarkFound(dynMsg);
    if (digest == NULL || !digest->active || len < 0 || (uint64_t)len > SIZE_MAX) {
        return 0;
    }
    return AppendDigest(digest->algorithm, &digest->hash, data, (size_t)len, dynMsg);
}

int DYN_EVP_DigestFinal_ex(void* ctx, unsigned char* md, unsigned int* len, DynMsg* dynMsg)
{
    DigestContext* digest = (DigestContext*)ctx;
    MarkFound(dynMsg);
    if (digest == NULL || !digest->active || md == NULL) {
        return 0;
    }
    digest->algorithm->finish(&digest->hash, md);
    digest->active = false;
    if (len != NULL) {
        *len = (unsigned int)digest->algorithm->digestSize;
    }
    return 1;
}

void DYN_EVP_MD_CTX_free(void* ctx, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    if (ctx == NULL) {
        return;
    }
    Wipe(ctx, sizeof(DigestContext));
    free(ctx);
}

void* DYN_HMAC_CTX_new(DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    return calloc(1, sizeof(HmacContext));
}

/* Hashes the padded key once, so that a restart with the same key can copy the results. */
static void SetHmacKey(HmacContext* hmac, const DigestAlgorithm* algorithm, const uint8_t* key, size_t len)
{
    uint8_t pad[MAX_BLOCK_SIZE] = {0};
    size_t i;

    Wipe(&hmac->keyedInner, sizeof(hmac->keyedInner));
    Wipe(&hmac->keyedOuter, sizeof(hmac->keyedOuter));
    Wipe(&hmac->inner, sizeof(hmac->inner));
    if (len > algorithm->blockSize) {
        algorithm->start(&hmac->inner);
        algorithm->append(&hmac->inner, key, len);
        algorithm->finish(&hmac->inner, pad);
    } else {
        memcpy(pad, key, len);
    }
    for (i = 0; i < algorithm->blockSize; i++) {
        pad[i] ^= HMAC_INNER_PAD;
    }
    algorithm->start(&hmac->keyedInner);
    algorithm->append(&hmac->keyedInner, pad, algorithm->blockSize);
    for (i = 0; i < algorithm->blockSize; i++) {
        pad[i] ^= HMAC_INNER_PAD ^ HMAC_OUTER_PAD;
    }
    algorithm->start(&hmac->keyedOuter);
    algorithm->append(&hmac->keyedOuter, pad, algorithm->blockSize);
    Wipe(pad, sizeof(pad));
    hmac->algorithm = algorithm;
}

/* A NULL key restarts with the previous key, which is only possible for the same algorithm. */
int DYN_HMAC_Init_ex(void* ctx, const void* key, int len, const void* md, void* impl, DynMsg* dynMsg)
{
    HmacContext* hmac = (HmacContext*)ctx;
    const DigestAlgorithm* algorithm = (const DigestAlgorithm*)md;
    (void)impl;
    MarkFound(dynMsg);
    if (hmac == NULL) {
        return 0;
    }
    if (algorithm == NULL) {
        algorithm = hmac->algorithm;
    }
    if (algorithm == NULL) {
        return 0;
    }
    if (key == NULL) {
        if (algorithm != hmac->algorithm) {
            return 0;
        }
    } else {
        if (len < 0) {
            return 0;
        }
        SetHmacKey(hmac, algorithm, (const uint8_t*)key, (size_t)len);
    }
    hmac->inner = hmac->keyedInner;
    hmac->active = true;
    return 1;
}

int DYN_HMAC_Update(void* ctx, const unsigned char* data, size_t len, DynMsg* dynMsg)
{
    HmacContext* hmac = (HmacContext*)ctx;
    MarkFound(dynMsg);
    if (hmac == NULL || !hmac->active) {
        return 0;
    }
    return AppendDigest(hmac->algorithm, &hmac->inner, data, len, dynMsg);
}

int DYN_HMAC_Final(void* ctx, unsigned char* md, unsigned int* len, DynMsg* dynMsg)
{
    HmacContext* hmac = (HmacContext*)ctx;
    const DigestAlgorithm* algorithm;
    uint8_t digest[MAX_DIGEST_SIZE];
    MarkFound(dynMsg);
    if (hmac == NULL || !hmac->active || md == NULL) {
        return 0;
    }
    algorithm = hmac->algorithm;
    algorithm->finish(&hmac->inner, digest);
    hmac->inner = hmac->keyedOuter;
    algorithm->append(&hmac->inner, digest, algorithm->digestSize);
    algorithm->finish(&hmac->inner, md);
    hmac->active = false;
    Wipe(digest, sizeof(digest));
    if (len != NULL) {
        *len = (unsigned int)algorithm->digestSize;
    }
    return 1;
}

void DYN_HMAC_CTX_free(void* ctx, DynMsg* dynMsg)
{
    MarkFound(dynMsg);
    if (ctx == NULL) {
        return;
    }
    Wipe(ctx, sizeof(HmacContext));
    free(ctx);
}
