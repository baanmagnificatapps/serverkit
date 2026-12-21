#pragma once

#include <stdbool.h>
#include <stddef.h>

typedef struct sk_epoll sk_epoll;
typedef struct sk_watch sk_watch;
enum { SK_READY_READ = 1, SK_READY_WRITE = 2, SK_READY_TIMEOUT = 4 };
typedef void (*sk_ready_fn)(void *context, unsigned ready);
typedef struct sk_epoll_task {
    void (*invoke)(void *context);
    void *context;
    struct sk_epoll_task *next;
} sk_epoll_task;

sk_epoll *sk_epoll_create(size_t capacity, sk_ready_fn ready);
void sk_epoll_run(sk_epoll *loop);
void sk_epoll_destroy(sk_epoll *loop);

// Thread-safe FIFO. Stop seals the queue and drains all accepted work.
// The caller owns the node until invoke runs or post returns false.
bool sk_epoll_post(sk_epoll *loop, sk_epoll_task *item);
void sk_epoll_stop(sk_epoll *loop);

// Owner thread only. Remove before closing fd or releasing context.
// A watch with no I/O interest still observes its monotonic deadline.
sk_watch *sk_epoll_add(sk_epoll *loop, int fd, void *context);
bool sk_epoll_interest(sk_watch *watch, unsigned interest);
void sk_epoll_deadline(sk_watch *watch, double deadline);
void sk_epoll_remove(sk_watch *watch);
