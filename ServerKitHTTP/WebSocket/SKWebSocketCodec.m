#import "SKWebSocketCodec.h"

#import "SKWebSocketFrame.h"

#import "Platform/SKBridge.h"
#include "ServerKitCore/websocket.h"

@interface SKWebSocketCodecEvent ()
- (instancetype)initWithType:(SKWebSocketCodecEventType)type
                 messageType:(SKWebSocketMessageType)messageType
                     payload:(NSData *)payload
                   closeCode:(NSUInteger)closeCode
                 closeReason:(NSString *)closeReason;
@end

@implementation SKWebSocketCodecEvent

- (instancetype)initWithType:(SKWebSocketCodecEventType)type
                 messageType:(SKWebSocketMessageType)messageType
                     payload:(NSData *)payload
                   closeCode:(NSUInteger)closeCode
                 closeReason:(NSString *)closeReason {
    self = [super init];
    if (self) {
        _type = type;
        _messageType = messageType;
        _payload = [payload copy] ?: [NSData data];
        _closeCode = closeCode;
        _closeReason = [closeReason copy];
    }
    return self;
}

@end

@implementation SKWebSocketCodec {
    sk_ws *_core;
    SKWebSocketCodecReserveBlock _reserve;
    SKWebSocketCodecReleaseBlock _release;
}

static bool SKReserveMessage(void *context, size_t n) {
    __unsafe_unretained SKWebSocketCodec *codec = (__bridge SKWebSocketCodec *)context;
    return !codec->_reserve || codec->_reserve(n);
}

static void SKReleaseMessage(void *context, size_t n) {
    __unsafe_unretained SKWebSocketCodec *codec = (__bridge SKWebSocketCodec *)context;
    if (codec->_release) codec->_release(n);
}

- (instancetype)initWithMaximumMessageBytes:(NSUInteger)maximumMessageBytes
                           maximumFragments:(NSUInteger)maximumFragments
                                    reserve:(SKWebSocketCodecReserveBlock)reserve
                                    release:(SKWebSocketCodecReleaseBlock)release {
    self = [super init];
    if (self) {
        _reserve = [reserve copy];
        _release = [release copy];
        _core = sk_ws_new(maximumMessageBytes, maximumFragments, SKReserveMessage, SKReleaseMessage,
                          (__bridge void *)self);
        if (!_core) return nil;
    }
    return self;
}

- (BOOL)isFinished { return sk_ws_finished(_core); }
- (void)dealloc { [self invalidate]; }
- (void)invalidate {
    sk_ws *core = _core;
    _core = NULL;
    sk_ws_destroy(core);
}

- (NSUInteger)consumeBytes:(const uint8_t *)bytes
                    length:(NSUInteger)length
                     event:(SKWebSocketCodecEvent **)event {
    sk_ws_event value;
    size_t consumed = sk_ws_parse(_core, bytes, length, &value);
    *event = nil;
    if (value.kind != SK_WS_NONE) {
        NSString *reason = nil;
        if (value.kind == SK_WS_CLOSE) {
            if (value.payload.length > 2)
                reason = [[NSString alloc] initWithBytes:value.payload.bytes+2 length:value.payload.length-2
                                                encoding:NSUTF8StringEncoding];
            sk_dispose(&value.payload);
        }
        *event = [[SKWebSocketCodecEvent alloc] initWithType:(SKWebSocketCodecEventType)value.kind
            messageType:value.text ? SKWebSocketMessageTypeText : SKWebSocketMessageTypeBinary
                payload:SKTakeBuffer(&value.payload) closeCode:value.code closeReason:reason];
    }
    return consumed;
}

+ (NSData *)frameWithOpcode:(uint8_t)opcode payload:(NSData *)payload {
    sk_buffer frame;
    if (!sk_ws_frame(opcode, payload.bytes, payload.length, &frame))
        [NSException raise:NSMallocException format:@"Cannot allocate WebSocket frame"];
    return SKTakeBuffer(&frame);
}

+ (BOOL)isSendableCloseCode:(NSUInteger)code {
    return code <= UINT16_MAX && SKWSCloseCodeIsValidOnWire((uint16_t)code);
}

+ (NSData *)closeFrameWithCode:(NSUInteger)code reason:(NSString *)reason {
    NSData *bytes = [reason dataUsingEncoding:NSUTF8StringEncoding];
    sk_buffer frame;
    if (!sk_ws_close_frame(code, bytes.bytes, bytes.length, &frame))
        [NSException raise:NSMallocException format:@"Cannot allocate WebSocket close frame"];
    return SKTakeBuffer(&frame);
}

+ (NSString *)acceptValueForClientKey:(NSString *)key {
    NSData *keyData = [key dataUsingEncoding:NSASCIIStringEncoding];
    if (keyData == nil) return nil;
    char accept[29];
    if (!SKWSComputeAcceptValue(keyData.bytes, keyData.length, accept)) return nil;
    return [[NSString alloc] initWithBytes:accept length:28 encoding:NSASCIIStringEncoding];
}

@end
