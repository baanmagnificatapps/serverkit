#import <Foundation/Foundation.h>
#import <ServerKit/SKCookie.h>

@class SKRequest;
@class SKResponse;

NS_ASSUME_NONNULL_BEGIN

/// Continues the asynchronous middleware pipeline with a request. The supplied
/// completion must be passed through or invoked exactly once.
typedef void (^SKAsyncNext)(SKRequest *request, void (^completion)(SKResponse *response));

/// Common middleware contract. Every middleware is asynchronous-capable, even
/// when its implementation completes inline.
@protocol SKMiddleware <NSObject>

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(void (^)(SKResponse *response))completion;

@optional
/// Return NO when this middleware requires buffered body bytes. Such
/// middleware is rejected for streaming routes instead of being bypassed.
- (BOOL)supportsStreamingRequestBodies;

@end

/// Explicit async spelling retained for middleware declarations. It has the
/// same execution contract as SKMiddleware.
@protocol SKAsyncMiddleware <SKMiddleware>
@end

/// Exact-origin policy for browser-supplied Origin and Referer headers. Allowed
/// origins must include scheme and host, for example `https://app.example.com`.
@interface SKOriginPolicy : NSObject <NSCopying>

/// Exact allowed origins, normalized as lower-case scheme/host plus an explicit
/// port when it is not the default for the scheme.
@property (nonatomic, copy, readonly) NSSet<NSString *> *allowedOrigins;

/// When YES, requests whose Origin matches SKRequest.scheme and SKRequest.host
/// are allowed. Defaults to YES.
@property (nonatomic, assign) BOOL allowsSameOrigin;

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithAllowedOrigins:(NSSet<NSString *> *)allowedOrigins NS_DESIGNATED_INITIALIZER;

+ (instancetype)policyWithAllowedOrigins:(NSSet<NSString *> *)allowedOrigins;

/// Returns YES when the Origin header is present and allowed.
- (BOOL)allowsOriginHeaderForRequest:(SKRequest *)request;

/// Returns YES when either Origin is allowed, or Origin is absent and Referer is
/// present with an allowed origin.
- (BOOL)allowsOriginOrRefererForRequest:(SKRequest *)request;

@end

/// Enforces Origin / Referer checks for browser-initiated state-changing HTTP
/// requests. Safe methods (GET, HEAD, OPTIONS) are allowed by default.
@interface SKOriginPolicyMiddleware : NSObject <SKAsyncMiddleware>

@property (nonatomic, strong, readonly) SKOriginPolicy *originPolicy;
@property (nonatomic, copy) NSSet<NSString *> *protectedMethods;

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithOriginPolicy:(SKOriginPolicy *)originPolicy NS_DESIGNATED_INITIALIZER;

@end

/// Stateless double-submit CSRF token middleware. Safe requests receive a random
/// non-HttpOnly token cookie when one is absent; protected methods must echo that
/// value in `headerName`.
@interface SKCSRFMiddleware : NSObject <SKAsyncMiddleware>

@property (nonatomic, copy) NSString *cookieName;
@property (nonatomic, copy) NSString *headerName;
@property (nonatomic, assign, getter=isSecure) BOOL secure;
@property (nonatomic, assign) SKCookieSameSitePolicy sameSitePolicy;
@property (nonatomic, copy) NSSet<NSString *> *protectedMethods;

- (instancetype)init;

@end

/// Process-wide fixed-window rate limiting middleware. This is useful for a
/// single embedded process; production deployments should still rate limit at
/// the reverse proxy.
@interface SKRateLimitMiddleware : NSObject <SKAsyncMiddleware>

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithMaxRequests:(NSUInteger)maxRequests
                     perTimeInterval:(NSTimeInterval)timeInterval NS_DESIGNATED_INITIALIZER;

@end


NS_ASSUME_NONNULL_END
