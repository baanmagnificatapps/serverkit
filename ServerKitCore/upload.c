#include "connection.h"
#include <stdlib.h>
#include <string.h>

struct sk_chunk {
    sk_buffer buffer;
    sk_chunk *next;
};

sk_buffer sk_upload_take(sk_upload *queue) {
    if (queue->in_flight || !queue->first) return (sk_buffer){0};
    sk_chunk *head = queue->first;
    sk_buffer result = head->buffer;
    queue->first = head->next;
    if (!queue->first) queue->last = NULL;
    queue->in_flight = result.length;
    free(head);
    return result;
}

size_t sk_upload_ack(sk_upload *queue, sk_connection *c) {
    size_t n = queue->in_flight;
    sk_release(&c->upload_bytes, n);
    queue->in_flight = 0;
    return n;
}

static void dispose(sk_upload *queue) {
    while (queue->first) {
        sk_chunk *head = queue->first;
        queue->first = head->next;
        sk_dispose(&head->buffer);
        free(head);
    }
    *queue = (sk_upload){0};
}

size_t sk_upload_clear(sk_upload *queue, sk_connection *c) {
    size_t n = c->upload_bytes;
    dispose(queue);
    c->upload_bytes = 0;
    return n;
}

bool sk_upload_push(sk_upload *queue, sk_connection *c, const uint8_t *data, size_t size, size_t chunk_size) {
    if (!size) return true;
    if (!data || !chunk_size || size > sk_upload_allowance(c, SIZE_MAX)) return false;
    // Build the entire addition before committing to the connection budget.
    sk_upload pending = {0};
    for (size_t offset = 0; offset < size;) {
        size_t n = size - offset < chunk_size ? size - offset : chunk_size;
        sk_chunk *chunk = malloc(sizeof(*chunk));
        if (!chunk || !(chunk->buffer.bytes = malloc(n))) {
            free(chunk);
            dispose(&pending);
            return false;
        }
        memcpy(chunk->buffer.bytes, data + offset, n);
        chunk->buffer.length = chunk->buffer.capacity = n;
        chunk->next = NULL;
        if (pending.last)
            pending.last->next = chunk;
        else
            pending.first = chunk;
        pending.last = chunk;
        offset += n;
    }
    if (queue->last)
        queue->last->next = pending.first;
    else
        queue->first = pending.first;
    queue->last = pending.last;
    c->upload_bytes += size;
    return true;
}
