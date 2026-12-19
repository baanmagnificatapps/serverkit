// Private, I/O-free RFC 6455 primitives for the ServerKit WebSocket codec.
//
// Everything here is plain C so it can be unit tested and fuzzed without a
// socket, a run loop, or Foundation. Nothing in this header is public API.

#ifndef SKWebSocketFrame_h
#define SKWebSocketFrame_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    SKWSOpcodeContinuation = 0x0,
    SKWSOpcodeText = 0x1,
    SKWSOpcodeBinary = 0x2,
    SKWSOpcodeClose = 0x8,
    SKWSOpcodePing = 0x9,
    SKWSOpcodePong = 0xA
};

enum {
    SKWSCloseNormal = 1000,
    SKWSCloseGoingAway = 1001,
    SKWSCloseProtocolError = 1002,
    SKWSCloseUnsupportedData = 1003,
    SKWSCloseNoStatus = 1005,
    SKWSCloseAbnormal = 1006,
    SKWSCloseInvalidPayload = 1007,
    SKWSClosePolicyViolation = 1008,
    SKWSCloseMessageTooBig = 1009,
    SKWSCloseInternalError = 1011,
    SKWSCloseServiceRestart = 1012,
    SKWSCloseTryAgainLater = 1013
};

/// Largest payload of a control frame (RFC 6455 section 5.5).
#define SKWS_MAX_CONTROL_PAYLOAD 125u
/// Largest server frame header: 2 bytes plus a 64-bit extended length.
#define SKWS_MAX_SERVER_HEADER 10u

typedef enum {
    /// More input is required before another event can be produced.
    SKWSParseNeedMore = 0,
    /// A frame header was parsed; opcode, fin, and payloadLength are valid.
    SKWSParseFrameHeader = 1,
    /// Unmasked payload bytes were written to the caller's output buffer.
    SKWSParsePayload = 2,
    /// The current frame's payload is complete.
    SKWSParseFrameEnd = 3,
    /// The input violates the protocol; errorCode holds the close status.
    SKWSParseError = 4
} SKWSParseResult;

typedef struct {
    uint64_t maxPayloadLength;
    uint8_t state;
    uint8_t header[14];
    uint8_t headerLength;
    uint8_t opcode;
    bool fin;
    uint8_t mask[4];
    uint64_t payloadLength;
    uint64_t payloadOffset;
    uint16_t errorCode;
} SKWSFrameParser;

/// Initializes a server-side (client-to-server) frame parser. Frames whose
/// declared payload exceeds maxPayloadLength fail with 1009 before any payload
/// byte is accepted.
void SKWSFrameParserInit(SKWSFrameParser *parser, uint64_t maxPayloadLength);

/// Produces at most one event. `consumed` receives the number of input bytes
/// used. For SKWSParsePayload, up to outputCapacity unmasked bytes are written
/// to output and outputLength receives the count. Once SKWSParseError is
/// returned the parser stays failed.
///
/// Enforced: RSV bits clear (no extensions), known opcodes, client masking,
/// control frames final and at most 125 bytes, 64-bit lengths with a clear
/// high bit, and the configured payload ceiling.
SKWSParseResult SKWSFrameParserExecute(SKWSFrameParser *parser,
                                       const uint8_t *input,
                                       size_t inputLength,
                                       size_t *consumed,
                                       uint8_t *output,
                                       size_t outputCapacity,
                                       size_t *outputLength);

/// Incremental UTF-8 validation (RFC 3629: no overlong forms, surrogates, or
/// code points above U+10FFFF), usable across fragment boundaries.
typedef struct {
    uint8_t needed;
    uint8_t lower;
    uint8_t upper;
    bool failed;
} SKWSUTF8Validator;

void SKWSUTF8ValidatorReset(SKWSUTF8Validator *validator);
/// Returns false as soon as the bytes seen so far cannot be valid UTF-8.
bool SKWSUTF8ValidatorUpdate(SKWSUTF8Validator *validator, const uint8_t *bytes, size_t length);
/// True when no multi-byte sequence is left incomplete.
bool SKWSUTF8ValidatorIsComplete(const SKWSUTF8Validator *validator);
bool SKWSUTF8IsValid(const uint8_t *bytes, size_t length);

/// Close codes that may legitimately appear on the wire.
bool SKWSCloseCodeIsValidOnWire(uint16_t code);

/// Validates a received close payload. Returns 0 when valid and stores the
/// status (SKWSCloseNoStatus for an empty payload) in *code. Otherwise returns
/// the close status the endpoint must fail the connection with.
uint16_t SKWSValidateClosePayload(const uint8_t *payload, size_t length, uint16_t *code);

/// Writes an unmasked server frame header and returns its length.
size_t SKWSEncodeFrameHeader(uint8_t output[SKWS_MAX_SERVER_HEADER],
                             uint8_t opcode,
                             bool fin,
                             uint64_t payloadLength);

/// True for a Sec-WebSocket-Key that is the base64 encoding of 16 bytes.
bool SKWSClientKeyIsValid(const char *key, size_t length);

/// Computes Sec-WebSocket-Accept for a valid client key. output receives 28
/// characters and a NUL terminator. Returns false for an invalid key.
bool SKWSComputeAcceptValue(const char *key, size_t length, char output[29]);

#ifdef __cplusplus
}
#endif

#endif
