#import <Foundation/Foundation.h>

#import <ServerKit/SKCookie.h>
#import <ServerKit/SKMiddleware.h>

NS_ASSUME_NONNULL_BEGIN

/// A request-scoped, JSON-compatible cookie session. Configure
/// SKCookieSessionMiddleware before accessing this object from a route.
@interface SKSession : NSObject

@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *allValues;
@property (nonatomic, assign, readonly) NSUInteger count;
@property (nonatomic, assign, readonly, getter=isInvalidated) BOOL invalidated;

- (nullable id)objectForKey:(NSString *)key;
- (nullable id)objectForKeyedSubscript:(NSString *)key;

/// Values must be JSON-compatible. Assigning nil removes the key.
- (void)setObject:(nullable id)object forKey:(NSString *)key;
- (void)setObject:(nullable id)object forKeyedSubscript:(NSString *)key;
- (void)removeObjectForKey:(NSString *)key;
- (void)removeAllObjects;

/// Clears the values and expires the browser cookie after the route returns.
- (void)invalidate;

- (instancetype)init NS_UNAVAILABLE;

@end

/// Database-free encrypted cookie sessions. Each middleware instance is safe to
/// share across requests; every request receives its own SKSession object.
@interface SKCookieSessionMiddleware : NSObject <SKAsyncMiddleware>

/// Cookie name. Defaults to __Host-serverkit_session.
@property (nonatomic, copy) NSString *cookieName;

/// Authenticated lifetime in seconds. Defaults to one hour.
@property (nonatomic, assign) NSTimeInterval lifetime;

/// Maximum serialized JSON payload. Defaults to 2048 bytes and cannot exceed
/// 2800 bytes, keeping the complete cookie below common browser limits.
@property (nonatomic, assign) NSUInteger maximumPayloadSize;

/// Cookie controls. Defaults are Secure=YES, HttpOnly=YES, SameSite=Strict.
@property (nonatomic, assign, getter=isSecure) BOOL secure;
@property (nonatomic, assign, getter=isHTTPOnly) BOOL HTTPOnly;
@property (nonatomic, assign) SKCookieSameSitePolicy sameSitePolicy;

/// Requires at least 32 bytes of unpredictable secret material.
- (instancetype)initWithSecret:(NSData *)secret NS_DESIGNATED_INITIALIZER;

/// Convenience initializer for a standard base64-encoded secret, such as the
/// output of `openssl rand -base64 32`.
- (instancetype)initWithBase64EncodedSecret:(NSString *)secret;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
