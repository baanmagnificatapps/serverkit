#include "http.h"
#include <stdio.h>
#include <string.h>
#include <time.h>

bool sk_no_body(int status) {
    return (status >= 100 && status < 200) || status == 204 || status == 205 || status == 304;
}

const char *sk_reason(int status) {
    switch (status) {
    case 101:
        return "Switching Protocols";
    case 200:
        return "OK";
    case 201:
        return "Created";
    case 202:
        return "Accepted";
    case 204:
        return "No Content";
    case 205:
        return "Reset Content";
    case 206:
        return "Partial Content";
    case 301:
        return "Moved Permanently";
    case 302:
        return "Found";
    case 303:
        return "See Other";
    case 304:
        return "Not Modified";
    case 307:
        return "Temporary Redirect";
    case 308:
        return "Permanent Redirect";
    case 400:
        return "Bad Request";
    case 401:
        return "Unauthorized";
    case 403:
        return "Forbidden";
    case 404:
        return "Not Found";
    case 405:
        return "Method Not Allowed";
    case 406:
        return "Not Acceptable";
    case 408:
        return "Request Timeout";
    case 409:
        return "Conflict";
    case 410:
        return "Gone";
    case 411:
        return "Length Required";
    case 412:
        return "Precondition Failed";
    case 413:
        return "Content Too Large";
    case 414:
        return "URI Too Long";
    case 415:
        return "Unsupported Media Type";
    case 416:
        return "Range Not Satisfiable";
    case 417:
        return "Expectation Failed";
    case 421:
        return "Misdirected Request";
    case 422:
        return "Unprocessable Content";
    case 426:
        return "Upgrade Required";
    case 428:
        return "Precondition Required";
    case 429:
        return "Too Many Requests";
    case 431:
        return "Request Header Fields Too Large";
    case 500:
        return "Internal Server Error";
    case 501:
        return "Not Implemented";
    case 502:
        return "Bad Gateway";
    case 503:
        return "Service Unavailable";
    case 504:
        return "Gateway Timeout";
    case 505:
        return "HTTP Version Not Supported";
    default:
        return "Status";
    }
}

static bool add(sk_buffer *out, const char *s) { return sk_append(out, s, strlen(s), SIZE_MAX); }

bool sk_header_line(sk_buffer *out, const char *name, const char *value) {
    return sk_http_token(name) && value && sk_http_value((const uint8_t *)value, strlen(value)) &&
           add(out, name) && add(out, ": ") && add(out, value) && add(out, "\r\n");
}

bool sk_end_headers(sk_buffer *out) { return add(out, "\r\n"); }

bool sk_response_head(sk_buffer *out, int status, size_t length, bool has_type, bool keep_alive,
                      size_t timeout, size_t remaining) {
    return sk_response_head_framed(out, status, length, has_type, keep_alive, timeout, remaining, false);
}

bool sk_response_head_framed(sk_buffer *out, int status, size_t length, bool has_type, bool keep_alive,
                             size_t timeout, size_t remaining, bool chunked) {
    static const char *const days[] = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};
    static const char *const months[] = {"Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                         "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"};
    time_t now = time(NULL);
    struct tm t;
    if (!gmtime_r(&now, &t)) return false;
    char buf[160];
    int n = snprintf(buf, sizeof(buf), "HTTP/1.1 %d %s\r\nDate: %s, %02d %s %04d %02d:%02d:%02d GMT\r\n",
                     status, sk_reason(status), days[t.tm_wday], t.tm_mday, months[t.tm_mon],
                     t.tm_year + 1900, t.tm_hour, t.tm_min, t.tm_sec);
    if (n < 0 || (size_t)n >= sizeof(buf) || !add(out, buf)) return false;
    if (sk_no_body(status)) length = 0;
    if (length && !has_type && !add(out, "Content-Type: application/octet-stream\r\n")) return false;
    if (chunked && !sk_no_body(status)) {
        if (!add(out, "Transfer-Encoding: chunked\r\n")) return false;
    } else if (!sk_no_body(status) || status == 205) {
        snprintf(buf, sizeof(buf), "Content-Length: %zu\r\n", length);
        if (!add(out, buf)) return false;
    }
    if (!keep_alive) return add(out, "Connection: close\r\n");
    snprintf(buf, sizeof(buf), "Connection: keep-alive\r\nKeep-Alive: timeout=%zu, max=%zu\r\n", timeout,
             remaining);
    return add(out, buf);
}

bool sk_upgrade_head(sk_buffer *out, const char *accept, const char *protocol) {
    return add(out, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n") &&
           sk_header_line(out, "Sec-WebSocket-Accept", accept) &&
           (!protocol || !*protocol || sk_header_line(out, "Sec-WebSocket-Protocol", protocol)) &&
           sk_end_headers(out);
}
