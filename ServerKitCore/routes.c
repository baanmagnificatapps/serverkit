#include "routes.h"
#include <stdlib.h>
#include <string.h>

// Each node has sorted literal edges and at most one parameter edge.
// An intrusive allocation list avoids recursive teardown of deep trees.
typedef struct node node;
struct node {
    node *next, *parameter, **children;
    size_t count, capacity, rank, best, length;
    char literal[];
};
struct sk_routes {
    node *allocated, *root;
    size_t depth;
};

static node *make_node(sk_routes *t, const char *s, size_t n) {
    if (n > SIZE_MAX - sizeof(node)) return NULL;
    node *v = calloc(1, sizeof(node) + n);
    if (!v) return NULL;
    v->next = t->allocated;
    t->allocated = v;
    v->rank = v->best = SIZE_MAX;
    v->length = n;
    if (n) memcpy(v->literal, s, n);
    return v;
}

sk_routes *sk_routes_create(void) {
    sk_routes *t = calloc(1, sizeof(*t));
    if (t && !(t->root = make_node(t, NULL, 0))) {
        free(t);
        return NULL;
    }
    return t;
}

void sk_routes_destroy(sk_routes *t) {
    if (!t) return;
    while (t->allocated) {
        node *v = t->allocated;
        t->allocated = v->next;
        free(v->children);
        free(v);
    }
    free(t);
}

static node *edge(node *v, const char *s, size_t n, sk_routes *create) {
    size_t lo = 0, hi = v->count;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        node *child = v->children[mid];
        int cmp = n == child->length ? memcmp(s, child->literal, n) : (n < child->length ? -1 : 1);
        if (!cmp) return child;
        if (cmp < 0)
            hi = mid;
        else
            lo = mid + 1;
    }
    if (!create) return NULL;
    if (v->count == v->capacity) {
        if (v->capacity > SIZE_MAX / 2 / sizeof(node *)) return NULL;
        size_t cap = v->capacity ? v->capacity * 2 : 2;
        node **list = realloc(v->children, cap * sizeof(node *));
        if (!list) return NULL;
        v->children = list;
        v->capacity = cap;
    }
    node *child = make_node(create, s, n);
    if (!child) return NULL;
    memmove(v->children + lo + 1, v->children + lo, (v->count - lo) * sizeof(node *));
    v->children[lo] = child;
    v->count++;
    return child;
}

bool sk_routes_add(sk_routes *t, const char *method, const char *pattern, size_t rank) {
    if (!t || !method || !pattern || rank == SIZE_MAX) return false;
    node *v = edge(t->root, method, strlen(method), t);
    if (!v) return false;
    const char *p = pattern + (*pattern == '/');
    size_t depth = 0;
    while (*p) {
        size_t n = strcspn(p, "/");
        if (*p == ':') {
            if (n == 1) return true; // Same unmatchable pattern as SKRoute.
            if (!v->parameter) v->parameter = make_node(t, NULL, 0);
            v = v->parameter;
        } else {
            v = edge(v, p, n, t);
        }
        if (!v) return false;
        if (rank < v->best) v->best = rank;
        if (++depth > t->depth) t->depth = depth;
        p += n;
        if (*p) ++p;
    }
    if (v->rank != SIZE_MAX) return false;
    v->rank = rank;
    return true;
}

typedef struct {
    node *branch;
    const char *rest;
} alternative;

size_t sk_routes_find(const sk_routes *t, const char *method, const char *path) {
    if (!t || !method || !path) return SIZE_MAX;
    node *v = edge(t->root, method, strlen(method), NULL);
    if (!v) return SIZE_MAX;
    const char *p = path + (*path == '/');
    alternative local[32], *stack = local;
    size_t count = 0, best = SIZE_MAX;
    for (;;) {
        while (v && *p) {
            size_t n = strcspn(p, "/");
            node *literal = edge(v, p, n, NULL);
            node *param = v->parameter;
            p += n;
            if (*p) ++p;
            if (literal && param && param->best < best) {
                if (count == 32 && stack == local) {
                    if (t->depth > SIZE_MAX / sizeof(*stack)) return SIZE_MAX;
                    stack = malloc(t->depth * sizeof(*stack));
                    if (!stack) return SIZE_MAX;
                    memcpy(stack, local, sizeof(local));
                }
                stack[count++] = (alternative){param, p};
            }
            v = literal ? literal : param;
        }
        if (v && v->rank < best) best = v->rank;
        while (count && stack[count - 1].branch->best >= best)
            --count;
        if (!count) break;
        v = stack[--count].branch;
        p = stack[count].rest;
    }
    if (stack != local) free(stack);
    return best;
}

bool sk_pattern_matches(const char *pattern, const char *path) {
    if (!pattern || !path) return false;
    pattern += *pattern == '/';
    path += *path == '/';
    while (*pattern && *path) {
        size_t n = strcspn(pattern, "/"), m = strcspn(path, "/");
        if (*pattern == ':') {
            if (n == 1 || m == 0) return false;
        } else if (n != m || memcmp(pattern, path, m))
            return false;
        pattern += n + (pattern[n] != 0);
        path += m + (path[m] != 0);
    }
    return !*pattern && !*path;
}

void sk_route_captures(const char *pattern, const char *path, sk_capture_fn capture, void *context) {
    const char *value = path + (*path == '/');
    pattern += *pattern == '/';
    size_t ordinal = 0;
    while (*pattern && *value) {
        size_t n = strcspn(pattern, "/"), m = strcspn(value, "/");
        if (*pattern == ':') capture(context, ordinal++, (size_t)(value - path), m);
        pattern += n + (pattern[n] != 0);
        value += m + (value[m] != 0);
    }
}
