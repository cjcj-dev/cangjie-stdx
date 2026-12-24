/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/*
 * Tests for digest_wasm.c. Not part of the library build. From this directory:
 *
 *   cc -std=c99 -Wall -Wextra -Werror digest_wasm.c digest_wasm_test.c -o digest_wasm_test
 *   ./digest_wasm_test                          standard vectors and API behaviour
 *   python3 digest_wasm_test.py ./digest_wasm_test    comparison with OpenSSL
 *
 * Other modes: "matrix" prints the digests that digest_wasm_test.py checks, and
 * "zeros ALGORITHM BYTES" prints the digest of that many zero bytes.
 */

#include "digest_wasm.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_DIGEST_SIZE 64
#define MILLION 1000000
#define MAX_MATRIX_MESSAGE 1048577
#define MAX_MATRIX_KEY 200
#define ZEROS_CHUNK 1048576

typedef struct Hash {
    const char* name;
    size_t digestSize;
    size_t contextSize; /* 0 when ../native.cj uses the EVP functions */
    int (*init)(void* ctx, DynMsg* dynMsg);
    int (*update)(void* ctx, const void* data, size_t len, DynMsg* dynMsg);
    int (*finish)(unsigned char* md, void* ctx, DynMsg* dynMsg);
} Hash;

static const Hash HASHES[] = {
    {"MD5", 16, MD5_STRUCT_SIZE, DYN_MD5_Init, DYN_MD5_Update, DYN_MD5_Final},
    {"SHA1", 20, SHA1_STRUCT_SIZE, DYN_SHA1_Init, DYN_SHA1_Update, DYN_SHA1_Final},
    {"SHA224", 28, SHA256_STRUCT_SIZE, DYN_SHA224_Init, DYN_SHA224_Update, DYN_SHA224_Final},
    {"SHA256", 32, SHA256_STRUCT_SIZE, DYN_SHA256_Init, DYN_SHA256_Update, DYN_SHA256_Final},
    {"SHA384", 48, SHA512_STRUCT_SIZE, DYN_SHA384_Init, DYN_SHA384_Update, DYN_SHA384_Final},
    {"SHA512", 64, SHA512_STRUCT_SIZE, DYN_SHA512_Init, DYN_SHA512_Update, DYN_SHA512_Final},
    {"SM3", 32, 0, NULL, NULL, NULL}
};

#define HASH_COUNT (sizeof(HASHES) / sizeof(HASHES[0]))

typedef struct DigestVector {
    const char* name;
    const char* message;
    size_t repeat;
    const char* expected;
} DigestVector;

#define TWO_BLOCKS_64 "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
#define TWO_BLOCKS_128 \
    "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmn" \
    "hijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"

/* RFC 1321 appendix A.5, the FIPS 180 examples and GM/T 0004-2012 appendix A. */
static const DigestVector DIGEST_VECTORS[] = {
    {"MD5", "", 1, "d41d8cd98f00b204e9800998ecf8427e"},
    {"MD5", "abc", 1, "900150983cd24fb0d6963f7d28e17f72"},
    {"MD5", "1234567890", 8, "57edf4a22be3c955ac49da2e2107b67a"},
    {"MD5", "a", MILLION, "7707d6ae4e027c70eea2a935c2296f21"},
    {"SHA1", "", 1, "da39a3ee5e6b4b0d3255bfef95601890afd80709"},
    {"SHA1", "abc", 1, "a9993e364706816aba3e25717850c26c9cd0d89d"},
    {"SHA1", TWO_BLOCKS_64, 1, "84983e441c3bd26ebaae4aa1f95129e5e54670f1"},
    {"SHA1", "a", MILLION, "34aa973cd4c4daa4f61eeb2bdbad27316534016f"},
    {"SHA224", "", 1, "d14a028c2a3a2bc9476102bb288234c415a2b01f828ea62ac5b3e42f"},
    {"SHA224", "abc", 1, "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7"},
    {"SHA224", TWO_BLOCKS_64, 1, "75388b16512776cc5dba5da1fd890150b0c6455cb4f58b1952522525"},
    {"SHA224", "a", MILLION, "20794655980c91d8bbb4c1ea97618a4bf03f42581948b2ee4ee7ad67"},
    {"SHA256", "", 1, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
    {"SHA256", "abc", 1, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"},
    {"SHA256", TWO_BLOCKS_64, 1, "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"},
    {"SHA256", "a", MILLION, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"},
    {"SHA384", "", 1,
        "38b060a751ac96384cd9327eb1b1e36a21fdb71114be07434c0cc7bf63f6e1da"
        "274edebfe76f65fbd51ad2f14898b95b"},
    {"SHA384", "abc", 1,
        "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed"
        "8086072ba1e7cc2358baeca134c825a7"},
    {"SHA384", TWO_BLOCKS_128, 1,
        "09330c33f71147e83d192fc782cd1b4753111b173b3b05d22fa08086e3b0f712"
        "fcc7c71a557e2db966c3e9fa91746039"},
    {"SHA384", "a", MILLION,
        "9d0e1809716474cb086e834e310a4a1ced149e9c00f248527972cec5704c2a5b"
        "07b8b3dc38ecc4ebae97ddd87f3d8985"},
    {"SHA512", "", 1,
        "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce"
        "47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e"},
    {"SHA512", "abc", 1,
        "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
        "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"},
    {"SHA512", TWO_BLOCKS_128, 1,
        "8e959b75dae313da8cf4f72814fc143f8f7779c6eb9f7fa17299aeadb6889018"
        "501d289e4900f7e4331b99dec4b5433ac7d329eeb6dd26545e96e55b874be909"},
    {"SHA512", "a", MILLION,
        "e718483d0ce769644e2e42c7bc15b4638e1f98b13b2044285632a803afa973eb"
        "de0ff244877ea60a4cb0432ce577c31beb009c5c2c49aa2e4eadb217ad8cc09b"},
    {"SM3", "", 1, "1ab21d8355cfa17f8e61194831e81a8f22bec8c728fefb747ed035eb5082aa2b"},
    {"SM3", "abc", 1, "66c7f0f462eeedd9d1f2d46bdc10e4e24167c4875cf2f7a2297da02b8f4ba8e0"},
    {"SM3", "abcd", 16, "debe9ff92275b8a138604889c18e5a4d6fdb70e5387e5765293dcba39c0c5732"},
    {"SM3", "a", MILLION, "c8aaf89429554029e231941a2acc0ad61ff2a5acd8fadd25847a3a732b3b02c3"}
};

typedef struct HmacVector {
    const char* name;
    const char* key;
    size_t keyRepeat;
    const char* message;
    const char* expected;
} HmacVector;

#define LONG_KEY_MESSAGE "Test Using Larger Than Block-Size Key - Hash Key First"

/* RFC 2202 and RFC 4231 test cases 1, 2 and 6. No standard lists HMAC-SM3 values, so OpenSSL computed those. */
static const HmacVector HMAC_VECTORS[] = {
    {"MD5", "\x0b", 16, "Hi There", "9294727a3638bb1c13f48ef8158bfc9d"},
    {"MD5", "Jefe", 1, "what do ya want for nothing?", "750c783e6ab0b503eaa86e310a5db738"},
    {"MD5", "\xaa", 80, LONG_KEY_MESSAGE, "6b1ab7fe4bd7bf8f0b62e6ce61b9d0cd"},
    {"SHA1", "\x0b", 20, "Hi There", "b617318655057264e28bc0b6fb378c8ef146be00"},
    {"SHA1", "Jefe", 1, "what do ya want for nothing?", "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79"},
    {"SHA1", "\xaa", 80, LONG_KEY_MESSAGE, "aa4ae5e15272d00e95705637ce8a3b55ed402112"},
    {"SHA224", "\x0b", 20, "Hi There", "896fb1128abbdf196832107cd49df33f47b4b1169912ba4f53684b22"},
    {"SHA224", "Jefe", 1, "what do ya want for nothing?",
        "a30e01098bc6dbbf45690f3a7e9e6d0f8bbea2a39e6148008fd05e44"},
    {"SHA224", "\xaa", 131, LONG_KEY_MESSAGE, "95e9a0db962095adaebe9b2d6f0dbce2d499f112f2d2b7273fa6870e"},
    {"SHA256", "\x0b", 20, "Hi There", "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"},
    {"SHA256", "Jefe", 1, "what do ya want for nothing?",
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"},
    {"SHA256", "\xaa", 131, LONG_KEY_MESSAGE,
        "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"},
    {"SHA384", "\x0b", 20, "Hi There",
        "afd03944d84895626b0825f4ab46907f15f9dadbe4101ec682aa034c7cebc59c"
        "faea9ea9076ede7f4af152e8b2fa9cb6"},
    {"SHA384", "Jefe", 1, "what do ya want for nothing?",
        "af45d2e376484031617f78d2b58a6b1b9c7ef464f5a01b47e42ec3736322445e"
        "8e2240ca5e69e2c78b3239ecfab21649"},
    {"SHA384", "\xaa", 131, LONG_KEY_MESSAGE,
        "4ece084485813e9088d2c63a041bc5b44f9ef1012a2b588f3cd11f05033ac4c6"
        "0c2ef6ab4030fe8296248df163f44952"},
    {"SHA512", "\x0b", 20, "Hi There",
        "87aa7cdea5ef619d4ff0b4241a1d6cb02379f4e2ce4ec2787ad0b30545e17cde"
        "daa833b7d6b8a702038b274eaea3f4e4be9d914eeb61f1702e696c203a126854"},
    {"SHA512", "Jefe", 1, "what do ya want for nothing?",
        "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea250554"
        "9758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737"},
    {"SHA512", "\xaa", 131, LONG_KEY_MESSAGE,
        "80b24263c7c1a3ebb71493c1dd7be8b49b46d1f41b4aeec1121b013783f8f352"
        "6b56d037e05f2598bd0fd2215d6a1e5295e64f73f63f0aec8b915a985d786598"},
    {"SM3", "\x0b", 20, "Hi There", "51b00d1fb49832bfb01c3ce27848e59f871d9ba938dc563b338ca964755cce70"},
    {"SM3", "Jefe", 1, "what do ya want for nothing?",
        "2e87f1d16862e6d964b50a5200bf2b10b764faa9680a296a2405f24bec39f882"},
    {"SM3", "\xaa", 131, LONG_KEY_MESSAGE,
        "b4fd844e13342002f0b2e0690ea7741f1497d993a70494cea601e657bedf67a0"}
};

static int g_checks = 0;
static int g_failures = 0;
static DynMsg g_dynMsg;

static void Check(bool passed, const char* algorithm, const char* what)
{
    g_checks++;
    if (!passed) {
        g_failures++;
        printf("FAIL %s: %s\n", algorithm, what);
    }
}

/* Marks the message as failed, so that Reported() proves the callee updated it. */
static DynMsg* Unset(void)
{
    g_dynMsg.found = false;
    g_dynMsg.funcName = "unset";
    return &g_dynMsg;
}

static bool Reported(void)
{
    return g_dynMsg.found && g_dynMsg.funcName == NULL;
}

/* Runs one of the calls below, which take Unset() as their message, and checks both results. */
#define SUCCEEDS(call) ((call) == 1 && Reported())
#define REJECTS(call) ((call) == 0 && Reported())

static void* Allocate(size_t size)
{
    void* memory = malloc(size > 0 ? size : 1);
    if (memory == NULL) {
        printf("FAIL out of memory\n");
        exit(EXIT_FAILURE);
    }
    return memory;
}

static void ToHex(const uint8_t* bytes, size_t size, char* hex)
{
    size_t i;
    for (i = 0; i < size; i++) {
        (void)sprintf(hex + i * 2, "%02x", bytes[i]);
    }
}

static bool Matches(const uint8_t* digest, size_t size, const char* expected)
{
    char hex[MAX_DIGEST_SIZE * 2 + 1] = {0};
    ToHex(digest, size, hex);
    return strcmp(hex, expected) == 0;
}

static const Hash* FindHash(const char* name)
{
    size_t i;
    for (i = 0; i < HASH_COUNT; i++) {
        if (strcmp(HASHES[i].name, name) == 0) {
            return &HASHES[i];
        }
    }
    printf("FAIL unknown algorithm %s\n", name);
    exit(EXIT_FAILURE);
}

static uint8_t* Repeat(const char* text, size_t count, size_t* size)
{
    size_t length = strlen(text);
    uint8_t* bytes = (uint8_t*)Allocate(length * count);
    size_t i;
    for (i = 0; i < count; i++) {
        memcpy(bytes + i * length, text, length);
    }
    *size = length * count;
    return bytes;
}

static bool UpdateEvp(void* ctx, const uint8_t* data, size_t size, size_t chunk)
{
    bool ok = true;
    while (size > 0) {
        size_t taken = size < chunk ? size : chunk;
        ok = SUCCEEDS(DYN_EVP_DigestUpdate(ctx, data, (int64_t)taken, Unset())) && ok;
        data += taken;
        size -= taken;
    }
    return ok;
}

/* The call sequence of sm3.cj. */
static bool HashEvp(const Hash* hash, const uint8_t* data, size_t size, size_t chunk, uint8_t* digest)
{
    unsigned int length = 0;
    void* ctx = DYN_EVP_MD_CTX_new(Unset());
    const void* type = DYN_EVP_get_digestbyname(hash->name, Unset());
    bool ok = ctx != NULL && type != NULL;
    ok = ok && SUCCEEDS(DYN_EVP_DigestInit_ex(ctx, type, NULL, Unset()));
    ok = ok && UpdateEvp(ctx, data, size, chunk);
    ok = ok && SUCCEEDS(DYN_EVP_DigestFinal_ex(ctx, digest, &length, Unset())) && length == hash->digestSize;
    DYN_EVP_MD_CTX_free(ctx, Unset());
    return ok && Reported();
}

static bool UpdateDirect(const Hash* hash, void* ctx, const uint8_t* data, size_t size, size_t chunk)
{
    bool ok = true;
    while (size > 0) {
        size_t taken = size < chunk ? size : chunk;
        ok = SUCCEEDS(hash->update(ctx, data, taken, Unset())) && ok;
        data += taken;
        size -= taken;
    }
    return ok;
}

/* The call sequence of md5.cj and sha*.cj, in a context of exactly the size they allocate. */
static bool HashDirect(const Hash* hash, const uint8_t* data, size_t size, size_t chunk, uint8_t* digest)
{
    void* ctx = Allocate(hash->contextSize);
    bool ok = SUCCEEDS(hash->init(ctx, Unset()));
    ok = ok && UpdateDirect(hash, ctx, data, size, chunk);
    ok = ok && SUCCEEDS(hash->finish(digest, ctx, Unset()));
    free(ctx);
    return ok;
}

static bool HashMessage(const Hash* hash, const uint8_t* data, size_t size, size_t chunk, uint8_t* digest)
{
    return hash->contextSize > 0 ? HashDirect(hash, data, size, chunk, digest) :
                                   HashEvp(hash, data, size, chunk, digest);
}

/* The call sequence of hmac.cj. */
static bool HmacMessage(const Hash* hash, const uint8_t* key, size_t keySize, const uint8_t* data, size_t size,
    size_t chunk, uint8_t* digest)
{
    unsigned int length = 0;
    void* ctx = DYN_HMAC_CTX_new(Unset());
    const void* type = DYN_EVP_get_digestbyname(hash->name, Unset());
    bool ok = ctx != NULL && type != NULL;
    ok = ok && SUCCEEDS(DYN_HMAC_Init_ex(ctx, key, (int)keySize, type, NULL, Unset()));
    while (ok && size > 0) {
        size_t taken = size < chunk ? size : chunk;
        ok = SUCCEEDS(DYN_HMAC_Update(ctx, data, taken, Unset()));
        data += taken;
        size -= taken;
    }
    ok = ok && SUCCEEDS(DYN_HMAC_Final(ctx, digest, &length, Unset())) && length == hash->digestSize;
    DYN_HMAC_CTX_free(ctx, Unset());
    return ok && Reported();
}

static void TestDigestVectors(void)
{
    static const size_t chunks[] = {1, 63, 65, 129, (size_t)-1};
    size_t i;
    size_t j;
    for (i = 0; i < sizeof(DIGEST_VECTORS) / sizeof(DIGEST_VECTORS[0]); i++) {
        const DigestVector* vector = &DIGEST_VECTORS[i];
        const Hash* hash = FindHash(vector->name);
        size_t size;
        uint8_t* message = Repeat(vector->message, vector->repeat, &size);
        char what[64];
        (void)snprintf(what, sizeof(what), "\"%.12s\" x %lu", vector->message, (unsigned long)vector->repeat);
        for (j = 0; j < sizeof(chunks) / sizeof(chunks[0]); j++) {
            uint8_t digest[MAX_DIGEST_SIZE] = {0};
            bool ok = HashMessage(hash, message, size, chunks[j], digest);
            Check(ok && Matches(digest, hash->digestSize, vector->expected), vector->name, what);
            memset(digest, 0, sizeof(digest));
            ok = HashEvp(hash, message, size, chunks[j], digest);
            Check(ok && Matches(digest, hash->digestSize, vector->expected), vector->name, what);
        }
        free(message);
    }
}

static void TestHmacVectors(void)
{
    static const size_t chunks[] = {1, 5, (size_t)-1};
    size_t i;
    size_t j;
    for (i = 0; i < sizeof(HMAC_VECTORS) / sizeof(HMAC_VECTORS[0]); i++) {
        const HmacVector* vector = &HMAC_VECTORS[i];
        const Hash* hash = FindHash(vector->name);
        size_t keySize;
        uint8_t* key = Repeat(vector->key, vector->keyRepeat, &keySize);
        char what[64];
        (void)snprintf(what, sizeof(what), "HMAC \"%.12s\" with a %lu byte key", vector->message,
            (unsigned long)keySize);
        for (j = 0; j < sizeof(chunks) / sizeof(chunks[0]); j++) {
            uint8_t digest[MAX_DIGEST_SIZE] = {0};
            bool ok = HmacMessage(hash, key, keySize, (const uint8_t*)vector->message, strlen(vector->message),
                chunks[j], digest);
            Check(ok && Matches(digest, hash->digestSize, vector->expected), vector->name, what);
        }
        free(key);
    }
}

/* reset() in md5.cj and sha*.cj calls Init again on the same context, finished or not. */
static void TestDirectReuse(const Hash* hash, const char* expectedAbc)
{
    uint8_t digest[MAX_DIGEST_SIZE];
    void* ctx = Allocate(hash->contextSize);
    memset(ctx, 0xa5, hash->contextSize);
    Check(SUCCEEDS(hash->init(ctx, Unset())) && SUCCEEDS(hash->update(ctx, "discarded", 9, Unset())), hash->name,
        "first use");
    Check(SUCCEEDS(hash->init(ctx, Unset())) && SUCCEEDS(hash->update(ctx, "abc", 3, Unset())) &&
        SUCCEEDS(hash->finish(digest, ctx, Unset())) && Matches(digest, hash->digestSize, expectedAbc),
        hash->name, "reset before finish");
    Check(SUCCEEDS(hash->init(ctx, Unset())) && SUCCEEDS(hash->update(ctx, NULL, 0, Unset())) &&
        SUCCEEDS(hash->update(ctx, "abc", 3, Unset())) && SUCCEEDS(hash->finish(digest, ctx, Unset())) &&
        Matches(digest, hash->digestSize, expectedAbc),
        hash->name, "reset after finish");
    Check(REJECTS(hash->init(NULL, Unset())) && REJECTS(hash->update(NULL, "abc", 3, Unset())) &&
        REJECTS(hash->finish(digest, NULL, Unset())) && REJECTS(hash->update(ctx, NULL, 1, Unset())),
        hash->name, "null arguments");
    free(ctx);
}

static void TestEvpReuse(const Hash* hash, const char* expectedAbc)
{
    uint8_t digest[MAX_DIGEST_SIZE];
    const void* type = DYN_EVP_get_digestbyname(hash->name, Unset());
    void* ctx = DYN_EVP_MD_CTX_new(Unset());
    Check(REJECTS(DYN_EVP_DigestInit_ex(ctx, NULL, NULL, Unset())) &&
        REJECTS(DYN_EVP_DigestUpdate(ctx, "abc", 3, Unset())) &&
        REJECTS(DYN_EVP_DigestFinal_ex(ctx, digest, NULL, Unset())),
        hash->name, "EVP use before init");
    Check(SUCCEEDS(DYN_EVP_DigestInit_ex(ctx, type, NULL, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestUpdate(ctx, "discarded", 9, Unset())) &&
        REJECTS(DYN_EVP_DigestUpdate(ctx, "abc", -1, Unset())),
        hash->name, "EVP first use");
    Check(SUCCEEDS(DYN_EVP_DigestInit_ex(ctx, NULL, NULL, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestUpdate(ctx, "abc", 3, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestFinal_ex(ctx, digest, NULL, Unset())) &&
        Matches(digest, hash->digestSize, expectedAbc),
        hash->name, "EVP restart");
    Check(REJECTS(DYN_EVP_DigestUpdate(ctx, "abc", 3, Unset())) &&
        REJECTS(DYN_EVP_DigestFinal_ex(ctx, digest, NULL, Unset())),
        hash->name, "EVP use after final");
    DYN_EVP_MD_CTX_free(ctx, Unset());
    Check(Reported(), hash->name, "EVP free");
}

static bool HmacOnce(void* ctx, const char* message, uint8_t* digest)
{
    return SUCCEEDS(DYN_HMAC_Update(ctx, (const unsigned char*)message, strlen(message), Unset())) &&
        SUCCEEDS(DYN_HMAC_Final(ctx, digest, NULL, Unset()));
}

static void TestHmacReuse(const Hash* hash)
{
    static const char message[] = "what do ya want for nothing?";
    uint8_t expected[MAX_DIGEST_SIZE];
    uint8_t digest[MAX_DIGEST_SIZE];
    const void* type = DYN_EVP_get_digestbyname(hash->name, Unset());
    const void* other = DYN_EVP_get_digestbyname(strcmp(hash->name, "MD5") == 0 ? "SHA512" : "MD5", Unset());
    void* ctx = DYN_HMAC_CTX_new(Unset());

    Check(HmacMessage(hash, (const uint8_t*)"Jefe", 4, (const uint8_t*)message, strlen(message), 100, expected),
        hash->name, "HMAC reference");
    Check(REJECTS(DYN_HMAC_Init_ex(ctx, "Jefe", 4, NULL, NULL, Unset())) &&
        REJECTS(DYN_HMAC_Init_ex(ctx, NULL, 0, type, NULL, Unset())) &&
        REJECTS(DYN_HMAC_Init_ex(ctx, "Jefe", -1, type, NULL, Unset())) &&
        REJECTS(DYN_HMAC_Update(ctx, (const unsigned char*)"abc", 3, Unset())) &&
        REJECTS(DYN_HMAC_Final(ctx, digest, NULL, Unset())),
        hash->name, "HMAC use before init");
    Check(SUCCEEDS(DYN_HMAC_Init_ex(ctx, "Jefe", 4, type, NULL, Unset())) && HmacOnce(ctx, message, digest) &&
        memcmp(digest, expected, hash->digestSize) == 0,
        hash->name, "HMAC first use");
    Check(REJECTS(DYN_HMAC_Update(ctx, (const unsigned char*)"abc", 3, Unset())) &&
        REJECTS(DYN_HMAC_Final(ctx, digest, NULL, Unset())),
        hash->name, "HMAC use after final");
    memset(digest, 0, sizeof(digest));
    Check(SUCCEEDS(DYN_HMAC_Init_ex(ctx, NULL, 0, NULL, NULL, Unset())) && HmacOnce(ctx, message, digest) &&
        memcmp(digest, expected, hash->digestSize) == 0,
        hash->name, "HMAC restart with the same key");
    Check(SUCCEEDS(DYN_HMAC_Init_ex(ctx, "other", 5, NULL, NULL, Unset())) && HmacOnce(ctx, message, digest) &&
        memcmp(digest, expected, hash->digestSize) != 0,
        hash->name, "HMAC restart with another key");
    Check(REJECTS(DYN_HMAC_Init_ex(ctx, NULL, 0, other, NULL, Unset())), hash->name,
        "HMAC algorithm change without a key");
    DYN_HMAC_CTX_free(ctx, Unset());
    Check(Reported(), hash->name, "HMAC free");
}

static void TestAlgorithmSwitch(void)
{
    static const char hmacMsg[] = "what do ya want for nothing?";
    static const char expectedSha512Abc[] =
        "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
        "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f";
    static const char expectedMd5Abc[] = "900150983cd24fb0d6963f7d28e17f72";
    static const char expectedHmacSha512Jefe[] =
        "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea250554"
        "9758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737";
    static const char expectedHmacMd5Jefe[] = "750c783e6ab0b503eaa86e310a5db738";
    static const char expectedHmacMd5Long[] = "6b1ab7fe4bd7bf8f0b62e6ce61b9d0cd";
    const void* sha512 = DYN_EVP_get_digestbyname("SHA512", Unset());
    const void* md5 = DYN_EVP_get_digestbyname("MD5", Unset());
    uint8_t digest[MAX_DIGEST_SIZE];
    unsigned int outLen = 0;
    uint8_t longKey[131];
    void* evpCtx = DYN_EVP_MD_CTX_new(Unset());
    void* hmacCtx = DYN_HMAC_CTX_new(Unset());

    memset(longKey, 0xaa, sizeof(longKey));

    /* EVP: switch SHA-512 -> MD5 mid-stream (before finish), then after finish. */
    Check(evpCtx != NULL && sha512 != NULL && md5 != NULL, "switch", "EVP setup");
    Check(SUCCEEDS(DYN_EVP_DigestInit_ex(evpCtx, sha512, NULL, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestUpdate(evpCtx, TWO_BLOCKS_128, (int64_t)strlen(TWO_BLOCKS_128), Unset())) &&
        SUCCEEDS(DYN_EVP_DigestInit_ex(evpCtx, md5, NULL, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestUpdate(evpCtx, "abc", 3, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestFinal_ex(evpCtx, digest, &outLen, Unset())) &&
        outLen == 16 && Matches(digest, 16, expectedMd5Abc),
        "switch", "EVP SHA512 -> MD5 mid-stream");
    Check(SUCCEEDS(DYN_EVP_DigestInit_ex(evpCtx, sha512, NULL, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestUpdate(evpCtx, "abc", 3, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestFinal_ex(evpCtx, digest, &outLen, Unset())) &&
        outLen == 64 && Matches(digest, 64, expectedSha512Abc) &&
        SUCCEEDS(DYN_EVP_DigestInit_ex(evpCtx, md5, NULL, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestUpdate(evpCtx, "abc", 3, Unset())) &&
        SUCCEEDS(DYN_EVP_DigestFinal_ex(evpCtx, digest, &outLen, Unset())) &&
        outLen == 16 && Matches(digest, 16, expectedMd5Abc),
        "switch", "EVP SHA512 -> MD5 after finish");
    DYN_EVP_MD_CTX_free(evpCtx, Unset());
    Check(Reported(), "switch", "EVP free");

    /* HMAC: switch SHA-512 -> MD5 mid-stream, after finish, and with long key. */
    Check(hmacCtx != NULL, "switch", "HMAC setup");
    Check(SUCCEEDS(DYN_HMAC_Init_ex(hmacCtx, longKey, (int)sizeof(longKey), sha512, NULL, Unset())) &&
        SUCCEEDS(DYN_HMAC_Update(hmacCtx, (const unsigned char*)LONG_KEY_MESSAGE, strlen(LONG_KEY_MESSAGE), Unset())) &&
        SUCCEEDS(DYN_HMAC_Init_ex(hmacCtx, "Jefe", 4, md5, NULL, Unset())) &&
        SUCCEEDS(DYN_HMAC_Update(hmacCtx, (const unsigned char*)hmacMsg, strlen(hmacMsg), Unset())) &&
        SUCCEEDS(DYN_HMAC_Final(hmacCtx, digest, &outLen, Unset())) &&
        outLen == 16 && Matches(digest, 16, expectedHmacMd5Jefe),
        "switch", "HMAC SHA512 -> MD5 mid-stream");
    Check(SUCCEEDS(DYN_HMAC_Init_ex(hmacCtx, "Jefe", 4, sha512, NULL, Unset())) &&
        SUCCEEDS(DYN_HMAC_Update(hmacCtx, (const unsigned char*)hmacMsg, strlen(hmacMsg), Unset())) &&
        SUCCEEDS(DYN_HMAC_Final(hmacCtx, digest, &outLen, Unset())) &&
        outLen == 64 && Matches(digest, 64, expectedHmacSha512Jefe) &&
        SUCCEEDS(DYN_HMAC_Init_ex(hmacCtx, longKey, 80, md5, NULL, Unset())) &&
        SUCCEEDS(DYN_HMAC_Update(hmacCtx, (const unsigned char*)LONG_KEY_MESSAGE, strlen(LONG_KEY_MESSAGE), Unset())) &&
        SUCCEEDS(DYN_HMAC_Final(hmacCtx, digest, &outLen, Unset())) &&
        outLen == 16 && Matches(digest, 16, expectedHmacMd5Long),
        "switch", "HMAC SHA512 -> MD5 after finish");
    Check(SUCCEEDS(DYN_HMAC_Init_ex(hmacCtx, NULL, 0, NULL, NULL, Unset())) &&
        SUCCEEDS(DYN_HMAC_Update(hmacCtx, (const unsigned char*)LONG_KEY_MESSAGE, strlen(LONG_KEY_MESSAGE), Unset())) &&
        SUCCEEDS(DYN_HMAC_Final(hmacCtx, digest, &outLen, Unset())) &&
        outLen == 16 && Matches(digest, 16, expectedHmacMd5Long),
        "switch", "HMAC restart after SHA512 -> MD5 switch");
    DYN_HMAC_CTX_free(hmacCtx, Unset());
    Check(Reported(), "switch", "HMAC free");
}

static void TestHelpers(void)
{
    static const char* const unknown[] = {"", "MD", "MD55", "SHA", "SHA2566", "SM4"};
    const uint8_t left[4] = {1, 2, 3, 4};
    uint8_t right[4] = {1, 2, 3, 4};
    DynMsg* dynMsg = MallocDynMsg();
    size_t i;

    Check(dynMsg != NULL && dynMsg->found && dynMsg->funcName == NULL, "helpers", "MallocDynMsg");
    FreeDynMsg(dynMsg);
    FreeDynMsg(NULL);
    DYN_EVP_MD_CTX_free(NULL, NULL);
    DYN_HMAC_CTX_free(NULL, NULL);

    Check(DYN_EVP_sm3(Unset()) == DYN_EVP_get_digestbyname("SM3", NULL) && Reported(), "helpers", "DYN_EVP_sm3");
    Check(DYN_EVP_get_digestbyname("sha256", NULL) == DYN_EVP_get_digestbyname("SHA256", NULL), "helpers",
        "digest names ignore case");
    Check(DYN_EVP_get_digestbyname(NULL, NULL) == NULL, "helpers", "null digest name");
    for (i = 0; i < sizeof(unknown) / sizeof(unknown[0]); i++) {
        Check(DYN_EVP_get_digestbyname(unknown[i], Unset()) == NULL && Reported(), "helpers", "unknown digest name");
    }

    Check(DYN_CRYPTO_memcmp(left, right, 4, Unset()) == 0 && Reported(), "helpers", "equal bytes");
    Check(DYN_CRYPTO_memcmp(NULL, NULL, 0, NULL) == 0, "helpers", "compare nothing");
    for (i = 0; i < 4; i++) {
        right[i] ^= 0x80;
        Check(DYN_CRYPTO_memcmp(left, right, 4, NULL) != 0, "helpers", "different bytes");
        right[i] ^= 0x80;
    }
}

static int RunTests(void)
{
    size_t i;
    TestDigestVectors();
    TestHmacVectors();
    for (i = 0; i < sizeof(DIGEST_VECTORS) / sizeof(DIGEST_VECTORS[0]); i++) {
        const DigestVector* vector = &DIGEST_VECTORS[i];
        if (strcmp(vector->message, "abc") == 0) {
            const Hash* hash = FindHash(vector->name);
            if (hash->contextSize > 0) {
                TestDirectReuse(hash, vector->expected);
            }
            TestEvpReuse(hash, vector->expected);
            TestHmacReuse(hash);
        }
    }
    TestAlgorithmSwitch();
    TestHelpers();
    printf("%d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}

/* digest_wasm_test.py generates the same bytes. */
static void FillPattern(uint8_t* bytes, size_t size, unsigned int seed)
{
    size_t i;
    for (i = 0; i < size; i++) {
        bytes[i] = (uint8_t)(i * 167 + (i >> 8) + seed);
    }
}

static int PrintMatrix(void)
{
    static const size_t sizes[] = {
        0, 1, 3, 55, 56, 57, 63, 64, 65, 111, 112, 113, 119, 120, 127, 128, 129, 1000, MAX_MATRIX_MESSAGE
    };
    static const size_t keySizes[] = {0, 1, 20, 63, 64, 65, 127, 128, 129, MAX_MATRIX_KEY};
    static const size_t chunks[] = {1, 7, (size_t)-1};
    uint8_t* message = (uint8_t*)Allocate(MAX_MATRIX_MESSAGE);
    uint8_t key[MAX_MATRIX_KEY];
    uint8_t digest[MAX_DIGEST_SIZE];
    size_t h;
    size_t i;
    size_t j;
    size_t k;

    FillPattern(message, MAX_MATRIX_MESSAGE, 13);
    FillPattern(key, sizeof(key), 91);
    for (h = 0; h < HASH_COUNT; h++) {
        const Hash* hash = &HASHES[h];
        for (i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
            for (j = 0; j < sizeof(chunks) / sizeof(chunks[0]); j++) {
                char hex[MAX_DIGEST_SIZE * 2 + 1] = {0};
                if (!HashMessage(hash, message, sizes[i], chunks[j], digest)) {
                    return EXIT_FAILURE;
                }
                ToHex(digest, hash->digestSize, hex);
                printf("digest %s - %lu %s\n", hash->name, (unsigned long)sizes[i], hex);
            }
            for (k = 0; k < sizeof(keySizes) / sizeof(keySizes[0]); k++) {
                char hex[MAX_DIGEST_SIZE * 2 + 1] = {0};
                if (!HmacMessage(hash, key, keySizes[k], message, sizes[i], chunks[k % 3], digest)) {
                    return EXIT_FAILURE;
                }
                ToHex(digest, hash->digestSize, hex);
                printf("hmac %s %lu %lu %s\n", hash->name, (unsigned long)keySizes[k], (unsigned long)sizes[i], hex);
            }
        }
    }
    free(message);
    return EXIT_SUCCESS;
}

static int PrintZeros(const char* name, const char* count)
{
    const Hash* hash = FindHash(name);
    unsigned long long remaining = strtoull(count, NULL, 10);
    uint8_t* zeros = (uint8_t*)Allocate(ZEROS_CHUNK);
    uint8_t digest[MAX_DIGEST_SIZE];
    char hex[MAX_DIGEST_SIZE * 2 + 1] = {0};
    void* ctx = DYN_EVP_MD_CTX_new(NULL);
    bool ok = SUCCEEDS(DYN_EVP_DigestInit_ex(ctx, DYN_EVP_get_digestbyname(name, NULL), NULL, Unset()));

    memset(zeros, 0, ZEROS_CHUNK);
    while (ok && remaining > 0) {
        size_t taken = remaining < ZEROS_CHUNK ? (size_t)remaining : ZEROS_CHUNK;
        ok = UpdateEvp(ctx, zeros, taken, taken);
        remaining -= taken;
    }
    ok = ok && SUCCEEDS(DYN_EVP_DigestFinal_ex(ctx, digest, NULL, Unset()));
    DYN_EVP_MD_CTX_free(ctx, NULL);
    free(zeros);
    if (!ok) {
        return EXIT_FAILURE;
    }
    ToHex(digest, hash->digestSize, hex);
    printf("%s\n", hex);
    return EXIT_SUCCESS;
}

int main(int argc, char** argv)
{
    if (argc == 2 && strcmp(argv[1], "matrix") == 0) {
        return PrintMatrix();
    }
    if (argc == 4 && strcmp(argv[1], "zeros") == 0) {
        return PrintZeros(argv[2], argv[3]);
    }
    return RunTests();
}
