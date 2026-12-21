#import "SKWebSocket.h"

@interface SKWebSocketMessage ()
- (instancetype)initWithType:(SKWebSocketMessageType)type data:(NSData *)data;
@end

@implementation SKWebSocketMessage

- (instancetype)initWithType:(SKWebSocketMessageType)type data:(NSData *)data {
    self = [super init];
    if (self) {
        _type = type;
        _data = [data copy] ?: [NSData data];
        if (type == SKWebSocketMessageTypeText) {
            _text = [[NSString alloc] initWithData:_data encoding:NSUTF8StringEncoding];
        }
    }
    return self;
}

@end

typedef void (^SKWebSocketEnqueueBlock)(SKWebSocketMessageType type,
                                         NSData *data,
                                         SKWebSocketSendCompletion completion);
typedef void (^SKWebSocketCloseBlock)(NSUInteger code, NSString * _Nullable reason);

@interface SKWebSocket ()
@property (nonatomic, copy, readwrite) NSUUID *identifier;
@property (nonatomic, copy, readwrite, nullable) NSString *subprotocol;
@property (atomic, assign, readwrite, getter=isOpen) BOOL open;
@property (nonatomic, copy) SKWebSocketEnqueueBlock enqueueBlock;
@property (nonatomic, copy) SKWebSocketCloseBlock closeBlock;
- (instancetype)initWithSubprotocol:(nullable NSString *)subprotocol
                            enqueue:(SKWebSocketEnqueueBlock)enqueue
                              close:(SKWebSocketCloseBlock)close;
@end

@implementation SKWebSocket

- (instancetype)initWithSubprotocol:(NSString *)subprotocol
                            enqueue:(SKWebSocketEnqueueBlock)enqueue
                              close:(SKWebSocketCloseBlock)close {
    self = [super init];
    if (self) {
        _identifier = [NSUUID UUID];
        _subprotocol = [subprotocol copy];
        _open = YES;
        _enqueueBlock = [enqueue copy];
        _closeBlock = [close copy];
    }
    return self;
}

// Avoid an implicit generic retain of stack blocks on libobjc2. Always
// take a strong, typed copy before touching socket state or queueing work.
- (void)sendText:(NSString *)text completion:(SKWebSocketSendCompletion __unsafe_unretained)callback {
    SKWebSocketSendCompletion completion = callback;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (data == nil) {
        if (completion) completion(SKWebSocketSendResultInvalidMessage);
        return;
    }
    [self enqueueType:SKWebSocketMessageTypeText data:data completion:completion];
}

- (void)sendData:(NSData *)data completion:(SKWebSocketSendCompletion __unsafe_unretained)callback {
    SKWebSocketSendCompletion completion = callback;
    [self enqueueType:SKWebSocketMessageTypeBinary data:[data copy] completion:completion];
}

- (void)enqueueType:(SKWebSocketMessageType)type
               data:(NSData *)data
         completion:(SKWebSocketSendCompletion __unsafe_unretained)callback {
    SKWebSocketSendCompletion completion = callback;
    if (!self.isOpen || self.enqueueBlock == nil) {
        if (completion) completion(SKWebSocketSendResultClosed);
        return;
    }
    self.enqueueBlock(type, data ?: [NSData data], completion ?: ^(SKWebSocketSendResult result) {});
}

- (void)closeWithCode:(NSUInteger)code reason:(NSString *)reason {
    SKWebSocketCloseBlock close = nil;
    @synchronized (self) {
        if (!self.isOpen) return;
        self.open = NO;
        close = self.closeBlock;
    }
    if (close) close(code, reason);
}

@end
