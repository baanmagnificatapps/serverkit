// Records the upstream llhttp behaviors that the ServerKit parser core relies
// on. Every case runs with llhttp's defaults (no leniency flags). If an llhttp
// update changes any of these results, review SKHTTPRequestParser before
// accepting it. Run with scripts/test-transport-cores.sh.

#include "llhttp.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;
static int checks = 0;
static int pauseAtHeaders = 0;

static int onHeadersComplete(llhttp_t *parser) {
    (void)parser;
    return pauseAtHeaders ? HPE_PAUSED : HPE_OK;
}

static int onMessageComplete(llhttp_t *parser) {
    (void)parser;
    return HPE_PAUSED;
}

typedef struct {
    llhttp_errno_t error;
    size_t consumed;
    int upgrade;
} Outcome;

static Outcome parse(const char *input, size_t length) {
    llhttp_settings_t settings;
    llhttp_settings_init(&settings);
    settings.on_headers_complete = onHeadersComplete;
    settings.on_message_complete = onMessageComplete;
    llhttp_t parser;
    llhttp_init(&parser, HTTP_REQUEST, &settings);
    Outcome outcome;
    outcome.error = llhttp_execute(&parser, input, length);
    const char *position = llhttp_get_error_pos(&parser);
    outcome.consumed = (outcome.error == HPE_OK || position == NULL) ? length : (size_t)(position - input);
    outcome.upgrade = parser.upgrade;
    return outcome;
}

static void expectRejected(const char *name, const char *input) {
    checks++;
    Outcome outcome = parse(input, strlen(input));
    if (outcome.error == HPE_OK || outcome.error == HPE_PAUSED) {
        failures++;
        fprintf(stderr, "FAIL %s: expected llhttp to reject, got %s\n", name, llhttp_errno_name(outcome.error));
    }
}

static void expectComplete(const char *name, const char *input, size_t consumed) {
    checks++;
    Outcome outcome = parse(input, strlen(input));
    if (outcome.error != HPE_PAUSED || outcome.consumed != consumed) {
        failures++;
        fprintf(stderr, "FAIL %s: expected pause after %zu bytes, got %s after %zu\n",
                name, consumed, llhttp_errno_name(outcome.error), outcome.consumed);
    }
}

int main(void) {
    // Framing and line-ending ambiguity is rejected by llhttp itself.
    expectRejected("bare LF", "GET / HTTP/1.1\nHost: x\n\n");
    expectRejected("CR without LF", "GET / HTTP/1.1\rHost: x\r\n\r\n");
    expectRejected("obsolete line folding", "GET / HTTP/1.1\r\nHost: x\r\nX-T: one\r\n two\r\n\r\n");
    expectRejected("space before colon", "GET / HTTP/1.1\r\nHost : x\r\n\r\n");
    expectRejected("empty header name", "GET / HTTP/1.1\r\nHost: x\r\n: v\r\n\r\n");
    expectRejected("DEL in header name", "GET / HTTP/1.1\r\nHost: x\r\nBad\x7fName: 1\r\n\r\n");
    expectRejected("Transfer-Encoding with Content-Length",
                   "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n");
    expectRejected("duplicate Content-Length", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx");
    expectRejected("negative Content-Length", "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: -1\r\n\r\n");
    expectRejected("overflowing Content-Length",
                   "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 999999999999999999999\r\n\r\n");
    expectRejected("HTTP/1.2", "GET / HTTP/1.2\r\nHost: x\r\n\r\n");
    expectRejected("space in method", "G ET / HTTP/1.1\r\nHost: x\r\n\r\n");
    expectRejected("control byte in target", "GET /\x1f HTTP/1.1\r\nHost: x\r\n\r\n");
    expectRejected("raw UTF-8 in target", "GET /\xc3\xa9 HTTP/1.1\r\nHost: x\r\n\r\n");
    expectRejected("NUL-prefixed garbage", "\x01\x02\x03\x04");

    // These parse; the ServerKit policy layer must reject or bound them.
    expectComplete("HTTP/2.0 version digits (policy: 505)", "GET / HTTP/2.0\r\nHost: x\r\n\r\n", 27);
    expectComplete("obs-text header value (policy: 400)", "GET / HTTP/1.1\r\nHost: x\r\nX: a\x80\r\n\r\n", 34);
    expectComplete("fragment in target (policy: 400)", "GET /a#b HTTP/1.1\r\nHost: x\r\n\r\n", 30);
    expectComplete("Transfer-Encoding alone (policy: 501)",
                   "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 61);

    // Pipelined input stops at the first message boundary.
    expectComplete("pipelined requests", "GET /a HTTP/1.1\r\nHost: x\r\n\r\nGET /b HTTP/1.1\r\nHost: x\r\n\r\n", 28);

    // Pausing in on_headers_complete stops exactly at the end of the head, and
    // a WebSocket handshake reports the upgrade flag.
    pauseAtHeaders = 1;
    const char *upgrade = "GET /s HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\nFRAME";
    Outcome outcome = parse(upgrade, strlen(upgrade));
    checks++;
    if (outcome.error != HPE_PAUSED || outcome.consumed != strlen(upgrade) - 5 || outcome.upgrade != 1) {
        failures++;
        fprintf(stderr, "FAIL upgrade pause: %s consumed %zu upgrade %d\n",
                llhttp_errno_name(outcome.error), outcome.consumed, outcome.upgrade);
    }
    const char *body = "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc";
    outcome = parse(body, strlen(body));
    checks++;
    if (outcome.error != HPE_PAUSED || outcome.consumed != strlen(body) - 3) {
        failures++;
        fprintf(stderr, "FAIL headers pause: %s consumed %zu\n", llhttp_errno_name(outcome.error), outcome.consumed);
    }

    printf("llhttp strictness: %d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
