#pragma once
#include <stddef.h>
#include <stdbool.h>

// The pool owns one retained reference per connection, including while leased.
// Ownership transfers to the caller on discard, shutdown or destruction.
typedef struct sk_pool sk_pool;
typedef void *(*sk_factory)(void *ctx);
typedef enum { SK_LEASED, SK_STOPPED, SK_TIMEOUT, SK_CREATE_FAILED } sk_checkout;
sk_pool *sk_pool_new(size_t limit);
void sk_pool_destroy(sk_pool *pool, void (*dispose)(void *));
sk_checkout sk_pool_take(sk_pool *pool, double timeout, sk_factory factory, void *ctx, void **item);
bool sk_pool_stopped(sk_pool *pool);
bool sk_pool_return(sk_pool *pool, void *item, bool reusable);
size_t sk_pool_stop(sk_pool *pool, void **idle);
void sk_pool_disconnected(sk_pool *pool);
void sk_pool_wait(sk_pool *pool, double deadline);
size_t sk_pool_choose(const size_t *loads, size_t count, size_t limit);
