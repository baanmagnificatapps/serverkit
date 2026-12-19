#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const SKHTTPClientErrorDomain;

typedef NS_ENUM(NSInteger, SKHTTPClientErrorCode) {
    /// libcurl could not be loaded, or lacks a required symbol.
    SKHTTPClientErrorLibCurlUnavailable = 1,
    /// The URL, method or a header is not acceptable.
    SKHTTPClientErrorInvalidRequest = 2,
    /// The request failed before a complete response arrived (DNS, TLS,
    /// connection, timeout). The libcurl message is the description.
    SKHTTPClientErrorTransferFailed = 3,
    /// The response body exceeded `maximumResponseBytes`.
    SKHTTPClientErrorResponseTooLarge = 4
};

/// A complete HTTP response. Any status code is a response, not an error.
@interface SKHTTPClientResponse : NSObject
@property (nonatomic, assign, readonly) NSInteger statusCode;
/// Header names are lowercased. A repeated header keeps its last value.
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, copy, readonly) NSData *body;
/// `body` decoded as UTF-8, or nil when it is not valid UTF-8.
@property (nonatomic, copy, readonly, nullable) NSString *bodyString;
@end

/// A small, blocking HTTP client for outbound calls from route handlers and
/// jobs. It uses libcurl, loaded at runtime like libpq (`SERVERKIT_LIBCURL_PATH`
/// overrides the search), so applications that never call it need nothing extra.
///
/// - Only `http` and `https` URLs; redirects are not followed.
/// - TLS peers are always verified.
/// - HTTP/2 is used over TLS when the server and libcurl support it, as APNs
///   requires; otherwise HTTP/1.1.
/// - The call blocks the calling thread; keep timeouts short in handlers.
/// - Safe to use from several threads at once; each call uses its own handle.
@interface SKHTTPClient : NSObject

/// Whole-request timeout. Default 30 seconds.
@property (nonatomic, assign) NSTimeInterval timeout;
/// Connection (including TLS handshake) timeout. Default 10 seconds.
@property (nonatomic, assign) NSTimeInterval connectTimeout;
/// Largest response body accepted. Default 16 MiB.
@property (nonatomic, assign) NSUInteger maximumResponseBytes;

/// Sends one request. `body` may be nil. Returns nil and sets `error` only
/// when no complete response was received.
- (nullable SKHTTPClientResponse *)sendRequestWithMethod:(NSString *)method
                                                     URL:(NSURL *)URL
                                                 headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                                                    body:(nullable NSData *)body
                                                   error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
