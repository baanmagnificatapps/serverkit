#import "SKHTTPRequest+Internal.h"

#include <stdlib.h>

#include "ServerKitCore/http.h"

// Keep Foundation's definition of Unicode control characters after percent decoding.
static BOOL SKDecodedPathIsValid(NSString *path) {
    NSString *decoded = [path stringByRemovingPercentEncoding];
    return decoded && [decoded rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}

@implementation SKHTTPRequest

{
    NSData *_storedBody;
    SKVerifiedPath _verifiedPath;
}

// Only the transport parser calls this after both wire and Unicode validation.
+ (instancetype)sk_bufferedMessage:(const sk_message *)message
                           headers:(NSDictionary *)headers
                              body:(NSData *)body
                     remoteAddress:(NSString *)address {
    NSString *method = SKWireMethod(message->method);
    SKHTTPRequest *request = [[self alloc] initWithMethod:method target:@(message->target)
                                                  headers:headers body:body
                                         HTTPMajorVersion:message->major HTTPMinorVersion:message->minor
                                            remoteAddress:address];
    if (!request) return nil;
    SKHTTPVerb verb = SKVerbForName(request.method);
    size_t n = strcspn(message->target, "?%");
    if (verb && n && n < sizeof(request->_verifiedPath.path) && message->target[n] != '%') {
        request->_verifiedPath.verb = verb;
        request->_verifiedPath.length = (uint8_t)n;
        memcpy(request->_verifiedPath.path, message->target, n);
        request->_verifiedPath.path[n] = 0;
    }
    return request;
}

- (const SKVerifiedPath *)sk_verifiedPath {
    return _verifiedPath.length ? &_verifiedPath : NULL;
}

+ (BOOL)isValidPath:(NSString *)path {
    if (!path.length || path.length > 65536) return NO;
    const char *s = path.UTF8String;
    size_t n = [path lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    return sk_http_path(s, n) && (!memchr(s, '%', n) || SKDecodedPathIsValid(path));
}

+ (BOOL)isValidRequestTarget:(NSString *)target method:(NSString *)method {
    if ([target isEqualToString:@"*"]) return [method isEqualToString:@"OPTIONS"];
    if (!target.length || target.length > 65536) return NO;
    const char *s = target.UTF8String;
    size_t n = [target lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (!sk_http_target(s, n)) return NO;
    const char *query = memchr(s, '?', n);
    size_t length = query ? (size_t)(query-s) : n;
    return !memchr(s, '%', length) || SKDecodedPathIsValid([target substringToIndex:length]);
}

- (instancetype)initWithMethod:(NSString *)method
                         target:(NSString *)target
                        headers:(NSDictionary<NSString *, NSString *> *)headers
                           body:(NSData *)body
               HTTPMajorVersion:(NSUInteger)HTTPMajorVersion
               HTTPMinorVersion:(NSUInteger)HTTPMinorVersion
                  remoteAddress:(NSString *)remoteAddress {
    self = [super init];
    if (self) {
        _method = SKVerbName(SKVerbForName(method)) ?: [[method uppercaseString] copy];
        _target = [target copy];
        _headers = [headers copy] ?: @{};
        _storedBody = [body copy] ?: [NSData data];
        _bodyMode = SKHTTPRequestBodyModeBuffered;
        _declaredBodyLength = _storedBody.length;
        _HTTPMajorVersion = HTTPMajorVersion;
        _HTTPMinorVersion = HTTPMinorVersion;
        _remoteAddress = [remoteAddress copy] ?: @"";
    }
    return self;
}

- (instancetype)initStreamingWithMethod:(NSString *)method
                                  target:(NSString *)target
                                 headers:(NSDictionary<NSString *,NSString *> *)headers
                      declaredBodyLength:(unsigned long long)declaredBodyLength
                        HTTPMajorVersion:(NSUInteger)HTTPMajorVersion
                        HTTPMinorVersion:(NSUInteger)HTTPMinorVersion
                           remoteAddress:(NSString *)remoteAddress {
    self = [super init];
    if (self) {
        _method = SKVerbName(SKVerbForName(method)) ?: [[method uppercaseString] copy];
        _target = [target copy];
        _headers = [headers copy] ?: @{};
        _storedBody = nil;
        _bodyMode = SKHTTPRequestBodyModeStreaming;
        _declaredBodyLength = declaredBodyLength;
        _HTTPMajorVersion = HTTPMajorVersion;
        _HTTPMinorVersion = HTTPMinorVersion;
        _remoteAddress = [remoteAddress copy] ?: @"";
    }
    return self;
}

- (NSData *)body {
    if (self.bodyMode == SKHTTPRequestBodyModeStreaming) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"A streaming request body is delivered through its body receiver."];
    }
    return _storedBody ?: [NSData data];
}

@end
