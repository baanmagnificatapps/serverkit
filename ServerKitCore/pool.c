#include "pool.h"
#include "transport.h"
#include <pthread.h>
#include <stdlib.h>
#include <time.h>

struct sk_pool {
    pthread_mutex_t lock;
    pthread_cond_t changed;
    size_t limit, used, idle, closing;
    bool stopped;
    // Free connections grow from the start, borrowed connections from the end.
    void *items[];
};

sk_pool *sk_pool_new(size_t limit) {
    if (!limit || limit > 1024) return NULL;
    sk_pool *p = calloc(1, sizeof(*p) + limit * sizeof(void *));
    if (!p) return NULL;
    p->limit = limit;
    if (pthread_mutex_init(&p->lock, NULL)) {
        free(p);
        return NULL;
    }
    if (pthread_cond_init(&p->changed, NULL)) {
        pthread_mutex_destroy(&p->lock);
        free(p);
        return NULL;
    }
    return p;
}

void sk_pool_destroy(sk_pool *p, void (*dispose)(void *)) {
    if (!p) return;
    for (size_t i = 0; i < p->idle; i++)
        dispose(p->items[i]);
    for (size_t i = p->limit - p->used; i < p->limit; i++)
        dispose(p->items[i]);
    pthread_mutex_destroy(&p->lock);
    pthread_cond_destroy(&p->changed);
    free(p);
}

static bool wait_until(sk_pool *p, double end) {
    double remaining = end - sk_now();
    if (!(remaining > 0)) return false;
    if (remaining > 3600) remaining = 3600;
    struct timespec t = {.tv_sec = (time_t)remaining};
    t.tv_nsec = (long)((remaining - t.tv_sec) * 1e9);
#ifdef __APPLE__
    return pthread_cond_timedwait_relative_np(&p->changed, &p->lock, &t) == 0;
#else
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    t.tv_nsec += now.tv_nsec;
    t.tv_sec += now.tv_sec + t.tv_nsec / 1000000000;
    t.tv_nsec %= 1000000000;
    return pthread_cond_clockwait(&p->changed, &p->lock, CLOCK_MONOTONIC, &t) == 0;
#endif
}

sk_checkout sk_pool_take(sk_pool *p, double timeout, sk_factory factory, void *ctx, void **item) {
    double end = sk_now() + timeout;
    sk_checkout result = SK_STOPPED;
    pthread_mutex_lock(&p->lock);
    while (!p->stopped) {
        if (p->used < p->limit) {
            *item = p->idle ? p->items[--p->idle] : factory(ctx);
            if (*item) p->items[p->limit - ++p->used] = *item;
            result = *item ? SK_LEASED : SK_CREATE_FAILED;
            break;
        }
        if (!wait_until(p, end)) {
            result = SK_TIMEOUT;
            break;
        }
    }
    pthread_mutex_unlock(&p->lock);
    return result;
}

bool sk_pool_stopped(sk_pool *p) {
    pthread_mutex_lock(&p->lock);
    bool stopped = p->stopped;
    pthread_mutex_unlock(&p->lock);
    return stopped;
}

bool sk_pool_return(sk_pool *p, void *item, bool reusable) {
    bool discard = false;
    pthread_mutex_lock(&p->lock);
    for (size_t i = p->limit - p->used; i < p->limit; i++) {
        if (p->items[i] != item) continue;
        p->items[i] = p->items[p->limit - p->used];
        p->used--;
        if (reusable && !p->stopped)
            p->items[p->idle++] = item;
        else {
            discard = true;
            p->closing++;
        }
        pthread_cond_broadcast(&p->changed);
        break;
    }
    pthread_mutex_unlock(&p->lock);
    return discard;
}

size_t sk_pool_stop(sk_pool *p, void **idle) {
    pthread_mutex_lock(&p->lock);
    p->stopped = true;
    size_t count = p->idle;
    while (p->idle) {
        p->idle--;
        idle[p->idle] = p->items[p->idle];
    }
    p->closing += count;
    pthread_cond_broadcast(&p->changed);
    pthread_mutex_unlock(&p->lock);
    return count;
}

void sk_pool_disconnected(sk_pool *p) {
    pthread_mutex_lock(&p->lock);
    if (p->closing) p->closing--;
    pthread_cond_broadcast(&p->changed);
    pthread_mutex_unlock(&p->lock);
}

void sk_pool_wait(sk_pool *p, double deadline) {
    pthread_mutex_lock(&p->lock);
    while ((p->used || p->closing) && wait_until(p, deadline)) {
    }
    pthread_mutex_unlock(&p->lock);
}

size_t sk_pool_choose(const size_t *loads, size_t count, size_t limit) {
    size_t best = SIZE_MAX;
    for (size_t i = 0; i < count; i++) {
        if (loads[i] < limit) {
            best = i;
            limit = loads[i];
        }
    }
    return best;
}
