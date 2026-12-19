#include "connection.h"
#include <float.h>

void sk_enter(sk_connection *c, SKHTTPConnectionPhase phase, double now) {
    const sk_connection_config *cfg = &c->config;
    double *d = c->deadlines;
    for (int i = 0; i < SKHTTPDeadlineCount; i++)
        d[i] = DBL_MAX;
    c->pending = 0;
    c->phase = phase;
    switch (phase) {
    case SKHTTPConnectionPhaseHead: {
        c->close_after = c->keep_alive = c->upload_complete = false;
        double window = cfg->header;
        if (c->requests && cfg->max_requests && cfg->idle < window) window = cfg->idle;
        d[SKHTTPDeadlineConnection] = now + cfg->connection;
        d[SKHTTPDeadlineRead] = now + cfg->read;
        d[SKHTTPDeadlineHeader] = now + window;
        break;
    }
    case SKHTTPConnectionPhaseAdmission:
        d[SKHTTPDeadlineAdmission] = now + cfg->admission;
        break;
    case SKHTTPConnectionPhaseBody:
        d[SKHTTPDeadlineRead] = now + cfg->read;
        d[SKHTTPDeadlineBody] = now + cfg->body;
        break;
    case SKHTTPConnectionPhaseStreaming:
        d[SKHTTPDeadlineUploadIdle] = now + cfg->upload_idle;
        d[SKHTTPDeadlineUploadTotal] = now + cfg->upload_total;
        break;
    case SKHTTPConnectionPhaseFinalizing:
        d[SKHTTPDeadlineFinalization] = now + cfg->finalization;
        break;
    case SKHTTPConnectionPhaseHandler:
        d[SKHTTPDeadlineHandler] = now + cfg->handler;
        break;
    case SKHTTPConnectionPhaseResponding:
        d[SKHTTPDeadlineWrite] = now + cfg->write;
        break;
    case SKHTTPConnectionPhaseUpgradeDecision:
        d[SKHTTPDeadlineUpgrade] = now + cfg->upgrade;
        break;
    case SKHTTPConnectionPhaseWebSocket:
    case SKHTTPConnectionPhaseLingering:
    case SKHTTPConnectionPhaseClosed:
        break;
    }
}

bool sk_complete_callback(sk_connection *c, SKHTTPConnectionPhase expected, uint64_t token) {
    if (!token || c->phase != expected || c->pending != token) return false;
    c->pending = 0;
    return true;
}

size_t sk_upload_allowance(const sk_connection *c, size_t available) {
    size_t limit = c->config.max_upload_buffer;
    size_t remaining = c->upload_bytes >= limit ? 0 : limit - c->upload_bytes;
    return remaining < available ? remaining : available;
}

bool sk_can_reuse(const sk_connection *c, bool stopping, bool http11, bool wants_close, size_t buffered) {
    return !c->close_after && !stopping && http11 && !wants_close && !buffered &&
           c->requests < c->config.max_requests;
}

bool sk_should_close(const sk_connection *c, bool stopping, size_t buffered) {
    return !c->keep_alive || c->close_after || stopping || c->eof || buffered;
}
