// Fuzz target for SKWebSocketCodec (message reassembly and limits).
//
// Input layout: byte 0 selects the feed step, byte 1 the message ceiling,
// byte 2 the fragment ceiling; the rest is the client byte stream.
// Checked invariants (any violation aborts):
//   - consumeBytes never reports more bytes than it was given;
//   - delivered messages respect the size ceiling and text is valid UTF-8;
//   - failure and close codes are values an endpoint may send;
//   - every reserved incoming byte is released once the codec is invalidated;
//   - the event sequence is identical however the stream is chunked.

#import <Foundation/Foundation.h>

#import "SKWebSocketCodec.h"
#import "SKWebSocketFrame.h"

#include <stdio.h>
#include <stdlib.h>

#define CHECK(condition)                                                              \
    do {                                                                              \
        if (!(condition)) {                                                           \
            fprintf(stderr, "CHECK failed: %s (%s:%d)\n", #condition, __FILE__, __LINE__); \
            abort();                                                                  \
        }                                                                             \
    } while (0)

static NSArray<NSString *> *SKFuzzRun(const uint8_t *bytes, NSUInteger length, NSUInteger step,
                                      NSUInteger maximumMessage, NSUInteger maximumFragments) {
    __block NSUInteger reserved = 0;
    __block NSUInteger released = 0;
    NSMutableArray<NSString *> *events = [NSMutableArray array];
    @autoreleasepool {
        SKWebSocketCodec *codec = [[SKWebSocketCodec alloc]
            initWithMaximumMessageBytes:maximumMessage
                       maximumFragments:maximumFragments
                                reserve:^BOOL(NSUInteger count) {
                                    if (count > (1u << 20) - (reserved - released)) return NO;
                                    reserved += count;
                                    return YES;
                                }
                                release:^(NSUInteger count) { released += count; }];
        NSUInteger offset = 0;
        for (NSUInteger guard = 0; guard < 4 * length + 16 && offset < length && !codec.isFinished; guard++) {
            NSUInteger available = MIN(step, length - offset);
            SKWebSocketCodecEvent *event = nil;
            NSUInteger consumed = [codec consumeBytes:bytes + offset length:available event:&event];
            CHECK(consumed <= available);
            offset += consumed;
            if (event == nil) {
                if (consumed == 0) break;
                continue;
            }
            switch (event.type) {
                case SKWebSocketCodecEventMessage:
                    CHECK(event.payload.length <= maximumMessage);
                    if (event.messageType == SKWebSocketMessageTypeText)
                        CHECK(SKWSUTF8IsValid(event.payload.bytes, event.payload.length));
                    [events addObject:[NSString stringWithFormat:@"m%lu:%lu:%lu", (unsigned long)event.messageType,
                                       (unsigned long)event.payload.length, (unsigned long)event.payload.hash]];
                    break;
                case SKWebSocketCodecEventPing:
                case SKWebSocketCodecEventPong:
                    CHECK(event.payload.length <= SKWS_MAX_CONTROL_PAYLOAD);
                    [events addObject:[NSString stringWithFormat:@"c%lu:%lu", (unsigned long)event.type,
                                       (unsigned long)event.payload.length]];
                    break;
                case SKWebSocketCodecEventClose:
                    CHECK(event.closeCode == SKWSCloseNoStatus || [SKWebSocketCodec isSendableCloseCode:event.closeCode]);
                    CHECK(codec.isFinished);
                    [events addObject:[NSString stringWithFormat:@"close%lu", (unsigned long)event.closeCode]];
                    break;
                case SKWebSocketCodecEventFailure:
                    CHECK([SKWebSocketCodec isSendableCloseCode:event.closeCode]);
                    CHECK(codec.isFinished);
                    [events addObject:[NSString stringWithFormat:@"fail%lu", (unsigned long)event.closeCode]];
                    break;
            }
        }
        [codec invalidate];
    }
    CHECK(reserved == released);
    return events;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 3) return 0;
    @autoreleasepool {
        NSUInteger step = 1 + data[0] % 64;
        NSUInteger maximumMessage = 1 + (NSUInteger)data[1] * 64;
        NSUInteger maximumFragments = 1 + data[2] % 16;
        const uint8_t *stream = data + 3;
        NSUInteger length = size - 3;
        NSArray<NSString *> *chunked = SKFuzzRun(stream, length, step, maximumMessage, maximumFragments);
        NSArray<NSString *> *whole = SKFuzzRun(stream, length, length ? length : 1, maximumMessage, maximumFragments);
        NSArray<NSString *> *bytewise = SKFuzzRun(stream, length, 1, maximumMessage, maximumFragments);
        CHECK([chunked isEqualToArray:whole] && [whole isEqualToArray:bytewise]);

        // Server frames produced by the encoder are well formed for any size.
        NSData *payload = [NSData dataWithBytes:stream length:MIN(length, (NSUInteger)300)];
        NSData *frame = [SKWebSocketCodec frameWithOpcode:SKWSOpcodeBinary payload:payload];
        CHECK(frame.length >= payload.length + 2);
        NSString *reason = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
        NSData *closeFrame = [SKWebSocketCodec closeFrameWithCode:(NSUInteger)(length * 131) reason:reason];
        const uint8_t *closeBytes = closeFrame.bytes;
        CHECK(closeFrame.length >= 4 && closeFrame.length <= 2 + SKWS_MAX_CONTROL_PAYLOAD);
        CHECK(closeBytes[0] == 0x88 && closeBytes[1] == closeFrame.length - 2);
        uint16_t code = 0;
        CHECK(SKWSValidateClosePayload(closeBytes + 2, closeFrame.length - 2, &code) == 0);
    }
    return 0;
}
