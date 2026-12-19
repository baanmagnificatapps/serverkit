#include "session.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#ifdef __APPLE__
#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonHMAC.h>
#else
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/rand.h>
#endif

static bool digest(const void *key, size_t n, const void *data, size_t size, uint8_t out[32]) {
#ifdef __APPLE__
    CCHmac(kCCHmacAlgSHA256, key, n, data, size, out);
    return true;
#else
    return n <= INT_MAX && HMAC(EVP_sha256(), key, (int)n, data, size, out, NULL) != NULL;
#endif
}

bool sk_derive_key(const void *secret, size_t size, const char *purpose, uint8_t out[32]) {
    return digest(secret, size, purpose, strlen(purpose), out);
}

static bool cipher(bool seal, const uint8_t *key, const uint8_t *iv, const uint8_t *src, size_t size,
                   uint8_t *dst, size_t *written) {
#ifdef __APPLE__
    return CCCrypt(seal ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, key, 32, iv, src,
                   size, dst, size + 16, written) == kCCSuccess;
#else
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (!ctx) return false;
    int count = 0, tail = 0;
    bool ok = EVP_CipherInit_ex(ctx, EVP_aes_256_cbc(), NULL, key, iv, seal) == 1 &&
              EVP_CipherUpdate(ctx, dst, &count, src, (int)size) == 1 &&
              EVP_CipherFinal_ex(ctx, dst + count, &tail) == 1;
    EVP_CIPHER_CTX_free(ctx);
    if (ok) *written = (size_t)count + tail;
    return ok;
#endif
}

static bool authenticate(const char *name, const uint8_t *key, const uint8_t *data, size_t size,
                         uint8_t out[32]) {
    sk_buffer signed_bytes = {0};
    bool ok = sk_append(&signed_bytes, name, strlen(name) + 1, SIZE_MAX) &&
              sk_append(&signed_bytes, data, size, SIZE_MAX) &&
              digest(key, 32, signed_bytes.bytes, signed_bytes.length, out);
    sk_dispose(&signed_bytes);
    return ok;
}

bool sk_cookie(bool seal, const char *name, const uint8_t key[32], const uint8_t mac_key[32],
               const uint8_t *input, size_t size, sk_buffer *out) {
    if (!input || !name || !key || !mac_key || size > 4096) return false;
    if (!seal) {
        if (size < 68 || (size - 52) % 16 || memcmp(input, "SKS\1", 4)) return false;
        uint8_t tag[32];
        if (!authenticate(name, mac_key, input, size - 32, tag)) return false;
        volatile unsigned diff = 0;
        for (size_t i = 0; i < 32; i++)
            diff |= tag[i] ^ input[size - 32 + i];
        if (diff) return false;
    }
    size_t capacity = size + 68, length = 0;
    uint8_t *buf = malloc(capacity);
    if (!buf) return false;
    if (seal) {
        memcpy(buf, "SKS\1", 4);
#ifdef __APPLE__
        arc4random_buf(buf + 4, 16);
#else
        if (RAND_bytes(buf + 4, 16) != 1) goto error;
#endif
        if (!cipher(true, key, buf + 4, input, size, buf + 20, &length)) goto error;
        length += 20;
        if (!authenticate(name, mac_key, buf, length, buf + length)) goto error;
        length += 32;
    } else if (!cipher(false, key, input + 4, input + 20, size - 52, buf, &length))
        goto error;
    *out = (sk_buffer){buf, length, capacity};
    return true;
error:
    free(buf);
    return false;
}
