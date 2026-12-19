#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <sys/socket.h>

typedef struct {
    uint8_t *bytes;
    size_t length, capacity;
} sk_buffer;
bool sk_append(sk_buffer *b, const void *bytes, size_t n, size_t limit);
void sk_consume(sk_buffer *b, size_t n);
void sk_dispose(sk_buffer *b);
int sk_read_file(const char *root, const char *child, size_t limit, sk_buffer *out);
enum sk_listen_error { SK_ADDRESS, SK_BIND, SK_LISTEN };
int sk_listen(const char *address, size_t port, size_t backlog, enum sk_listen_error *error);
int sk_accept(int fd, struct sockaddr_storage *peer, socklen_t *length, bool local);
bool sk_peer_uid(int fd, uid_t *uid);
ssize_t sk_send(int fd, const void *bytes, size_t n);
ssize_t sk_receive(int fd, sk_buffer *input, size_t allowance, size_t limit);
double sk_now(void);
bool sk_reserve(size_t *current, size_t limit, size_t n);
void sk_release(size_t *current, size_t n);

typedef enum {
    SKHTTPConnectionPhaseHead = 0,
    SKHTTPConnectionPhaseAdmission,
    SKHTTPConnectionPhaseBody,
    SKHTTPConnectionPhaseStreaming,
    SKHTTPConnectionPhaseFinalizing,
    SKHTTPConnectionPhaseHandler,
    SKHTTPConnectionPhaseResponding,
    SKHTTPConnectionPhaseUpgradeDecision,
    SKHTTPConnectionPhaseWebSocket,
    SKHTTPConnectionPhaseLingering,
    SKHTTPConnectionPhaseClosed
} SKHTTPConnectionPhase;

typedef enum {
    SKHTTPDeadlineConnection = 0,
    SKHTTPDeadlineRead,
    SKHTTPDeadlineHeader,
    SKHTTPDeadlineBody,
    SKHTTPDeadlineAdmission,
    SKHTTPDeadlineHandler,
    SKHTTPDeadlineUploadIdle,
    SKHTTPDeadlineUploadTotal,
    SKHTTPDeadlineFinalization,
    SKHTTPDeadlineWrite,
    SKHTTPDeadlineUpgrade,
    SKHTTPDeadlineWebSocketMessage,
    SKHTTPDeadlineWebSocketClose,
    SKHTTPDeadlineLinger,
    SKHTTPDeadlineCount
} SKHTTPDeadline;

size_t sk_read_allowance(SKHTTPConnectionPhase phase, size_t chunk, size_t upload, bool paused);
double sk_next_deadline(const double *deadlines);
SKHTTPDeadline sk_expiration(SKHTTPConnectionPhase phase, double *deadlines, double now);

uint16_t sk_bound_port(int fd);
int sk_inherit_listener(int fd, bool local, size_t backlog, bool *invalid);

// Relative path is percent-decoded by the application. Returns an HTTP status.
int sk_static_file(const char *root, const char *relative, size_t limit, sk_buffer *out, const char **mime);
