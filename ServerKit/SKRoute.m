#include "ServerKitCore/routes.h"
#import "SKRoute+Internal.h"
#import "SKResponse.h"
#import <ServerKitHTTP/SKHTTPRequest.h>

static NSArray<NSString *> *SKNormalizeSegments(NSString *path) {
    if (path == nil) {
        path = @"";
    }
    NSString *s = path;
    if ([s hasPrefix:@"/"]) {
        s = [s substringFromIndex:1];
    }
    if ([s hasSuffix:@"/"]) {
        s = [s substringToIndex:s.length - 1];
    }
    if (s.length == 0) {
        return @[];
    }
    return [s componentsSeparatedByString:@"/"];
}

typedef struct {
    __unsafe_unretained NSArray<NSString *> *names;
    __unsafe_unretained NSString *path;
    __unsafe_unretained NSMutableDictionary *parameters;
} SKCaptures;

static void SKCapture(void *ctx, size_t ordinal, size_t offset, size_t length) {
    SKCaptures *captures = ctx;
    // The wire path is ASCII, so byte offsets are also NSString indexes.
    captures->parameters[captures->names[ordinal]] =
        [captures->path substringWithRange:NSMakeRange(offset, length)];
}

@implementation SKRoute {
    NSData *_patternBytes;
}

- (instancetype)initWithMethod:(NSString *)method
                   pathPattern:(NSString *)pathPattern
                  asyncHandler:(SKAsyncRouteHandler)handler {
    return [self initWithMethod:method pathPattern:pathPattern middleware:@[]
                  asyncHandler:handler];
}

- (instancetype)initWithMethod:(NSString *)method
                   pathPattern:(NSString *)pathPattern
                    middleware:(NSArray *)middleware
                  asyncHandler:(SKAsyncRouteHandler)handler {
    if (handler == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Routes require a handler."];
    }
    self = [super init];
    if (self) {
        _method = [method.uppercaseString copy];
        _pathPattern = [pathPattern copy];
        _asyncHandler = [handler copy];
        _bodyMode = SKRouteBodyModeBuffered;
        _middleware = [middleware copy] ?: @[];
        [self preparePattern];
    }
    return self;
}

- (instancetype)initWithMethod:(NSString *)method
                   pathPattern:(NSString *)pathPattern
                 streamHandler:(SKStreamingRouteHandler)handler
                    middleware:(NSArray *)middleware {
    if (handler == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Streaming routes require a handler."];
    }
    self = [super init];
    if (self) {
        _method = [method.uppercaseString copy];
        _pathPattern = [pathPattern copy];
        _streamingHandler = [handler copy];
        _middleware = [middleware copy] ?: @[];
        [self preparePattern];
        _bodyMode = SKRouteBodyModeStreaming;
        _asyncHandler = [^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse text:@"Streaming route requires transport admission." status:500]);
        } copy];
    }
    return self;
}

- (void)preparePattern {
    _patternSegments = SKNormalizeSegments(_pathPattern);
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *segment in _patternSegments)
        if ([segment hasPrefix:@":"]) [names addObject:[segment substringFromIndex:1]];
    _parameterCount = names.count;
    const char *pattern = _pathPattern.UTF8String;
    if (pattern && strlen(pattern) == [_pathPattern lengthOfBytesUsingEncoding:NSUTF8StringEncoding])
        _patternBytes = [NSData dataWithBytes:pattern length:strlen(pattern)+1];
    if (_parameterCount) {
        // Retained requests must not keep the route handler or middleware alive.
        NSArray *keys = [names copy];
        NSData *patternData = _patternBytes;
        _pathCapture = ^(NSString *path, const char *bytes, NSMutableDictionary *parameters) {
            SKCaptures captures = {keys, path, parameters};
            sk_route_captures(patternData.bytes, bytes, SKCapture, &captures);
        };
    }
}

// Compare only at registration. Equivalent patterns have the same method,
// literal segments and parameter positions, regardless of parameter names.
- (NSComparisonResult)compareForRouting:(SKRoute *)other {
    NSComparisonResult method = [self.method compare:other.method];
    if (method != NSOrderedSame) return method;
    NSArray<NSString *> *a = self.patternSegments;
    NSArray<NSString *> *b = other.patternSegments;
    if (a.count != b.count) return a.count < b.count ? NSOrderedAscending : NSOrderedDescending;
    if (self.parameterCount != other.parameterCount) {
        return self.parameterCount < other.parameterCount ? NSOrderedAscending : NSOrderedDescending;
    }
    for (NSUInteger i = 0; i < a.count; i++) {
        BOOL left = [a[i] hasPrefix:@":"];
        BOOL right = [b[i] hasPrefix:@":"];
        if (left != right) return left ? NSOrderedDescending : NSOrderedAscending;
        if (!left) {
            NSComparisonResult literal = [a[i] compare:b[i] options:NSLiteralSearch];
            if (literal != NSOrderedSame) return literal;
        }
    }
    return NSOrderedSame;
}

- (BOOL)matchesValidatedBytes:(const char *)bytes {
    return sk_pattern_matches(_patternBytes.bytes, bytes);
}

- (void)capturePath:(NSString *)path bytes:(const char *)bytes
         parameters:(NSMutableDictionary<NSString *, NSString *> *)parameters {
    if (_pathCapture && parameters) _pathCapture(path, bytes, parameters);
}

- (BOOL)matchesPath:(NSString *)path
         parameters:(NSMutableDictionary<NSString *, NSString *> *)parameters {
    [parameters removeAllObjects];
    if ([path isEqualToString:@"*"])
        return [_method isEqualToString:@"OPTIONS"] && [_pathPattern isEqualToString:@"*"];
    if (![SKHTTPRequest isValidPath:path]) return NO;
    const char *bytes = path.UTF8String;
    if (![self matchesValidatedBytes:bytes]) return NO;
    [self capturePath:path bytes:bytes parameters:parameters];
    return YES;
}

@end
