#include "websocket.h"
#include "SKWebSocketFrame.h"
#include <float.h>
#include <stdlib.h>
#include <string.h>

struct sk_ws {
    SKWSFrameParser parser;
    SKWSUTF8Validator utf8;
    uint8_t scratch[16384], opcode;
    size_t limit, max_fragments, fragments, reserved;
    bool finished, text, fin;
    sk_buffer control, message;
    sk_ws_reserve reserve;
    sk_ws_release release;
    void *ctx;
};

sk_ws *sk_ws_new(size_t limit, size_t fragments, sk_ws_reserve reserve, sk_ws_release release, void *ctx) {
    sk_ws *ws = calloc(1, sizeof(*ws));
    if (!ws) return NULL;
    ws->limit = limit;
    ws->max_fragments = fragments ? fragments : 1;
    ws->reserve = reserve;
    ws->release = release;
    ws->ctx = ctx;
    SKWSFrameParserInit(&ws->parser, limit);
    return ws;
}

static void reset_message(sk_ws *ws) {
    if (ws->reserved && ws->release) ws->release(ws->ctx, ws->reserved);
    ws->reserved = ws->fragments = 0;
    sk_dispose(&ws->message);
}

void sk_ws_destroy(sk_ws *ws) {
    if (!ws) return;
    reset_message(ws);
    sk_dispose(&ws->control);
    free(ws);
}

bool sk_ws_finished(sk_ws *ws) { return !ws || ws->finished; }

static uint16_t begin(sk_ws *ws) {
    ws->opcode = ws->parser.opcode;
    ws->fin = ws->parser.fin;
    if (ws->opcode & 8) return 0;
    if ((ws->opcode == SKWSOpcodeContinuation) != (ws->fragments != 0)) return SKWSCloseProtocolError;
    if (!ws->fragments) {
        ws->text = ws->opcode == SKWSOpcodeText;
        SKWSUTF8ValidatorReset(&ws->utf8);
    }
    if (++ws->fragments > ws->max_fragments) return SKWSClosePolicyViolation;
    uint64_t n = ws->parser.payloadLength;
    if (n > ws->limit - ws->message.length || (n && ws->reserve && !ws->reserve(ws->ctx, n)))
        return SKWSCloseMessageTooBig;
    ws->reserved += n;
    return 0;
}

static uint16_t finish(sk_ws *ws, sk_ws_event *event) {
    if (ws->opcode & 8) {
        if (ws->opcode == SKWSOpcodeClose) {
            uint16_t error = SKWSValidateClosePayload(ws->control.bytes, ws->control.length, &event->code);
            if (error) return error;
            ws->finished = true;
            reset_message(ws);
            event->kind = SK_WS_CLOSE;
        } else
            event->kind = ws->opcode == SKWSOpcodePing ? SK_WS_PING : SK_WS_PONG;
        event->payload = ws->control;
        ws->control = (sk_buffer){0};
    } else if (ws->fin) {
        if (ws->text && !SKWSUTF8ValidatorIsComplete(&ws->utf8)) return SKWSCloseInvalidPayload;
        event->kind = SK_WS_MESSAGE;
        event->text = ws->text;
        event->payload = ws->message;
        ws->message = (sk_buffer){0};
        reset_message(ws);
    }
    return 0;
}

size_t sk_ws_parse(sk_ws *ws, const uint8_t *bytes, size_t length, sk_ws_event *event) {
    *event = (sk_ws_event){0};
    size_t offset = 0;
    while (!sk_ws_finished(ws) && !event->kind) {
        size_t n = 0, produced = 0;
        SKWSParseResult result =
            SKWSFrameParserExecute(&ws->parser, bytes ? bytes + offset : NULL, length - offset, &n,
                                   ws->scratch, sizeof(ws->scratch), &produced);
        offset += n;
        uint16_t error = 0;
        switch (result) {
        case SKWSParseNeedMore:
            return offset;
        case SKWSParseError:
            error = ws->parser.errorCode ? ws->parser.errorCode : SKWSCloseProtocolError;
            break;
        case SKWSParseFrameHeader:
            error = begin(ws);
            break;
        case SKWSParsePayload:
            if (ws->opcode & 8) {
                if (!sk_append(&ws->control, ws->scratch, produced, SKWS_MAX_CONTROL_PAYLOAD))
                    error = SKWSCloseInternalError;
            } else if (ws->text && !SKWSUTF8ValidatorUpdate(&ws->utf8, ws->scratch, produced))
                error = SKWSCloseInvalidPayload;
            else if (!sk_append(&ws->message, ws->scratch, produced, ws->limit))
                error = SKWSCloseMessageTooBig;
            break;
        case SKWSParseFrameEnd:
            error = finish(ws, event);
            break;
        }
        if (error) {
            ws->finished = true;
            reset_message(ws);
            event->kind = SK_WS_FAILURE;
            event->code = error;
        }
    }
    return offset;
}

bool sk_ws_close(sk_ws_session *s, sk_ws_close_kind kind, size_t code, double *deadlines, double now) {
    bool send = !s->sent;
    if (kind == SK_WS_PEER) s->received = true;
    if (kind == SK_WS_ABORT) {
        s->aborting = true;
        s->token = 0;
        deadlines[SKHTTPDeadlineWebSocketMessage] = DBL_MAX;
    }
    if (send || kind == SK_WS_PEER) s->code = code;
    s->sent = true;
    double *close = &deadlines[SKHTTPDeadlineWebSocketClose];
    if (*close > now + 2.0) *close = now + 2.0;
    return send;
}

bool sk_ws_queue(sk_ws_session *s, size_t bytes, size_t max_count, size_t max_bytes) {
    if (s->sent || s->queued >= max_count || !sk_reserve(&s->bytes, max_bytes, bytes)) return false;
    s->queued++;
    return true;
}

void sk_ws_dequeue(sk_ws_session *s, size_t bytes, bool complete) {
    sk_release(&s->bytes, bytes);
    if (complete && s->queued) s->queued--;
}

bool sk_ws_frame(uint8_t opcode, const uint8_t *data, size_t size, sk_buffer *out) {
    uint8_t header[SKWS_MAX_SERVER_HEADER];
    size_t n = SKWSEncodeFrameHeader(header, opcode, true, size);
    if (!n || size > SIZE_MAX - n || (size && !data)) return false;
    uint8_t *bytes = malloc(size + n);
    if (!bytes) return false;
    memcpy(bytes, header, n);
    if (size) memcpy(bytes + n, data, size);
    *out = (sk_buffer){bytes, size + n, size + n};
    return true;
}

bool sk_ws_close_frame(size_t code, const uint8_t *reason, size_t size, sk_buffer *out) {
    if (code > UINT16_MAX || !SKWSCloseCodeIsValidOnWire((uint16_t)code)) code = SKWSCloseNormal;
    uint8_t payload[SKWS_MAX_CONTROL_PAYLOAD] = {(uint8_t)(code >> 8), (uint8_t)code};
    if (size > sizeof(payload) - 2) size = sizeof(payload) - 2;
    while (size && !SKWSUTF8IsValid(reason, size))
        size--;
    if (size) memcpy(payload + 2, reason, size);
    return sk_ws_frame(SKWSOpcodeClose, payload, size + 2, out);
}
