#include "transport.h"
#include <sys/stat.h>
#include <sys/un.h>
#include <float.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <errno.h>
#include <limits.h>
#include <fcntl.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

bool sk_reserve(size_t *current, size_t limit, size_t n) {
    if (*current > limit || n > limit - *current) return false;
    *current += n;
    return true;
}

void sk_release(size_t *current, size_t n) { *current = *current < n ? 0 : *current - n; }

static bool grow(sk_buffer *b, size_t n, size_t limit) {
    if (b->length > limit || n > limit - b->length) return false;
    if (b->capacity >= b->length + n) return true;
    size_t cap = b->capacity > limit / 2 ? limit : b->capacity * 2;
    if (cap < 64) cap = limit < 64 ? limit : 64;
    if (cap < b->length + n) cap = b->length + n;
    void *bytes = realloc(b->bytes, cap);
    if (!bytes) return false;
    b->bytes = bytes;
    b->capacity = cap;
    return true;
}

bool sk_append(sk_buffer *b, const void *bytes, size_t n, size_t limit) {
    if (!grow(b, n, limit)) return false;
    if (n) memcpy(b->bytes + b->length, bytes, n);
    b->length += n;
    return true;
}

void sk_consume(sk_buffer *b, size_t n) {
    if (n >= b->length) {
        b->length = 0;
        return;
    }
    b->length -= n;
    memmove(b->bytes, b->bytes + n, b->length);
}

void sk_dispose(sk_buffer *b) {
    free(b->bytes);
    *b = (sk_buffer){0};
}

int sk_read_file(const char *root, const char *child, size_t limit, sk_buffer *out) {
    if (!root || !child || !*child || out->length) return 404;
    int fd = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return 404;
    int status = 404;
    for (;;) {
        char name[NAME_MAX + 1];
        size_t n = strcspn(child, "/");
        if (!n || n > NAME_MAX) goto done;
        memcpy(name, child, n);
        name[n] = 0;
        if (!strcmp(name, ".") || !strcmp(name, "..")) goto done;
        int flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK;
        int next = openat(fd, name, flags | (child[n] ? O_DIRECTORY : 0));
        close(fd);
        if (next < 0) return 404;
        fd = next;
        if (!child[n]) break;
        child += n + 1;
    }
    struct stat info;
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_size < 0) goto done;
    if ((uint64_t)info.st_size > limit || !grow(out, info.st_size, limit)) {
        status = 503;
        goto done;
    }
    size_t offset = 0, len = info.st_size;
    while (offset < len) {
        size_t left = len - offset;
        ssize_t n = read(fd, out->bytes + offset, left > 65536 ? 65536 : left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) goto done;
        offset += n;
    }
    char extra;
    ssize_t count;
    do {
        count = read(fd, &extra, 1);
    } while (count < 0 && errno == EINTR);
    if (count > 0) status = 503;
    if (count == 0) {
        out->length = len;
        status = 200;
    }
done:
    close(fd);
    return status;
}

static bool configure(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0)
        return false;
#ifdef SO_NOSIGPIPE
    int enabled = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled))) return false;
#endif
    return true;
}

int sk_listen(const char *address, size_t port, size_t backlog, enum sk_listen_error *error) {
    *error = SK_ADDRESS;
    if (!address || !*address || port > UINT16_MAX || !backlog) {
        errno = EINVAL;
        return -1;
    }
    struct addrinfo hints = {.ai_family = AF_UNSPEC,
                             .ai_socktype = SOCK_STREAM,
                             .ai_protocol = IPPROTO_TCP,
                             .ai_flags = AI_NUMERICHOST | AI_PASSIVE},
                    *list = NULL;
    char service[8];
    snprintf(service, sizeof(service), "%u", (unsigned)port);
    if (getaddrinfo(address, service, &hints, &list)) {
        errno = EINVAL;
        return -1;
    }
    *error = SK_BIND;
    int fd = -1, last = EADDRNOTAVAIL, yes = 1;
    for (struct addrinfo *a = list; a; a = a->ai_next) {
        fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd < 0) {
            last = errno;
            continue;
        }
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        if (configure(fd) && !bind(fd, a->ai_addr, a->ai_addrlen)) break;
        last = errno;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(list);
    if (fd < 0) {
        errno = last;
        return -1;
    }
    if (listen(fd, backlog > INT_MAX ? INT_MAX : (int)backlog)) {
        *error = SK_LISTEN;
        last = errno;
        close(fd);
        errno = last;
        return -1;
    }
    return fd;
}

int sk_accept(int fd, struct sockaddr_storage *peer, socklen_t *length, bool local) {
    int client = accept(fd, (struct sockaddr *)peer, length);
    if (client < 0) return -1;
    if (!configure(client)) {
        int error = errno;
        close(client);
        errno = error;
        return -1;
    }
    int yes = 1;
    if (!local) setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    return client;
}

bool sk_peer_uid(int fd, uid_t *uid) {
#ifdef __linux__
    struct ucred cred;
    socklen_t length = sizeof(cred);
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &length) || length != sizeof(cred)) return false;
    *uid = cred.uid;
    return true;
#else
    gid_t gid;
    return getpeereid(fd, uid, &gid) == 0;
#endif
}

ssize_t sk_send(int fd, const void *bytes, size_t n) {
#ifdef MSG_NOSIGNAL
    return send(fd, bytes, n, MSG_NOSIGNAL);
#else
    return send(fd, bytes, n, 0);
#endif
}

ssize_t sk_receive(int fd, sk_buffer *b, size_t allowance, size_t limit) {
    if (b->length >= limit || !allowance) {
        errno = EAGAIN;
        return -1;
    }
    if (allowance > limit - b->length) allowance = limit - b->length;
    if (!grow(b, allowance, limit)) {
        errno = ENOMEM;
        return -1;
    }
    ssize_t count = recv(fd, b->bytes + b->length, allowance, 0);
    if (count > 0) b->length += (size_t)count;
    return count;
}

double sk_now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

size_t sk_read_allowance(SKHTTPConnectionPhase phase, size_t chunk, size_t upload, bool paused) {
    switch (phase) {
    case SKHTTPConnectionPhaseHead:
    case SKHTTPConnectionPhaseBody:
    case SKHTTPConnectionPhaseLingering:
        return chunk;
    case SKHTTPConnectionPhaseStreaming:
        return upload < chunk ? upload : chunk;
    case SKHTTPConnectionPhaseWebSocket:
        return paused ? 0 : chunk;
    default:
        return 0;
    }
}

double sk_next_deadline(const double *d) {
    double earliest = DBL_MAX;
    for (int i = 0; i < SKHTTPDeadlineCount; ++i)
        if (d[i] < earliest) earliest = d[i];
    return earliest;
}

SKHTTPDeadline sk_expiration(SKHTTPConnectionPhase phase, double *d, double now) {
#define EXPIRED(name)                                                                                        \
    if (d[SKHTTPDeadline##name] <= now) return SKHTTPDeadline##name
    switch (phase) {
    case SKHTTPConnectionPhaseHead:
    case SKHTTPConnectionPhaseBody:
        if (d[SKHTTPDeadlineRead] <= now || d[SKHTTPDeadlineConnection] <= now ||
            d[SKHTTPDeadlineBody] <= now || d[SKHTTPDeadlineHeader] <= now)
            return phase == SKHTTPConnectionPhaseHead ? SKHTTPDeadlineHeader : SKHTTPDeadlineBody;
        break;
    case SKHTTPConnectionPhaseAdmission:
        EXPIRED(Admission);
        break;
    case SKHTTPConnectionPhaseStreaming:
        EXPIRED(UploadTotal);
        EXPIRED(UploadIdle);
        break;
    case SKHTTPConnectionPhaseFinalizing:
        EXPIRED(Finalization);
        break;
    case SKHTTPConnectionPhaseHandler:
        EXPIRED(Handler);
        break;
    case SKHTTPConnectionPhaseResponding:
        EXPIRED(Write);
        break;
    case SKHTTPConnectionPhaseUpgradeDecision:
        EXPIRED(Upgrade);
        break;
    case SKHTTPConnectionPhaseWebSocket:
        EXPIRED(Write);
        EXPIRED(WebSocketClose);
        EXPIRED(WebSocketMessage);
        break;
    case SKHTTPConnectionPhaseLingering:
        EXPIRED(Linger);
        break;
    case SKHTTPConnectionPhaseClosed:
        break;
    }
#undef EXPIRED
    for (int i = 0; i < SKHTTPDeadlineCount; ++i)
        if (d[i] <= now) d[i] = DBL_MAX;
    return SKHTTPDeadlineCount;
}

uint16_t sk_bound_port(int fd) {
    struct sockaddr_storage address;
    socklen_t n = sizeof(address);
    if (getsockname(fd, (struct sockaddr *)&address, &n)) return 0;
    if (address.ss_family == AF_INET) return ntohs(((struct sockaddr_in *)&address)->sin_port);
    if (address.ss_family == AF_INET6) return ntohs(((struct sockaddr_in6 *)&address)->sin6_port);
    return 0;
}

int sk_inherit_listener(int fd, bool local, size_t backlog, bool *invalid) {
    *invalid = true;
    int type;
    socklen_t length = sizeof(type);
    if (fd < 0 || getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &length) || type != SOCK_STREAM) return -1;
    if (local) {
        struct sockaddr_un address = {0};
        length = sizeof(address);
        if (getsockname(fd, (struct sockaddr *)&address, &length) || address.sun_family != AF_UNIX ||
            length <= offsetof(struct sockaddr_un, sun_path) || !address.sun_path[0])
            return -1;
    } else {
        struct sockaddr_storage peer;
        length = sizeof(peer);
        if (!sk_bound_port(fd) || !getpeername(fd, (struct sockaddr *)&peer, &length)) return -1;
    }
    *invalid = false;
    int listener = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    if (listener < 0) return -1;
    int flags = fcntl(listener, F_GETFL);
    if (flags < 0 || fcntl(listener, F_SETFL, flags | O_NONBLOCK) ||
        listen(listener, backlog > INT_MAX ? INT_MAX : (int)backlog)) {
        close(listener);
        return -1;
    }
    return listener;
}
