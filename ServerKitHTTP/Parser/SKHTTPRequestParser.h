// Private, I/O-free strict HTTP/1 request parser built on llhttp.
//
// The parser applies ServerKit's request policy while bytes are parsed, so
// limits are enforced before any allocation proportional to attacker input and
// before the application delegate sees a request. It owns no socket, queue, or
// timer; the transport feeds it bytes and reacts to its state.

#import <Foundation/Foundation.h>
#include "ServerKitCore/http.h"

@class SKHTTPRequest;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, SKHTTPRequestParserState) {
    /// Reading the request line and header fields.
    SKHTTPRequestParserStateHead = 0,
    /// A valid head was parsed and parsing is paused. Call -resumeBody.
    SKHTTPRequestParserStateHeadersComplete = 1,
    /// Reading a Content-Length body.
    SKHTTPRequestParserStateBody = 2,
    /// The message is complete. Unconsumed input belongs to a later message.
    SKHTTPRequestParserStateComplete = 3,
    /// A valid WebSocket opening handshake. Unconsumed input is WebSocket data.
    SKHTTPRequestParserStateUpgrade = 4,
    /// The request was rejected; see failureStatus and failureReason.
    SKHTTPRequestParserStateFailed = 5
};

typedef sk_http_limits SKHTTPRequestParserLimits;

/// Receives body bytes. The pointer is valid only during the call. Return 0 to
/// continue or an HTTP status code to reject the request.
typedef NSInteger (^SKHTTPRequestParserBodyHandler)(const uint8_t *bytes, NSUInteger length);

@interface SKHTTPRequestParser : NSObject

- (instancetype)initWithLimits:(SKHTTPRequestParserLimits)limits
                allowedMethods:(NSSet<NSString *> *)allowedMethods
                 remoteAddress:(NSString *)remoteAddress NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, assign, readonly) SKHTTPRequestParserState state;
@property (nonatomic, assign, readonly) NSInteger failureStatus;
@property (nonatomic, copy, readonly, nullable) NSString *failureReason;
/// Bytes of request line and header fields consumed so far.
@property (nonatomic, assign, readonly) NSUInteger headBytes;
/// True once any byte of this message has been consumed.
@property (nonatomic, assign, readonly) BOOL receivedAnyBytes;

/// Headers-only request, available from HeadersComplete onward.
@property (nonatomic, strong, readonly, nullable) SKHTTPRequest *requestHead;
@property (nonatomic, assign, readonly) BOOL hasContentLength;
@property (nonatomic, assign, readonly) unsigned long long declaredBodyLength;

/// WebSocket handshake details, valid in the Upgrade state.
@property (nonatomic, copy, readonly, nullable) NSString *webSocketKey;
@property (nonatomic, copy, readonly) NSArray<NSString *> *offeredSubprotocols;

@property (nonatomic, copy, nullable) SKHTTPRequestParserBodyHandler bodyHandler;

/// Create a separate buffered snapshot without ever mutating an admission request.
- (SKHTTPRequest *)bufferedRequestWithBody:(NSData *)body;
/// Reuse only after successful completion, on the connection queue.
- (BOOL)resetForNextRequest;

/// Parses bytes in the Head or Body state and returns how many were consumed.
/// Parsing stops at HeadersComplete, Complete, Upgrade, and Failed.
- (NSUInteger)consumeBytes:(const uint8_t *)bytes length:(NSUInteger)length;
/// Continues after HeadersComplete. A request without a body completes at once.
- (void)resumeBody;
/// The peer closed its write side. An unfinished message fails with 400.
- (void)finishInput;
/// Rejects the request from outside the parser, such as a transport budget.
- (void)failWithStatus:(NSInteger)status reason:(NSString *)reason;

@end

NS_ASSUME_NONNULL_END
