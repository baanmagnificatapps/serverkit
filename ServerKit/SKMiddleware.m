#import "SKMiddleware.h"

#import <math.h>

#import "SKCookie.h"
#import "SKRequest.h"
#import "SKResponse.h"

static NSSet<NSString *> *SKDefaultProtectedMethods(void);
static BOOL SKMethodRequiresBrowserProtection(NSString *method, NSSet<NSString *> *protectedMethods);
static NSString * _Nullable SKNormalizedOriginString(NSString *origin);
static NSString * _Nullable SKOriginForRequestSchemeAndHost(NSString *scheme, NSString *host);
static NSString * _Nullable SKOriginFromReferer(NSString *referer);
static NSString *SKRandomCSRFToken(void);
static BOOL SKCSRFTokenIsValid(NSString *token);
static BOOL SKConstantTimeStringEqual(NSString *left, NSString *right);

@implementation SKOriginPolicy

- (instancetype)initWithAllowedOrigins:(NSSet<NSString *> *)allowedOrigins {
    self = [super init];
    if (self) {
        NSMutableSet<NSString *> *normalized = [NSMutableSet set];
        for (NSString *origin in allowedOrigins) {
            NSString *candidate = SKNormalizedOriginString(origin);
            if (candidate.length == 0) {
                [NSException raise:NSInvalidArgumentException
                            format:@"Allowed origins must be absolute origins such as https://app.example.com."];
            }
            [normalized addObject:candidate];
        }
        _allowedOrigins = [normalized copy];
        _allowsSameOrigin = YES;
    }
    return self;
}

+ (instancetype)policyWithAllowedOrigins:(NSSet<NSString *> *)allowedOrigins {
    return [[self alloc] initWithAllowedOrigins:allowedOrigins];
}

- (id)copyWithZone:(NSZone *)zone {
    SKOriginPolicy *copy = [[[self class] allocWithZone:zone] initWithAllowedOrigins:self.allowedOrigins];
    copy.allowsSameOrigin = self.allowsSameOrigin;
    return copy;
}

- (BOOL)allowsOriginHeaderForRequest:(SKRequest *)request {
    NSString *origin = SKNormalizedOriginString([request headerValueForName:@"Origin"]);
    return origin.length > 0 && [self allowsNormalizedOrigin:origin forRequest:request];
}

- (BOOL)allowsOriginOrRefererForRequest:(SKRequest *)request {
    NSString *originHeader = [request headerValueForName:@"Origin"];
    if (originHeader.length > 0) {
        NSString *origin = SKNormalizedOriginString(originHeader);
        return origin.length > 0 && [self allowsNormalizedOrigin:origin forRequest:request];
    }

    NSString *refererOrigin = SKOriginFromReferer([request headerValueForName:@"Referer"]);
    return refererOrigin.length > 0 && [self allowsNormalizedOrigin:refererOrigin forRequest:request];
}

- (BOOL)allowsNormalizedOrigin:(NSString *)origin forRequest:(SKRequest *)request {
    if ([self.allowedOrigins containsObject:origin]) {
        return YES;
    }
    if (!self.allowsSameOrigin) {
        return NO;
    }
    NSString *requestOrigin = SKOriginForRequestSchemeAndHost(request.scheme, request.host);
    return requestOrigin.length > 0 && [origin isEqualToString:requestOrigin];
}

@end

@implementation SKOriginPolicyMiddleware

- (instancetype)initWithOriginPolicy:(SKOriginPolicy *)originPolicy {
    if (originPolicy == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Origin policy middleware requires a policy."];
    }
    self = [super init];
    if (self) {
        _originPolicy = [originPolicy copy];
        _protectedMethods = SKDefaultProtectedMethods();
    }
    return self;
}

- (BOOL)supportsStreamingRequestBodies { return YES; }

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(void (^)(SKResponse *))completion {
    SKResponse *rejection = [self rejectionForRequest:request];
    if (rejection) completion(rejection);
    else next(request, completion);
}

- (SKResponse *)rejectionForRequest:(SKRequest *)request {
    if (!SKMethodRequiresBrowserProtection(request.method, self.protectedMethods)) {
        return nil;
    }
    if ([self.originPolicy allowsOriginOrRefererForRequest:request]) {
        return nil;
    }
    return [SKResponse text:@"Forbidden" status:403];
}

- (void)setProtectedMethods:(NSSet<NSString *> *)protectedMethods {
    NSMutableSet<NSString *> *normalized = [NSMutableSet set];
    for (NSString *method in protectedMethods) {
        if (method.length > 0) {
            [normalized addObject:method.uppercaseString];
        }
    }
    _protectedMethods = [normalized copy];
}

@end

@implementation SKCSRFMiddleware

- (instancetype)init {
    self = [super init];
    if (self) {
        _cookieName = @"__Host-serverkit_csrf";
        _headerName = @"X-CSRF-Token";
        _secure = YES;
        _sameSitePolicy = SKCookieSameSitePolicyStrict;
        _protectedMethods = SKDefaultProtectedMethods();
    }
    return self;
}

- (BOOL)supportsStreamingRequestBodies { return YES; }

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(void (^)(SKResponse *))completion {
    SKResponse *rejection = [self rejectionForRequest:request];
    if (rejection) {
        completion(rejection);
        return;
    }
    next(request, ^(SKResponse *response) {
        completion([self responseByEnsuringTokenCookie:response forRequest:request]);
    });
}

- (SKResponse *)rejectionForRequest:(SKRequest *)request {
    if (!SKMethodRequiresBrowserProtection(request.method, self.protectedMethods)) {
        return nil;
    }
    NSString *cookieToken = request.cookies[self.cookieName];
    NSString *headerToken = [request headerValueForName:self.headerName];
    if (SKCSRFTokenIsValid(cookieToken) &&
        SKCSRFTokenIsValid(headerToken) &&
        SKConstantTimeStringEqual(cookieToken, headerToken)) {
        return nil;
    }
    return [SKResponse text:@"Forbidden" status:403];
}

- (SKResponse *)responseByEnsuringTokenCookie:(SKResponse *)response
                                   forRequest:(SKRequest *)request {
    NSString *existing = request.cookies[self.cookieName];
    if (SKCSRFTokenIsValid(existing)) {
        return response;
    }

    SKCookie *cookie = [SKCookie cookieWithName:self.cookieName value:SKRandomCSRFToken()];
    cookie.HTTPOnly = NO;
    cookie.secure = self.secure;
    cookie.sameSitePolicy = self.sameSitePolicy;
    return [response responseBySettingCookie:cookie];
}

- (void)setCookieName:(NSString *)cookieName {
    if (cookieName.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"CSRF cookie name cannot be empty."];
    }
    _cookieName = [cookieName copy];
}

- (void)setHeaderName:(NSString *)headerName {
    if (headerName.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"CSRF header name cannot be empty."];
    }
    _headerName = [headerName copy];
}

- (void)setProtectedMethods:(NSSet<NSString *> *)protectedMethods {
    NSMutableSet<NSString *> *normalized = [NSMutableSet set];
    for (NSString *method in protectedMethods) {
        if (method.length > 0) {
            [normalized addObject:method.uppercaseString];
        }
    }
    _protectedMethods = [normalized copy];
}

@end

@interface SKRateLimitMiddleware ()
@property (nonatomic, assign) NSUInteger maxRequests;
@property (nonatomic, assign) NSTimeInterval timeInterval;
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSDate *windowStart;
@property (nonatomic, assign) NSUInteger requestCount;
- (nullable SKResponse *)admissionRejection;
@end

static NSSet<NSString *> *SKDefaultProtectedMethods(void) {
    static NSSet<NSString *> *methods = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        methods = [NSSet setWithArray:@[ @"POST", @"PUT", @"PATCH", @"DELETE" ]];
    });
    return methods;
}

static BOOL SKMethodRequiresBrowserProtection(NSString *method, NSSet<NSString *> *protectedMethods) {
    return [protectedMethods containsObject:method.uppercaseString ?: @""];
}

static NSString *SKLowercaseHostWithoutTrailingDot(NSString *host) {
    NSString *lowercase = host.lowercaseString;
    while ([lowercase hasSuffix:@"."]) {
        lowercase = [lowercase substringToIndex:lowercase.length - 1];
    }
    return lowercase;
}

static NSNumber *SKDefaultPortForScheme(NSString *scheme) {
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"ws"]) {
        return @80;
    }
    if ([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"wss"]) {
        return @443;
    }
    return nil;
}

static NSString *SKComparableScheme(NSString *scheme) {
    NSString *lowercase = scheme.lowercaseString;
    if ([lowercase isEqualToString:@"ws"]) {
        return @"http";
    }
    if ([lowercase isEqualToString:@"wss"]) {
        return @"https";
    }
    return lowercase;
}

static NSString *SKNormalizedOriginFromParts(NSString *scheme, NSString *host, NSNumber *port) {
    NSString *normalizedScheme = SKComparableScheme(scheme);
    if (normalizedScheme.length == 0 ||
        (![normalizedScheme isEqualToString:@"http"] && ![normalizedScheme isEqualToString:@"https"])) {
        return nil;
    }
    NSString *normalizedHost = SKLowercaseHostWithoutTrailingDot(host);
    if (normalizedHost.length == 0 ||
        [normalizedHost rangeOfString:@"/"].location != NSNotFound ||
        [normalizedHost rangeOfString:@"@"].location != NSNotFound) {
        return nil;
    }
    NSNumber *defaultPort = SKDefaultPortForScheme(normalizedScheme);
    if (port != nil && defaultPort != nil && ![port isEqualToNumber:defaultPort]) {
        return [NSString stringWithFormat:@"%@://%@:%@", normalizedScheme, normalizedHost, port];
    }
    return [NSString stringWithFormat:@"%@://%@", normalizedScheme, normalizedHost];
}

static NSString *SKNormalizedOriginString(NSString *origin) {
    if (origin.length == 0) {
        return nil;
    }
    NSString *trimmed =
        [origin stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || [trimmed rangeOfString:@","].location != NSNotFound ||
        [trimmed caseInsensitiveCompare:@"null"] == NSOrderedSame) {
        return nil;
    }
    NSURLComponents *components = [NSURLComponents componentsWithString:trimmed];
    if (components == nil || components.scheme.length == 0 || components.host.length == 0 ||
        components.user.length > 0 || components.password.length > 0 ||
        components.path.length > 0 || components.query.length > 0 || components.fragment.length > 0) {
        return nil;
    }
    return SKNormalizedOriginFromParts(components.scheme, components.host, components.port);
}

static NSString *SKOriginForRequestSchemeAndHost(NSString *scheme, NSString *host) {
    if (scheme.length == 0 || host.length == 0) {
        return nil;
    }
    NSString *hostForURL = host;
    if ([host hasPrefix:@"["] && [host containsString:@"]"]) {
        hostForURL = host;
    }
    NSURLComponents *components =
        [NSURLComponents componentsWithString:[NSString stringWithFormat:@"%@://%@", scheme, hostForURL]];
    if (components.host.length == 0) {
        return nil;
    }
    return SKNormalizedOriginFromParts(components.scheme, components.host, components.port);
}

static NSString *SKOriginFromReferer(NSString *referer) {
    if (referer.length == 0) {
        return nil;
    }
    NSString *trimmed =
        [referer stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSURLComponents *components = [NSURLComponents componentsWithString:trimmed];
    if (components == nil || components.scheme.length == 0 || components.host.length == 0 ||
        components.user.length > 0 || components.password.length > 0) {
        return nil;
    }
    return SKNormalizedOriginFromParts(components.scheme, components.host, components.port);
}

static NSString *SKBase64URLString(NSData *data) {
    NSString *encoded = [data base64EncodedStringWithOptions:0];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"=" withString:@""];
    return encoded;
}

static NSString *SKRandomCSRFToken(void) {
    uint8_t bytes[32];
    arc4random_buf(bytes, sizeof(bytes));
    return SKBase64URLString([NSData dataWithBytes:bytes length:sizeof(bytes)]);
}

static BOOL SKCSRFTokenIsValid(NSString *token) {
    if (token.length < 32 || token.length > 128 ||
        ![token canBeConvertedToEncoding:NSASCIIStringEncoding]) {
        return NO;
    }
    NSCharacterSet *allowed =
        [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"];
    return [token rangeOfCharacterFromSet:[allowed invertedSet]].location == NSNotFound;
}

static BOOL SKConstantTimeStringEqual(NSString *left, NSString *right) {
    NSData *leftData = [left dataUsingEncoding:NSUTF8StringEncoding];
    NSData *rightData = [right dataUsingEncoding:NSUTF8StringEncoding];
    if (leftData.length != rightData.length) {
        return NO;
    }
    const uint8_t *leftBytes = leftData.bytes;
    const uint8_t *rightBytes = rightData.bytes;
    uint8_t difference = 0;
    for (NSUInteger i = 0; i < leftData.length; i++) {
        difference |= leftBytes[i] ^ rightBytes[i];
    }
    return difference == 0;
}

@implementation SKRateLimitMiddleware

- (BOOL)supportsStreamingRequestBodies { return YES; }

- (instancetype)initWithMaxRequests:(NSUInteger)maxRequests
                     perTimeInterval:(NSTimeInterval)timeInterval {
    if (maxRequests == 0 || timeInterval <= 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Rate limiter requires maxRequests > 0 and timeInterval > 0."];
    }
    self = [super init];
    if (self) {
        _maxRequests = maxRequests;
        _timeInterval = timeInterval;
        _lock = [[NSLock alloc] init];
        _windowStart = [NSDate date];
    }
    return self;
}

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(void (^)(SKResponse *))completion {
    SKResponse *rejection = [self admissionRejection];
    if (rejection) completion(rejection);
    else next(request, completion);
}

- (SKResponse *)admissionRejection {
    NSTimeInterval retryAfter = 0;
    BOOL allowed = NO;

    [self.lock lock];
    NSDate *now = [NSDate date];
    NSTimeInterval elapsed = [now timeIntervalSinceDate:self.windowStart];
    if (elapsed >= self.timeInterval || elapsed < 0) {
        self.windowStart = now;
        self.requestCount = 0;
        elapsed = 0;
    }

    if (self.requestCount < self.maxRequests) {
        self.requestCount += 1;
        allowed = YES;
    } else {
        retryAfter = MAX(1, ceil(self.timeInterval - elapsed));
    }
    [self.lock unlock];

    if (!allowed) {
        NSData *body = [@"Too Many Requests" dataUsingEncoding:NSUTF8StringEncoding];
        return [SKResponse responseWithStatus:429
                                         body:body
                                  contentType:@"text/plain; charset=utf-8"
                                      headers:@{
            @"Retry-After": [NSString stringWithFormat:@"%.0f", retryAfter]
        }];
    }

    return nil;
}

@end
