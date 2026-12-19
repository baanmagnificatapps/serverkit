// Private, I/O-free RFC 6455 server codec used by the ServerKitHTTP transport.
// It turns client bytes into whole messages and control events, and encodes
// server frames. It never touches a socket or a queue.

#import <Foundation/Foundation.h>

#import "SKWebSocket.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, SKWebSocketCodecEventType) {
    /// A complete text or binary message. Text has already been validated as UTF-8.
    SKWebSocketCodecEventMessage = 1,
    /// A ping; payload is the application data the pong must echo.
    SKWebSocketCodecEventPing = 2,
    SKWebSocketCodecEventPong = 3,
    /// The peer started or answered the closing handshake. closeCode is 1005
    /// when the peer sent no status.
    SKWebSocketCodecEventClose = 4,
    /// The peer violated the protocol or a limit. closeCode is the status the
    /// server must send before closing the connection.
    SKWebSocketCodecEventFailure = 5
};

@interface SKWebSocketCodecEvent : NSObject
@property (nonatomic, assign, readonly) SKWebSocketCodecEventType type;
@property (nonatomic, assign, readonly) SKWebSocketMessageType messageType;
@property (nonatomic, copy, readonly) NSData *payload;
@property (nonatomic, assign, readonly) NSUInteger closeCode;
@property (nonatomic, copy, readonly, nullable) NSString *closeReason;
- (instancetype)init NS_UNAVAILABLE;
@end

typedef BOOL (^SKWebSocketCodecReserveBlock)(NSUInteger bytes);
typedef void (^SKWebSocketCodecReleaseBlock)(NSUInteger bytes);

@interface SKWebSocketCodec : NSObject

/// Message bytes are reserved through `reserve` when a frame header declares
/// them, before payload is copied, and released when the message is handed
/// out or the codec is invalidated.
- (instancetype)initWithMaximumMessageBytes:(NSUInteger)maximumMessageBytes
                           maximumFragments:(NSUInteger)maximumFragments
                                    reserve:(SKWebSocketCodecReserveBlock)reserve
                                    release:(SKWebSocketCodecReleaseBlock)release NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Consumes bytes until one event is produced or the input is exhausted, and
/// returns the number of bytes consumed. After a Close or Failure event the
/// codec is finished and consumes nothing further.
- (NSUInteger)consumeBytes:(const uint8_t *)bytes
                    length:(NSUInteger)length
                     event:(SKWebSocketCodecEvent * _Nullable * _Nonnull)event;

@property (nonatomic, assign, readonly, getter=isFinished) BOOL finished;

/// Releases any reservation held for a partially received message.
- (void)invalidate;

/// Encodes one unfragmented, unmasked server frame.
+ (NSData *)frameWithOpcode:(uint8_t)opcode payload:(NSData *)payload;
/// Encodes a close frame. Codes that may not be sent become 1000; the reason is
/// truncated to 123 bytes on a UTF-8 boundary.
+ (NSData *)closeFrameWithCode:(NSUInteger)code reason:(nullable NSString *)reason;
/// Close codes an endpoint may send.
+ (BOOL)isSendableCloseCode:(NSUInteger)code;
/// Base64 SHA-1 accept value, or nil when the client key is not a canonical
/// encoding of 16 bytes.
+ (nullable NSString *)acceptValueForClientKey:(NSString *)key;

@end

NS_ASSUME_NONNULL_END
