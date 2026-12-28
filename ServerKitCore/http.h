#pragma once
#include "transport.h"

typedef struct {
    size_t maxRequestTargetBytes, maxRequestLineBytes, maxRequestHeaderBytes;
    size_t maxRequestHeaderCount, maxRequestHeaderNameBytes, maxRequestHeaderValueBytes;
} sk_http_limits;

typedef enum { SK_HEAD, SK_ADMIT, SK_BODY, SK_COMPLETE, SK_UPGRADE, SK_FAILED } sk_http_state;
typedef struct {
    char *name, *value;
} sk_header;
typedef struct {
    const char *method, *target;
    unsigned major, minor;
    size_t header_count, head_bytes;
    sk_header *headers;
    bool has_length, received;
    uint64_t content_length;
    sk_http_state state;
    int status;
    const char *error;
} sk_message;

// The parser owns all strings until reset, destruction or explicit header transfer. Body spans are borrowed only
// during the callback. Return zero to continue or an HTTP error to reject.
typedef int (*sk_body_fn)(void *, const uint8_t *, size_t);
typedef struct sk_parser sk_parser;
typedef bool (*sk_method_policy)(void *, const char *);
void sk_parser_method_policy(sk_parser *p, sk_method_policy allow, void *context);
sk_parser *sk_parser_new(sk_http_limits limits);
// Only completed messages can be recycled. Configuration and method policy survive.
bool sk_parser_reset(sk_parser *p);
void sk_parser_free(sk_parser *p);
const sk_message *sk_parser_message(const sk_parser *p);
size_t sk_parse(sk_parser *p, const uint8_t *bytes, size_t n, sk_body_fn body, void *context);
void sk_resume(sk_parser *p);
void sk_finish(sk_parser *p);
void sk_reject(sk_parser *p, int status, const char *reason);
// After admission or upgrade, transfer validated fields to a longer-lived owner.
// The parser no longer reads the fields during body delivery.
sk_header *sk_take_headers(sk_parser *p, size_t *count);
void sk_free_headers(sk_header *headers, size_t count);
const char *sk_header_value(const sk_message *msg, const char *name);
bool sk_http_token(const char *s);
bool sk_http_value(const uint8_t *bytes, size_t n);
bool sk_http_host(const char *s);
bool sk_http_path(const char *path, size_t n);
bool sk_http_target(const char *target, size_t n);
const char *sk_reason(int status);
bool sk_no_body(int status);
bool sk_response_head_framed(sk_buffer *out, int status, size_t length, bool has_type, bool keep_alive,
                             size_t timeout, size_t remaining, bool chunked);
bool sk_response_head(sk_buffer *out, int status, size_t length, bool has_type, bool keep_alive,
                      size_t timeout, size_t remaining);
bool sk_header_line(sk_buffer *out, const char *name, const char *value);
bool sk_end_headers(sk_buffer *out);
bool sk_upgrade_head(sk_buffer *out, const char *accept, const char *protocol);
