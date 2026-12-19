#pragma once
#include "transport.h"

bool sk_derive_key(const void *secret, size_t size, const char *purpose, uint8_t out[32]);
// Transform an SKS v1 cookie envelope. Inputs are borrowed. The caller owns
// the returned buffer. Authenticate the cookie name and envelope before decrypting.
bool sk_cookie(bool seal, const char *name, const uint8_t key[32], const uint8_t mac_key[32],
               const uint8_t *input, size_t size, sk_buffer *out);
