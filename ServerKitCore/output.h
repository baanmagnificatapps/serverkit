#pragma once
#include "connection.h"

typedef enum { SK_OUT_HTTP, SK_OUT_CONTROL, SK_OUT_MESSAGE, SK_OUT_PONG } sk_output_kind;
typedef enum { SK_DRAINED, SK_BLOCKED, SK_IO_ERROR } sk_write_result;
typedef struct sk_segment sk_segment;
typedef void (*sk_segment_release)(void *ctx, void *owner, sk_output_kind kind, size_t charge);
typedef struct {
    sk_segment *first, *last, *pong;
    sk_segment_release release;
    void *context;
} sk_output;

// The queue takes ownership even on failure. The release function must keep
// the connection alive for the duration of the call and must not reenter it.
bool sk_enqueue(sk_output *q, sk_output_kind kind, const void *data, size_t size, void *owner, size_t charge);
sk_write_result sk_flush(sk_output *q, int fd, sk_connection *flow);
void sk_drop_messages(sk_output *q);
void sk_output_clear(sk_output *q);
