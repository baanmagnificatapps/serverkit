#pragma once
#include "transport.h"

// Mutated only by the connection's serial executor. A phase owns its deadlines
// and outstanding continuation. Leaving the phase invalidates both.
typedef struct {
    double connection, read, header, body, admission, idle, handler, write;
    double upload_idle, upload_total, finalization, upgrade, message;
    size_t max_requests, max_upload_buffer;
} sk_connection_config;

typedef struct {
    sk_connection_config config;
    SKHTTPConnectionPhase phase;
    double deadlines[SKHTTPDeadlineCount];
    uint64_t pending;
    size_t requests, upload_bytes;
    bool eof, close_after, keep_alive, upload_complete;
} sk_connection;

void sk_enter(sk_connection *c, SKHTTPConnectionPhase phase, double now);
bool sk_complete_callback(sk_connection *c, SKHTTPConnectionPhase expected, uint64_t token);
size_t sk_upload_allowance(const sk_connection *c, size_t available);
bool sk_can_reuse(const sk_connection *c, bool stopping, bool http11, bool wants_close, size_t buffered);
bool sk_should_close(const sk_connection *c, bool stopping, size_t buffered);

typedef struct sk_chunk sk_chunk;
typedef struct {
    sk_chunk *first, *last;
    size_t in_flight;
} sk_upload;

// Caller reserves the global budget before pushing. Taking a chunk transfers
// ownership of the storage but keeps its bytes charged until acknowledgement.
bool sk_upload_push(sk_upload *queue, sk_connection *c, const uint8_t *data, size_t size, size_t chunk_size);
sk_buffer sk_upload_take(sk_upload *queue);
size_t sk_upload_ack(sk_upload *queue, sk_connection *c);
size_t sk_upload_clear(sk_upload *queue, sk_connection *c);
