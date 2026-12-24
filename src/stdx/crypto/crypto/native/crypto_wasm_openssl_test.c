/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/*
 * Compares the ciphers of crypto_wasm.c with OpenSSL 3. Not part of the library build. From this
 * directory:
 *
 *   cc -std=c99 -O2 -Wall -Wextra -Werror crypto_wasm.c crypto_wasm_openssl_test.c -lcrypto -o openssl_test
 *   ./openssl_test
 *
 * Every call is made to both implementations, and the return value, the output size and the output
 * have to match after each one, also when the call fails.
 */

#include "crypto_wasm.h"

#include <openssl/evp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define BLOCK_SIZE 16
#define MAX_TEXT 1024
#define MAX_NONCE 128
#define MILLION 1000000
#define REUSE_ROUNDS 10000
#define COUNT(array) (sizeof(array) / sizeof((array)[0]))

typedef struct Pair {
    const char* name;
    bool encrypting;
    void* ours;
    EVP_CIPHER_CTX* theirs;
    const void* ourCipher;
    EVP_CIPHER* theirCipher;
} Pair;

typedef struct Message {
    uint8_t key[BLOCK_SIZE];
    uint8_t iv[MAX_NONCE];
    int ivSize; /* only used for GCM */
    uint8_t aad[MAX_TEXT];
    size_t aadSize;
    uint8_t text[MAX_TEXT + BLOCK_SIZE];
    size_t textSize;
    uint8_t tag[BLOCK_SIZE];
    int tagSize;
} Message;

/* Bytes per Update call. 0 stands for a random number of bytes that changes from call to call. */
static const size_t CHUNKS[] = {1, 7, 15, 16, 17, 33, MAX_TEXT, 0};
static const size_t SIZES[] = {0, 1, 7, 15, 16, 17, 31, 32, 33, 48, 100, 255, 256, 1000, MAX_TEXT};

static unsigned long comparisons = 0;
static uint64_t randomState = 0x9e3779b97f4a7c15ULL;

static uint32_t Random(uint32_t limit)
{
    randomState ^= randomState << 13;
    randomState ^= randomState >> 7;
    randomState ^= randomState << 17;
    return (uint32_t)(randomState >> 32) % limit;
}

static void RandomFill(uint8_t* bytes, size_t size)
{
    size_t i;
    for (i = 0; i < size; i++) {
        bytes[i] = (uint8_t)Random(256);
    }
}

static void Compare(const Pair* pair, const char* call, int ours, int theirs)
{
    comparisons++;
    if (ours != theirs) {
        printf("FAIL %s %s %s: got %d, OpenSSL %d\n", pair->name, pair->encrypting ? "encrypt" : "decrypt", call, ours,
            theirs);
        exit(EXIT_FAILURE);
    }
}

/* OpenSSL returns values other than 1 for success and values below 0 for some failures. */
static int Succeeded(int result)
{
    return result > 0 ? 1 : 0;
}

static Pair OpenPair(const char* name, bool encrypting)
{
    Pair pair = {name, encrypting, DYN_EVP_CIPHER_CTX_new(NULL), EVP_CIPHER_CTX_new(),
        DYN_EVP_CIPHER_fetch(NULL, name, NULL, NULL), EVP_CIPHER_fetch(NULL, name, NULL)};
    if (pair.ours == NULL || pair.theirs == NULL || pair.ourCipher == NULL || pair.theirCipher == NULL) {
        printf("FAIL cannot create %s\n", name);
        exit(EXIT_FAILURE);
    }
    return pair;
}

static void ClosePair(Pair* pair)
{
    DYN_EVP_CIPHER_CTX_free(pair->ours, NULL);
    EVP_CIPHER_CTX_free(pair->theirs);
    EVP_CIPHER_free(pair->theirCipher);
}

static void Init(Pair* pair, bool setCipher, const uint8_t* key, const uint8_t* iv)
{
    const void* ourCipher = setCipher ? pair->ourCipher : NULL;
    const EVP_CIPHER* theirCipher = setCipher ? pair->theirCipher : NULL;
    if (pair->encrypting) {
        Compare(pair, "init", DYN_EVP_EncryptInit_ex(pair->ours, ourCipher, NULL, key, iv, NULL),
            EVP_EncryptInit_ex(pair->theirs, theirCipher, NULL, key, iv));
    } else {
        Compare(pair, "init", DYN_EVP_DecryptInit_ex(pair->ours, ourCipher, NULL, key, iv, NULL),
            EVP_DecryptInit_ex(pair->theirs, theirCipher, NULL, key, iv));
    }
}

static void SetPadding(Pair* pair, int padding)
{
    Compare(pair, "set_padding", DYN_EVP_CIPHER_CTX_set_padding(pair->ours, padding, NULL),
        EVP_CIPHER_CTX_set_padding(pair->theirs, padding));
}

static int Control(Pair* pair, int type, int arg, void* ourPointer, void* theirPointer)
{
    int result = DYN_EVP_CIPHER_CTX_ctrl(pair->ours, type, arg, ourPointer, NULL);
    Compare(pair, "ctrl", result, Succeeded(EVP_CIPHER_CTX_ctrl(pair->theirs, type, arg, theirPointer)));
    return result;
}

/* Appends the output to `result` unless it is NULL, and returns the output size. */
static size_t Update(Pair* pair, uint8_t* result, bool isAad, const uint8_t* in, size_t size)
{
    uint8_t ours[MAX_TEXT + 2 * BLOCK_SIZE];
    uint8_t theirs[sizeof(ours)];
    int ourSize = 0;
    int theirSize = 0;

    memset(ours, 0xcc, sizeof(ours));
    memset(theirs, 0xcc, sizeof(theirs));
    if (pair->encrypting) {
        Compare(pair, "update",
            DYN_EVP_EncryptUpdate(pair->ours, isAad ? NULL : ours, &ourSize, in, (int64_t)size, NULL),
            EVP_EncryptUpdate(pair->theirs, isAad ? NULL : theirs, &theirSize, in, (int)size));
    } else {
        Compare(pair, "update",
            DYN_EVP_DecryptUpdate(pair->ours, isAad ? NULL : ours, &ourSize, in, (int64_t)size, NULL),
            EVP_DecryptUpdate(pair->theirs, isAad ? NULL : theirs, &theirSize, in, (int)size));
    }
    Compare(pair, "update size", ourSize, theirSize);
    /* Also covers the bytes after the output, which must not change. */
    Compare(pair, "update output", memcmp(ours, theirs, sizeof(ours)) != 0, 0);
    if (result != NULL) {
        memcpy(result, ours, (size_t)ourSize);
    }
    return isAad ? 0 : (size_t)ourSize;
}

static size_t Finish(Pair* pair, uint8_t* result, int* succeeded)
{
    uint8_t ours[BLOCK_SIZE];
    uint8_t theirs[BLOCK_SIZE];
    int ourSize = 0;
    int theirSize = 0;
    int ourResult;
    int theirResult;

    memset(ours, 0xcc, sizeof(ours));
    memset(theirs, 0xcc, sizeof(theirs));
    if (pair->encrypting) {
        ourResult = DYN_EVP_EncryptFinal_ex(pair->ours, ours, &ourSize, NULL);
        theirResult = EVP_EncryptFinal_ex(pair->theirs, theirs, &theirSize);
    } else {
        ourResult = DYN_EVP_DecryptFinal_ex(pair->ours, ours, &ourSize, NULL);
        theirResult = EVP_DecryptFinal_ex(pair->theirs, theirs, &theirSize);
    }
    Compare(pair, "final", ourResult, Succeeded(theirResult));
    Compare(pair, "final size", ourSize, theirSize);
    Compare(pair, "final output", memcmp(ours, theirs, (size_t)ourSize) != 0, 0);
    if (result != NULL) {
        memcpy(result, ours, (size_t)ourSize);
    }
    if (succeeded != NULL) {
        *succeeded = ourResult;
    }
    return (size_t)ourSize;
}

static size_t UpdateInChunks(Pair* pair, uint8_t* result, bool isAad, const uint8_t* in, size_t size, size_t chunk)
{
    size_t written = 0;
    size_t used = 0;
    while (used < size) {
        size_t taken = chunk == 0 ? Random(40) : chunk;
        if (taken > size - used) {
            taken = size - used;
        }
        written += Update(pair, result == NULL ? NULL : result + written, isAad, in + used, taken);
        used += taken;
    }
    return written;
}

/* Follows the calls of SM4.encrypt and SM4.decrypt in ../sm4.cj. The tag is written when encrypting. */
static size_t Process(const char* name, bool encrypting, int padding, Message* message, size_t chunk, uint8_t* result,
    int* succeeded)
{
    bool isGcm = strcmp(name, "SM4-GCM") == 0;
    Pair pair = OpenPair(name, encrypting);
    size_t written;

    Init(&pair, true, NULL, NULL);
    if (isGcm) {
        Control(&pair, EVP_CTRL_AEAD_SET_IVLEN, message->ivSize, NULL, NULL);
    }
    Init(&pair, false, message->key, message->iv);
    SetPadding(&pair, padding);
    if (isGcm) {
        UpdateInChunks(&pair, NULL, true, message->aad, message->aadSize, chunk);
    }
    written = message->textSize == 0 ? Update(&pair, result, false, message->text, 0) :
                                       UpdateInChunks(&pair, result, false, message->text, message->textSize, chunk);
    if (isGcm && !encrypting) {
        Control(&pair, EVP_CTRL_AEAD_SET_TAG, message->tagSize, message->tag, message->tag);
    }
    written += Finish(&pair, result + written, succeeded);
    if (isGcm && encrypting) {
        uint8_t theirTag[BLOCK_SIZE] = {0};
        memset(message->tag, 0, sizeof(message->tag));
        Control(&pair, EVP_CTRL_AEAD_GET_TAG, message->tagSize, message->tag, theirTag);
        Compare(&pair, "tag", memcmp(message->tag, theirTag, BLOCK_SIZE) != 0, 0);
    }
    ClosePair(&pair);
    return written;
}

static void Expect(bool condition, const char* text)
{
    comparisons++;
    if (!condition) {
        printf("FAIL %s\n", text);
        exit(EXIT_FAILURE);
    }
}

/* Encrypts and decrypts one message with every chunk size, then decrypts damaged messages. */
static void TestMessage(const char* name, int padding, Message* message)
{
    bool isGcm = strcmp(name, "SM4-GCM") == 0;
    bool isBlockMode = strcmp(name, "SM4-ECB") == 0 || strcmp(name, "SM4-CBC") == 0;
    size_t i;

    for (i = 0; i < COUNT(CHUNKS); i++) {
        uint8_t output[MAX_TEXT + 2 * BLOCK_SIZE];
        Message encrypted = *message;
        Message damaged;
        size_t size;
        int succeeded = 0;

        encrypted.textSize = Process(name, true, padding, message, CHUNKS[i], encrypted.text, &succeeded);
        Expect(succeeded == (!isBlockMode || padding != 0 || message->textSize % BLOCK_SIZE == 0), "encryption result");
        memcpy(encrypted.tag, message->tag, sizeof(encrypted.tag));
        size = Process(name, false, padding, &encrypted, CHUNKS[i], output, &succeeded);
        if (!isBlockMode || padding != 0) {
            Expect(succeeded == 1 && size == message->textSize, "decryption result");
            Expect(memcmp(output, message->text, size) == 0, "round trip");
        }

        /* Random text usually has invalid padding, and cut text has an incomplete block. */
        damaged = encrypted;
        if (damaged.textSize > 0) {
            damaged.text[Random((uint32_t)damaged.textSize)] ^= (uint8_t)(1U << Random(8));
            Process(name, false, padding, &damaged, CHUNKS[i], output, &succeeded);
            Expect(!isGcm || succeeded == 0, "changed text is rejected");
            damaged.textSize--;
            Process(name, false, padding, &damaged, CHUNKS[i], output, &succeeded);
        }
        if (isGcm) {
            damaged = encrypted;
            damaged.tag[Random((uint32_t)damaged.tagSize)] ^= (uint8_t)(1U << Random(8));
            Process(name, false, padding, &damaged, CHUNKS[i], output, &succeeded);
            Expect(succeeded == 0, "changed tag is rejected");
            damaged = encrypted;
            if (damaged.aadSize > 0) {
                damaged.aad[Random((uint32_t)damaged.aadSize)] ^= (uint8_t)(1U << Random(8));
                Process(name, false, padding, &damaged, CHUNKS[i], output, &succeeded);
                Expect(succeeded == 0, "changed AAD is rejected");
            }
        }
    }
}

static void FillMessage(Message* message, size_t textSize)
{
    memset(message, 0, sizeof(*message));
    RandomFill(message->key, sizeof(message->key));
    RandomFill(message->iv, sizeof(message->iv));
    RandomFill(message->text, textSize);
    message->textSize = textSize;
    message->ivSize = 12;
    message->tagSize = BLOCK_SIZE;
}

static void TestModes(void)
{
    static const char* const names[] = {"SM4-ECB", "SM4-CBC", "SM4-CTR", "SM4-OFB", "SM4-CFB"};
    Message message;
    size_t i;
    size_t j;

    for (i = 0; i < COUNT(names); i++) {
        for (j = 0; j < COUNT(SIZES); j++) {
            FillMessage(&message, SIZES[j]);
            TestMessage(names[i], 1, &message);
            TestMessage(names[i], 0, &message);
        }
    }
    /* The CTR counter wraps around in all 16 bytes. */
    FillMessage(&message, 100);
    memset(message.iv, 0xff, BLOCK_SIZE);
    TestMessage("SM4-CTR", 1, &message);
}

static void TestGcm(void)
{
    static const int ivSizes[] = {1, 8, 11, 12, 13, 16, 17, 33, 128};
    static const size_t aadSizes[] = {0, 1, 15, 16, 17, 40, 1000};
    Message message;
    size_t i;
    size_t j;

    for (i = 0; i < COUNT(SIZES); i++) {
        for (j = 0; j < COUNT(ivSizes) * COUNT(aadSizes); j++) {
            FillMessage(&message, SIZES[i]);
            message.ivSize = ivSizes[j % COUNT(ivSizes)];
            message.aadSize = aadSizes[j / COUNT(ivSizes)];
            message.tagSize = 12 + (int)(j % 5);
            RandomFill(message.aad, message.aadSize);
            TestMessage("SM4-GCM", (int)(j % 2), &message);
        }
    }
}

/* Multiplies in GF(2^128) as GCM does. */
static void Multiply(uint8_t* x, const uint8_t* y)
{
    uint8_t product[BLOCK_SIZE] = {0};
    uint8_t shifted[BLOCK_SIZE];
    int i;
    int j;

    memcpy(shifted, y, BLOCK_SIZE);
    for (i = 0; i < 128; i++) {
        int carry = shifted[BLOCK_SIZE - 1] & 1;
        for (j = 0; j < BLOCK_SIZE && ((x[i / 8] >> (7 - i % 8)) & 1) != 0; j++) {
            product[j] ^= shifted[j];
        }
        for (j = BLOCK_SIZE - 1; j > 0; j--) {
            shifted[j] = (uint8_t)((shifted[j] >> 1) | (shifted[j - 1] << 7));
        }
        shifted[0] = (uint8_t)((shifted[0] >> 1) ^ (carry != 0 ? 0xe1 : 0));
    }
    memcpy(x, product, BLOCK_SIZE);
}

/*
 * The GCM counter wraps around in its last 4 bytes only. No random nonce gets there, so this solves
 * counter = (nonce * H + sizes) * H for a 16-byte nonce, where H is the hash key.
 */
static void TestGcmCounterWrap(void)
{
    uint8_t counter[BLOCK_SIZE];
    uint8_t hashKey[BLOCK_SIZE] = {0};
    uint8_t inverse[BLOCK_SIZE] = {0x80}; /* one */
    uint8_t power[BLOCK_SIZE];
    Message message;
    int size = 0;
    int i;
    EVP_CIPHER_CTX* ctx = EVP_CIPHER_CTX_new();

    FillMessage(&message, MAX_TEXT);
    EVP_EncryptInit_ex(ctx, EVP_sm4_ecb(), NULL, message.key, NULL);
    EVP_EncryptUpdate(ctx, hashKey, &size, hashKey, BLOCK_SIZE);

    /* The inverse of H is H^(2^128 - 2). */
    memcpy(power, hashKey, BLOCK_SIZE);
    for (i = 1; i < 128; i++) {
        uint8_t square[BLOCK_SIZE];
        memcpy(square, power, BLOCK_SIZE);
        Multiply(power, square);
        Multiply(inverse, power);
    }
    memset(counter, 0xff, sizeof(counter));
    counter[BLOCK_SIZE - 1] = 0xfd;
    memcpy(message.iv, counter, BLOCK_SIZE);
    Multiply(message.iv, inverse);
    message.iv[BLOCK_SIZE - 1] ^= 128; /* the nonce size in bits */
    Multiply(message.iv, inverse);
    message.ivSize = BLOCK_SIZE;
    TestMessage("SM4-GCM", 1, &message);

    /* Check that the nonce really gives that counter: the third text block uses counter ff..ff00000000. */
    message.textSize = 3 * BLOCK_SIZE;
    memset(message.text, 0, message.textSize);
    {
        uint8_t output[MAX_TEXT + 2 * BLOCK_SIZE];
        int succeeded = 0;
        Process("SM4-GCM", true, 1, &message, MAX_TEXT, output, &succeeded);
        memset(counter + BLOCK_SIZE - 4, 0, 4);
        EVP_EncryptUpdate(ctx, counter, &size, counter, BLOCK_SIZE);
        Expect(succeeded == 1 && memcmp(output + 2 * BLOCK_SIZE, counter, BLOCK_SIZE) == 0, "GCM counter wrap");
    }
    EVP_CIPHER_CTX_free(ctx);
}

/* Decrypts blocks with every value of the last byte, and with one wrong byte in the padding. */
static void TestPadding(void)
{
    Message message;
    uint8_t output[MAX_TEXT + 2 * BLOCK_SIZE];
    int succeeded = 0;
    int size;
    int wrong;

    for (size = 0; size < 256; size++) {
        for (wrong = 0; wrong < BLOCK_SIZE; wrong++) {
            Message encrypted;
            FillMessage(&message, 2 * BLOCK_SIZE);
            memset(message.text + BLOCK_SIZE, size, BLOCK_SIZE);
            message.text[BLOCK_SIZE + wrong] ^= (uint8_t)(wrong == BLOCK_SIZE - 1 ? 0 : 1);
            encrypted = message;
            encrypted.textSize = Process("SM4-CBC", true, 0, &message, MAX_TEXT, encrypted.text, &succeeded);
            Process("SM4-CBC", false, 1, &encrypted, MAX_TEXT, output, &succeeded);
        }
    }
}

/*
 * Reuses one context for many messages. Each one starts with an Init call that may keep the key or the
 * IV, and may change the padding halfway.
 */
static void TestReuse(void)
{
    static const char* const names[] = {"SM4-ECB", "SM4-CBC", "SM4-CTR", "SM4-OFB", "SM4-CFB", "SM4-GCM"};
    size_t i;
    int round;

    for (i = 0; i < COUNT(names); i++) {
        Pair pair = OpenPair(names[i], true);
        bool isGcm = strcmp(names[i], "SM4-GCM") == 0;
        Message message;
        FillMessage(&message, 0);
        Init(&pair, true, message.key, message.iv);
        for (round = 0; round < REUSE_ROUNDS; round++) {
            /* OpenSSL expands the key for one direction, so the other direction needs the key again. */
            bool encrypting = Random(2) == 0;
            bool setKey = encrypting != pair.encrypting || Random(2) == 0;
            int updates = (int)Random(5);

            FillMessage(&message, 0);
            pair.encrypting = encrypting;
            Init(&pair, false, setKey ? message.key : NULL, isGcm || Random(2) == 0 ? message.iv : NULL);
            if (isGcm && !encrypting) {
                Control(&pair, EVP_CTRL_AEAD_SET_TAG, BLOCK_SIZE, message.key, message.key);
            }
            while (updates-- > 0) {
                RandomFill(message.text, 100);
                Update(&pair, NULL, false, message.text, Random(100));
                if (Random(4) == 0) {
                    SetPadding(&pair, (int)Random(2));
                }
            }
            /* A message can also be given up without a Final call. */
            if (Random(4) != 0) {
                Finish(&pair, NULL, NULL);
            }
        }
        ClosePair(&pair);
    }
}

/* GB/T 32907-2016, appendix A: the results have to match OpenSSL after one million encryptions. */
static void TestMillionEncryptions(void)
{
    uint8_t ours[BLOCK_SIZE] = {
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10};
    uint8_t theirs[BLOCK_SIZE];
    Pair pair = OpenPair("SM4-ECB", true);
    int size = 0;
    int i;

    memcpy(theirs, ours, BLOCK_SIZE);
    Init(&pair, true, ours, NULL);
    for (i = 0; i < MILLION; i++) {
        DYN_EVP_EncryptUpdate(pair.ours, ours, &size, ours, BLOCK_SIZE, NULL);
        EVP_EncryptUpdate(pair.theirs, theirs, &size, theirs, BLOCK_SIZE);
    }
    Compare(&pair, "one million encryptions", memcmp(ours, theirs, BLOCK_SIZE) != 0, 0);
    ClosePair(&pair);
}

int main(void)
{
    TestMillionEncryptions();
    TestModes();
    TestGcm();
    TestGcmCounterWrap();
    TestPadding();
    TestReuse();
    printf("%lu comparisons with %s passed\n", comparisons, OpenSSL_version(OPENSSL_VERSION));
    return EXIT_SUCCESS;
}
