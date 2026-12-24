/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/*
 * Tests for crypto_wasm.c: published vectors, random bytes and error handling. Not part of the
 * library build. From this directory:
 *
 *   cc -std=c99 -O2 -Wall -Wextra -Werror crypto_wasm.c crypto_wasm_test.c -o crypto_wasm_test
 *   ./crypto_wasm_test
 *
 * It also runs on WebAssembly. crypto_wasm_openssl_test.c compares the ciphers with OpenSSL.
 */

#include "crypto_wasm.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define BLOCK_SIZE 16
#define MAX_TEXT 128
#define MILLION 1000000
#define ENTROPY_LIMIT 256
#define COUNT(array) (sizeof(array) / sizeof((array)[0]))

#define CHECK(condition) Check((condition), #condition, __LINE__)

typedef struct Vector {
    const char* cipher;
    const char* iv;
    const char* aad;
    const char* plaintext;
    const char* ciphertext;
    const char* tag;
} Vector;

static const char* const KEY = "0123456789abcdeffedcba9876543210";

/* draft-ribose-cfrg-sm4-10, appendix A.2, and RFC 8998, appendix A.1. */
static const Vector VECTORS[] = {
    {"SM4-ECB", NULL, NULL, "aaaaaaaabbbbbbbbccccccccddddddddeeeeeeeeffffffffaaaaaaaabbbbbbbb",
        "5ec8143de509cff7b5179f8f474b86192f1d305a7fb17df985f81c8482192304", NULL},
    {"SM4-CBC", "000102030405060708090a0b0c0d0e0f", NULL,
        "aaaaaaaabbbbbbbbccccccccddddddddeeeeeeeeffffffffaaaaaaaabbbbbbbb",
        "78ebb11cc40b0a48312aaeb2040244cb4cb7016951909226979b0d15dc6a8f6d", NULL},
    {"SM4-OFB", "000102030405060708090a0b0c0d0e0f", NULL,
        "aaaaaaaabbbbbbbbccccccccddddddddeeeeeeeeffffffffaaaaaaaabbbbbbbb",
        "ac3236cb861dd316e6413b4e3c7524b71d01aca2487ca582cbf5463e6698539b", NULL},
    {"SM4-CFB", "000102030405060708090a0b0c0d0e0f", NULL,
        "aaaaaaaabbbbbbbbccccccccddddddddeeeeeeeeffffffffaaaaaaaabbbbbbbb",
        "ac3236cb861dd316e6413b4e3c7524b769d4c54ed433b9a0346009beb37b2b3f", NULL},
    {"SM4-CTR", "000102030405060708090a0b0c0d0e0f", NULL,
        "aaaaaaaaaaaaaaaabbbbbbbbbbbbbbbbccccccccccccccccdddddddddddddddd"
        "eeeeeeeeeeeeeeeeffffffffffffffffaaaaaaaaaaaaaaaabbbbbbbbbbbbbbbb",
        "ac3236cb970cc20791364c395a1342d1a3cbc1878c6f30cd074cce385cdd70c7"
        "f234bc0e24c11980fd1286310ce37b926e02fcd0faa0baf38b2933851d824514", NULL},
    {"SM4-GCM", "00001234567800000000abcd", "feedfacedeadbeeffeedfacedeadbeefabaddad2",
        "aaaaaaaaaaaaaaaabbbbbbbbbbbbbbbbccccccccccccccccdddddddddddddddd"
        "eeeeeeeeeeeeeeeeffffffffffffffffeeeeeeeeeeeeeeeeaaaaaaaaaaaaaaaa",
        "17f399f08c67d5ee19d0dc9969c4bb7d5fd46fd3756489069157b282bb200735"
        "d82710ca5c22f0ccfa7cbf93d496ac15a56834cbcf98c397b4024a2691233b8d",
        "83de3541e4c2b58177e065a9bf7b62ec"}
};

static int failures = 0;

static void Check(bool condition, const char* text, int line)
{
    if (!condition) {
        failures++;
        printf("FAIL line %d: %s\n", line, text);
    }
}

static uint8_t FromHexDigit(char digit)
{
    return (uint8_t)(digit <= '9' ? digit - '0' : digit - 'a' + 10);
}

static size_t FromHex(const char* hex, uint8_t* bytes)
{
    size_t size = strlen(hex) / 2;
    size_t i;
    for (i = 0; i < size; i++) {
        bytes[i] = (uint8_t)((FromHexDigit(hex[2 * i]) << 4) | FromHexDigit(hex[2 * i + 1]));
    }
    return size;
}

static bool EqualsHex(const uint8_t* bytes, const char* hex)
{
    uint8_t expected[MAX_TEXT];
    size_t size = FromHex(hex, expected);
    return memcmp(bytes, expected, size) == 0;
}

static bool AllEqual(const uint8_t* bytes, size_t size, uint8_t value)
{
    size_t i;
    for (i = 0; i < size; i++) {
        if (bytes[i] != value) {
            return false;
        }
    }
    return true;
}

/**============= Random bytes =============*/

#if !defined(__wasm__)
/* Replaces the function of the C library, so that the tests can count the requests and make them fail. */
static int entropyRequests = 0;
static int failingRequest = 0;
static size_t largestRequest = 0;

int getentropy(void* buf, size_t size);

int getentropy(void* buf, size_t size)
{
    FILE* source = NULL;
    size_t received;
    entropyRequests++;
    if (size > largestRequest) {
        largestRequest = size;
    }
    if (size > ENTROPY_LIMIT || entropyRequests == failingRequest) {
        return -1;
    }
    source = fopen("/dev/urandom", "rb");
    if (source == NULL) {
        return -1;
    }
    received = fread(buf, 1, size, source);
    fclose(source);
    return received == size ? 0 : -1;
}

static void TestEntropyRequests(int (*random)(unsigned char* buf, int len, DynMsg* dynMsg))
{
    uint8_t buf[1024];
    DynMsg message = {true, NULL};

    entropyRequests = 0;
    largestRequest = 0;
    CHECK(random(buf, sizeof(buf), &message) == 1);
    CHECK(entropyRequests == 4 && largestRequest == ENTROPY_LIMIT);

    for (failingRequest = 1; failingRequest <= 4; failingRequest++) {
        entropyRequests = 0;
        message.found = true;
        CHECK(random(buf, sizeof(buf), &message) == 0);
        CHECK(entropyRequests == failingRequest);
        CHECK(!message.found && message.funcName != NULL && strcmp(message.funcName, "getentropy") == 0);
        entropyRequests = 0;
        CHECK(random(buf, sizeof(buf), NULL) == 0);
    }
    failingRequest = 0;
}
#endif

static void TestRandom(int (*random)(unsigned char* buf, int len, DynMsg* dynMsg))
{
    static const int sizes[] = {16, 255, 256, 257, 512, 1000, 1024};
    uint8_t first[1024 + 1];
    uint8_t second[1024 + 1];
    DynMsg message = {false, "unset"};
    size_t i;
    size_t j;

    for (i = 0; i < COUNT(sizes); i++) {
        size_t size = (size_t)sizes[i];
        memset(first, 0, sizeof(first));
        memset(second, 0, sizeof(second));
        message.found = false;
        CHECK(random(first, sizes[i], &message) == 1);
        CHECK(message.found && message.funcName == NULL);
        CHECK(random(second, sizes[i], NULL) == 1);
        CHECK(memcmp(first, second, size) != 0);
        CHECK(first[size] == 0 && second[size] == 0);
        /* 16 zero bytes in a row have a probability of 2^-128, so every part must have been filled. */
        for (j = 0; j + BLOCK_SIZE <= size; j += BLOCK_SIZE) {
            CHECK(!AllEqual(first + j, BLOCK_SIZE, 0));
        }
        CHECK(!AllEqual(first + size - BLOCK_SIZE, BLOCK_SIZE, 0));
    }

    memset(first, 0x5a, sizeof(first));
    CHECK(random(first, 0, &message) == 1);
    CHECK(random(NULL, 0, &message) == 1);
    CHECK(random(NULL, 16, &message) == 0);
    CHECK(random(first, -1, &message) == 0);
    CHECK(message.found);
    CHECK(AllEqual(first, sizeof(first), 0x5a));
}

/**============= SM4 =============*/

static void* NewContext(const char* name, const uint8_t* key, const uint8_t* iv, bool encrypting)
{
    void* ctx = DYN_EVP_CIPHER_CTX_new(NULL);
    const void* cipher = DYN_EVP_CIPHER_fetch(NULL, name, NULL, NULL);
    int result;
    CHECK(ctx != NULL && cipher != NULL);
    result = encrypting ? DYN_EVP_EncryptInit_ex(ctx, cipher, NULL, key, iv, NULL) :
                          DYN_EVP_DecryptInit_ex(ctx, cipher, NULL, key, iv, NULL);
    CHECK(result == 1);
    return ctx;
}

/* GB/T 32907-2016, appendix A: one encryption, then one million encryptions of the previous result. */
static void TestStandardExamples(void)
{
    uint8_t key[BLOCK_SIZE];
    uint8_t block[BLOCK_SIZE + 1] = {0};
    void* encryptor = NULL;
    void* decryptor = NULL;
    bool ok = true;
    int size = 0;
    int i;

    FromHex(KEY, key);
    memcpy(block, key, sizeof(key));
    encryptor = NewContext("SM4-ECB", key, NULL, true);
    decryptor = NewContext("SM4-ECB", key, NULL, false);
    CHECK(DYN_EVP_CIPHER_CTX_set_padding(encryptor, 0, NULL) == 1);
    CHECK(DYN_EVP_CIPHER_CTX_set_padding(decryptor, 0, NULL) == 1);

    CHECK(DYN_EVP_EncryptUpdate(encryptor, block, &size, block, BLOCK_SIZE, NULL) == 1 && size == BLOCK_SIZE);
    CHECK(EqualsHex(block, "681edf34d206965e86b3e94f536e4246"));
    for (i = 1; i < MILLION; i++) {
        ok = DYN_EVP_EncryptUpdate(encryptor, block, &size, block, BLOCK_SIZE, NULL) == 1 && ok;
    }
    CHECK(ok);
    CHECK(EqualsHex(block, "595298c7c6fd271f0402f804c33d3f66"));
    for (i = 0; i < MILLION; i++) {
        ok = DYN_EVP_DecryptUpdate(decryptor, block, &size, block, BLOCK_SIZE, NULL) == 1 && ok;
    }
    CHECK(ok);
    CHECK(EqualsHex(block, KEY));
    DYN_EVP_CIPHER_CTX_free(encryptor, NULL);
    DYN_EVP_CIPHER_CTX_free(decryptor, NULL);
}

/* Makes the same calls in the same order as SM4.encrypt and SM4.decrypt in ../sm4.cj. */
static void TestVector(const Vector* vector, bool encrypting)
{
    int (*init)(void*, const void*, void*, const unsigned char*, const unsigned char*, DynMsg*) =
        encrypting ? DYN_EVP_EncryptInit_ex : DYN_EVP_DecryptInit_ex;
    int (*update)(void*, unsigned char*, int*, const unsigned char*, int64_t, DynMsg*) =
        encrypting ? DYN_EVP_EncryptUpdate : DYN_EVP_DecryptUpdate;
    int (*finish)(void*, unsigned char*, int*, DynMsg*) =
        encrypting ? DYN_EVP_EncryptFinal_ex : DYN_EVP_DecryptFinal_ex;
    const char* output = encrypting ? vector->ciphertext : vector->plaintext;
    uint8_t key[BLOCK_SIZE];
    uint8_t iv[BLOCK_SIZE] = {0};
    uint8_t text[MAX_TEXT];
    uint8_t result[MAX_TEXT + BLOCK_SIZE] = {0};
    uint8_t tag[BLOCK_SIZE];
    size_t ivSize = vector->iv == NULL ? 0 : FromHex(vector->iv, iv);
    size_t size = FromHex(encrypting ? vector->plaintext : vector->ciphertext, text);
    int written = 0;
    int finalSize = 0;
    DynMsg* message = MallocDynMsg();
    void* ctx = DYN_EVP_CIPHER_CTX_new(message);
    const void* cipher = DYN_EVP_CIPHER_fetch(NULL, vector->cipher, NULL, message);

    FromHex(KEY, key);
    CHECK(init(ctx, cipher, NULL, NULL, NULL, message) == 1);
    if (vector->tag != NULL) {
        CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_SET_IV_LENGTH, (int)ivSize, NULL, message) == 1);
    }
    CHECK(init(ctx, NULL, NULL, key, iv, message) == 1);
    CHECK(DYN_EVP_CIPHER_CTX_set_padding(ctx, 0, message) == 1);
    if (vector->aad != NULL) {
        uint8_t aad[MAX_TEXT];
        size_t aadSize = FromHex(vector->aad, aad);
        CHECK(update(ctx, NULL, &written, aad, (int64_t)aadSize, message) == 1);
    }
    CHECK(update(ctx, result, &written, text, (int64_t)size, message) == 1 && (size_t)written == size);
    if (vector->tag != NULL && !encrypting) {
        FromHex(vector->tag, tag);
        CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_SET_TAG, BLOCK_SIZE, tag, message) == 1);
    }
    CHECK(finish(ctx, result + written, &finalSize, message) == 1 && finalSize == 0);
    CHECK(EqualsHex(result, output));
    if (vector->tag != NULL && encrypting) {
        CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_GET_TAG, BLOCK_SIZE, tag, message) == 1);
        CHECK(EqualsHex(tag, vector->tag));
    }
    CHECK(message->found);
    DYN_EVP_CIPHER_free((void*)cipher, message);
    DYN_EVP_CIPHER_CTX_free(ctx, message);
    FreeDynMsg(message);
}

/* ../sm4.cj accepts an IV of any size for ECB, which does not use it, so nothing may be read from it. */
static void TestUnusedIv(void)
{
    uint8_t key[BLOCK_SIZE] = {0};
    uint8_t* iv = (uint8_t*)malloc(1); /* the address sanitizer reports any access after the first byte */
    uint8_t out[BLOCK_SIZE];
    int size = 0;
    void* ctx = NewContext("SM4-ECB", key, iv, true);
    CHECK(DYN_EVP_EncryptInit_ex(ctx, NULL, NULL, key, iv, NULL) == 1);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, key, BLOCK_SIZE, NULL) == 1 && size == BLOCK_SIZE);
    DYN_EVP_CIPHER_CTX_free(ctx, NULL);
    free(iv);
}

/* Changes every bit of the tag, and one bit of the AAD and of the text. */
static void TestGcmRejection(const Vector* vector)
{
    uint8_t key[BLOCK_SIZE];
    uint8_t iv[BLOCK_SIZE];
    uint8_t aad[MAX_TEXT];
    uint8_t text[MAX_TEXT];
    uint8_t tag[BLOCK_SIZE];
    uint8_t result[MAX_TEXT];
    size_t aadSize = FromHex(vector->aad, aad);
    size_t size = FromHex(vector->ciphertext, text);
    int written = 0;
    int i;

    FromHex(KEY, key);
    FromHex(vector->iv, iv);
    FromHex(vector->tag, tag);
    for (i = 0; i < 8 * BLOCK_SIZE + 3; i++) {
        uint8_t* changed = i < 8 * BLOCK_SIZE ? &tag[i / 8] : i == 8 * BLOCK_SIZE ? aad : text;
        uint8_t bit = i == 8 * BLOCK_SIZE + 2 ? 0 : (uint8_t)(1U << (i % 8)); /* the last message is correct */
        void* ctx = NewContext("SM4-GCM", key, iv, false);
        *changed ^= bit;
        CHECK(DYN_EVP_DecryptUpdate(ctx, NULL, &written, aad, (int64_t)aadSize, NULL) == 1);
        CHECK(DYN_EVP_DecryptUpdate(ctx, result, &written, text, (int64_t)size, NULL) == 1);
        CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_SET_TAG, BLOCK_SIZE, tag, NULL) == 1);
        CHECK(DYN_EVP_DecryptFinal_ex(ctx, result, &written, NULL) == (bit == 0 ? 1 : 0));
        *changed ^= bit;
        DYN_EVP_CIPHER_CTX_free(ctx, NULL);
    }
}

/* Decrypts a block that ends in the given bytes and returns the size without padding, or -1. */
static int UnpadBlock(const uint8_t* plaintext)
{
    uint8_t key[BLOCK_SIZE] = {0};
    uint8_t ciphertext[BLOCK_SIZE];
    uint8_t output[BLOCK_SIZE];
    int size = 0;
    int result;
    void* ctx = NewContext("SM4-ECB", key, NULL, true);

    DYN_EVP_CIPHER_CTX_set_padding(ctx, 0, NULL);
    CHECK(DYN_EVP_EncryptUpdate(ctx, ciphertext, &size, plaintext, BLOCK_SIZE, NULL) == 1);
    CHECK(DYN_EVP_DecryptInit_ex(ctx, NULL, NULL, NULL, NULL, NULL) == 1);
    DYN_EVP_CIPHER_CTX_set_padding(ctx, 1, NULL);
    memset(output, 0xcc, sizeof(output));
    CHECK(DYN_EVP_DecryptUpdate(ctx, output, &size, ciphertext, BLOCK_SIZE, NULL) == 1 && size == 0);
    result = DYN_EVP_DecryptFinal_ex(ctx, output, &size, NULL);
    CHECK(result == 1 || size == 0);
    CHECK(AllEqual(output + size, BLOCK_SIZE - (size_t)size, 0xcc));
    CHECK(memcmp(output, plaintext, (size_t)size) == 0);
    DYN_EVP_CIPHER_CTX_free(ctx, NULL);
    return result == 1 ? size : -1;
}

static void TestPadding(void)
{
    uint8_t block[BLOCK_SIZE];
    int size;
    int i;

    for (size = 0; size < 256; size++) {
        memset(block, size, sizeof(block));
        CHECK(UnpadBlock(block) == (size >= 1 && size <= BLOCK_SIZE ? BLOCK_SIZE - size : -1));
    }
    for (size = 1; size <= BLOCK_SIZE; size++) {
        for (i = 0; i < BLOCK_SIZE - 1; i++) {
            memset(block, size, sizeof(block));
            block[i] ^= 0x80;
            CHECK(UnpadBlock(block) == (i < BLOCK_SIZE - size ? BLOCK_SIZE - size : -1));
        }
    }
}

static void TestErrors(void)
{
    uint8_t key[BLOCK_SIZE] = {1};
    uint8_t in[2 * BLOCK_SIZE] = {2};
    uint8_t out[3 * BLOCK_SIZE];
    int size = -1;
    void* ctx = DYN_EVP_CIPHER_CTX_new(NULL);
    const void* gcm = DYN_EVP_CIPHER_fetch(NULL, "SM4-GCM", NULL, NULL);

    CHECK(DYN_EVP_CIPHER_fetch(NULL, "SM4-XTS", NULL, NULL) == NULL);
    CHECK(DYN_EVP_CIPHER_fetch(NULL, NULL, NULL, NULL) == NULL);
    CHECK(DYN_EVP_sm4_ecb(NULL) == DYN_EVP_CIPHER_fetch(NULL, "SM4-ECB", NULL, NULL));
    CHECK(DYN_EVP_sm4_cbc(NULL) == DYN_EVP_CIPHER_fetch(NULL, "SM4-CBC", NULL, NULL));
    CHECK(DYN_EVP_sm4_ctr(NULL) == DYN_EVP_CIPHER_fetch(NULL, "SM4-CTR", NULL, NULL));
    CHECK(DYN_EVP_sm4_ofb(NULL) == DYN_EVP_CIPHER_fetch(NULL, "SM4-OFB", NULL, NULL));
    CHECK(DYN_EVP_sm4_cfb(NULL) == DYN_EVP_CIPHER_fetch(NULL, "SM4-CFB", NULL, NULL));
    DYN_EVP_CIPHER_CTX_free(NULL, NULL);
    CHECK(DYN_EVP_CIPHER_CTX_set_padding(NULL, 1, NULL) == 0);

    /* No cipher, then no key, then no IV. */
    CHECK(DYN_EVP_EncryptInit_ex(NULL, gcm, NULL, key, key, NULL) == 0);
    CHECK(DYN_EVP_EncryptInit_ex(ctx, NULL, NULL, key, key, NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, in, sizeof(in), NULL) == 0 && size == 0);
    CHECK(DYN_EVP_EncryptInit_ex(ctx, DYN_EVP_sm4_cbc(NULL), NULL, NULL, key, NULL) == 1);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, in, sizeof(in), NULL) == 0 && size == 0);
    CHECK(DYN_EVP_EncryptInit_ex(ctx, DYN_EVP_sm4_cbc(NULL), NULL, key, NULL, NULL) == 1);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, in, sizeof(in), NULL) == 0 && size == 0);

    /* Wrong direction, sizes and pointers. */
    CHECK(DYN_EVP_EncryptInit_ex(ctx, NULL, NULL, NULL, key, NULL) == 1);
    CHECK(DYN_EVP_DecryptUpdate(ctx, out, &size, in, sizeof(in), NULL) == 0);
    CHECK(DYN_EVP_DecryptFinal_ex(ctx, out, &size, NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, in, -1, NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, in, INT64_C(0x100000010), NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, NULL, &size, in, sizeof(in), NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, NULL, sizeof(in), NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, NULL, in, sizeof(in), NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, NULL, 0, NULL) == 1 && size == 0);
    CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_GET_TAG, BLOCK_SIZE, out, NULL) == 0);

    /* A GCM nonce works for one message only. */
    CHECK(DYN_EVP_EncryptInit_ex(ctx, gcm, NULL, key, in, NULL) == 1);
    CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_SET_IV_LENGTH, 0, NULL, NULL) == 0);
    CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_SET_IV_LENGTH, 129, NULL, NULL) == 0);
    CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_GET_TAG, BLOCK_SIZE, out, NULL) == 0);
    CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_SET_TAG, BLOCK_SIZE, in, NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, in, sizeof(in), NULL) == 1);
    CHECK(DYN_EVP_EncryptUpdate(ctx, NULL, &size, in, sizeof(in), NULL) == 0); /* AAD after the text */
    CHECK(DYN_EVP_EncryptFinal_ex(ctx, NULL, &size, NULL) == 1);
    CHECK(DYN_EVP_CIPHER_CTX_ctrl(ctx, CTRL_AEAD_GET_TAG, BLOCK_SIZE + 1, out, NULL) == 0);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, in, sizeof(in), NULL) == 0);
    CHECK(DYN_EVP_EncryptFinal_ex(ctx, NULL, &size, NULL) == 0);
    CHECK(DYN_EVP_EncryptInit_ex(ctx, NULL, NULL, key, NULL, NULL) == 1);
    CHECK(DYN_EVP_EncryptUpdate(ctx, out, &size, in, sizeof(in), NULL) == 0);
    DYN_EVP_CIPHER_CTX_free(ctx, NULL);

    /* Decryption fails without a tag. */
    ctx = NewContext("SM4-GCM", key, in, false);
    CHECK(DYN_EVP_DecryptUpdate(ctx, out, &size, in, sizeof(in), NULL) == 1);
    CHECK(DYN_EVP_DecryptFinal_ex(ctx, out, &size, NULL) == 0);
    DYN_EVP_CIPHER_CTX_free(ctx, NULL);
}

int main(void)
{
    size_t i;

    TestRandom(DYN_RAND_bytes);
    TestRandom(DYN_RAND_priv_bytes);
#if !defined(__wasm__)
    TestEntropyRequests(DYN_RAND_bytes);
    TestEntropyRequests(DYN_RAND_priv_bytes);
#endif
    TestStandardExamples();
    for (i = 0; i < COUNT(VECTORS); i++) {
        TestVector(&VECTORS[i], true);
        TestVector(&VECTORS[i], false);
        if (VECTORS[i].tag != NULL) {
            TestGcmRejection(&VECTORS[i]);
        }
    }
    TestUnusedIv();
    TestPadding();
    TestErrors();
    if (failures > 0) {
        printf("%d checks failed\n", failures);
        return EXIT_FAILURE;
    }
    printf("all checks passed\n");
    return EXIT_SUCCESS;
}
