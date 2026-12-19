#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Controls when a browser includes a cookie on cross-site requests.
typedef NS_ENUM(NSInteger, SKCookieSameSitePolicy) {
    /// Send only in same-site contexts. This is the secure default.
    SKCookieSameSitePolicyStrict = 0,
    /// Also send on top-level cross-site navigations using safe HTTP methods.
    SKCookieSameSitePolicyLax,
    /// Allow cross-site use. Secure must remain enabled.
    SKCookieSameSitePolicyNone,
};

/// One response cookie. New cookies default to Secure, HttpOnly,
/// SameSite=Strict, Path=/, and no Domain attribute.
@interface SKCookie : NSObject <NSCopying>

@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSString *value;

/// Defaults to YES.
@property (nonatomic, assign, getter=isSecure) BOOL secure;

/// Defaults to YES.
@property (nonatomic, assign, getter=isHTTPOnly) BOOL HTTPOnly;

/// Defaults to SKCookieSameSitePolicyStrict.
@property (nonatomic, assign) SKCookieSameSitePolicy sameSitePolicy;

/// Defaults to @"/". Set to an empty string to omit Path.
@property (nonatomic, copy) NSString *path;

/// Defaults to nil, making the cookie host-only. Broad Domain values should be
/// avoided for authentication cookies.
@property (nonatomic, copy, nullable) NSString *domain;

/// Optional persistent-cookie expiration. The default nil creates a browser
/// session cookie.
@property (nonatomic, strong, nullable) NSDate *expires;

/// Optional lifetime in seconds. Must be zero or greater.
@property (nonatomic, strong, nullable) NSNumber *maximumAge;

- (instancetype)initWithName:(NSString *)name
                        value:(NSString *)value NS_DESIGNATED_INITIALIZER;

+ (instancetype)cookieWithName:(NSString *)name value:(NSString *)value;

/// Creates a secure deletion cookie for Path=/ with Max-Age=0 and an expired
/// Expires value. Adjust path/domain before returning it when needed.
+ (instancetype)deletionCookieWithName:(NSString *)name;

/// RFC 6265 Set-Cookie field value. Raises NSInvalidArgumentException when a
/// name, value, or attribute is unsafe or internally inconsistent.
- (NSString *)serializedHeaderValue;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
