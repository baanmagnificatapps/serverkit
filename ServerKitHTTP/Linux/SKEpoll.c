#include "SKEpoll.h"
#include "ServerKitCore/transport.h"
#include <errno.h>
#include <float.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <unistd.h>

enum { BATCH = 128, INDEX_BITS = 12, INDEX_MASK = (1 << INDEX_BITS) - 1 };

struct sk_watch {
    sk_epoll *loop;
    void *context;
    double deadline;
    uint64_t key;
    int fd;
    unsigned interest;
    sk_watch *next_free;
};

struct sk_epoll {
    int poll_fd, wake_fd;
    pthread_mutex_t mutex;
    sk_epoll_task *head, *tail;
    bool stopping;
    sk_ready_fn ready;
    uint64_t generation;
    size_t used, capacity;
    sk_watch *slots, *free_list;
};

static void close_loop(sk_epoll *loop) {
    if (loop->wake_fd >= 0) close(loop->wake_fd);
    if (loop->poll_fd >= 0) close(loop->poll_fd);
    loop->wake_fd = loop->poll_fd = -1;
    free(loop->slots);
    loop->slots = NULL;
}

void sk_epoll_destroy(sk_epoll *loop) {
    if (!loop) return;
    close_loop(loop);
    pthread_mutex_destroy(&loop->mutex);
    free(loop);
}

sk_epoll *sk_epoll_create(size_t capacity, sk_ready_fn ready) {
    if (!capacity || capacity > INDEX_MASK || !ready) return NULL;
    sk_epoll *loop = calloc(1, sizeof(*loop));
    if (!loop) return NULL;
    if (pthread_mutex_init(&loop->mutex, NULL)) {
        free(loop);
        return NULL;
    }
    loop->capacity = capacity;
    loop->ready = ready;
    loop->slots = calloc(capacity, sizeof(sk_watch));
    loop->poll_fd = epoll_create1(EPOLL_CLOEXEC);
    loop->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    struct epoll_event event = {.events = EPOLLIN}; // key zero is the mailbox
    if (!loop->slots || loop->poll_fd < 0 || loop->wake_fd < 0 ||
        epoll_ctl(loop->poll_fd, EPOLL_CTL_ADD, loop->wake_fd, &event) < 0) {
        sk_epoll_destroy(loop);
        return NULL;
    }
    return loop;
}

// Signal under the mutex so shutdown cannot close/recycle the eventfd
// between enqueue and write. EAGAIN means a wakeup is already pending.
static void wake(sk_epoll *loop) {
    while (eventfd_write(loop->wake_fd, 1) < 0 && errno == EINTR) {}
}

bool sk_epoll_post(sk_epoll *loop, sk_epoll_task *item) {
    item->next = NULL;
    pthread_mutex_lock(&loop->mutex);
    if (loop->stopping) {
        pthread_mutex_unlock(&loop->mutex);
        return false;
    }
    if (loop->tail) loop->tail->next = item;
    else {
        loop->head = item;
        wake(loop);
    }
    loop->tail = item;
    pthread_mutex_unlock(&loop->mutex);
    return true;
}

void sk_epoll_stop(sk_epoll *loop) {
    pthread_mutex_lock(&loop->mutex);
    if (!loop->stopping) {
        loop->stopping = true;
        wake(loop);
    }
    pthread_mutex_unlock(&loop->mutex);
}

// Take a bounded batch so sustained producer traffic cannot starve I/O.
static bool drain(sk_epoll *loop) {
    eventfd_t value;
    while (eventfd_read(loop->wake_fd, &value) < 0 && errno == EINTR) {}
    pthread_mutex_lock(&loop->mutex);
    sk_epoll_task *items = loop->head;
    sk_epoll_task *last = items;
    for (int i = 1; last && last->next && i < BATCH; ++i) last = last->next;
    if (last) {
        loop->head = last->next;
        last->next = NULL;
    }
    if (loop->head) wake(loop);
    else loop->tail = NULL;
    bool done = loop->stopping && !loop->head;
    pthread_mutex_unlock(&loop->mutex);
    while (items) {
        sk_epoll_task *item = items;
        items = item->next;
        item->invoke(item->context);
    }
    return done;
}

sk_watch *sk_epoll_add(sk_epoll *loop, int fd, void *context) {
    sk_watch *watch = loop->free_list;
    if (watch) loop->free_list = watch->next_free;
    else if (loop->used < loop->capacity) watch = &loop->slots[loop->used++];
    else return NULL;
    *watch = (sk_watch){.loop = loop, .context = context, .fd = fd, .deadline = DBL_MAX};
    return watch;
}

bool sk_epoll_interest(sk_watch *watch, unsigned interest) {
    if (interest == watch->interest) return true;
    sk_epoll *loop = watch->loop;
    // Never put a pointer or an fd in the event batch. A preceding callback
    // can close, reuse or rearm the same slot before this event is consumed.
    uint64_t key = (++loop->generation << INDEX_BITS) | (uint64_t)(watch - loop->slots + 1);
    int op = !interest ? EPOLL_CTL_DEL : watch->interest ? EPOLL_CTL_MOD : EPOLL_CTL_ADD;
    struct epoll_event event = {.data.u64 = key};
    if (interest & SK_READY_READ) event.events |= EPOLLIN | EPOLLRDHUP;
    if (interest & SK_READY_WRITE) event.events |= EPOLLOUT;
    if (epoll_ctl(loop->poll_fd, op, watch->fd, &event) < 0) return false;
    watch->key = key;
    watch->interest = interest;
    return true;
}

void sk_epoll_deadline(sk_watch *watch, double deadline) {
    watch->deadline = deadline;
}

void sk_epoll_remove(sk_watch *watch) {
    if (!watch) return;
    sk_epoll *loop = watch->loop;
    if (watch->interest) epoll_ctl(loop->poll_fd, EPOLL_CTL_DEL, watch->fd, NULL);
    *watch = (sk_watch){.next_free = loop->free_list, .deadline = DBL_MAX};
    loop->free_list = watch;
}

// Deadlines change frequently. Scan contiguous, bounded slots once per
// batch instead of making a timer syscall on every phase change or read.
static int timeout_ms(sk_epoll *loop) {
    double now = sk_now(), earliest = DBL_MAX;
    for (size_t i = 0; i < loop->used; ++i) {
        sk_watch *watch = &loop->slots[i];
        if (watch->deadline <= now) {
            watch->deadline = DBL_MAX;
            loop->ready(watch->context, SK_READY_TIMEOUT);
        }
        if (watch->deadline < earliest) earliest = watch->deadline;
    }
    if (earliest == DBL_MAX) return -1;
    double ms = (earliest - sk_now()) * 1000;
    return ms <= 0 ? 0 : ms >= INT_MAX ? INT_MAX : (int)ms + 1;
}

void sk_epoll_run(sk_epoll *loop) {
    struct epoll_event events[BATCH];
    for (;;) {
        int n = epoll_wait(loop->poll_fd, events, BATCH, timeout_ms(loop));
        if (n < 0) {
            if (errno != EINTR) usleep(1000); // transient kernel resource pressure
            continue;
        }
        for (int i = 0; i < n; ++i) {
            uint64_t key = events[i].data.u64;
            if (!key) {
                if (drain(loop)) {
                    close_loop(loop);
                    return;
                }
                continue;
            }
            sk_watch *watch = &loop->slots[(key & INDEX_MASK) - 1];
            if (watch->key != key) continue;
            unsigned ready = 0, flags = events[i].events;
            if (flags & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR)) ready |= SK_READY_READ;
            if (flags & (EPOLLOUT | EPOLLHUP | EPOLLERR)) ready |= SK_READY_WRITE;
            loop->ready(watch->context, ready & watch->interest);
        }
    }
}
