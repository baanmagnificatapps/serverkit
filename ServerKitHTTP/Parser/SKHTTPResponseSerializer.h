// Private, I/O-free HTTP/1.1 response head encoder.

#import <Foundation/Foundation.h>

@class SKHTTPResponse;

NS_ASSUME_NONNULL_BEGIN

@interface SKHTTPResponseSerializer : NSObject

/// Number of body bytes that must follow the head for this response and
/// request method: zero for HEAD and for statuses that forbid a body.
+ (NSUInteger)transmittedBodyLengthForResponse:(SKHTTPResponse *)response
                                 requestMethod:(NSString *)requestMethod;

/// Encodes the status line and header fields. The transport owns framing:
/// Content-Length or chunked encoding, Connection, and Keep-Alive are generated here.
+ (NSData *)headForResponse:(SKHTTPResponse *)response
              requestMethod:(NSString *)requestMethod
                  keepAlive:(BOOL)keepAlive
           keepAliveTimeout:(NSUInteger)keepAliveTimeout
   remainingKeepAliveRequests:(NSUInteger)remainingKeepAliveRequests
               extraHeaders:(nullable NSDictionary<NSString *, NSString *> *)extraHeaders;

/// 101 Switching Protocols for an accepted WebSocket handshake.
+ (NSData *)webSocketAcceptHeadWithAcceptValue:(NSString *)acceptValue
                                   subprotocol:(nullable NSString *)subprotocol;

+ (NSString *)reasonPhraseForStatus:(NSInteger)status;

@end

NS_ASSUME_NONNULL_END
