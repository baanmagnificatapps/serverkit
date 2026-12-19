#pragma once
#include "transport.h"

typedef struct sk_ws sk_ws;
typedef bool (*sk_ws_reserve)(void *, size_t);
typedef void (*sk_ws_release)(void *, size_t);
typedef enum { SK_WS_NONE, SK_WS_MESSAGE, SK_WS_PING, SK_WS_PONG, SK_WS_CLOSE, SK_WS_FAILURE } sk_ws_kind;
typedef struct {
    sk_ws_kind kind;
    bool text;
    uint16_t code;
    sk_buffer payload;
} sk_ws_event;

sk_ws *sk_ws_new(size_t limit, size_t fragments, sk_ws_reserve reserve, sk_ws_release release, void *ctx);
void sk_ws_destroy(sk_ws *ws);
bool sk_ws_finished(sk_ws *ws);
// Returns the consumed byte count. The caller owns event.payload.
size_t sk_ws_parse(sk_ws *ws, const uint8_t *bytes, size_t length, sk_ws_event *event);

typedef struct {
    size_t queued, bytes, code;
    uint64_t token;
    bool sent, received, aborting, finished;
} sk_ws_session;
typedef enum { SK_WS_LOCAL, SK_WS_PEER, SK_WS_ABORT } sk_ws_close_kind;
bool sk_ws_close(sk_ws_session *s, sk_ws_close_kind kind, size_t code, double *deadlines, double now);
bool sk_ws_queue(sk_ws_session *s, size_t bytes, size_t max_count, size_t max_bytes);
void sk_ws_dequeue(sk_ws_session *s, size_t bytes, bool complete);

bool sk_ws_frame(uint8_t opcode, const uint8_t *data, size_t size, sk_buffer *out);
bool sk_ws_close_frame(size_t code, const uint8_t *reason, size_t size, sk_buffer *out);
