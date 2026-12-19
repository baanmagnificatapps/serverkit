// Unit tests for the I/O-free WebSocket frame primitives.
// Run with scripts/test-transport-cores.sh.

#include "SKWebSocketFrame.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;
static int checks = 0;

#define CHECK(condition) do { \
    checks++; \
    if (!(condition)) { failures++; fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition); } \
} while (0)

typedef struct {
    int headers;
    int ends;
    int error;
    uint16_t errorCode;
    uint8_t opcode;
    int fin;
    uint64_t declared;
    uint8_t payload[1 << 17];
    size_t payloadLength;
} Collected;

// Feeds input in `step`-sized slices and collects every event.
static void collect(const uint8_t *input, size_t length, size_t step, size_t outputCapacity,
                    uint64_t maxPayload, Collected *result) {
    memset(result, 0, sizeof(*result));
    SKWSFrameParser parser;
    SKWSFrameParserInit(&parser, maxPayload);
    uint8_t *output = malloc(outputCapacity ? outputCapacity : 1);
    size_t offset = 0;
    for (int guard = 0; guard < 1000000; guard++) {
        size_t available = length - offset;
        if (available > step) available = step;
        size_t consumed = 0, produced = 0;
        SKWSParseResult event = SKWSFrameParserExecute(&parser, input + offset, available, &consumed,
                                                       output, outputCapacity, &produced);
        offset += consumed;
        if (event == SKWSParseError) {
            result->error = 1;
            result->errorCode = parser.errorCode;
            break;
        }
        if (event == SKWSParseFrameHeader) {
            result->headers++;
            result->opcode = parser.opcode;
            result->fin = parser.fin;
            result->declared = parser.payloadLength;
        } else if (event == SKWSParsePayload) {
            memcpy(result->payload + result->payloadLength, output, produced);
            result->payloadLength += produced;
        } else if (event == SKWSParseFrameEnd) {
            result->ends++;
        } else if (event == SKWSParseNeedMore && offset >= length) {
            break;
        }
    }
    free(output);
}

static size_t maskedFrame(uint8_t *out, uint8_t first, const uint8_t *payload, size_t length,
                          int masked, const uint8_t mask[4]) {
    size_t cursor = 0;
    out[cursor++] = first;
    uint8_t maskBit = masked ? 0x80 : 0x00;
    if (length < 126) {
        out[cursor++] = (uint8_t)(maskBit | length);
    } else if (length <= 0xFFFF) {
        out[cursor++] = maskBit | 126;
        out[cursor++] = (uint8_t)(length >> 8);
        out[cursor++] = (uint8_t)length;
    } else {
        out[cursor++] = maskBit | 127;
        for (int byte = 7; byte >= 0; byte--) out[cursor++] = (uint8_t)((uint64_t)length >> (8 * byte));
    }
    if (masked) {
        memcpy(out + cursor, mask, 4);
        cursor += 4;
    }
    for (size_t index = 0; index < length; index++)
        out[cursor++] = masked ? (uint8_t)(payload[index] ^ mask[index & 3]) : payload[index];
    return cursor;
}

static void testRFCMaskedHello(void) {
    const uint8_t frame[] = { 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    for (size_t step = 1; step <= sizeof(frame); step++) {
        Collected result;
        collect(frame, sizeof(frame), step, 64, 1024, &result);
        CHECK(!result.error);
        CHECK(result.headers == 1 && result.ends == 1);
        CHECK(result.opcode == SKWSOpcodeText && result.fin);
        CHECK(result.payloadLength == 5 && memcmp(result.payload, "Hello", 5) == 0);
    }
}

static void testSmallOutputBufferKeepsMaskPhase(void) {
    uint8_t payload[300];
    for (size_t index = 0; index < sizeof(payload); index++) payload[index] = (uint8_t)(index * 7);
    const uint8_t mask[4] = { 1, 2, 3, 250 };
    uint8_t frame[400];
    size_t length = maskedFrame(frame, 0x82, payload, sizeof(payload), 1, mask);
    Collected result;
    collect(frame, length, 13, 7, 4096, &result);
    CHECK(!result.error);
    CHECK(result.declared == sizeof(payload));
    CHECK(result.payloadLength == sizeof(payload) && memcmp(result.payload, payload, sizeof(payload)) == 0);
}

static void testSixtyFourBitLength(void) {
    static uint8_t payload[70000];
    memset(payload, 'x', sizeof(payload));
    const uint8_t mask[4] = { 9, 8, 7, 6 };
    static uint8_t frame[70100];
    size_t length = maskedFrame(frame, 0x82, payload, sizeof(payload), 1, mask);
    Collected result;
    collect(frame, length, 4096, 4096, 100000, &result);
    CHECK(!result.error && result.declared == sizeof(payload) && result.payloadLength == sizeof(payload));
    collect(frame, length, 4096, 4096, 65536, &result);
    CHECK(result.error && result.errorCode == SKWSCloseMessageTooBig && result.payloadLength == 0);
}

static void testProtocolViolations(void) {
    const uint8_t mask[4] = { 0, 0, 0, 0 };
    uint8_t frame[64];
    Collected result;
    size_t length = maskedFrame(frame, 0x81, (const uint8_t *)"hi", 2, 0, mask);
    collect(frame, length, 64, 64, 1024, &result);
    CHECK(result.error && result.errorCode == SKWSCloseProtocolError);

    uint8_t firstBytes[] = { 0xC1, 0x91, 0xA1, 0x83, 0x8B, 0x09, 0x0A };
    for (size_t index = 0; index < sizeof(firstBytes); index++) {
        length = maskedFrame(frame, firstBytes[index], (const uint8_t *)"x", 1, 1, mask);
        collect(frame, length, 64, 64, 1024, &result);
        CHECK(result.error && result.errorCode == SKWSCloseProtocolError);
    }

    uint8_t bigPing[126];
    memset(bigPing, 0, sizeof(bigPing));
    length = maskedFrame(frame, 0x89, bigPing, 0, 1, mask);
    frame[1] = 0x80 | 126; // Extended length on a control frame.
    collect(frame, length, 64, 64, 1024, &result);
    CHECK(result.error && result.errorCode == SKWSCloseProtocolError);

    uint8_t highBit[] = { 0x82, 0xFF, 0x80, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 };
    collect(highBit, sizeof(highBit), 64, 64, UINT64_MAX, &result);
    CHECK(result.error && result.errorCode == SKWSCloseProtocolError);
}

static void testEmptyControlFrame(void) {
    const uint8_t frame[] = { 0x89, 0x80, 1, 2, 3, 4 };
    Collected result;
    collect(frame, sizeof(frame), 1, 64, 1024, &result);
    CHECK(!result.error && result.headers == 1 && result.ends == 1 && result.payloadLength == 0);
    CHECK(result.opcode == SKWSOpcodePing);
}

static void testUTF8(void) {
    const char *valid[] = { "", "plain ascii", "\xce\xba\xe1\xbd\xb9\xcf\x83\xce\xbc\xce\xb5",
                            "\xf0\x9f\x98\x80", "\xef\xbf\xbf", "\xf4\x8f\xbf\xbf" };
    for (size_t index = 0; index < sizeof(valid) / sizeof(valid[0]); index++)
        CHECK(SKWSUTF8IsValid((const uint8_t *)valid[index], strlen(valid[index])));
    const char *invalid[] = { "\xc0\x80", "\xc1\xbf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xf5\x80\x80\x80",
                              "\x80", "\xe0\x80\x80", "\xf0\x80\x80\x80", "\xff", "\xce" };
    for (size_t index = 0; index < sizeof(invalid) / sizeof(invalid[0]); index++)
        CHECK(!SKWSUTF8IsValid((const uint8_t *)invalid[index], strlen(invalid[index])));

    SKWSUTF8Validator validator;
    SKWSUTF8ValidatorReset(&validator);
    CHECK(SKWSUTF8ValidatorUpdate(&validator, (const uint8_t *)"\xf0\x9f", 2));
    CHECK(!SKWSUTF8ValidatorIsComplete(&validator));
    CHECK(SKWSUTF8ValidatorUpdate(&validator, (const uint8_t *)"\x98\x80", 2));
    CHECK(SKWSUTF8ValidatorIsComplete(&validator));
    SKWSUTF8ValidatorReset(&validator);
    CHECK(!SKWSUTF8ValidatorUpdate(&validator, (const uint8_t *)"a\xed\xa0", 3));
    CHECK(!SKWSUTF8ValidatorUpdate(&validator, (const uint8_t *)"a", 1));
}

static void testClosePayload(void) {
    uint16_t code = 0;
    CHECK(SKWSValidateClosePayload(NULL, 0, &code) == 0 && code == SKWSCloseNoStatus);
    const uint8_t one[] = { 0x03 };
    CHECK(SKWSValidateClosePayload(one, 1, &code) == SKWSCloseProtocolError);
    const uint8_t normal[] = { 0x03, 0xE8, 'b', 'y', 'e' };
    CHECK(SKWSValidateClosePayload(normal, sizeof(normal), &code) == 0 && code == 1000);
    uint16_t invalidCodes[] = { 0, 999, 1004, 1005, 1006, 1015, 1016, 2999, 5000, 65535 };
    for (size_t index = 0; index < sizeof(invalidCodes) / sizeof(invalidCodes[0]); index++) {
        uint8_t payload[2] = { (uint8_t)(invalidCodes[index] >> 8), (uint8_t)invalidCodes[index] };
        CHECK(SKWSValidateClosePayload(payload, 2, &code) == SKWSCloseProtocolError);
    }
    uint16_t validCodes[] = { 1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014, 3000, 4999 };
    for (size_t index = 0; index < sizeof(validCodes) / sizeof(validCodes[0]); index++) {
        uint8_t payload[2] = { (uint8_t)(validCodes[index] >> 8), (uint8_t)validCodes[index] };
        CHECK(SKWSValidateClosePayload(payload, 2, &code) == 0 && code == validCodes[index]);
    }
    const uint8_t badReason[] = { 0x03, 0xE8, 0xFF };
    CHECK(SKWSValidateClosePayload(badReason, sizeof(badReason), &code) == SKWSCloseInvalidPayload);
}

static void testEncoder(void) {
    uint8_t header[SKWS_MAX_SERVER_HEADER];
    CHECK(SKWSEncodeFrameHeader(header, SKWSOpcodeText, true, 0) == 2 && header[0] == 0x81 && header[1] == 0);
    CHECK(SKWSEncodeFrameHeader(header, SKWSOpcodeBinary, true, 125) == 2 && header[1] == 125);
    CHECK(SKWSEncodeFrameHeader(header, SKWSOpcodeBinary, true, 126) == 4 && header[1] == 126 &&
          header[2] == 0 && header[3] == 126);
    CHECK(SKWSEncodeFrameHeader(header, SKWSOpcodeBinary, true, 65535) == 4 && header[2] == 0xFF && header[3] == 0xFF);
    CHECK(SKWSEncodeFrameHeader(header, SKWSOpcodeClose, true, 65536) == 10 && header[1] == 127 &&
          header[0] == 0x88 && header[7] == 1 && header[8] == 0 && header[9] == 0);
}

static void testHandshakeKey(void) {
    char accept[29];
    const char *sample = "dGhlIHNhbXBsZSBub25jZQ==";
    CHECK(SKWSClientKeyIsValid(sample, strlen(sample)));
    CHECK(SKWSComputeAcceptValue(sample, strlen(sample), accept));
    CHECK(strcmp(accept, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") == 0);
    const char *invalid[] = { "", "abc", "dGhlIHNhbXBsZSBub25jZQ=", "dGhlIHNhbXBsZSBub25jZR==",
                              "dGhlIHNhbXBsZSBub25j*Q==", "dGhlIHNhbXBsZSBub25jZQ=A", "dGhlIHNhbXBsZSBub25jZQ===" };
    for (size_t index = 0; index < sizeof(invalid) / sizeof(invalid[0]); index++) {
        CHECK(!SKWSClientKeyIsValid(invalid[index], strlen(invalid[index])));
        CHECK(!SKWSComputeAcceptValue(invalid[index], strlen(invalid[index]), accept));
    }
}

int main(void) {
    testRFCMaskedHello();
    testSmallOutputBufferKeepsMaskPhase();
    testSixtyFourBitLength();
    testProtocolViolations();
    testEmptyControlFrame();
    testUTF8();
    testClosePayload();
    testEncoder();
    testHandshakeKey();
    printf("SKWebSocketFrame: %d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
