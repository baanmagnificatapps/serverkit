#include "output.h"
#include <errno.h>
#include <float.h>
#include <limits.h>
#include <stdlib.h>
#include <sys/uio.h>

struct sk_segment {
    sk_segment *next;
    const uint8_t *data;
    void *owner;
    size_t size, offset, charge;
    sk_output_kind kind;
};

static void dispose(sk_output *q, sk_segment *s) {
    if (s == q->pong) q->pong = NULL;
    q->release(q->context, s->owner, s->kind, s->charge);
    free(s);
}

bool sk_enqueue(sk_output *q, sk_output_kind kind, const void *data, size_t size, void *owner,
                size_t charge) {
    // RFC 6455 permits replacing a pending pong until its first byte is sent.
    if (kind == SK_OUT_PONG && q->pong && !q->pong->offset) {
        sk_segment *s = q->pong;
        q->release(q->context, s->owner, s->kind, s->charge);
        s->owner = owner;
        s->data = data;
        s->size = size;
        s->charge = charge;
        return true;
    }
    sk_segment *s = malloc(sizeof(*s));
    if (!s) {
        q->release(q->context, owner, kind, charge);
        return false;
    }
    *s = (sk_segment){.data = data, .size = size, .owner = owner, .charge = charge, .kind = kind};
    if (kind == SK_OUT_PONG) {
        q->pong = s;
        // Never split a partially transmitted frame or precede the 101 response.
        sk_segment **at = &q->first;
        if (*at && ((*at)->offset || (*at)->kind == SK_OUT_CONTROL)) at = &(*at)->next;
        s->next = *at;
        *at = s;
        if (!s->next) q->last = s;
    } else {
        if (q->last)
            q->last->next = s;
        else
            q->first = s;
        q->last = s;
    }
    return true;
}

static void pop(sk_output *q) {
    sk_segment *s = q->first;
    q->first = s->next;
    if (!q->first) q->last = NULL;
    dispose(q, s);
}

void sk_output_clear(sk_output *q) {
    while (q->first)
        pop(q);
}

void sk_drop_messages(sk_output *q) {
    sk_segment **link = &q->first;
    q->last = NULL;
    while (*link) {
        sk_segment *s = *link;
        if (s->kind == SK_OUT_MESSAGE && !s->offset) {
            *link = s->next;
            dispose(q, s);
        } else {
            q->last = s;
            link = &s->next;
        }
    }
}

sk_write_result sk_flush(sk_output *q, int fd, sk_connection *flow) {
    bool websocket = flow->phase == SKHTTPConnectionPhaseWebSocket;
    double *deadline = &flow->deadlines[SKHTTPDeadlineWrite];
    while (q->first) {
        if (q->first->size == q->first->offset) {
            pop(q);
            continue;
        }
        // Gather adjacent buffers so response headers and body share a write
        // without allocating or copying the body into a combined buffer.
        struct iovec spans[8];
        size_t count = 0, available = INT_MAX;
        for (sk_segment *s = q->first; s && count < 8 && available; s = s->next) {
            size_t n = s->size - s->offset;
            if (!n) continue;
            if (n > available) n = available;
            spans[count++] = (struct iovec){.iov_base = (void *)(s->data + s->offset), .iov_len = n};
            available -= n;
        }
        struct msghdr msg = {.msg_iov = spans, .msg_iovlen = count};
        int flags = 0;
#ifdef MSG_NOSIGNAL
        flags |= MSG_NOSIGNAL;
#endif
        ssize_t sent = sendmsg(fd, &msg, flags);
        if (sent < 0 && errno == EINTR) continue;
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (websocket && *deadline == DBL_MAX) *deadline = sk_now() + flow->config.write;
            return SK_BLOCKED;
        }
        if (sent <= 0) return SK_IO_ERROR;
        if (websocket) *deadline = sk_now() + flow->config.write;
        size_t left = (size_t)sent;
        while (left) {
            sk_segment *s = q->first;
            size_t n = s->size - s->offset;
            if (left < n) {
                s->offset += left;
                break;
            }
            left -= n;
            pop(q);
        }
    }
    return SK_DRAINED;
}
