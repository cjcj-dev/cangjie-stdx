/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

/*
 * Compile with src/stdx/net/tls/native on the include path and link the other sources of that directory:
 *   clang -I src/stdx/net/tls/native -I src/stdx/dynamicLoader -I src/stdx <this file>
 *       <src/stdx/net/tls/native sources except provider_signature.c and provider_asymcipher.c>
 *       src/stdx/dynamicLoader/opensslSymbols.c -ldl -lpthread
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void* g_remoteOutput;
static int g_remoteFrees;

static void CountedFree(void* p)
{
    if (p && p == g_remoteOutput) {
        g_remoteFrees++;
        g_remoteOutput = NULL;
    }
    free(p);
}

#define free CountedFree
#include "provider_signature.c"
#undef free
#include "provider_asymcipher.c"

enum { SIGNATURE_LEN = 70, BUFFER_LEN = 512, RSA_LEN = 256, MAX_P256_LEN = 72, CANARY = 0xA5 };

static int g_failed;
static int g_passed;
static int g_remoteCalls;

static void Check(int ok, const char* name)
{
    printf("[ %s ] %s\n", ok ? "PASSED" : "FAILED", name);
    ok ? g_passed++ : g_failed++;
}

static char* RemoteSign(const char* keyId, const char* alg, const unsigned char* digest, const int64_t size, int64_t* written)
{
    (void)keyId;
    (void)alg;
    (void)digest;
    (void)size;
    g_remoteCalls++;
    *written = strncmp(alg, "ecdsa", strlen("ecdsa")) == 0 ? SIGNATURE_LEN : RSA_LEN;
    char* out = malloc((size_t)*written);
    if (out) {
        memset(out, 1, (size_t)*written);
    }
    g_remoteOutput = out;
    return out;
}

static int Untouched(const unsigned char* buffer)
{
    for (int i = 0; i < BUFFER_LEN; i++) {
        if (buffer[i] != CANARY) {
            return 0;
        }
    }
    return 1;
}

static void TestEcdsa(void)
{
    KeylessKey key = {.type = KEYLESS_KEY_TYPE_EC, .keyId = "ec", .groupName = "prime256v1", .refCnt = 1};
    KeylessSignCtx ctx = {.keyData = &key, .type = KEYLESS_KEY_TYPE_EC, .digestName = "sha256", .mdLen = 32};
    unsigned char digest[32] = {0};
    unsigned char sig[BUFFER_LEN];
    memset(sig, CANARY, sizeof(sig));

    size_t len = 0;
    int ret = KeylessEcdsaSign(&ctx, RemoteSign, sig, &len, 0, digest, sizeof(digest));
    Check(ret == 0 && Untouched(sig) && len == MAX_P256_LEN && g_remoteCalls == 0, "ECDSA rejects a zero-capacity buffer");

    g_remoteFrees = 0;
    ret = KeylessEcdsaSign(&ctx, RemoteSign, sig, NULL, sizeof(sig), digest, sizeof(digest));
    Check(ret == 1 && g_remoteFrees == 1, "ECDSA frees the remote signature without a length pointer");

    len = sizeof(sig);
    g_remoteFrees = 0;
    ret = KeylessEcdsaSign(&ctx, RemoteSign, sig, &len, sizeof(sig), digest, sizeof(digest));
    Check(ret == 1 && len == SIGNATURE_LEN && g_remoteFrees == 1, "ECDSA signs into a sufficient buffer");
}

static void TestRsa(void)
{
    unsigned char modulus[RSA_LEN];
    memset(modulus, 0xFF, sizeof(modulus));
    KeylessKey key = {.type = KEYLESS_KEY_TYPE_RSA, .keyId = "rsa", .n = modulus, .nLen = sizeof(modulus), .refCnt = 1};
    KeylessSignCtx ctx = {.keyData = &key, .type = KEYLESS_KEY_TYPE_RSA, .digestName = "sha256", .mdLen = 32,
        .padMode = RSA_PKCS1_PADDING};
    unsigned char digest[32] = {0};
    unsigned char sig[BUFFER_LEN];
    memset(sig, CANARY, sizeof(sig));

    size_t len = 0;
    int ret = KeylessRsaSign(&ctx, RemoteSign, sig, &len, 0, digest, sizeof(digest));
    Check(ret == 0 && Untouched(sig), "RSA rejects a zero-capacity buffer");

    len = sizeof(sig);
    ret = KeylessRsaSign(&ctx, RemoteSign, sig, &len, sizeof(sig), digest, sizeof(digest));
    Check(ret == 1 && len == RSA_LEN, "RSA signs into a sufficient buffer");
}

static void TestReinit(int (*init)(void*, void*, const OSSL_PARAM*), const char* name)
{
    KeylessKey first = {.type = KEYLESS_KEY_TYPE_RSA, .refCnt = 1};
    KeylessKey second = {.type = KEYLESS_KEY_TYPE_RSA, .refCnt = 1};
    KeylessAsymcipherCtx ctx = {.padMode = RSA_PKCS1_PADDING};
    int ok = init(&ctx, &first, NULL) == 1 && first.refCnt == 2;
    ok = ok && init(&ctx, &first, NULL) == 1 && first.refCnt == 2;
    ok = ok && init(&ctx, &second, NULL) == 1 && first.refCnt == 1 && second.refCnt == 2;
    Check(ok, name);
}

int main(void)
{
    TestEcdsa();
    TestRsa();
    TestReinit(KeylessAcDecryptInit, "decrypt re-initialization releases the previous key");
    TestReinit(KeylessAcEncryptInit, "encrypt re-initialization releases the previous key");
    printf("PASSED: %d, FAILED: %d\n", g_passed, g_failed);
    return g_failed != 0;
}
