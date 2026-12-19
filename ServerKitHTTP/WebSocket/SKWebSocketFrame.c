#include "SKWebSocketFrame.h"

#include <string.h>

#if defined(__APPLE__)
#include <CommonCrypto/CommonDigest.h>
#define SKWS_SHA1_LENGTH CC_SHA1_DIGEST_LENGTH
static void SKWSSHA1(const uint8_t *bytes, size_t length, uint8_t digest[SKWS_SHA1_LENGTH]) {
    CC_SHA1(bytes, (CC_LONG)length, digest);
}
#elif defined(__linux__)
#include <openssl/sha.h>
#define SKWS_SHA1_LENGTH SHA_DIGEST_LENGTH
static void SKWSSHA1(const uint8_t *bytes, size_t length, uint8_t digest[SKWS_SHA1_LENGTH]) {
    SHA1(bytes, length, digest);
}
#else
#error "SKWebSocketFrame requires CommonCrypto or OpenSSL."
#endif

enum {
    SKWSStateHeader = 0,
    SKWSStatePayload = 1,
    SKWSStateFrameEnd = 2,
    SKWSStateFailed = 3
};

static const char SKWSBase64Alphabet[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
static const char SKWSGUID[] = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

void SKWSFrameParserInit(SKWSFrameParser *parser, uint64_t maxPayloadLength) {
    memset(parser, 0, sizeof(*parser));
    parser->maxPayloadLength = maxPayloadLength;
    parser->state = SKWSStateHeader;
}

static SKWSParseResult SKWSFail(SKWSFrameParser *parser, uint16_t code) {
    parser->state = SKWSStateFailed;
    parser->errorCode = code;
    return SKWSParseError;
}

static size_t SKWSRequiredHeaderLength(const SKWSFrameParser *parser) {
    if (parser->headerLength < 2) return 2;
    size_t required = 2;
    uint8_t lengthField = parser->header[1] & 0x7F;
    if (lengthField == 126) required += 2;
    else if (lengthField == 127) required += 8;
    return required + 4; // Client frames are always masked.
}

static uint16_t SKWSValidateInitialBytes(const SKWSFrameParser *parser) {
    uint8_t first = parser->header[0];
    uint8_t second = parser->header[1];
    if (first & 0x70) return SKWSCloseProtocolError; // RSV1-3: no extensions are negotiated.
    uint8_t opcode = first & 0x0F;
    bool control = (opcode & 0x08) != 0;
    switch (opcode) {
        case SKWSOpcodeContinuation:
        case SKWSOpcodeText:
        case SKWSOpcodeBinary:
        case SKWSOpcodeClose:
        case SKWSOpcodePing:
        case SKWSOpcodePong:
            break;
        default:
            return SKWSCloseProtocolError;
    }
    if (!(second & 0x80)) return SKWSCloseProtocolError; // Unmasked client frame.
    if (control && (!(first & 0x80) || (second & 0x7F) > SKWS_MAX_CONTROL_PAYLOAD))
        return SKWSCloseProtocolError;
    return 0;
}

SKWSParseResult SKWSFrameParserExecute(SKWSFrameParser *parser,
                                       const uint8_t *input,
                                       size_t inputLength,
                                       size_t *consumed,
                                       uint8_t *output,
                                       size_t outputCapacity,
                                       size_t *outputLength) {
    *consumed = 0;
    *outputLength = 0;
    switch (parser->state) {
        case SKWSStateFailed:
            return SKWSParseError;
        case SKWSStateFrameEnd:
            parser->state = SKWSStateHeader;
            parser->headerLength = 0;
            return SKWSParseFrameEnd;
        case SKWSStateHeader: {
            size_t index = 0;
            while (index < inputLength && parser->headerLength < SKWSRequiredHeaderLength(parser)) {
                parser->header[parser->headerLength++] = input[index++];
                if (parser->headerLength == 2) {
                    uint16_t error = SKWSValidateInitialBytes(parser);
                    if (error != 0) {
                        *consumed = index;
                        return SKWSFail(parser, error);
                    }
                }
            }
            *consumed = index;
            size_t required = SKWSRequiredHeaderLength(parser);
            if (parser->headerLength < required) return SKWSParseNeedMore;

            uint8_t lengthField = parser->header[1] & 0x7F;
            uint64_t payloadLength = lengthField;
            size_t cursor = 2;
            if (lengthField == 126) {
                payloadLength = ((uint64_t)parser->header[2] << 8) | parser->header[3];
                cursor = 4;
            } else if (lengthField == 127) {
                payloadLength = 0;
                for (size_t byte = 0; byte < 8; byte++)
                    payloadLength = (payloadLength << 8) | parser->header[2 + byte];
                cursor = 10;
                if (payloadLength & 0x8000000000000000ULL)
                    return SKWSFail(parser, SKWSCloseProtocolError);
            }
            if (payloadLength > parser->maxPayloadLength)
                return SKWSFail(parser, SKWSCloseMessageTooBig);
            memcpy(parser->mask, parser->header + cursor, 4);
            parser->opcode = parser->header[0] & 0x0F;
            parser->fin = (parser->header[0] & 0x80) != 0;
            parser->payloadLength = payloadLength;
            parser->payloadOffset = 0;
            parser->state = payloadLength == 0 ? SKWSStateFrameEnd : SKWSStatePayload;
            return SKWSParseFrameHeader;
        }
        case SKWSStatePayload: {
            if (inputLength == 0 || outputCapacity == 0) return SKWSParseNeedMore;
            uint64_t remaining = parser->payloadLength - parser->payloadOffset;
            size_t amount = inputLength < outputCapacity ? inputLength : outputCapacity;
            if ((uint64_t)amount > remaining) amount = (size_t)remaining;
            for (size_t index = 0; index < amount; index++)
                output[index] = input[index] ^ parser->mask[(parser->payloadOffset + index) & 3];
            parser->payloadOffset += amount;
            *consumed = amount;
            *outputLength = amount;
            if (parser->payloadOffset == parser->payloadLength) parser->state = SKWSStateFrameEnd;
            return SKWSParsePayload;
        }
        default:
            return SKWSFail(parser, SKWSCloseInternalError);
    }
}

void SKWSUTF8ValidatorReset(SKWSUTF8Validator *validator) {
    memset(validator, 0, sizeof(*validator));
}

bool SKWSUTF8ValidatorUpdate(SKWSUTF8Validator *validator, const uint8_t *bytes, size_t length) {
    if (validator->failed) return false;
    for (size_t index = 0; index < length; index++) {
        uint8_t byte = bytes[index];
        if (validator->needed > 0) {
            if (byte < validator->lower || byte > validator->upper) {
                validator->failed = true;
                return false;
            }
            validator->needed -= 1;
            validator->lower = 0x80;
            validator->upper = 0xBF;
            continue;
        }
        if (byte <= 0x7F) continue;
        validator->lower = 0x80;
        validator->upper = 0xBF;
        if (byte >= 0xC2 && byte <= 0xDF) {
            validator->needed = 1;
        } else if (byte == 0xE0) {
            validator->needed = 2;
            validator->lower = 0xA0;
        } else if ((byte >= 0xE1 && byte <= 0xEC) || byte == 0xEE || byte == 0xEF) {
            validator->needed = 2;
        } else if (byte == 0xED) {
            validator->needed = 2;
            validator->upper = 0x9F;
        } else if (byte == 0xF0) {
            validator->needed = 3;
            validator->lower = 0x90;
        } else if (byte >= 0xF1 && byte <= 0xF3) {
            validator->needed = 3;
        } else if (byte == 0xF4) {
            validator->needed = 3;
            validator->upper = 0x8F;
        } else {
            validator->failed = true;
            return false;
        }
    }
    return true;
}

bool SKWSUTF8ValidatorIsComplete(const SKWSUTF8Validator *validator) {
    return !validator->failed && validator->needed == 0;
}

bool SKWSUTF8IsValid(const uint8_t *bytes, size_t length) {
    SKWSUTF8Validator validator;
    SKWSUTF8ValidatorReset(&validator);
    return SKWSUTF8ValidatorUpdate(&validator, bytes, length) &&
           SKWSUTF8ValidatorIsComplete(&validator);
}

bool SKWSCloseCodeIsValidOnWire(uint16_t code) {
    if (code >= 1000 && code <= 1003) return true;
    if (code >= 1007 && code <= 1014) return true;
    return code >= 3000 && code <= 4999;
}

uint16_t SKWSValidateClosePayload(const uint8_t *payload, size_t length, uint16_t *code) {
    if (length == 0) {
        *code = SKWSCloseNoStatus;
        return 0;
    }
    if (length == 1 || length > SKWS_MAX_CONTROL_PAYLOAD) return SKWSCloseProtocolError;
    uint16_t status = (uint16_t)(((uint16_t)payload[0] << 8) | payload[1]);
    if (!SKWSCloseCodeIsValidOnWire(status)) return SKWSCloseProtocolError;
    if (!SKWSUTF8IsValid(payload + 2, length - 2)) return SKWSCloseInvalidPayload;
    *code = status;
    return 0;
}

size_t SKWSEncodeFrameHeader(uint8_t output[SKWS_MAX_SERVER_HEADER],
                             uint8_t opcode,
                             bool fin,
                             uint64_t payloadLength) {
    output[0] = (uint8_t)((fin ? 0x80 : 0x00) | (opcode & 0x0F));
    if (payloadLength <= 125) {
        output[1] = (uint8_t)payloadLength;
        return 2;
    }
    if (payloadLength <= 0xFFFF) {
        output[1] = 126;
        output[2] = (uint8_t)(payloadLength >> 8);
        output[3] = (uint8_t)payloadLength;
        return 4;
    }
    output[1] = 127;
    for (size_t byte = 0; byte < 8; byte++)
        output[2 + byte] = (uint8_t)(payloadLength >> (56 - 8 * byte));
    return 10;
}

static bool SKWSIsBase64Character(char character) {
    return (character >= 'A' && character <= 'Z') || (character >= 'a' && character <= 'z') ||
           (character >= '0' && character <= '9') || character == '+' || character == '/';
}

bool SKWSClientKeyIsValid(const char *key, size_t length) {
    if (key == NULL || length != 24 || key[22] != '=' || key[23] != '=') return false;
    for (size_t index = 0; index < 22; index++)
        if (!SKWSIsBase64Character(key[index])) return false;
    // The final significant character carries only two data bits; the
    // remaining four must be zero for a canonical 16-byte encoding.
    char last = key[21];
    return last == 'A' || last == 'Q' || last == 'g' || last == 'w';
}

static void SKWSBase64Encode(const uint8_t *bytes, size_t length, char *output) {
    size_t out = 0;
    size_t index = 0;
    while (index + 2 < length) {
        uint32_t triple = ((uint32_t)bytes[index] << 16) | ((uint32_t)bytes[index + 1] << 8) | bytes[index + 2];
        output[out++] = SKWSBase64Alphabet[(triple >> 18) & 0x3F];
        output[out++] = SKWSBase64Alphabet[(triple >> 12) & 0x3F];
        output[out++] = SKWSBase64Alphabet[(triple >> 6) & 0x3F];
        output[out++] = SKWSBase64Alphabet[triple & 0x3F];
        index += 3;
    }
    if (index < length) {
        uint32_t triple = (uint32_t)bytes[index] << 16;
        if (index + 1 < length) triple |= (uint32_t)bytes[index + 1] << 8;
        output[out++] = SKWSBase64Alphabet[(triple >> 18) & 0x3F];
        output[out++] = SKWSBase64Alphabet[(triple >> 12) & 0x3F];
        output[out++] = index + 1 < length ? SKWSBase64Alphabet[(triple >> 6) & 0x3F] : '=';
        output[out++] = '=';
    }
    output[out] = '\0';
}

bool SKWSComputeAcceptValue(const char *key, size_t length, char output[29]) {
    if (!SKWSClientKeyIsValid(key, length)) return false;
    uint8_t input[24 + sizeof(SKWSGUID) - 1];
    memcpy(input, key, 24);
    memcpy(input + 24, SKWSGUID, sizeof(SKWSGUID) - 1);
    uint8_t digest[SKWS_SHA1_LENGTH];
    SKWSSHA1(input, sizeof(input), digest);
    SKWSBase64Encode(digest, sizeof(digest), output);
    return true;
}
