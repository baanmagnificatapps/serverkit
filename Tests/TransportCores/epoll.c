#include "ServerKitHTTP/Linux/SKEpoll.h"
#include "ServerKitCore/transport.h"
#undef NDEBUG
#include <assert.h>
#include <pthread.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

typedef struct {
    sk_epoll *loop;
    int fd[2][2];
    sk_watch *watch[2];
    unsigned phase, count;
} fixture;

static void open_pair(fixture *f, int i) {
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, f->fd[i]) == 0);
    f->watch[i] = sk_epoll_add(f->loop, f->fd[i][0], f);
    assert(f->watch[i] && sk_epoll_interest(f->watch[i], SK_READY_READ));
}

static void close_pair(fixture *f, int i) {
    sk_epoll_remove(f->watch[i]);
    close(f->fd[i][0]);
    close(f->fd[i][1]);
}

static void socket_event(void *context, unsigned events) {
    fixture *f = context;
    char byte;
    switch (f->phase++) {
    case 0:
        // Both sockets were already ready in the same batch. Replace both
        // slots and descriptors before the second notification is consumed.
        assert(events == SK_READY_READ);
        close_pair(f, 0);
        close_pair(f, 1);
        open_pair(f, 0);
        assert(sk_epoll_interest(f->watch[0], 0));
        sk_epoll_deadline(f->watch[0], sk_now() + 0.01);
        break;
    case 1:
        assert(events == SK_READY_TIMEOUT);
        assert(sk_epoll_interest(f->watch[0], SK_READY_WRITE));
        break;
    case 2:
        assert(events == SK_READY_WRITE);
        assert(sk_epoll_interest(f->watch[0], SK_READY_READ));
        assert(write(f->fd[0][1], "x", 1) == 1);
        assert(shutdown(f->fd[0][1], SHUT_WR) == 0);
        break;
    case 3:
        assert(events == SK_READY_READ);
        assert(read(f->fd[0][0], &byte, 1) == 1 && byte == 'x');
        break;
    case 4:
        assert(events == SK_READY_READ);
        assert(read(f->fd[0][0], &byte, 1) == 0);
        close_pair(f, 0);
        sk_epoll_stop(f->loop);
        break;
    default:
        assert(0);
    }
}

typedef struct {
    fixture *f;
    sk_epoll_task jobs[10000];
} producer_batch;

static void count(void *context) {
    fixture *f = context;
    f->count++;
}

static void *producer(void *context) {
    producer_batch *batch = context;
    for (int i = 0; i < 10000; ++i) {
        batch->jobs[i] = (sk_epoll_task){.invoke = count, .context = batch->f};
        assert(sk_epoll_post(batch->f->loop, &batch->jobs[i]));
    }
    return NULL;
}

static void *consume(void *context) {
    sk_epoll_run(context);
    return NULL;
}

int main(void) {
    fixture f = {.loop = sk_epoll_create(2, socket_event)};
    assert(f.loop);
    for (int i = 0; i < 2; ++i) {
        open_pair(&f, i);
        assert(write(f.fd[i][1], "a", 1) == 1);
    }
    assert(!sk_epoll_add(f.loop, f.fd[0][1], &f));
    sk_epoll_run(f.loop);
    assert(f.phase == 5);
    sk_epoll_destroy(f.loop);

    f.loop = sk_epoll_create(1, socket_event);
    assert(f.loop);
    pthread_t owner, workers[4];
    assert(!pthread_create(&owner, NULL, consume, f.loop));
    producer_batch *batches = calloc(4, sizeof(*batches));
    assert(batches);
    for (int i = 0; i < 4; ++i) {
        batches[i].f = &f;
        assert(!pthread_create(&workers[i], NULL, producer, &batches[i]));
    }
    for (int i = 0; i < 4; ++i) assert(!pthread_join(workers[i], NULL));
    sk_epoll_stop(f.loop);
    sk_epoll_task late = {.invoke = count, .context = &f};
    assert(!sk_epoll_post(f.loop, &late));
    assert(!pthread_join(owner, NULL));
    assert(f.count == 40000);
    free(batches);
    sk_epoll_stop(f.loop);
    sk_epoll_destroy(f.loop);
    return 0;
}
