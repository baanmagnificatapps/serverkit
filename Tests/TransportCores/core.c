// A complete loopback request with no Objective-C runtime or Foundation.
#include "ServerKitCore/http.h"
#include "ThirdParty/yyjson/yyjson.h"
#include "ServerKitCore/routes.h"
#include "ServerKitCore/session.h"
#include "ServerKitCore/pool.h"
#include "ServerKitCore/websocket.h"
#include "ServerKitCore/worker.h"
#include "ServerKitCore/output.h"
#include <fcntl.h>
#include <float.h>
#include <netinet/in.h>
#include <stdio.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr)                                                                                          \
    do {                                                                                                     \
        if (!(expr)) {                                                                                       \
            fprintf(stderr, "%d: %s\n", __LINE__, #expr);                                                    \
            exit(1);                                                                                         \
        }                                                                                                    \
    } while (0)

static int collect(void *ctx, const uint8_t *data, size_t length) {
    return sk_append(ctx, data, length, 4) ? 0 : 413;
}

static void loopback(void) {
    enum sk_listen_error error;
    int server = sk_listen("127.0.0.1", 0, 8, &error);
    CHECK(server >= 0);
    struct sockaddr_storage addr;
    socklen_t length = sizeof(addr);
    CHECK(getsockname(server, (struct sockaddr *)&addr, &length) == 0);
    int client = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(client >= 0 && connect(client, (struct sockaddr *)&addr, length) == 0);
    length = sizeof(addr);
    struct pollfd ready = {.fd = server, .events = POLLIN};
    CHECK(poll(&ready, 1, 3000) == 1);
    int peer = sk_accept(server, &addr, &length, false);
    CHECK(peer >= 0);
    const char req[] = "POST /a/b/c HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\ntestNEXT";
    CHECK(write(client, req, sizeof(req) - 1) == sizeof(req) - 1);
    sk_buffer input = {0}, body = {0}, output = {0};
    while (input.length < sizeof(req) - 1) {
        ready.fd = peer;
        CHECK(poll(&ready, 1, 3000) == 1);
        ssize_t n = sk_receive(peer, &input, 13, 128);
        CHECK(n > 0);
    }
    sk_parser *p = sk_parser_new((sk_http_limits){256, 512, 1024, 16, 64, 128});
    CHECK(p);
    const sk_message *m = sk_parser_message(p);
    while (m->state == SK_HEAD) {
        CHECK(input.length && sk_parse(p, input.bytes, 1, NULL, NULL) == 1);
        sk_consume(&input, 1);
    }
    CHECK(m->state == SK_ADMIT && m->content_length == 4);
    sk_message snapshot = {0};
    snapshot.headers = sk_take_headers(p, &snapshot.header_count);
    CHECK(snapshot.header_count == 2 && m->header_count == 0 && !m->headers);
    sk_resume(p);
    CHECK(sk_parse(p, input.bytes, input.length, collect, &body) == 4);
    CHECK(m->state == SK_COMPLETE && body.length == 4 && !memcmp(body.bytes, "test", 4));
    sk_routes *routes = sk_routes_create();
    CHECK(sk_routes_add(routes, "POST", "/a/b/d", 0));
    CHECK(sk_routes_add(routes, "POST", "/:first/b/c", 1));
    CHECK(sk_routes_add(routes, "POST", "/a/:b/:c", 2));
    CHECK(sk_routes_find(routes, m->method, m->target) == 1);
    CHECK(sk_routes_find(routes, "GET", m->target) == SIZE_MAX);
    CHECK(sk_response_head(&output, 200, body.length, false, false, 0, 0));
    CHECK(sk_end_headers(&output) && sk_append(&output, body.bytes, body.length, 512));
    CHECK(sk_send(peer, output.bytes, output.length) == (ssize_t)output.length);
    char result[512];
    CHECK(recv(client, result, output.length, MSG_WAITALL) == (ssize_t)output.length);
    CHECK(!memcmp(result, "HTTP/1.1 200 OK\r\n", 17) && !memcmp(result + output.length - 4, "test", 4));
    sk_routes_destroy(routes);
    CHECK(sk_parser_reset(p));
    CHECK(!m->target && !m->headers && !m->received && !m->has_length && !m->content_length);
    const char next[] = "GET / HTTP/1.1\r\nHost: next\r\n\r\n";
    for (int i = 0; i < 2; i++) {
        CHECK(sk_parse(p, (const uint8_t *)next, sizeof(next) - 1, NULL, NULL) == sizeof(next) - 1);
        CHECK(m->state == SK_ADMIT && !sk_parser_reset(p));
        CHECK(!strcmp(m->target, "/") && m->header_count == 1);
        CHECK(!strcmp(sk_header_value(m, "Host"), "next"));
        CHECK(!sk_header_value(m, "Content-Length"));
        sk_resume(p);
        // Exercise disposal when the caller did not take ownership of headers.
        CHECK(sk_parser_reset(p));
    }
    sk_parser_free(p);
    CHECK(!strcmp(sk_header_value(&snapshot, "HOST"), "localhost"));
    CHECK(!strcmp(sk_header_value(&snapshot, "content-length"), "4"));
    sk_free_headers(snapshot.headers, snapshot.header_count);
    sk_dispose(&body);
    sk_dispose(&input);
    sk_dispose(&output);
    close(client);
    close(server);
    close(peer);
}

static void check_deep_routes(void) {
    // A literal chain with more alternatives than the local traversal stack.
    sk_routes *table = sk_routes_create();
    char path[256] = "", pattern[256];
    for (int i = 0; i < 64; ++i) {
        snprintf(pattern, sizeof(pattern), "%s/:param/end", path);
        CHECK(sk_routes_add(table, "GET", pattern, (size_t)i));
        strcat(path, "/x");
    }
    CHECK(sk_routes_add(table, "GET", path, 64));
    CHECK(sk_routes_find(table, "GET", path) == 64);
    strcat(path, "/end");
    CHECK(sk_routes_find(table, "GET", path) == 63);
    sk_routes_destroy(table);
}

static void *create(void *item) { return item; }
static void dispose(void *item) { (void)item; }

static void released(void *ctx, void *owner, sk_output_kind kind, size_t charge) {
    (void)kind;
    (void)charge;
    CHECK(owner == ctx);
    (*(int *)ctx)++;
}

static void check_output(void) {
    sk_connection c = {.config = {.header = 10,
                                  .connection = 60,
                                  .read = 20,
                                  .idle = 3,
                                  .max_requests = 4,
                                  .max_upload_buffer = 16,
                                  .write = 2}};
    sk_enter(&c, SKHTTPConnectionPhaseHead, 1);
    CHECK(sk_next_deadline(c.deadlines) == 11);
    c.requests = 1;
    sk_enter(&c, SKHTTPConnectionPhaseHead, 2);
    CHECK(sk_next_deadline(c.deadlines) == 5);
    sk_enter(&c, SKHTTPConnectionPhaseAdmission, 3);
    c.pending = 5;
    CHECK(!sk_complete_callback(&c, SKHTTPConnectionPhaseHandler, 5));
    CHECK(sk_complete_callback(&c, SKHTTPConnectionPhaseAdmission, 5));
    CHECK(!sk_complete_callback(&c, SKHTTPConnectionPhaseAdmission, 5));
    c.pending = 6;
    sk_enter(&c, SKHTTPConnectionPhaseStreaming, 4);
    CHECK(!sk_complete_callback(&c, SKHTTPConnectionPhaseStreaming, 6));
    c.upload_bytes = 12;
    CHECK(sk_upload_allowance(&c, 15) == 4 && sk_upload_allowance(&c, 2) == 2);
    sk_upload upload = {0};
    c.upload_bytes = 0;
    const uint8_t payload[] = "abcdefgh";
    CHECK(sk_upload_push(&upload, &c, payload, 8, 5));
    CHECK(!sk_upload_push(&upload, &c, payload, 9, 5));
    sk_buffer chunk = sk_upload_take(&upload);
    CHECK(chunk.length == 5 && !memcmp(chunk.bytes, payload, 5));
    CHECK(!sk_upload_take(&upload).length && c.upload_bytes == 8);
    sk_dispose(&chunk);
    CHECK(sk_upload_ack(&upload, &c) == 5);
    chunk = sk_upload_take(&upload);
    CHECK(chunk.length == 3 && !memcmp(chunk.bytes, payload + 5, 3));
    CHECK(sk_upload_clear(&upload, &c) == 3 && !c.upload_bytes);
    sk_dispose(&chunk);
    CHECK(sk_can_reuse(&c, false, true, false, 0) && !sk_can_reuse(&c, false, true, false, 1));

    int pair[2], send_buffer = 4096;
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    CHECK(setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &send_buffer, sizeof(send_buffer)) == 0);
    CHECK(fcntl(pair[0], F_SETFL, O_NONBLOCK) == 0);
    int count = 0;
    sk_output q = {.release = released, .context = &count};
    sk_enter(&c, SKHTTPConnectionPhaseWebSocket, 5);
    CHECK(sk_enqueue(&q, SK_OUT_CONTROL, "101", 3, &count, 0));
    CHECK(sk_enqueue(&q, SK_OUT_MESSAGE, "discard", 7, &count, 7));
    CHECK(sk_enqueue(&q, SK_OUT_PONG, "old", 3, &count, 0));
    CHECK(sk_enqueue(&q, SK_OUT_PONG, "new", 3, &count, 0));
    sk_drop_messages(&q);
    CHECK(count == 2 && sk_flush(&q, pair[0], &c) == SK_DRAINED && count == 4);
    char bytes[16384];
    CHECK(recv(pair[1], bytes, 6, MSG_WAITALL) == 6 && !memcmp(bytes, "101new", 6));

    static uint8_t frame[512 * 1024];
    memset(frame, 'x', sizeof(frame));
    CHECK(sk_enqueue(&q, SK_OUT_MESSAGE, frame, sizeof(frame), &count, sizeof(frame)));
    CHECK(sk_flush(&q, pair[0], &c) == SK_BLOCKED && count == 4);
    CHECK(c.deadlines[SKHTTPDeadlineWrite] != DBL_MAX);
    sk_drop_messages(&q); // The partially written frame must survive.
    size_t received = 0;
    while (received < sizeof(frame)) {
        ssize_t n = read(pair[1], bytes, sizeof(bytes));
        CHECK(n > 0 && (size_t)n <= sizeof(frame) - received && !memcmp(bytes, frame + received, n));
        received += (size_t)n;
        CHECK(sk_flush(&q, pair[0], &c) != SK_IO_ERROR);
    }
    sk_output_clear(&q);
    CHECK(count == 5);
    close(pair[0]);
    close(pair[1]);
}

int main(void) {
    CHECK(YYJSON_VERSION_HEX == 0x000D00 && yyjson_version() == YYJSON_VERSION_HEX);
    check_output();
    check_deep_routes();
    loopback();
    uint8_t key[32] = {1}, auth[32] = {2}, msg[] = "session";
    sk_buffer sealed = {0}, plain = {0};
    CHECK(sk_cookie(true, "cookie", key, auth, msg, sizeof(msg), &sealed));
    CHECK(!sk_cookie(false, "other", key, auth, sealed.bytes, sealed.length, &plain));
    CHECK(sk_cookie(false, "cookie", key, auth, sealed.bytes, sealed.length, &plain));
    CHECK(plain.length == sizeof(msg) && !memcmp(plain.bytes, msg, sizeof(msg)));
    sk_dispose(&plain);
    sk_dispose(&sealed);
    sk_pool *pool = sk_pool_new(1);
    void *item, *extra;
    CHECK(sk_pool_take(pool, 1, create, msg, &item) == SK_LEASED);
    CHECK(sk_pool_take(pool, 0.001, create, msg, &extra) == SK_TIMEOUT);
    CHECK(!sk_pool_return(pool, item, true));
    CHECK(sk_pool_stop(pool, &extra) == 1 && extra == item);
    sk_pool_disconnected(pool);
    CHECK(sk_pool_take(pool, 1, create, msg, &item) == SK_STOPPED);
    sk_pool_destroy(pool, dispose);
    CHECK(sk_backoff(4, 1, 5, 0, 0) == 5);
    sk_restart_config config = {.healthy = 10, .window = 60, .limit = 2, .initial = 1, .maximum = 5};
    sk_restart_history history = {0};
    double delay;
    CHECK(sk_restart_schedule(&history, config, 1, 0, 0, &delay) && delay == 1);
    CHECK(sk_restart_schedule(&history, config, 2, 0, 0, &delay) && delay == 2);
    CHECK(!sk_restart_schedule(&history, config, 3, 0, 0, &delay));
    CHECK(sk_restart_schedule(&history, config, 20, 15, 0, &delay) && delay == 1);
    sk_restart_clear(&history);
    double deadlines[SKHTTPDeadlineCount];
    for (int i = 0; i < SKHTTPDeadlineCount; i++)
        deadlines[i] = DBL_MAX;
    sk_ws_session ws = {0};
    CHECK(sk_ws_queue(&ws, 10, 1, 10) && !sk_ws_queue(&ws, 1, 1, 10));
    CHECK(sk_ws_close(&ws, SK_WS_LOCAL, 1000, deadlines, 10));
    CHECK(!sk_ws_close(&ws, SK_WS_PEER, 1001, deadlines, 11));
    CHECK(ws.received && ws.code == 1001 && sk_next_deadline(deadlines) == 12);
    CHECK(sk_expiration(SKHTTPConnectionPhaseWebSocket, deadlines, 12) == SKHTTPDeadlineWebSocketClose);
    return 0;
}
