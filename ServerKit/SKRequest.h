#import <Foundation/Foundation.h>

@protocol SKContent;
@class SKSession;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, SKRequestBodyMode) {
    SKRequestBodyModeBuffered = 0,
    SKRequestBodyModeStreaming = 1
};

/// An immutable HTTP request handed to a route handler.
@interface SKRequest : NSObject

/// The HTTP method, e.g. @"GET".
@property (nonatomic, copy, readonly) NSString *method;

/// The request path without any query string, e.g. @"/hello/world".
@property (nonatomic, copy, readonly) NSString *path;

/// Convenient views of path parameters, query parameters and a JSON object body.
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *params;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *query;
@property (nonatomic, readonly, nullable) NSDictionary<NSString *, id> *json;

/// Path parameters extracted from a pattern such as @"/hello/:name".
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *pathParameters;

/// Query parameters parsed from the URL query string.
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *queryParameters;

/// HTTP headers use canonical spelling for known fields and preserve other
/// names. The transport rejects duplicates before constructing this object.
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *headers;

/// Request cookies parsed from the Cookie header. Names are case-sensitive and
/// values are returned without percent decoding. Ambiguous duplicate names and
/// malformed pairs are omitted.
@property (nonatomic, copy, readonly) NSDictionary<NSString *, NSString *> *cookies;

/// The request-scoped encrypted session when SKCookieSessionMiddleware is in
/// this route's middleware pipeline; otherwise nil.
@property (nonatomic, strong, readonly, nullable) SKSession *session;

/// Authorized request host after trusted-proxy handling, if present.
@property (nonatomic, copy, readonly) NSString *host;

/// Immediate peer address accepted by the HTTP server.
@property (nonatomic, copy, readonly) NSString *remoteAddress;

/// Client address after trusted-proxy handling. Equals `remoteAddress` unless
/// the immediate peer is trusted and forwarded headers are valid.
@property (nonatomic, copy, readonly) NSString *clientAddress;

/// Request scheme after trusted-proxy handling. Defaults to `http`.
@property (nonatomic, copy, readonly) NSString *scheme;

/// Raw request body bytes. Access raises NSInternalInconsistencyException for
/// streaming requests; consume those bytes through SKUploadReceiver instead.
@property (nonatomic, copy, readonly) NSData *body;
@property (nonatomic, assign, readonly) SKRequestBodyMode bodyMode;
@property (nonatomic, assign, readonly) unsigned long long declaredBodyLength;
@property (atomic, assign, readonly, getter=isCancelled) BOOL cancelled;

/// Parsed JSON request body when the request content type is JSON and parsing
/// succeeds; otherwise nil.
@property (nonatomic, strong, readonly, nullable) id jsonBody;

/// JSON parsing error when the request content type is JSON but parsing fails.
@property (nonatomic, strong, readonly, nullable) NSError *jsonBodyError;

/// Deadline for cooperative request work. Long-running handlers and blocking
/// clients should stop before this date.
@property (nonatomic, strong, readonly) NSDate *deadline;

/// YES when the current time is later than `deadline`.
@property (nonatomic, assign, readonly, getter=isExpired) BOOL expired;

/// Returns a header value using a case-insensitive field-name comparison, or
/// an empty string when the header is absent.
- (NSString *)headerValueForName:(NSString *)name;

/// Returns the token from a strict `Authorization: Bearer <token>` header.
/// Empty tokens and tokens containing whitespace are rejected.
- (nullable NSString *)bearerToken;

/// Returns the parsed JSON body when its top-level value is an object and no
/// parsing error occurred.
- (nullable NSDictionary<NSString *, id> *)JSONBodyObject;

/// Returns an object-body value only when it has the expected Objective-C class.
- (nullable id)JSONBodyValueForKey:(NSString *)key expectedClass:(Class)expectedClass;

/// Decodes the parsed JSON object into an explicitly declared SKContent class.
- (nullable id)decodeJSONBodyAsClass:(Class<SKContent>)contentClass
                               error:(NSError * _Nullable * _Nullable)error;

- (instancetype)initWithMethod:(NSString *)method
                          path:(NSString *)path
                pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters;

- (instancetype)initWithMethod:(NSString *)method
                          path:(NSString *)path
                pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters
               queryParameters:(NSDictionary<NSString *, NSString *> *)queryParameters
                       headers:(NSDictionary<NSString *, NSString *> *)headers
                          body:(NSData *)body;

- (instancetype)initWithMethod:(NSString *)method
                          path:(NSString *)path
                pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters
               queryParameters:(NSDictionary<NSString *, NSString *> *)queryParameters
                       headers:(NSDictionary<NSString *, NSString *> *)headers
                          body:(NSData *)body
                      deadline:(NSDate *)deadline;

- (instancetype)initWithMethod:(NSString *)method
                          path:(NSString *)path
                pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters
               queryParameters:(NSDictionary<NSString *, NSString *> *)queryParameters
                       headers:(NSDictionary<NSString *, NSString *> *)headers
                           host:(NSString *)host
                  remoteAddress:(NSString *)remoteAddress
                  clientAddress:(NSString *)clientAddress
                         scheme:(NSString *)scheme
                           body:(NSData *)body
                       deadline:(NSDate *)deadline NS_DESIGNATED_INITIALIZER;

- (instancetype)initStreamingWithMethod:(NSString *)method
                                    path:(NSString *)path
                          pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters
                         queryParameters:(NSDictionary<NSString *, NSString *> *)queryParameters
                                 headers:(NSDictionary<NSString *, NSString *> *)headers
                                    host:(NSString *)host
                           remoteAddress:(NSString *)remoteAddress
                           clientAddress:(NSString *)clientAddress
                                  scheme:(NSString *)scheme
                      declaredBodyLength:(unsigned long long)declaredBodyLength
                                deadline:(NSDate *)deadline NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
