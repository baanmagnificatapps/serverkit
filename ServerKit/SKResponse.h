#import <Foundation/Foundation.h>
#import <ServerKitHTTP/SKHTTPResponse.h>

@class SKCookie;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SKHTTPStatusCode) {
    SKHTTPStatusOK = 200,
    SKHTTPStatusFound = 302,
    SKHTTPStatusBadRequest = 400,
    SKHTTPStatusUnauthorized = 401,
    SKHTTPStatusForbidden = 403,
    SKHTTPStatusNotFound = 404,
    SKHTTPStatusPayloadTooLarge = 413,
    SKHTTPStatusMisdirectedRequest = 421,
    SKHTTPStatusTooManyRequests = 429,
    SKHTTPStatusInternalServerError = 500,
    SKHTTPStatusServiceUnavailable = 503
};

FOUNDATION_EXPORT NSString * const SKHTTPHeaderCacheControl;
FOUNDATION_EXPORT NSString * const SKHTTPHeaderLocation;

FOUNDATION_EXPORT NSString * const SKHTTPCacheControlNoStore;

FOUNDATION_EXPORT NSString * const SKHTTPContentTypeHTMLUTF8;
FOUNDATION_EXPORT NSString * const SKHTTPContentTypeJSONUTF8;
FOUNDATION_EXPORT NSString * const SKHTTPContentTypeTextPlainUTF8;

/// An HTTP response produced by a route handler.
@interface SKResponse : NSObject

@property (nonatomic, assign, readonly) NSInteger statusCode;
@property (nonatomic, copy, readonly) NSString *contentType;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *headers;
/// Serialized Set-Cookie field values. Kept separate because Set-Cookie cannot
/// be safely combined and may occur more than once.
@property (nonatomic, copy, readonly) NSArray<NSString *> *setCookieHeaderValues;
@property (nonatomic, copy, readonly) NSData *body;

/// Streaming responses have an empty body. Call send once per request for a
/// chunk, synchronously or later. Return promptly and stop work on close.
@property (nonatomic, strong, readonly, nullable) SKHTTPResponseStream *stream;
+ (instancetype)streamWithStatus:(NSInteger)status
                     contentType:(NSString *)contentType
                         headers:(NSDictionary<NSString *, NSString *> *)headers
                       nextChunk:(SKHTTPChunkProducer)nextChunk
                         onClose:(nullable void (^)(BOOL finished))onClose;

/// Server-sent events use UTF-8 and disable caching and nginx buffering.
+ (instancetype)eventStreamWithNextChunk:(SKHTTPChunkProducer)nextChunk
                                 onClose:(nullable void (^)(BOOL finished))onClose;
+ (NSData *)eventWithData:(NSString *)data name:(nullable NSString *)name identifier:(nullable NSString *)identifier;

/// Common HTTP responses. created: and unprocessableEntity: serialize JSON.
/// Pass a trusted location to redirectTo:.
+ (instancetype)created:(id)object;
+ (instancetype)noContent;
+ (instancetype)redirectTo:(NSString *)location;
+ (instancetype)badRequest:(NSString *)message;
+ (instancetype)unauthorized;
+ (instancetype)forbidden;
+ (instancetype)notFound;
+ (instancetype)conflict:(NSString *)message;
+ (instancetype)unprocessableEntity:(id)errors;
+ (instancetype)internalServerError;

/// A 200 plain-text response.
+ (instancetype)text:(NSString *)text;

/// A plain-text response with an explicit status code.
+ (instancetype)text:(NSString *)text status:(NSInteger)status;

/// A 200 HTML response.
+ (instancetype)html:(NSString *)html;

/// An HTML response with an explicit status code.
+ (instancetype)html:(NSString *)html status:(NSInteger)status;

/// An HTML response with an explicit status code and additional headers.
+ (instancetype)html:(NSString *)html
              status:(NSInteger)status
             headers:(NSDictionary<NSString *, NSString *> *)headers;

/// A 200 JSON response serialized from `object`.
+ (instancetype)json:(id)object;

/// A JSON response with an explicit status code.
+ (instancetype)json:(id)object status:(NSInteger)status;

/// Builds a response from raw body bytes. `contentType` is a full media type
/// such as @"text/plain; charset=utf-8". It may be empty only for statuses
/// that carry no body (1xx, 204, 304); then no Content-Type is sent.
+ (instancetype)responseWithStatus:(NSInteger)status
                              body:(NSData *)body
                       contentType:(NSString *)contentType;

/// Builds a response with additional headers. Reserved framing headers such as
/// Content-Length and Connection are managed by ServerKit.
+ (instancetype)responseWithStatus:(NSInteger)status
                              body:(NSData *)body
                       contentType:(NSString *)contentType
                           headers:(NSDictionary<NSString *, NSString *> *)headers;

/// Returns a response copy with an additional Set-Cookie field. SKCookie uses
/// Secure, HttpOnly, SameSite=Strict, Path=/, and host-only scope by default.
- (instancetype)responseBySettingCookie:(SKCookie *)cookie;

/// Returns a response copy that expires a secure Path=/ cookie.
- (instancetype)responseByDeletingCookieNamed:(NSString *)name;

@end

NS_ASSUME_NONNULL_END
