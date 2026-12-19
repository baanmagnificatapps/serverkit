#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, SKWebSocketMessageType) {
    SKWebSocketMessageTypeText = 1,
    SKWebSocketMessageTypeBinary = 2
};

typedef NS_ENUM(NSInteger, SKWebSocketSendResult) {
    SKWebSocketSendResultAccepted = 0,
    SKWebSocketSendResultClosed = 1,
    SKWebSocketSendResultBackpressure = 2,
    SKWebSocketSendResultInvalidMessage = 3
};

typedef void (^SKWebSocketSendCompletion)(SKWebSocketSendResult result);

@interface SKWebSocketMessage : NSObject

@property (nonatomic, assign, readonly) SKWebSocketMessageType type;
@property (nonatomic, copy, readonly) NSData *data;
@property (nonatomic, copy, readonly, nullable) NSString *text;

- (instancetype)init NS_UNAVAILABLE;

@end

/// A thread-safe handle for one upgraded connection. Sends are bounded by the
/// server configuration and are completed when accepted or rejected locally.
@interface SKWebSocket : NSObject

@property (nonatomic, copy, readonly) NSUUID *identifier;
@property (nonatomic, copy, readonly, nullable) NSString *subprotocol;
@property (atomic, assign, readonly, getter=isOpen) BOOL open;

- (void)sendText:(NSString *)text completion:(nullable SKWebSocketSendCompletion)completion;
- (void)sendData:(NSData *)data completion:(nullable SKWebSocketSendCompletion)completion;
- (void)closeWithCode:(NSUInteger)code reason:(nullable NSString *)reason;

- (instancetype)init NS_UNAVAILABLE;

@end


NS_ASSUME_NONNULL_END
