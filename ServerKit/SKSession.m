#import "SKSession.h"
#import "../Platform/SKJSON.h"

#import "Platform/SKBridge.h"
#include "ServerKitCore/session.h"
#include <math.h>
#include <stdlib.h>

#import "SKRequest+SessionPrivate.h"
#import "SKRequest.h"
#import "SKResponse.h"

static const NSUInteger SKSessionMinimumSecretSize = 32;
static const NSUInteger SKSessionDefaultMaximumPayloadSize = 2048;
static const NSUInteger SKSessionMaximumPayloadSize = 2800;
static const NSUInteger SKSessionMaximumCookieValueSize = 4096;
static const NSTimeInterval SKSessionMaximumLifetime = 365.0 * 24.0 * 60.0 * 60.0;
static NSData *SKSessionDerivedKey(NSData *secret, NSString *purpose);
static NSString *SKSessionBase64URLString(NSData *data);
static NSData * _Nullable SKSessionDataFromBase64URLString(NSString *string);
static id _Nullable SKSessionJSONCopy(id value);
static NSString * _Nullable SKSessionEncode(NSDictionary<NSString *, id> *values,
                                             NSString *cookieName,
                                             NSData *encryptionKey,
                                             NSData *authenticationKey,
                                             NSTimeInterval lifetime,
                                             NSUInteger maximumPayloadSize);
static NSDictionary<NSString *, id> * _Nullable SKSessionDecode(NSString *encoded,
                                                                 NSString *cookieName,
                                                                 NSData *encryptionKey,
                                                                 NSData *authenticationKey,
                                                                 NSUInteger maximumPayloadSize);

@interface SKSession ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *mutableValues;
@property (nonatomic, assign, readwrite, getter=isInvalidated) BOOL invalidated;
@property (nonatomic, assign) BOOL dirty;
- (instancetype)initWithValues:(NSDictionary<NSString *, id> *)values;
@end

@interface SKCookieSessionMiddleware ()
@property (nonatomic, copy) NSData *encryptionKey;
@property (nonatomic, copy) NSData *authenticationKey;
@end

@implementation SKSession

- (instancetype)initWithValues:(NSDictionary<NSString *, id> *)values {
    self = [super init];
    if (self) {
        _mutableValues = [values mutableCopy] ?: [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSDictionary<NSString *,id> *)allValues {
    return [self.mutableValues copy];
}

- (NSUInteger)count {
    return self.mutableValues.count;
}

- (id)objectForKey:(NSString *)key {
    return key.length > 0 ? self.mutableValues[key] : nil;
}

- (id)objectForKeyedSubscript:(NSString *)key {
    return [self objectForKey:key];
}

- (void)setObject:(id)object forKey:(NSString *)key {
    if (key.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"Session keys cannot be empty."];
    }
    if (object == nil) {
        [self removeObjectForKey:key];
        return;
    }
    id safeCopy = SKSessionJSONCopy(object);
    if (safeCopy == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Session values must be JSON-compatible."];
    }
    self.mutableValues[key] = safeCopy;
    self.invalidated = NO;
    self.dirty = YES;
}

- (void)setObject:(id)object forKeyedSubscript:(NSString *)key {
    [self setObject:object forKey:key];
}

- (void)removeObjectForKey:(NSString *)key {
    if (key.length == 0) {
        return;
    }
    [self.mutableValues removeObjectForKey:key];
    self.dirty = YES;
}

- (void)removeAllObjects {
    [self.mutableValues removeAllObjects];
    self.dirty = YES;
}

- (void)invalidate {
    [self.mutableValues removeAllObjects];
    self.invalidated = YES;
    self.dirty = YES;
}

@end

@implementation SKCookieSessionMiddleware

- (BOOL)supportsStreamingRequestBodies { return YES; }

- (instancetype)initWithSecret:(NSData *)secret {
    if (secret.length < SKSessionMinimumSecretSize) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Cookie session secrets require at least 32 unpredictable bytes."];
    }
    self = [super init];
    if (self) {
        _encryptionKey = SKSessionDerivedKey(secret, @"ServerKit cookie session encryption v1");
        _authenticationKey = SKSessionDerivedKey(secret, @"ServerKit cookie session authentication v1");
        _cookieName = @"__Host-serverkit_session";
        _lifetime = 60.0 * 60.0;
        _maximumPayloadSize = SKSessionDefaultMaximumPayloadSize;
        _secure = YES;
        _HTTPOnly = YES;
        _sameSitePolicy = SKCookieSameSitePolicyStrict;
    }
    return self;
}

- (instancetype)initWithBase64EncodedSecret:(NSString *)secret {
    NSData *data = [[NSData alloc] initWithBase64EncodedString:secret ?: @"" options:0];
    if (data == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Cookie session secret must be valid standard base64."];
    }
    return [self initWithSecret:data];
}

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(void (^)(SKResponse *))completion {
    [self validateConfiguration];
    NSString *encoded = request.cookies[self.cookieName];
    BOOL hadCookie = encoded != nil;
    NSDictionary<NSString *, id> *values = encoded == nil ? @{} :
        SKSessionDecode(encoded, self.cookieName, self.encryptionKey,
                        self.authenticationKey, self.maximumPayloadSize);
    BOOL invalidCookie = hadCookie && values == nil;
    SKSession *session = [[SKSession alloc] initWithValues:values ?: @{}];
    [request sk_attachSession:session];
    void (^finish)(SKResponse *) = ^(SKResponse *response) {
        completion([self response:response forSession:session invalidCookie:invalidCookie]);
    };
    next(request, finish);
}

- (SKResponse *)response:(SKResponse *)response
               forSession:(SKSession *)session
            invalidCookie:(BOOL)invalidCookie {
    if (!session.dirty && !invalidCookie) {
        return response;
    }

    if (session.invalidated || session.count == 0 || (invalidCookie && !session.dirty)) {
        SKCookie *deletion = [SKCookie deletionCookieWithName:self.cookieName];
        deletion.secure = self.secure;
        deletion.HTTPOnly = self.HTTPOnly;
        deletion.sameSitePolicy = self.sameSitePolicy;
        return [response responseBySettingCookie:deletion];
    }

    NSString *newValue = SKSessionEncode(session.allValues,
                                         self.cookieName,
                                         self.encryptionKey,
                                         self.authenticationKey,
                                         self.lifetime,
                                         self.maximumPayloadSize);
    if (newValue == nil) {
        NSLog(@"ServerKit event=cookie_session_serialization_failed");
        return [SKResponse text:@"Internal Server Error" status:500];
    }

    SKCookie *cookie = [SKCookie cookieWithName:self.cookieName value:newValue];
    cookie.secure = self.secure;
    cookie.HTTPOnly = self.HTTPOnly;
    cookie.sameSitePolicy = self.sameSitePolicy;
    return [response responseBySettingCookie:cookie];
}

- (void)validateConfiguration {
    if (self.cookieName.length == 0 || self.lifetime < 1.0 || !isfinite(self.lifetime) ||
        self.lifetime > SKSessionMaximumLifetime ||
        self.maximumPayloadSize == 0 ||
        self.maximumPayloadSize > SKSessionMaximumPayloadSize) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Cookie session middleware has invalid limits or cookie configuration."];
    }

    SKCookie *probe = [SKCookie cookieWithName:self.cookieName value:@"probe"];
    probe.secure = self.secure;
    probe.HTTPOnly = self.HTTPOnly;
    probe.sameSitePolicy = self.sameSitePolicy;
    (void)probe.serializedHeaderValue;
}

@end

static NSData *SKSessionDerivedKey(NSData *secret, NSString *purpose) {
    uint8_t key[32];
    if (!sk_derive_key(secret.bytes, secret.length, purpose.UTF8String, key))
        [NSException raise:NSInternalInconsistencyException format:@"Session key derivation failed."];
    return [NSData dataWithBytes:key length:sizeof(key)];
}

static NSString *SKSessionBase64URLString(NSData *data) {
    NSString *encoded = [data base64EncodedStringWithOptions:0];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [encoded stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

static NSData *SKSessionDataFromBase64URLString(NSString *string) {
    if (string.length == 0 || string.length > SKSessionMaximumCookieValueSize) {
        return nil;
    }
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz"];
    if ([string rangeOfCharacterFromSet:[allowed invertedSet]].location != NSNotFound ||
        string.length % 4 == 1) {
        return nil;
    }
    NSMutableString *base64 = [[string stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                               mutableCopy];
    [base64 replaceOccurrencesOfString:@"_"
                            withString:@"/"
                               options:0
                                 range:NSMakeRange(0, base64.length)];
    while (base64.length % 4 != 0) {
        [base64 appendString:@"="];
    }
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    if (decoded == nil || ![SKSessionBase64URLString(decoded) isEqualToString:string]) {
        return nil;
    }
    return decoded;
}

static id SKSessionJSONCopy(id value) {
    if (value == nil || !SKJSONObjectIsValid(@{ @"value": value })) {
        return nil;
    }
    NSData *data = SKJSONDataWithObject(@{ @"value": value }, 0, NULL);
    NSDictionary *wrapper = data == nil ? nil :
        SKJSONObjectWithData(data, NULL);
    return wrapper[@"value"];
}

static NSString *SKSessionEncode(NSDictionary<NSString *, id> *values,
                                 NSString *cookieName,
                                 NSData *encryptionKey,
                                 NSData *authenticationKey,
                                 NSTimeInterval lifetime,
                                 NSUInteger maximumPayloadSize) {
    NSTimeInterval now = floor([NSDate date].timeIntervalSince1970);
    NSDictionary *envelope = @{
        @"data": values,
        @"exp": @((long long)(now + lifetime)),
        @"iat": @((long long)now),
        @"v": @1
    };
    if (!SKJSONObjectIsValid(envelope)) {
        return nil;
    }
#ifdef __APPLE__
    NSData *plaintext = SKJSONDataWithObject(envelope, NSJSONWritingSortedKeys, NULL);
#else
    NSData *plaintext = SKJSONDataWithObject(envelope, 0, NULL);
#endif
    if (plaintext == nil || plaintext.length > maximumPayloadSize) {
        return nil;
    }

    sk_buffer payload = {0};
    if (!sk_cookie(true, cookieName.UTF8String, encryptionKey.bytes, authenticationKey.bytes,
                   plaintext.bytes, plaintext.length, &payload)) return nil;
    NSString *encoded = SKSessionBase64URLString(SKTakeBuffer(&payload));
    return encoded.length <= SKSessionMaximumCookieValueSize ? encoded : nil;
}

static NSDictionary<NSString *, id> *SKSessionDecode(NSString *encoded,
                                                      NSString *cookieName,
                                                      NSData *encryptionKey,
                                                      NSData *authenticationKey,
                                                      NSUInteger maximumPayloadSize) {
    NSData *decoded = SKSessionDataFromBase64URLString(encoded);
    sk_buffer payload = {0};
    if (!sk_cookie(false, cookieName.UTF8String, encryptionKey.bytes, authenticationKey.bytes,
                   decoded.bytes, decoded.length, &payload)) return nil;
    NSData *plaintext = SKTakeBuffer(&payload);
    if (plaintext.length > maximumPayloadSize) return nil;
    NSDictionary *envelope = SKJSONObjectWithData(plaintext, NULL);
    if (![envelope isKindOfClass:[NSDictionary class]] ||
        ![envelope[@"v"] isKindOfClass:[NSNumber class]] ||
        [envelope[@"v"] integerValue] != 1 ||
        ![envelope[@"exp"] isKindOfClass:[NSNumber class]] ||
        [envelope[@"exp"] doubleValue] <= [NSDate date].timeIntervalSince1970 ||
        ![envelope[@"data"] isKindOfClass:[NSDictionary class]] ||
        !SKJSONObjectIsValid(envelope[@"data"])) {
        return nil;
    }
    return envelope[@"data"];
}
