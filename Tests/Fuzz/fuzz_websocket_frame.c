// Fuzz target for the plain-C WebSocket frame primitives.
//
// Input layout: byte 0 selects the feed step, byte 1 the output capacity,
// byte 2 the payload ceiling; the rest is the client byte stream.
// Checked invariants (any violation aborts):
//   - the parser never consumes more than it is given or writes more than the
//     output capacity, and always makes progress when it can;
//   - header fields obey RFC 6455 (control frames final and <= 125 bytes,
//     payload within the ceiling, no oversized 64-bit length);
//   - total payload bytes per frame equal the declared length;
//   - parsing is independent of how the stream is chunked;
//   - incremental UTF-8 validation agrees with one-shot validation for every
//     split point;
//   - close-payload validation never accepts a reserved code or bad UTF-8.

#include "SKWebSocketFrame.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(condition)                                                              \
    do {                                                                              \
        if (!(condition)) {                                                           \
            fprintf(stderr, "CHECK failed: %s (%s:%d)\n", #condition, __FILE__, __LINE__); \
            abort();                                                                  \
        }                                                                             \
    } while (0)

typedef struct {
    uint32_t events;
    uint32_t frames;
    uint64_t payloadBytes;
    uint32_t hash;
    int failed;
    uint16_t errorCode;
} Summary;

static uint32_t mix(uint32_t hash, uint32_t value) {
    return (hash ^ value) * 16777619u;
}

static Summary parseStream(const uint8_t *stream, size_t length, size_t step, size_t capacity, uint64_t ceiling) {
    Summary summary = { 0, 0, 0, 2166136261u, 0, 0 };
    SKWSFrameParser parser;
    SKWSFrameParserInit(&parser, ceiling);
    uint8_t output[512];
    if (capacity > sizeof(output)) capacity = sizeof(output);
    size_t offset = 0;
    uint64_t framePayload = 0;
    int inFrame = 0;
    for (size_t guard = 0; guard < 4 * length + 64; guard++) {
        size_t available = length - offset;
        if (available > step) available = step;
        size_t consumed = 0, produced = 0;
        SKWSParseResult result = SKWSFrameParserExecute(&parser, stream + offset, available, &consumed,
                                                        output, capacity, &produced);
        CHECK(consumed <= available);
        CHECK(produced <= capacity);
        offset += consumed;
        summary.events++;
        if (result == SKWSParseError) {
            CHECK(parser.errorCode == SKWSCloseProtocolError || parser.errorCode == SKWSCloseMessageTooBig);
            summary.failed = 1;
            summary.errorCode = parser.errorCode;
            break;
        }
        if (result == SKWSParseFrameHeader) {
            CHECK(!inFrame);
            uint8_t opcode = parser.opcode;
            CHECK(opcode == 0 || opcode == 1 || opcode == 2 || opcode == 8 || opcode == 9 || opcode == 10);
            if (opcode & 0x08) CHECK(parser.fin && parser.payloadLength <= SKWS_MAX_CONTROL_PAYLOAD);
            CHECK(parser.payloadLength <= ceiling);
            CHECK(!(parser.payloadLength & 0x8000000000000000ULL));
            summary.frames++;
            summary.hash = mix(summary.hash, (uint32_t)opcode | ((uint32_t)parser.fin << 8));
            summary.hash = mix(summary.hash, (uint32_t)parser.payloadLength);
            framePayload = 0;
            inFrame = 1;
        } else if (result == SKWSParsePayload) {
            CHECK(inFrame && produced > 0 && produced == consumed);
            framePayload += produced;
            CHECK(framePayload <= parser.payloadLength);
            summary.payloadBytes += produced;
            for (size_t index = 0; index < produced; index++) summary.hash = mix(summary.hash, output[index]);
        } else if (result == SKWSParseFrameEnd) {
            CHECK(inFrame && framePayload == parser.payloadLength);
            inFrame = 0;
        } else {
            CHECK(result == SKWSParseNeedMore);
            // NeedMore means everything offered was used, or no room for payload.
            CHECK(consumed == available || capacity == 0);
            if (offset >= length) break;
        }
    }
    return summary;
}

static void checkUTF8(const uint8_t *bytes, size_t length) {
    int whole = SKWSUTF8IsValid(bytes, length);
    for (size_t split = 0; split <= length; split += 1 + split / 4) {
        SKWSUTF8Validator validator;
        SKWSUTF8ValidatorReset(&validator);
        int first = SKWSUTF8ValidatorUpdate(&validator, bytes, split);
        int second = first && SKWSUTF8ValidatorUpdate(&validator, bytes + split, length - split);
        int incremental = second && SKWSUTF8ValidatorIsComplete(&validator);
        CHECK(incremental == whole);
    }
}

static void checkClose(const uint8_t *bytes, size_t length) {
    uint16_t code = 0;
    uint16_t failure = SKWSValidateClosePayload(bytes, length, &code);
    if (failure != 0) {
        CHECK(failure == SKWSCloseProtocolError || failure == SKWSCloseInvalidPayload);
        return;
    }
    if (length == 0) {
        CHECK(code == SKWSCloseNoStatus);
        return;
    }
    CHECK(length >= 2 && length <= SKWS_MAX_CONTROL_PAYLOAD);
    CHECK(SKWSCloseCodeIsValidOnWire(code));
    CHECK(SKWSUTF8IsValid(bytes + 2, length - 2));
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 3) return 0;
    size_t step = 1 + data[0] % 64;
    size_t capacity = data[1] % 33;            // includes 0 to check the no-room path
    uint64_t ceiling = (uint64_t)data[2] * 97;  // 0 ... 24735 bytes
    const uint8_t *stream = data + 3;
    size_t length = size - 3;

    Summary chunked = parseStream(stream, length, step, capacity ? capacity : 1, ceiling);
    Summary whole = parseStream(stream, length, length ? length : 1, 512, ceiling);
    Summary bytewise = parseStream(stream, length, 1, 1, ceiling);
    CHECK(chunked.frames == whole.frames && whole.frames == bytewise.frames);
    CHECK(chunked.payloadBytes == whole.payloadBytes && whole.payloadBytes == bytewise.payloadBytes);
    CHECK(chunked.hash == whole.hash && whole.hash == bytewise.hash);
    CHECK(chunked.failed == whole.failed && whole.failed == bytewise.failed);
    CHECK(chunked.errorCode == whole.errorCode && whole.errorCode == bytewise.errorCode);

    // The zero-capacity parser must stall without consuming payload.
    if (capacity == 0) parseStream(stream, length, step, 0, ceiling);

    checkUTF8(stream, length > 512 ? 512 : length);
    checkClose(stream, length > 130 ? 130 : length);

    uint8_t header[SKWS_MAX_SERVER_HEADER];
    uint64_t declared = 0;
    for (size_t index = 0; index < 8 && index < length; index++) declared = (declared << 8) | stream[index];
    declared &= 0x7FFFFFFFFFFFFFFFULL;
    size_t headerLength = SKWSEncodeFrameHeader(header, SKWSOpcodeBinary, 1, declared);
    CHECK(headerLength == 2 || headerLength == 4 || headerLength == 10);

    char accept[29];
    size_t keyLength = length < 40 ? length : 40;
    int validKey = SKWSClientKeyIsValid((const char *)stream, keyLength);
    CHECK(SKWSComputeAcceptValue((const char *)stream, keyLength, accept) == validKey);
    if (validKey) CHECK(strlen(accept) == 28);
    return 0;
}
