#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct sk_routes sk_routes;
sk_routes *sk_routes_create(void);
void sk_routes_destroy(sk_routes *table);
// Insert in priority order, lowest rank first. Discard the table on failure.
// Method and pattern are copied. Once built the table permits concurrent reads.
bool sk_routes_add(sk_routes *table, const char *method, const char *pattern, size_t rank);
// Input must be an already validated, encoded path. SIZE_MAX denotes no match.
size_t sk_routes_find(const sk_routes *table, const char *method, const char *path);

// Direct matching is used during registration and by individual SKRoute objects.
// Both paths use the same segment boundaries, without decoding captured bytes.
bool sk_pattern_matches(const char *pattern, const char *path);
typedef void (*sk_capture_fn)(void *ctx, size_t ordinal, size_t offset, size_t length);
void sk_route_captures(const char *pattern, const char *path, sk_capture_fn capture, void *context);
