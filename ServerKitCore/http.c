#include "http.h"
#include "llhttp.h"
#include "SKWebSocketFrame.h"
#include <arpa/inet.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

struct sk_parser {
    llhttp_t wire;
    llhttp_settings_t settings;
    sk_http_limits limits;
    sk_message msg;
    sk_buffer target, name, value;
    size_t capacity;
    sk_method_policy allow;
    void *policy_context;
    sk_body_fn body;
    void *context;
};

static bool alnum_ascii(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
}

bool sk_http_token(const char *s) {
    if (!s || !*s) return false;
    for (; *s; s++)
        if (!alnum_ascii(*s) && !strchr("!#$%&'*+-.^_`|~", *s)) return false;
    return true;
}

bool sk_http_value(const uint8_t *bytes, size_t n) {
    for (size_t i = 0; i < n; ++i)
        if (bytes[i] != '\t' && (bytes[i] < 32 || bytes[i] > 126)) return false;
    return true;
}

static bool port_ok(const char *p) {
    if (!*p) return true;
    if (*p++ != ':' || !*p || strlen(p) > 5) return false;
    unsigned port = 0;
    for (; *p; ++p) {
        if (*p < '0' || *p > '9') return false;
        port = port * 10 + (*p - '0');
    }
    return port <= 65535;
}

bool sk_http_host(const char *s) {
    if (!s || !*s) return false;
    if (*s == '[') {
        char literal[INET6_ADDRSTRLEN];
        const char *end = strchr(++s, ']');
        if (!end || (size_t)(end - s) >= sizeof(literal) || !port_ok(end + 1)) return false;
        memcpy(literal, s, end - s);
        literal[end - s] = 0;
        struct in6_addr addr;
        return inet_pton(AF_INET6, literal, &addr) == 1;
    }
    size_t n = strcspn(s, ":");
    if (!port_ok(s + n)) return false;
    if (n && s[n - 1] == '.') n--;
    if (!n || n > 253) return false;
    size_t label = 0;
    for (size_t i = 0; i < n; ++i) {
        if (s[i] == '.') {
            if (!label || s[i - 1] == '-') return false;
            label = 0;
        } else {
            if (!alnum_ascii(s[i]) && (!label || s[i] != '-')) return false;
            if (++label > 63) return false;
        }
    }
    return label && s[n - 1] != '-';
}

static int hex(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static bool check_url(const char *s, size_t n, bool path) {
    SKWSUTF8Validator utf8;
    SKWSUTF8ValidatorReset(&utf8);
    size_t dots = 0;
    bool only_dots = true;
    unsigned percent = 0;
    uint8_t last = 0;
    for (size_t i = 0; i < n; ++i) {
        uint8_t c = s[i];
        if (c <= 32 || c >= 127 || c == '\\' || c == '#') return false;
        if (path && c == '?') return false;
        if (c == '%') {
            if (n - i < 3 || hex(s[i + 1]) < 0 || hex(s[i + 2]) < 0) return false;
            c = (uint8_t)(hex(s[i + 1]) * 16 + hex(s[i + 2]));
            i += 2;
            if (c < 32 || c == 127 || (path && (c == '/' || c == '\\'))) return false;
        }
        if (!path) continue;
        if (percent && hex(c) >= 0) {
            if (++percent == 3) return false;
        } else
            percent = c == '%' ? 1 : 0;
        if (c == '/') {
            if (last == '/' || (only_dots && (dots == 1 || dots == 2))) return false;
            only_dots = true;
            dots = 0;
        } else if (c == '.')
            dots++;
        else
            only_dots = false;
        if (last == 0xc2 && c >= 0x80 && c <= 0x9f) return false;
        if (c >= 128 || last >= 128) {
            if (!SKWSUTF8ValidatorUpdate(&utf8, &c, 1)) return false;
        }
        last = c;
    }
    return !path || (SKWSUTF8ValidatorIsComplete(&utf8) && !(only_dots && (dots == 1 || dots == 2)));
}

bool sk_http_path(const char *s, size_t n) {
    return s && n && n <= 65536 && *s == '/' && check_url(s, n, true);
}

bool sk_http_target(const char *s, size_t n) {
    if (!s || !n || n > 65536) return false;
    const char *q = memchr(s, '?', n);
    return sk_http_path(s, q ? (size_t)(q - s) : n) &&
           (!q || check_url(q + 1, n - (size_t)(q - s) - 1, false));
}

const char *sk_header_value(const sk_message *msg, const char *name) {
    for (size_t i = 0; i < msg->header_count; i++)
        if (!strcasecmp(msg->headers[i].name, name)) return msg->headers[i].value;
    return NULL;
}

void sk_reject(sk_parser *p, int code, const char *reason) {
    if (p->msg.state != SK_FAILED) {
        p->msg.state = SK_FAILED;
        p->msg.status = code;
        p->msg.error = reason;
    }
}

static int fail(sk_parser *p, int code, const char *reason) {
    sk_reject(p, code, reason);
    return HPE_USER;
}

static int append(sk_parser *p, sk_buffer *b, const char *s, size_t n) {
    return sk_append(b, s, n, SIZE_MAX) ? HPE_OK : fail(p, 503, "Out of memory.");
}

static int url(llhttp_t *wire, const char *s, size_t n) {
    sk_parser *p = wire->data;
    if (n > p->limits.maxRequestTargetBytes - p->target.length)
        return fail(p, 414, "Request target is too long.");
    const char *method = llhttp_method_name(llhttp_get_method(wire));
    if (p->target.length + n + 12 + (method ? strlen(method) : 0) > p->limits.maxRequestLineBytes)
        return fail(p, 414, "Request line is too long.");
    return append(p, &p->target, s, n);
}

static int field(llhttp_t *wire, const char *s, size_t n) {
    sk_parser *p = wire->data;
    if (n > p->limits.maxRequestHeaderNameBytes - p->name.length)
        return fail(p, 431, "Request header name is too long.");
    return append(p, &p->name, s, n);
}

static int field_done(llhttp_t *wire) {
    sk_parser *p = wire->data;
    sk_message *m = &p->msg;
    if (m->header_count >= p->limits.maxRequestHeaderCount) return fail(p, 431, "Too many request headers.");
    if (append(p, &p->name, "", 1)) return HPE_USER;
    char *name = (char *)p->name.bytes;
    if (!sk_http_token(name)) return fail(p, 400, "Invalid request header name.");
    if (sk_header_value(m, name)) return fail(p, 400, "Duplicate request headers are not accepted.");
    if (m->header_count == p->capacity) {
        size_t cap = p->capacity ? p->capacity * 2 : 8;
        if (cap < p->capacity || cap > SIZE_MAX / sizeof(sk_header)) return fail(p, 503, "Out of memory.");
        void *headers = realloc(m->headers, cap * sizeof(sk_header));
        if (!headers) return fail(p, 503, "Out of memory.");
        m->headers = headers;
        p->capacity = cap;
    }
    m->headers[m->header_count++] = (sk_header){name, NULL};
    p->name = (sk_buffer){0};
    return HPE_OK;
}

static int value(llhttp_t *wire, const char *s, size_t n) {
    sk_parser *p = wire->data;
    size_t room = p->limits.maxRequestHeaderValueBytes - p->value.length;
    if (!sk_http_value((const uint8_t *)s, n < room ? n : room))
        return fail(p, 400, "Request header values must be visible ASCII.");
    if (n > room) return fail(p, 431, "Request header value is too long.");
    return append(p, &p->value, s, n);
}

static int value_done(llhttp_t *wire) {
    sk_parser *p = wire->data;
    if (!p->msg.header_count) return fail(p, 400, "Request header value has no name.");
    if (append(p, &p->value, "", 1)) return HPE_USER;
    char *s = (char *)p->value.bytes;
    size_t n = p->value.length - 1;
    while (n && (s[n - 1] == ' ' || s[n - 1] == '\t'))
        s[--n] = 0;
    size_t leading = strspn(s, " \t");
    if (leading) memmove(s, s + leading, n - leading + 1);
    p->msg.headers[p->msg.header_count - 1].value = s;
    p->value = (sk_buffer){0};
    return HPE_OK;
}

void sk_parser_method_policy(sk_parser *p, sk_method_policy allow, void *context) {
    p->allow = allow;
    p->policy_context = context;
}

// Match comma-separated tokens after trimming optional HTTP whitespace.
// With no wanted token, validate every non-empty subprotocol name.
static bool list_matches(const char *list, const char *wanted, bool single) {
    bool found = false;
    size_t count = 0;
    while (list && *list) {
        list += strspn(list, " \t,");
        const char *end = list + strcspn(list, ",");
        const char *next = end;
        while (end > list && (end[-1] == ' ' || end[-1] == '\t'))
            end--;
        size_t len = end - list;
        if (len) {
            count++;
            if (wanted) {
                if (strlen(wanted) == len && !strncasecmp(list, wanted, len)) found = true;
            } else {
                for (size_t i = 0; i < len; ++i)
                    if (!alnum_ascii(list[i]) && !strchr("!#$%&'*+-.^_`|~", list[i])) return false;
            }
        }
        list = next;
    }
    return !wanted || (found && (!single || count == 1));
}

static int handshake(const sk_message *m) {
    if (strcmp(m->method, "GET") || m->minor != 1 || m->content_length ||
        !list_matches(sk_header_value(m, "Upgrade"), "websocket", true) ||
        !list_matches(sk_header_value(m, "Connection"), "upgrade", false))
        return 400;
    const char *version = sk_header_value(m, "Sec-WebSocket-Version");
    if (!version) return 400;
    if (strcmp(version, "13")) return 426;
    const char *key = sk_header_value(m, "Sec-WebSocket-Key");
    if (!key || strlen(key) != 24 || !list_matches(sk_header_value(m, "Sec-WebSocket-Protocol"), NULL, false))
        return 400;
    return 0;
}

static int headers_done(llhttp_t *wire) {
    sk_parser *p = wire->data;
    sk_message *m = &p->msg;
    m->major = llhttp_get_http_major(wire);
    m->minor = llhttp_get_http_minor(wire);
    if (m->major != 1 || m->minor > 1) return fail(p, 505, "Only HTTP/1.0 and HTTP/1.1 are supported.");
    m->method = llhttp_method_name(llhttp_get_method(wire));
    if (!m->method || (p->allow && !p->allow(p->policy_context, m->method)))
        return fail(p, 405, "HTTP method is not allowed.");
    if (!strcmp(m->method, "CONNECT")) return fail(p, 400, "CONNECT is not supported.");
    size_t length = p->target.length;
    if (append(p, &p->target, "", 1)) return HPE_USER;
    m->target = (const char *)p->target.bytes;
    if (!sk_http_target(m->target, length)) return fail(p, 400, "Invalid request target.");
    const char *host = sk_header_value(m, "Host");
    if ((host && !sk_http_host(host)) || (!host && m->minor))
        return fail(p, 400, "Invalid or missing Host header.");
    m->has_length = sk_header_value(m, "Content-Length") != NULL;
    if (sk_header_value(m, "Transfer-Encoding"))
        return fail(p, m->has_length ? 400 : 501, "Transfer-Encoding is not supported.");
    if (sk_header_value(m, "Expect")) return fail(p, 417, "Expect is not supported.");
    m->content_length = m->has_length ? wire->content_length : 0;
    m->state = wire->upgrade || sk_header_value(m, "Upgrade") ? SK_UPGRADE : SK_ADMIT;
    if (m->state == SK_UPGRADE) {
        int status = handshake(m);
        if (status)
            return fail(p, status,
                        status == 426 ? "Unsupported WebSocket version."
                                      : "Invalid or unsupported protocol upgrade.");
    }
    return HPE_PAUSED;
}

static int body_data(llhttp_t *wire, const char *s, size_t n) {
    sk_parser *p = wire->data;
    int code = p->body ? p->body(p->context, (const uint8_t *)s, n) : 0;
    return code ? fail(p, code, "Request body rejected.") : HPE_OK;
}

static int message_done(llhttp_t *wire) {
    ((sk_parser *)wire->data)->msg.state = SK_COMPLETE;
    return HPE_PAUSED;
}

sk_parser *sk_parser_new(sk_http_limits limits) {
    sk_parser *p = calloc(1, sizeof(*p));
    if (!p) return NULL;
    p->limits = limits;
    llhttp_settings_init(&p->settings);
    p->settings.on_url = url;
    p->settings.on_header_field = field;
    p->settings.on_header_field_complete = field_done;
    p->settings.on_header_value = value;
    p->settings.on_header_value_complete = value_done;
    p->settings.on_headers_complete = headers_done;
    p->settings.on_body = body_data;
    p->settings.on_message_complete = message_done;
    llhttp_init(&p->wire, HTTP_REQUEST, &p->settings);
    p->wire.data = p;
    return p;
}

sk_header *sk_take_headers(sk_parser *p, size_t *count) {
    *count = 0;
    if (p->msg.state != SK_ADMIT && p->msg.state != SK_UPGRADE) return NULL;
    sk_header *fields = p->msg.headers;
    *count = p->msg.header_count;
    p->msg.headers = NULL;
    p->msg.header_count = p->capacity = 0;
    return fields;
}

void sk_free_headers(sk_header *headers, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        free(headers[i].name);
        free(headers[i].value);
    }
    free(headers);
}

bool sk_parser_reset(sk_parser *p) {
    if (!p || p->msg.state != SK_COMPLETE || p->body || p->context) return false;
    sk_free_headers(p->msg.headers, p->msg.header_count);
    p->msg = (sk_message){0};
    p->capacity = 0;
    sk_dispose(&p->name);
    sk_dispose(&p->value);
    // Never retain large targets on idle sockets. Clear even the unused tail
    // before a shorter URL can be parsed into the same backing storage.
    if (p->target.capacity > 4096) sk_dispose(&p->target);
    if (p->target.bytes) memset(p->target.bytes, 0, p->target.capacity);
    p->target.length = 0;
    llhttp_init(&p->wire, HTTP_REQUEST, &p->settings);
    p->wire.data = p;
    return true;
}

void sk_parser_free(sk_parser *p) {
    if (!p) return;
    sk_free_headers(p->msg.headers, p->msg.header_count);
    sk_dispose(&p->value);
    sk_dispose(&p->name);
    sk_dispose(&p->target);
    free(p);
}

const sk_message *sk_parser_message(const sk_parser *p) { return &p->msg; }

size_t sk_parse(sk_parser *p, const uint8_t *bytes, size_t n, sk_body_fn body, void *context) {
    sk_message *m = &p->msg;
    bool head = m->state == SK_HEAD;
    if (!n || (!head && m->state != SK_BODY)) return 0;
    if (head) {
        m->received = true;
        size_t room = p->limits.maxRequestHeaderBytes - m->head_bytes;
        if (n > room) n = room + 1;
    }
    p->body = body;
    p->context = context;
    llhttp_errno_t rc = llhttp_execute(&p->wire, (const char *)bytes, n);
    p->body = NULL;
    p->context = NULL;
    const uint8_t *pos = (const uint8_t *)llhttp_get_error_pos(&p->wire);
    if (rc != HPE_OK && pos && pos >= bytes && pos <= bytes + n) n = (size_t)(pos - bytes);
    if (m->state == SK_FAILED) return n;
    if (head) m->head_bytes += n;
    if (rc != HPE_OK && rc != HPE_PAUSED)
        sk_reject(p, 400, "Malformed HTTP request.");
    else if (head && m->head_bytes > p->limits.maxRequestHeaderBytes)
        sk_reject(p, 431, "Request headers are too large.");
    return n;
}

void sk_resume(sk_parser *p) {
    if (p->msg.state != SK_ADMIT) return;
    p->msg.state = p->msg.content_length ? SK_BODY : SK_COMPLETE;
    if (p->msg.state == SK_BODY) llhttp_resume(&p->wire);
}

void sk_finish(sk_parser *p) {
    if (p->msg.state == SK_HEAD || p->msg.state == SK_BODY) sk_reject(p, 400, "Incomplete HTTP request.");
}
